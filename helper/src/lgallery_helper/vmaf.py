import json
import subprocess
import tempfile
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

from .ffmpeg import ALL_FRAMES, HelperError, Tools, video_packets
from .priority import background_popen_kwargs

# The quick test's samples are scored side by side, each with this share of the thread budget.
THREADS_PER_SAMPLE = 2


@dataclass
class VmafScore:
    mean: float
    p1: float  # the score the worst 1% of frames fall below
    frames: int


def pooled(values: list[float]) -> VmafScore:
    values = sorted(values)
    if not values:
        raise HelperError("VMAF scored no frames; the two videos may not overlap in time.")
    return VmafScore(mean=sum(values) / len(values), p1=values[int(len(values) * 0.01)], frames=len(values))


def _run_libvmaf(
    tools: Tools, distorted: tuple[list[str], Path], reference: tuple[list[str], Path],
    threads: int, subsample: int, full_speed: bool, all_frames: bool = False,
) -> tuple[list[dict], int]:
    """libvmaf's per-frame log for `distorted` against `reference`, each given as (seek arguments,
    path), and how many frame pairs it compared, scored or not.

    Both sides get the same 10-bit conversion so an 8-bit source is not marked down for the
    encoder's 10-bit output.
    """
    # log_path sits inside the filter graph, where a drive letter's colon breaks parsing, so
    # ffmpeg runs in a scratch folder and writes a plain relative file name.
    with tempfile.TemporaryDirectory(prefix="lgallery-vmaf-") as scratch:
        log_name = "vmaf.json"
        # Frames are paired by index: paired by timestamp, libvmaf's frame sync matches some
        # frames with their neighbours when the two files round frame times differently
        # (variable frame timing, or after a seek). With shortest=1 it stops at the end of the
        # shorter side, so the number of pairs (the frames ffmpeg's progress counts out of
        # libvmaf) is the smaller of the two sides' decoded frames, which the callers check.
        graph = (
            "[0:v]settb=1/30,setpts=N,format=yuv420p10le[d];"
            "[1:v]settb=1/30,setpts=N,format=yuv420p10le[r];"
            f"[d][r]libvmaf=n_threads={threads}:n_subsample={subsample}:shortest=1"
            f":log_fmt=json:log_path={log_name}"
        )
        cmd = [
            str(tools.ffmpeg), "-hide_banner", "-loglevel", "error", "-nostdin", "-progress", "pipe:1", "-nostats",
            "-filter_threads", str(threads), "-filter_complex_threads", str(threads),
        ]
        for seek, path in (distorted, reference):
            reader = ALL_FRAMES if all_frames else ()
            cmd += ["-threads", str(threads), "-noautorotate", *reader, *seek, "-i", str(Path(path).resolve())]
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
        counts = [line[len("frame="):] for line in result.stdout.splitlines() if line.startswith("frame=")]
        try:
            return json.loads(log.read_text(encoding="utf-8"))["frames"], int(counts[-1])
        except (KeyError, TypeError, ValueError, IndexError) as exc:
            raise HelperError("Measuring quality with VMAF failed: its log could not be read.") from exc


def score(
    tools: Tools,
    distorted: Path,
    reference: Path,
    threads: int,
    subsample: int = 5,
    full_speed: bool = False,
    all_frames: bool = False,
) -> VmafScore:
    """VMAF of `distorted` against `reference` on every `subsample`-th frame, in one pass.

    Frames are paired by position, so the two files must hold the same frames in the same
    order, as the encode's frame-count check makes sure. Runs at background priority unless
    `full_speed`. Splitting the video into windows scored side by side was tried and dropped: it
    was faster only by using more of the CPU (CALIBRATION.md). `all_frames` is for a video whose
    edit list cuts frames off, which the encode keeps: both sides are then read whole.
    """
    count = len(video_packets(tools, reference).pts)
    if len(video_packets(tools, distorted).pts) != count:
        raise HelperError("Measuring quality with VMAF failed: the two videos do not have the same number of frames.")
    frames, paired = _run_libvmaf(
        tools, ([], distorted), ([], reference), threads, subsample, full_speed, all_frames
    )
    # A frame lost in decoding on either side would shift every later pair by one.
    if paired != count or len(frames) != -(-count // subsample):
        raise HelperError("Measuring quality with VMAF failed: it did not compare every frame of the video.")
    return pooled([f["metrics"]["vmaf"] for f in frames])


def score_samples(
    tools: Tools, samples: list[tuple[Path, float, float]], reference: Path, threads: int, full_speed: bool,
    before_each: Callable[[], None] | None = None, all_frames: bool = False,
) -> VmafScore:
    """Every frame of each (sample file, start, length) against that stretch of `reference`, pooled.

    A sample's first and last frames lack a neighbour on one side and are left out.
    `before_each` runs before each sample is scored; an exception from it stops the scoring.
    """
    parts = max(1, min(threads // THREADS_PER_SAMPLE, len(samples)))
    per = max(1, threads // parts)

    def one(sample: tuple[Path, float, float]) -> list[float]:
        if before_each:
            before_each()
        path, start, length = sample
        expected = len(video_packets(tools, path).pts)
        frames, paired = _run_libvmaf(
            tools, ([], path), (["-ss", f"{start:.3f}", "-t", f"{length:.3f}"], reference),
            per, 1, full_speed, all_frames,
        )
        if paired != expected or len(frames) != expected:
            raise HelperError(
                "Measuring quality with VMAF failed: a sample did not line up with the original."
            )
        values = [f["metrics"]["vmaf"] for f in sorted(frames, key=lambda f: f["frameNum"])]
        return values[1:-1]

    with ThreadPoolExecutor(max_workers=parts) as pool:
        futures = [pool.submit(one, s) for s in samples]
    return pooled([v for future in futures for v in future.result()])
