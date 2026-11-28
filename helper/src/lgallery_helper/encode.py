import os
import subprocess
import tempfile
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from . import vmaf
from .ffmpeg import HelperError, MediaInfo, Tools, find_tools, probe, usable_av1_encoders
from .priority import background_popen_kwargs, worker_threads

MAX_ATTEMPTS = 3
QUALITY_STEP = 3
QUALITY_FLOOR = 10


@dataclass
class Target:
    vmaf_mean: float
    vmaf_p1: float


TARGETS = {
    "balanced": Target(vmaf_mean=97.0, vmaf_p1=94.5),
    "smaller": Target(vmaf_mean=96.0, vmaf_p1=93.5),
}

# CRF for libsvtav1, CQ for the hardware encoders; a lower number is higher quality.
# qsv and amf have not been calibrated: they borrow the nvenc values (see CALIBRATION.md).
START_QUALITY = {
    "libsvtav1": {"balanced": 26, "smaller": 30},
    "av1_nvenc": {"balanced": 28, "smaller": 32},
    "av1_qsv": {"balanced": 28, "smaller": 32},
    "av1_amf": {"balanced": 28, "smaller": 32},
}

_SUPPORTED_VIDEO = ("hevc", "h264")


class UnsupportedInput(HelperError):
    """The video is outside what the helper can convert without changing anything but the video."""


@dataclass
class EncodeReport:
    encoder: str
    quality: int
    attempts: int
    met_target: bool
    size: int
    frames: int
    seconds: float  # the whole run: every attempt and its quality check
    vmaf_mean: float
    vmaf_p1: float


def _quality_flags(encoder: str, quality: int, threads: int) -> list[str]:
    q = str(quality)
    match encoder:
        case "libsvtav1":
            return ["-preset", "6", "-crf", q, "-svtav1-params", f"lp={threads}"]
        case "av1_nvenc":
            return ["-preset", "p7", "-tune", "hq", "-rc", "vbr", "-cq", q, "-b:v", "0", "-multipass", "fullres"]
        case "av1_qsv":
            return ["-global_quality", q]
        case "av1_amf":
            return ["-rc", "cqp", "-qp_i", q, "-qp_p", q]
    raise HelperError(f"Unknown encoder '{encoder}'. Use one of: {', '.join(START_QUALITY)}.")


def build_command(
    tools: Tools, info: MediaInfo, src: Path, dst: Path, encoder: str, quality: int, threads: int
) -> list[str]:
    pix_fmt = "yuv420p10le" if encoder == "libsvtav1" else "p010le"
    cmd = [
        str(tools.ffmpeg), "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-filter_threads", str(threads), "-threads", str(threads),
        # The display matrix stays in the file instead of being baked into the pixels.
        "-noautorotate", "-i", str(src),
        "-map", "0:v:0", "-map", "0:a?", "-c:a", "copy",
        "-c:v", encoder, *_quality_flags(encoder, quality, threads),
        "-pix_fmt", pix_fmt, "-g", "300",
        "-fps_mode", "passthrough", "-map_metadata", "0", "-movflags", "+faststart",
    ]
    for flag, value in (
        ("-color_primaries", info.color_primaries),
        ("-color_trc", info.color_trc),
        ("-colorspace", info.colorspace),
        ("-color_range", info.color_range),
    ):
        if value:
            cmd += [flag, value]
    return [*cmd, str(dst)]


def _check_supported(info: MediaInfo) -> None:
    if info.video_codec not in _SUPPORTED_VIDEO:
        raise UnsupportedInput(
            f"This video is {info.video_codec}; the helper only converts HEVC and H.264 videos."
        )
    if len(info.audio_codecs) > 1:
        raise UnsupportedInput(
            f"This video has {len(info.audio_codecs)} audio tracks; the helper copies a single "
            "audio track and will not drop or re-encode any."
        )
    if info.audio_codecs and info.audio_codecs[0] != "aac":
        raise UnsupportedInput(
            f"The audio is {info.audio_codecs[0]}, not AAC; the helper copies audio untouched "
            "and cannot put it in an MP4 unchanged."
        )


def _run_encode(
    cmd: list[str], duration: float, popen_kwargs: dict, on_progress: Callable[[float], None] | None
) -> None:
    cmd = [cmd[0], "-progress", "pipe:1", "-nostats", *cmd[1:]]
    # stderr goes to a file so a chatty ffmpeg cannot fill a pipe while we read progress from stdout.
    with tempfile.TemporaryFile("w+", encoding="utf-8", errors="replace") as errors:
        try:
            proc = subprocess.Popen(
                cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=errors,
                text=True, encoding="utf-8", errors="replace", **popen_kwargs,
            )
        except OSError as exc:
            raise HelperError(f"Could not start ffmpeg: {exc}") from exc
        try:
            for line in proc.stdout:
                key, _, value = line.strip().partition("=")
                if on_progress and key == "out_time_us" and value.isdigit() and duration > 0:
                    on_progress(min(1.0, int(value) / 1_000_000 / duration))
            code = proc.wait()
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        if code != 0:
            errors.seek(0)
            tail = " ".join(errors.read().strip().splitlines()[-3:]) or "no details"
            raise HelperError(f"ffmpeg stopped with an error while encoding: {tail}")


def encode_to_target(
    src: Path,
    dst: Path,
    preset: str,
    encoder: str = "auto",
    full_speed: bool = False,
    on_progress: Callable[[float], None] | None = None,
) -> EncodeReport:
    """Encode `src` to AV1 at `dst`, lowering the quality number until VMAF meets the preset.

    `on_progress` gets 0..1 for the encode of the attempt in progress.
    """
    src, dst = Path(src), Path(dst)
    if preset not in TARGETS:
        raise HelperError(f"Unknown preset '{preset}'. Use one of: {', '.join(TARGETS)}.")
    if encoder != "auto" and encoder not in START_QUALITY:
        raise HelperError(f"Unknown encoder '{encoder}'. Use auto or one of: {', '.join(START_QUALITY)}.")

    info = probe(src)
    _check_supported(info)
    tools = find_tools()
    if encoder == "auto":
        encoder = usable_av1_encoders(tools)[0]

    target = TARGETS[preset]
    threads = worker_threads(full_speed)
    popen_kwargs = background_popen_kwargs(full_speed)
    quality = START_QUALITY[encoder][preset]
    started = time.monotonic()
    attempt_files: list[Path] = []
    try:
        for attempt in range(1, MAX_ATTEMPTS + 1):
            part = dst.with_name(f".{dst.stem}.attempt{attempt}{dst.suffix}")
            attempt_files.append(part)
            _run_encode(
                build_command(tools, info, src, part, encoder, quality, threads),
                info.duration, popen_kwargs, on_progress,
            )
            frames = probe(part).frame_count
            if frames != info.frame_count:
                raise HelperError(
                    f"The encoded video has {frames} frames but the original has {info.frame_count}; "
                    "the result was discarded."
                )
            result = vmaf.score(tools, part, src, threads, popen_kwargs=popen_kwargs)
            met = result.mean >= target.vmaf_mean and result.p1 >= target.vmaf_p1
            if met or attempt == MAX_ATTEMPTS or quality <= QUALITY_FLOOR:
                os.replace(part, dst)
                return EncodeReport(
                    encoder=encoder, quality=quality, attempts=attempt, met_target=met,
                    size=dst.stat().st_size, frames=frames, seconds=time.monotonic() - started,
                    vmaf_mean=result.mean, vmaf_p1=result.p1,
                )
            part.unlink()
            quality = max(QUALITY_FLOOR, quality - QUALITY_STEP)
        raise AssertionError("unreachable: the last attempt always returns")
    finally:
        for leftover in attempt_files:
            leftover.unlink(missing_ok=True)
