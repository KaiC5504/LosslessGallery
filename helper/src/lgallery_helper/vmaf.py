import json
import math
import subprocess
import tempfile
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

from .ffmpeg import HelperError, Packets, Tools, video_packets
from .priority import background_popen_kwargs

# One libvmaf pass barely speeds up with more threads, so long videos are cut into windows that
# are scored side by side, each with this share of the thread budget.
THREADS_PER_WINDOW = 2
WINDOW_MIN_FRAMES = 600
# VMAF's motion feature compares each frame with its neighbours, so a window also decodes a few
# frames on either side that it does not count, and its edge frames score as in a single pass.
EDGE_FRAMES = 2


@dataclass
class VmafScore:
    mean: float
    p1: float  # the score the worst 1% of frames fall below
    frames: int


@dataclass(frozen=True)
class Window:
    first: int
    count: int


def pooled(values: list[float]) -> VmafScore:
    values = sorted(values)
    if not values:
        raise HelperError("VMAF scored no frames; the two videos may not overlap in time.")
    return VmafScore(mean=sum(values) / len(values), p1=values[int(len(values) * 0.01)], frames=len(values))


def plan_windows(frames: int, parts: int, subsample: int) -> list[Window]:
    """At most `parts` windows covering every frame once, each starting on a frame a single pass scores."""
    inner = {round(frames * k / parts / subsample) * subsample for k in range(1, parts)}
    bounds = sorted({0, frames} | {b for b in inner if 0 < b < frames})
    return [Window(a, b - a) for a, b in zip(bounds, bounds[1:])]


def _split(threads: int, jobs: int) -> tuple[int, int]:
    parts = max(1, min(threads // THREADS_PER_WINDOW, jobs))
    return parts, max(1, threads // parts)


def _in_parallel(tasks: list[Callable[[], list[float]]], workers: int) -> list[list[float]]:
    with ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
        futures = [pool.submit(task) for task in tasks]
    return [future.result() for future in futures]


def _run_libvmaf(
    tools: Tools, distorted: tuple[list[str], Path], reference: tuple[list[str], Path],
    threads: int, subsample: int, full_speed: bool,
) -> dict[int, float]:
    """Per-frame VMAF keyed by the frame's index in this run, for the frames libvmaf scored.

    Both sides get the same 10-bit conversion so an 8-bit source is not marked down for the
    encoder's 10-bit output.
    """
    # log_path sits inside the filter graph, where a drive letter's colon breaks parsing, so
    # ffmpeg runs in a scratch folder and writes a plain relative file name.
    with tempfile.TemporaryDirectory(prefix="lgallery-vmaf-") as scratch:
        log_name = "vmaf.json"
        # Frames are paired by their index, not their timestamps: after a seek the two files'
        # timebases round the start differently and libvmaf's frame sync then pairs some frames
        # with their neighbours. The frame counts are checked by the callers instead.
        graph = (
            "[0:v]settb=1/30,setpts=N,format=yuv420p10le[d];"
            "[1:v]settb=1/30,setpts=N,format=yuv420p10le[r];"
            f"[d][r]libvmaf=n_threads={threads}:n_subsample={subsample}:shortest=1"
            f":log_fmt=json:log_path={log_name}"
        )
        cmd = [
            str(tools.ffmpeg), "-hide_banner", "-loglevel", "error", "-nostdin",
            "-filter_threads", str(threads), "-filter_complex_threads", str(threads),
        ]
        for seek, path in (distorted, reference):
            cmd += ["-threads", str(threads), "-noautorotate", *seek, "-i", str(path)]
        cmd += ["-lavfi", graph, "-f", "null", "-"]
        try:
            result = subprocess.run(
                cmd, cwd=scratch, capture_output=True, text=True, encoding="utf-8", errors="replace",
                stdin=subprocess.DEVNULL, **background_popen_kwargs(full_speed),
            )
        except OSError as exc:
            raise HelperError(f"Could not run ffmpeg to measure quality: {exc}") from exc
        log = Path(scratch) / log_name
        if result.returncode != 0 or not log.is_file():
            detail = result.stderr.strip().splitlines()[-1:] or ["no details"]
            raise HelperError(f"Measuring quality with VMAF failed: {detail[0]}")
        try:
            frames = json.loads(log.read_text(encoding="utf-8"))["frames"]
            return {int(f["frameNum"]): float(f["metrics"]["vmaf"]) for f in frames}
        except (KeyError, TypeError, ValueError) as exc:
            raise HelperError("Measuring quality with VMAF failed: its log could not be read.") from exc


def _cut(packets: Packets, begin: int, end: int) -> list[str]:
    """-ss/-t that decode exactly frames begin..end-1: every cut falls halfway between two frames."""
    args, start = [], 0.0
    if begin > 0:
        start = (packets.pts[begin - 1] + packets.pts[begin]) / 2 - packets.start_time
        args += ["-ss", f"{start:.6f}"]
    if end < len(packets.pts):
        stop = (packets.pts[end - 1] + packets.pts[end]) / 2 - packets.start_time
        args += ["-t", f"{stop - start:.6f}"]
    return args


def _score_window(
    tools: Tools, distorted: Path, reference: Path, dist: Packets, ref: Packets, window: Window,
    threads: int, subsample: int, full_speed: bool,
) -> list[float]:
    lead = subsample * math.ceil(EDGE_FRAMES / subsample)  # keeps the run's scored frames on the single pass's
    begin = max(0, window.first - lead)
    end = min(len(ref.pts), window.first + window.count + EDGE_FRAMES)
    scores = _run_libvmaf(
        tools, (_cut(dist, begin, end), distorted), (_cut(ref, begin, end), reference),
        threads, subsample, full_speed,
    )
    offset = window.first - begin
    values = [v for n, v in sorted(scores.items()) if offset <= n < offset + window.count]
    if len(scores) != math.ceil((end - begin) / subsample) or len(values) != math.ceil(window.count / subsample):
        raise HelperError(
            "Measuring quality with VMAF failed: a part of the converted video did not line up with the original."
        )
    return values


def score(
    tools: Tools,
    distorted: Path,
    reference: Path,
    threads: int,
    subsample: int = 5,
    full_speed: bool = False,
) -> VmafScore:
    """VMAF of `distorted` against `reference` on every `subsample`-th frame.

    A long video is scored in windows side by side that together use `threads`, pooled over
    the same frames a single pass would score. Runs at background priority unless `full_speed`.
    """
    distorted, reference = Path(distorted).resolve(), Path(reference).resolve()
    dist, ref = video_packets(tools, distorted), video_packets(tools, reference)
    if len(dist.pts) != len(ref.pts):
        raise HelperError(
            f"Measuring quality with VMAF failed: the converted video has {len(dist.pts)} frames "
            f"and the original {len(ref.pts)}."
        )
    parts, per = _split(threads, len(ref.pts) // WINDOW_MIN_FRAMES)
    windows = plan_windows(len(ref.pts), parts, subsample)
    chunks = _in_parallel(
        [
            lambda w=w: _score_window(tools, distorted, reference, dist, ref, w, per, subsample, full_speed)
            for w in windows
        ],
        len(windows),
    )
    return pooled([v for chunk in chunks for v in chunk])


def score_samples(
    tools: Tools, samples: list[tuple[Path, float, float]], reference: Path, threads: int, full_speed: bool,
) -> VmafScore:
    """Every frame of each (sample file, start, length) against that stretch of `reference`, pooled.

    A sample's first and last frames lack a neighbour on one side and are left out.
    """
    reference = Path(reference).resolve()
    parts, per = _split(threads, len(samples))

    def one(sample: tuple[Path, float, float]) -> list[float]:
        path, start, length = sample
        scores = _run_libvmaf(
            tools, ([], Path(path).resolve()), (["-ss", f"{start:.3f}", "-t", f"{length:.3f}"], reference),
            per, 1, full_speed,
        )
        return [scores[n] for n in sorted(scores)[1:-1]]

    chunks = _in_parallel([lambda s=s: one(s) for s in samples], parts)
    return pooled([v for chunk in chunks for v in chunk])
