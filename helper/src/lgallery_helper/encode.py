import os
import subprocess
import tempfile
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from . import vmaf
from .ffmpeg import (
    INPUT_FORMAT, NO_AV1_ENCODER, SOFTWARE_ENCODER, HelperError, MediaInfo, Tools, find_tools, probe,
    usable_av1_encoders,
)
from .priority import background_popen_kwargs, worker_threads

MAX_ATTEMPTS = 3
QUALITY_STEP = 3
QUALITY_FLOOR = 10
SVT_PRESET = 6

# Not a real target: one deliberately poor libsvtav1 pass so the phone can be shown rejecting it.
# It is accepted only when the caller allows debug presets.
DEBUG_PRESET = "debug-bad"
DEBUG_QUALITY = 58
DEBUG_SVT_PRESET = 10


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
    "av1_nvenc": {"balanced": 31, "smaller": 34},
    "av1_qsv": {"balanced": 31, "smaller": 34},
    "av1_amf": {"balanced": 31, "smaller": 34},
}

_SUPPORTED_VIDEO = ("hevc", "h264")


class UnsupportedInput(HelperError):
    """The video is outside what the helper can convert without changing anything but the video."""


class EncodeFailed(HelperError):
    """An encoder produced no usable file; with encoder="auto" the next one is tried."""


@dataclass
class EncodeReport:
    encoder: str
    quality: int
    attempts: int  # of the encoder that produced the result
    met_target: bool | None  # None, like the VMAF numbers, when nothing was scored (debug preset)
    size: int
    frames: int
    seconds: float  # the whole run: every attempt, quality check and encoder tried
    vmaf_mean: float | None
    vmaf_p1: float | None


def _quality_flags(encoder: str, quality: int, threads: int, svt_preset: int) -> list[str]:
    q = str(quality)
    match encoder:
        case "libsvtav1":
            return ["-preset", str(svt_preset), "-crf", q, "-svtav1-params", f"lp={threads}"]
        case "av1_nvenc":
            return ["-preset", "p7", "-tune", "hq", "-rc", "vbr", "-cq", q, "-b:v", "0", "-multipass", "fullres"]
        case "av1_qsv":
            return ["-global_quality", q]
        case "av1_amf":
            return ["-rc", "cqp", "-qp_i", q, "-qp_p", q]
    raise HelperError(f"Unknown encoder '{encoder}'. Use one of: {', '.join(START_QUALITY)}.")


def build_command(
    tools: Tools, info: MediaInfo, src: Path, dst: Path, encoder: str, quality: int, threads: int,
    svt_preset: int = SVT_PRESET,
) -> list[str]:
    pix_fmt = "yuv420p10le" if encoder == "libsvtav1" else "p010le"
    cmd = [
        str(tools.ffmpeg), "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-filter_threads", str(threads), "-threads", str(threads),
        # The display matrix stays in the file instead of being baked into the pixels.
        "-noautorotate", "-f", INPUT_FORMAT, "-i", str(src),
        "-map", "0:v:0", "-map", "0:a?", "-c:a", "copy",
        "-c:v", encoder, *_quality_flags(encoder, quality, threads, svt_preset),
        "-pix_fmt", pix_fmt, "-g", "300",
        "-fps_mode", "passthrough", "-map_metadata", "0",
        # Without use_metadata_tags the MP4 muxer drops QuickTime mdta keys (location, make, creation date).
        "-movflags", "+faststart+use_metadata_tags",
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
            raise EncodeFailed(f"ffmpeg stopped with an error while encoding: {tail}")


@dataclass
class _Job:
    tools: Tools
    info: MediaInfo
    src: Path
    dst: Path
    target: Target | None  # None for the debug preset
    preset: str
    threads: int
    full_speed: bool
    on_progress: Callable[[float], None] | None
    on_stage: Callable[[str], None] | None
    started: float


def _attempt_path(dst: Path, attempt: int) -> Path:
    return dst.with_name(f".{dst.stem}.attempt{attempt}{dst.suffix}")


def _count_frames(job: _Job, part: Path) -> int:
    frames = probe(part).frame_count
    if frames != job.info.frame_count:
        raise EncodeFailed(
            f"The encoded video has {frames} frames but the original has {job.info.frame_count}; "
            "the result was discarded."
        )
    return frames


def _closed_loop(job: _Job, encoder: str) -> EncodeReport:
    popen_kwargs = background_popen_kwargs(job.full_speed)
    quality = START_QUALITY[encoder][job.preset]
    dst = job.dst
    attempt_files: list[Path] = []
    try:
        attempt = 0
        while True:
            attempt += 1
            part = _attempt_path(dst, attempt)
            attempt_files.append(part)
            if job.on_stage:
                job.on_stage("encoding")
            _run_encode(
                build_command(job.tools, job.info, job.src, part, encoder, quality, job.threads),
                job.info.duration, popen_kwargs, job.on_progress,
            )
            frames = _count_frames(job, part)
            if job.on_stage:
                job.on_stage("scoring")
            result = vmaf.score(job.tools, part, job.src, job.threads, full_speed=job.full_speed)
            met = result.mean >= job.target.vmaf_mean and result.p1 >= job.target.vmaf_p1
            if met or attempt == MAX_ATTEMPTS or quality <= QUALITY_FLOOR:
                os.replace(part, dst)
                return EncodeReport(
                    encoder=encoder, quality=quality, attempts=attempt, met_target=met,
                    size=dst.stat().st_size, frames=frames, seconds=time.monotonic() - job.started,
                    vmaf_mean=result.mean, vmaf_p1=result.p1,
                )
            part.unlink()
            quality = max(QUALITY_FLOOR, quality - QUALITY_STEP)
    finally:
        for leftover in attempt_files:
            leftover.unlink(missing_ok=True)


def _debug_pass(job: _Job) -> EncodeReport:
    part = _attempt_path(job.dst, 1)
    try:
        if job.on_stage:
            job.on_stage("encoding")
        _run_encode(
            build_command(
                job.tools, job.info, job.src, part, SOFTWARE_ENCODER, DEBUG_QUALITY, job.threads,
                svt_preset=DEBUG_SVT_PRESET,
            ),
            job.info.duration, background_popen_kwargs(job.full_speed), job.on_progress,
        )
        frames = _count_frames(job, part)
        os.replace(part, job.dst)
    finally:
        part.unlink(missing_ok=True)
    return EncodeReport(
        encoder=SOFTWARE_ENCODER, quality=DEBUG_QUALITY, attempts=1, met_target=None,
        size=job.dst.stat().st_size, frames=frames, seconds=time.monotonic() - job.started,
        vmaf_mean=None, vmaf_p1=None,
    )


def _check_paths(src: Path, dst: Path) -> None:
    if src.resolve() == dst.resolve() or (dst.exists() and src.samefile(dst)):
        raise HelperError("The output file must be a different file from the original, which is never overwritten.")
    if not dst.suffix:
        raise HelperError(f"The output file name '{dst.name}' needs an extension such as .mp4.")


def encode_to_target(
    src: Path,
    dst: Path,
    preset: str,
    encoder: str = "auto",
    full_speed: bool = False,
    on_progress: Callable[[float], None] | None = None,
    on_stage: Callable[[str], None] | None = None,
    allow_debug_presets: bool = False,
) -> EncodeReport:
    """Encode `src` to AV1 at `dst`, lowering the quality number until VMAF meets the preset.

    With encoder="auto" an encoder whose encode fails hands over to the next usable one; a
    named encoder never does. `on_progress` gets 0..1 for the encode of the attempt in progress;
    `on_stage` gets "encoding" as each attempt starts and "scoring" before each quality check.
    An exception raised by either callback stops the work and propagates.

    The debug preset, accepted only with `allow_debug_presets`, ignores `encoder`: it is a single
    unscored libsvtav1 pass, so the report has no VMAF numbers and `on_stage` never gets "scoring".
    """
    src, dst = Path(src), Path(dst)
    debug = allow_debug_presets and preset == DEBUG_PRESET
    if preset not in TARGETS and not debug:
        raise HelperError(f"Unknown preset '{preset}'. Use one of: {', '.join(TARGETS)}.")
    if encoder != "auto" and encoder not in START_QUALITY:
        raise HelperError(f"Unknown encoder '{encoder}'. Use auto or one of: {', '.join(START_QUALITY)}.")
    _check_paths(src, dst)

    info = probe(src)
    _check_supported(info)
    tools = find_tools()

    def new_job() -> _Job:
        return _Job(
            tools=tools, info=info, src=src, dst=dst, target=TARGETS.get(preset), preset=preset,
            threads=worker_threads(full_speed), full_speed=full_speed, on_progress=on_progress,
            on_stage=on_stage, started=time.monotonic(),
        )

    if debug:
        return _debug_pass(new_job())
    candidates = usable_av1_encoders(tools) if encoder == "auto" else [encoder]
    if not candidates:
        raise HelperError(NO_AV1_ENCODER)

    job = new_job()
    for name in candidates[:-1]:
        try:
            return _closed_loop(job, name)
        except EncodeFailed:
            continue
    return _closed_loop(job, candidates[-1])
