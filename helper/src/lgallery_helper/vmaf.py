import json
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path

from .ffmpeg import HelperError, Tools
from .priority import background_popen_kwargs


@dataclass
class VmafScore:
    mean: float
    p1: float  # the score the worst 1% of frames fall below
    frames: int


def score(
    tools: Tools,
    distorted: Path,
    reference: Path,
    threads: int,
    subsample: int = 5,
    full_speed: bool = False,
) -> VmafScore:
    """VMAF of `distorted` against `reference` on every `subsample`-th frame.

    Both sides get the same 10-bit conversion so an 8-bit source is not marked down for the
    encoder's 10-bit output. Runs at background priority unless `full_speed`.
    """
    # log_path sits inside the filter graph, where a drive letter's colon breaks parsing, so
    # ffmpeg runs in a scratch folder and writes a plain relative file name.
    with tempfile.TemporaryDirectory(prefix="lgallery-vmaf-") as scratch:
        log_name = "vmaf.json"
        graph = (
            "[0:v]setpts=PTS-STARTPTS,format=yuv420p10le[d];"
            "[1:v]setpts=PTS-STARTPTS,format=yuv420p10le[r];"
            f"[d][r]libvmaf=n_threads={threads}:n_subsample={subsample}:log_fmt=json:log_path={log_name}"
        )
        cmd = [
            str(tools.ffmpeg), "-hide_banner", "-loglevel", "error", "-nostdin",
            "-filter_threads", str(threads), "-filter_complex_threads", str(threads),
            "-threads", str(threads), "-noautorotate", "-i", str(Path(distorted).resolve()),
            "-threads", str(threads), "-noautorotate", "-i", str(Path(reference).resolve()),
            "-lavfi", graph, "-f", "null", "-",
        ]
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
        frames = json.loads(log.read_text(encoding="utf-8"))["frames"]

    values = sorted(f["metrics"]["vmaf"] for f in frames)
    if not values:
        raise HelperError("VMAF scored no frames; the two videos may not overlap in time.")
    return VmafScore(
        mean=sum(values) / len(values),
        p1=values[int(len(values) * 0.01)],
        frames=len(values),
    )
