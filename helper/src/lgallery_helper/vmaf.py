import json
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

from .ffmpeg import HelperError, Tools, video_packets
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
    threads: int, subsample: int, full_speed: bool,
) -> list[dict]:
    """libvmaf's per-frame log for `distorted` against `reference`, each given as (seek arguments, path).

    Both sides get the same 10-bit conversion so an 8-bit source is not marked down for the
    encoder's 10-bit output.
    """
    # log_path sits inside the filter graph, where a drive letter's colon breaks parsing, so
    # ffmpeg runs in a scratch folder and writes a plain relative file name.
    with tempfile.TemporaryDirectory(prefix="lgallery-vmaf-") as scratch:
        log_name = "vmaf.json"
        # Frames are paired by index: paired by timestamp, libvmaf's frame sync matches some
        # frames with their neighbours when the two files round frame times differently
        # (variable frame timing, or after a seek). shortest=1 stops it padding a short side,
        # so the callers' frame counts catch a mismatch.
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
            cmd += ["-threads", str(threads), "-noautorotate", *seek, "-i", str(Path(path).resolve())]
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
            return json.loads(log.read_text(encoding="utf-8"))["frames"]
        except (KeyError, TypeError, ValueError) as exc:
            raise HelperError("Measuring quality with VMAF failed: its log could not be read.") from exc


def score(
    tools: Tools,
    distorted: Path,
    reference: Path,
    threads: int,
    subsample: int = 5,
    full_speed: bool = False,
) -> VmafScore:
    """VMAF of `distorted` against `reference` on every `subsample`-th frame, in one pass.

    Frames are paired by position, so the two files must hold the same frames in the same
    order, as the encode's frame-count check makes sure. Runs at background priority unless
    `full_speed`. Splitting the video into windows scored side by side was tried and dropped: it
    was faster only by using more of the CPU (CALIBRATION.md).
    """
    count = len(video_packets(tools, reference).pts)
    if len(video_packets(tools, distorted).pts) != count:
        raise HelperError("Measuring quality with VMAF failed: the two videos do not have the same number of frames.")
    frames = _run_libvmaf(tools, ([], distorted), ([], reference), threads, subsample, full_speed)
    if len(frames) != -(-count // subsample):
        raise HelperError("Measuring quality with VMAF failed: it did not score every frame of the video.")
    return pooled([f["metrics"]["vmaf"] for f in frames])


def score_samples(
    tools: Tools, samples: list[tuple[Path, float, float]], reference: Path, threads: int, full_speed: bool,
) -> VmafScore:
    """Every frame of each (sample file, start, length) against that stretch of `reference`, pooled.

    A sample's first and last frames lack a neighbour on one side and are left out.
    """
    parts = max(1, min(threads // THREADS_PER_SAMPLE, len(samples)))
    per = max(1, threads // parts)

    def one(sample: tuple[Path, float, float]) -> list[float]:
        path, start, length = sample
        expected = len(video_packets(tools, path).pts)
        frames = _run_libvmaf(
            tools, ([], path), (["-ss", f"{start:.3f}", "-t", f"{length:.3f}"], reference),
            per, 1, full_speed,
        )
        if len(frames) != expected:
            raise HelperError(
                "Measuring quality with VMAF failed: a sample did not line up with the original."
            )
        values = [f["metrics"]["vmaf"] for f in sorted(frames, key=lambda f: f["frameNum"])]
        return values[1:-1]

    with ThreadPoolExecutor(max_workers=parts) as pool:
        futures = [pool.submit(one, s) for s in samples]
    return pooled([v for future in futures for v in future.result()])
