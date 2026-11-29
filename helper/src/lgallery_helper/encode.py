import logging
import math
import os
import subprocess
import tempfile
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

from . import vmaf
from .edits import copy_edits
from .ffmpeg import (
    ALL_FRAMES, INPUT_FORMAT, KEEP_FRAME_TIMES, NO_AV1_ENCODER, SOFTWARE_ENCODER, HelperError, MediaInfo, Tools,
    find_tools,
    frame_times_are_even, probe, usable_av1_encoders, video_packets,
)
from .priority import background_popen_kwargs, worker_threads

log = logging.getLogger("lgallery_helper.encode")

MAX_ATTEMPTS = 3
QUALITY_STEP = 3
QUALITY_FLOOR = 10
SVT_PRESET = 6
NVENC_PRESET = "p5"

# Roughly what one QUALITY_STEP buys back near the start values (CALIBRATION.md); a miss larger
# than that steps down further, by at most MAX_STEPS_PER_MISS steps.
MEAN_GAIN_PER_STEP = 1.0
P1_GAIN_PER_STEP = 1.3
MAX_STEPS_PER_MISS = 2

# The quick test: short samples, evenly spaced plus where the source spends the most bits,
# encoded one step either side of the start and scored to pick the start of the full encode.
QUICK_EVEN_SAMPLES = 4
QUICK_BUSY_SAMPLES = 4
QUICK_SAMPLE_SECONDS = 3.0
QUICK_MIN_DURATION = 120.0
QUICK_MARGIN_MEAN = 0.3
QUICK_MARGIN_P1 = 0.5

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
    probe_seconds: float | None = None  # the quick test, None when it did not run
    encode_seconds: list[float] = field(default_factory=list)  # one per full encode, every encoder tried
    score_seconds: list[float] = field(default_factory=list)


def _quality_flags(encoder: str, quality: int, threads: int, svt_preset: int, reorder: bool) -> list[str]:
    q = str(quality)
    in_order = [] if reorder else ["-bf", "0"]
    match encoder:
        case "libsvtav1":
            params = f"lp={threads}" if reorder else f"lp={threads}:pred-struct=1"
            return ["-preset", str(svt_preset), "-crf", q, "-svtav1-params", params]
        case "av1_nvenc":
            return ["-preset", NVENC_PRESET, "-tune", "hq", "-rc", "vbr", "-cq", q, "-b:v", "0", *in_order]
        case "av1_qsv":
            return ["-global_quality", q, *in_order]
        case "av1_amf":
            return ["-rc", "cqp", "-qp_i", q, "-qp_p", q, *in_order]
    raise HelperError(f"Unknown encoder '{encoder}'. Use one of: {', '.join(START_QUALITY)}.")


def _gpu_decodes(encoder: str, gpu_decode: bool) -> bool:
    return gpu_decode and encoder == "av1_nvenc"


def _input_args(
    tools: Tools, info: MediaInfo, src: Path, threads: int, gpu: bool, window: tuple[float, float] | None = None
) -> list[str]:
    cmd = [
        str(tools.ffmpeg), "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-filter_threads", str(threads), "-threads", str(threads),
    ]
    if gpu:
        cmd += ["-hwaccel", "cuda", "-hwaccel_output_format", "cuda"]
    if window:
        cmd += ["-ss", f"{window[0]:.3f}", "-t", f"{window[1]:.3f}"]
    if info.cut_frames:
        cmd += ALL_FRAMES
    # The display matrix stays in the file instead of being baked into the pixels.
    return [*cmd, "-noautorotate", "-f", INPUT_FORMAT, "-i", str(src)]


def _video_args(
    info: MediaInfo, encoder: str, quality: int, threads: int, svt_preset: int, gpu: bool
) -> list[str]:
    # When an AV1 video holds frames coded ahead of when they are shown, an iPhone reports every
    # frame's time rounded to a standard frame rate. That moves nothing in a video whose frames are
    # evenly spaced; one whose frames are not is encoded with every frame shown as it is coded.
    cmd = ["-c:v", encoder, *_quality_flags(encoder, quality, threads, svt_preset, info.even_frame_times)]
    if gpu:
        # The decoded frames never leave the GPU; scale_cuda only converts them to 10-bit.
        cmd += ["-vf", "scale_cuda=format=p010le"]
    else:
        cmd += ["-pix_fmt", "yuv420p10le" if encoder == "libsvtav1" else "p010le"]
    cmd += ["-g", "300", "-fps_mode", "passthrough", *KEEP_FRAME_TIMES]
    for flag, value in (
        ("-color_primaries", info.color_primaries),
        ("-color_trc", info.color_trc),
        ("-colorspace", info.colorspace),
        ("-color_range", info.color_range),
    ):
        if value:
            cmd += [flag, value]
    return cmd


def build_command(
    tools: Tools, info: MediaInfo, src: Path, dst: Path, encoder: str, quality: int, threads: int,
    svt_preset: int = SVT_PRESET, gpu_decode: bool = True,
) -> list[str]:
    """The full encode. `gpu_decode` only matters for av1_nvenc, which otherwise decodes on the GPU."""
    gpu = _gpu_decodes(encoder, gpu_decode)
    return [
        *_input_args(tools, info, src, threads, gpu),
        "-map", "0:v:0", "-map", "0:a?", "-c:a", "copy",
        *_video_args(info, encoder, quality, threads, svt_preset, gpu),
        "-map_metadata", "0",
        # Without use_metadata_tags the MP4 muxer drops QuickTime mdta keys (location, make, creation date).
        "-movflags", "+faststart+use_metadata_tags",
        str(dst),
    ]


def sample_command(
    tools: Tools, info: MediaInfo, src: Path, window: tuple[float, float], outputs: list[tuple[Path, int]],
    encoder: str, threads: int, svt_preset: int = SVT_PRESET, gpu_decode: bool = True,
) -> list[str]:
    """One (start, length) window of `src` encoded as the full encode would, once per (file, quality)."""
    gpu = _gpu_decodes(encoder, gpu_decode)
    per_output = max(1, threads // len(outputs))
    cmd = _input_args(tools, info, src, threads, gpu, window)
    for dst, quality in outputs:
        cmd += ["-map", "0:v:0", "-an", *_video_args(info, encoder, quality, per_output, svt_preset, gpu), str(dst)]
    return cmd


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
    gpu_decode: bool = True  # cleared for the rest of the job once a GPU decode has failed
    probe_seconds: float | None = None
    encode_seconds: list[float] = field(default_factory=list)
    score_seconds: list[float] = field(default_factory=list)
    # The caller's on_stage may wait for a turn on the GPU or CPU; that wait is not work.
    stage_wait_seconds: float = 0.0
    on_encoder: Callable[[str, bool], None] | None = None
    encoder: str | None = None  # the one the next encode runs on

    def announce(self, stage: str) -> None:
        if stage == "encoding" and self.on_encoder and self.encoder:
            self.on_encoder(self.encoder, _gpu_decodes(self.encoder, self.gpu_decode))
        if self.on_stage:
            began = time.monotonic()
            try:
                self.on_stage(stage)
            finally:
                self.stage_wait_seconds += time.monotonic() - began


def _attempt_path(dst: Path, attempt: int) -> Path:
    return dst.with_name(f".{dst.stem}.attempt{attempt}{dst.suffix}")


def _timed(job: _Job, into: list[float], work: Callable[[], object]):
    began, waited = time.monotonic(), job.stage_wait_seconds
    try:
        return work()
    finally:
        into.append(time.monotonic() - began - (job.stage_wait_seconds - waited))


def _count_frames(job: _Job, part: Path) -> int:
    frames = probe(part).frame_count
    if frames != job.info.frame_count:
        raise EncodeFailed(
            f"The encoded video has {frames} frames but the original has {job.info.frame_count}; "
            "the result was discarded."
        )
    return frames


def _encode_attempt(job: _Job, encoder: str, quality: int, part: Path, popen_kwargs: dict) -> int:
    def run(gpu_decode: bool) -> int:
        _run_encode(
            build_command(job.tools, job.info, job.src, part, encoder, quality, job.threads, gpu_decode=gpu_decode),
            job.info.duration, popen_kwargs, job.on_progress,
        )
        copy_edits(job.src, part)
        return _count_frames(job, part)

    if _gpu_decodes(encoder, job.gpu_decode):
        try:
            return run(True)
        except EncodeFailed as exc:
            log.warning("decoding on the GPU failed, so this job decodes on the CPU instead: %s", exc)
            job.gpu_decode = False
            part.unlink(missing_ok=True)
            # Decoding on the CPU is CPU-heavy work: the caller gets to move it before it starts.
            job.announce("encoding")
    return run(False)


def _next_quality(quality: int, result: vmaf.VmafScore, target: Target) -> int:
    shortfall = max(
        (target.vmaf_mean - result.mean) / MEAN_GAIN_PER_STEP, (target.vmaf_p1 - result.p1) / P1_GAIN_PER_STEP
    )
    steps = min(MAX_STEPS_PER_MISS, max(1, math.ceil(shortfall - 1e-9)))
    return max(QUALITY_FLOOR, quality - steps * QUALITY_STEP)


def _sample_windows(tools: Tools, src: Path, duration: float) -> list[tuple[float, float]]:
    """(start, length) of the quick test's samples, or none when the video is too short to sample."""
    length = QUICK_SAMPLE_SECONDS
    slots = int(duration // length)
    # The first and last slot are never sampled: a fade or a cut-off frame says little about the rest.
    if slots < 2 * (QUICK_EVEN_SAMPLES + QUICK_BUSY_SAMPLES) + 2:
        return []
    packets = video_packets(tools, src)
    weight = [0] * slots
    for pts, size in zip(packets.pts, packets.sizes):
        slot = int((pts - packets.start_time) // length)
        if 0 <= slot < slots:
            weight[slot] += size
    chosen = [1 + int((slots - 2) * (i + 0.5) / QUICK_EVEN_SAMPLES) for i in range(QUICK_EVEN_SAMPLES)]
    busiest = sorted(range(1, slots - 1), key=lambda s: -weight[s])
    for slot in busiest:
        if len(chosen) == QUICK_EVEN_SAMPLES + QUICK_BUSY_SAMPLES:
            break
        if all(abs(slot - other) > 1 for other in chosen):
            chosen.append(slot)
    return [(slot * length, length) for slot in sorted(chosen)]


def _check_stop(job: _Job, fraction: float) -> None:
    """Between samples: the progress callback is where a stop or a delete of the job surfaces."""
    if job.on_progress:
        job.on_progress(fraction)


def _encode_samples(
    job: _Job, encoder: str, windows: list[tuple[float, float]], qualities: list[int], folder: Path
) -> dict[int, list[tuple[Path, float, float]]]:
    samples: dict[int, list[tuple[Path, float, float]]] = {q: [] for q in qualities}
    popen_kwargs = background_popen_kwargs(job.full_speed)
    for i, window in enumerate(windows):
        _check_stop(job, i / len(windows))
        outputs = [(folder / f"q{q}-{i}.mp4", q) for q in qualities]
        cmd = sample_command(
            job.tools, job.info, job.src, window, outputs, encoder, job.threads, gpu_decode=job.gpu_decode
        )
        _run_encode(cmd, 0, popen_kwargs, None)
        for path, q in outputs:
            samples[q].append((path, *window))
    return samples


def _quick_start(job: _Job, encoder: str, start: int) -> int | None:
    """The start the samples point to, or None to keep the preset's start.

    It goes one step above `start` only when the samples clear the target there with margin;
    at `start` and below, meeting the target is enough. It is the lowest value tried when none
    meets it. Not an attempt: nothing it makes is kept.
    """
    if job.info.duration < QUICK_MIN_DURATION:
        return None
    qualities = sorted({max(QUALITY_FLOOR, q) for q in (start + QUALITY_STEP, start, start - QUALITY_STEP)}, reverse=True)
    began, waited = time.monotonic(), job.stage_wait_seconds
    try:
        windows = _sample_windows(job.tools, job.src, job.info.duration)
        if not windows:
            return None
        # A virus scanner may still hold a sample for a moment; a leftover folder must not fail the job.
        with tempfile.TemporaryDirectory(
            prefix=f".{job.dst.stem}.quick-", dir=job.dst.parent, ignore_cleanup_errors=True
        ) as folder:
            job.announce("encoding")
            samples = _encode_samples(job, encoder, windows, qualities, Path(folder))
            job.announce("scoring")
            for quality in qualities:
                result = vmaf.score_samples(
                    job.tools, samples[quality], job.src, job.threads, job.full_speed,
                    before_each=lambda: _check_stop(job, 1.0), all_frames=job.info.cut_frames,
                )
                above = quality > start
                if (
                    result.mean >= job.target.vmaf_mean + (QUICK_MARGIN_MEAN if above else 0)
                    and result.p1 >= job.target.vmaf_p1 + (QUICK_MARGIN_P1 if above else 0)
                ):
                    return quality
            return qualities[-1]
    except HelperError as exc:
        log.warning("the quick test failed, so the encode starts from the preset's value: %s", exc)
        return None
    finally:
        # Summed over every encoder tried, like the attempts' times.
        work = time.monotonic() - began - (job.stage_wait_seconds - waited)
        job.probe_seconds = (job.probe_seconds or 0.0) + work


def _closed_loop(job: _Job, encoder: str) -> EncodeReport:
    job.encoder = encoder
    popen_kwargs = background_popen_kwargs(job.full_speed)
    quality = START_QUALITY[encoder][job.preset]
    picked = _quick_start(job, encoder, quality)
    if picked is not None:
        quality = picked
    dst = job.dst
    attempt_files: list[Path] = []
    try:
        attempt = 0
        while True:
            attempt += 1
            part = _attempt_path(dst, attempt)
            attempt_files.append(part)
            job.announce("encoding")
            frames = _timed(job, job.encode_seconds, lambda: _encode_attempt(job, encoder, quality, part, popen_kwargs))
            job.announce("scoring")
            result = _timed(
                job, job.score_seconds, lambda: vmaf.score(
                    job.tools, part, job.src, job.threads, full_speed=job.full_speed, all_frames=job.info.cut_frames
                ),
            )
            met = result.mean >= job.target.vmaf_mean and result.p1 >= job.target.vmaf_p1
            if met or attempt == MAX_ATTEMPTS or quality <= QUALITY_FLOOR:
                os.replace(part, dst)
                return EncodeReport(
                    encoder=encoder, quality=quality, attempts=attempt, met_target=met,
                    size=dst.stat().st_size, frames=frames, seconds=time.monotonic() - job.started,
                    vmaf_mean=result.mean, vmaf_p1=result.p1, probe_seconds=job.probe_seconds,
                    encode_seconds=list(job.encode_seconds), score_seconds=list(job.score_seconds),
                )
            part.unlink()
            quality = _next_quality(quality, result, job.target)
    finally:
        for leftover in attempt_files:
            leftover.unlink(missing_ok=True)


def _debug_pass(job: _Job) -> EncodeReport:
    part = _attempt_path(job.dst, 1)
    job.encoder = SOFTWARE_ENCODER
    try:
        job.announce("encoding")
        _timed(job, job.encode_seconds, lambda: _run_encode(
            build_command(
                job.tools, job.info, job.src, part, SOFTWARE_ENCODER, DEBUG_QUALITY, job.threads,
                svt_preset=DEBUG_SVT_PRESET,
            ),
            job.info.duration, background_popen_kwargs(job.full_speed), job.on_progress,
        ))
        copy_edits(job.src, part)
        frames = _count_frames(job, part)
        os.replace(part, job.dst)
    finally:
        part.unlink(missing_ok=True)
    return EncodeReport(
        encoder=SOFTWARE_ENCODER, quality=DEBUG_QUALITY, attempts=1, met_target=None,
        size=job.dst.stat().st_size, frames=frames, seconds=time.monotonic() - job.started,
        vmaf_mean=None, vmaf_p1=None, encode_seconds=list(job.encode_seconds),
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
    on_encoder: Callable[[str, bool], None] | None = None,
) -> EncodeReport:
    """Encode `src` to AV1 at `dst`, lowering the quality number until VMAF meets the preset.

    With encoder="auto" an encoder whose encode fails hands over to the next usable one; a
    named encoder never does. Before the first attempt a quick test on short samples may move
    the start one step either way; it reports "encoding" while it encodes them and "scoring"
    while it scores them. `on_progress` gets 0..1 for the encode of the attempt in progress;
    `on_stage` gets "encoding" as each attempt starts and "scoring" before each quality check.
    Just before each "encoding", `on_encoder` gets the encoder it runs on and whether the GPU
    decodes; when a GPU decode fails partway, it is told so and "encoding" is announced again
    before the attempt reruns with the CPU decoding. An exception raised by any callback stops
    the work and propagates.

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
    packets = video_packets(tools, src)
    info.even_frame_times = frame_times_are_even(packets.pts)
    info.cut_frames = packets.cut > 0

    def new_job() -> _Job:
        return _Job(
            tools=tools, info=info, src=src, dst=dst, target=TARGETS.get(preset), preset=preset,
            threads=worker_threads(full_speed), full_speed=full_speed, on_progress=on_progress,
            on_stage=on_stage, started=time.monotonic(), on_encoder=on_encoder,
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
