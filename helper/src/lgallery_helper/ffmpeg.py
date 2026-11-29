import json
import os
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path

FFMPEG_MISSING = (
    "ffmpeg was not found. Install ffmpeg with SVT-AV1 and libvmaf and make sure it is on your PATH."
)

NO_AV1_ENCODER = (
    "No AV1 encoder is available in your ffmpeg. Install a build with SVT-AV1 (libsvtav1)."
)

TOO_OLD = (
    "Your ffmpeg is too old: the helper needs ffmpeg 6.1 or later to keep every frame's time. "
    "Install a current ffmpeg (on Windows, the 'full' build from gyan.dev)."
)

# The encoder otherwise rounds frame times to a 1/frame-rate grid; the phone checks each one.
KEEP_FRAME_TIMES = ("-enc_time_base", "demux")

# ffmpeg drops a frame the video's edit list cuts off. A screen recording's list ends a few
# microseconds into its last frame, which an iPhone still counts; this reads every stored frame.
ALL_FRAMES = ("-advanced_editlist", "0")

# Tried in this order; the software encoder is the fallback and always comes last.
_HARDWARE_ENCODERS = ("av1_nvenc", "av1_qsv", "av1_amf")
SOFTWARE_ENCODER = "libsvtav1"


# Forces the MP4/MOV demuxer, the only one the server's .mov/.mp4/.m4v allow-list needs, so a
# playlist or other text file renamed to .mp4 is refused instead of being opened by content.
INPUT_FORMAT = "mov"


class HelperError(Exception):
    """A problem the person running the helper can act on; the message says how."""


@dataclass
class MediaInfo:
    video_codec: str
    width: int
    height: int
    pix_fmt: str
    rotation: int
    color_primaries: str | None
    color_trc: str | None
    colorspace: str | None
    color_range: str | None
    frame_count: int
    duration: float
    audio_codecs: list[str]
    # Both set by the encode from the packet list; `probe` does not read every packet.
    even_frame_times: bool = True
    cut_frames: bool = False


@dataclass
class Tools:
    ffmpeg: Path
    ffprobe: Path


def _locate(name: str) -> Path:
    # On Windows shutil.which tries the current folder first, so a stray ffmpeg.exe next to
    # wherever the helper was started would win. Search the PATH entries one by one, and skip
    # the relative ones ("." and the like) that mean the current folder.
    for entry in os.environ.get("PATH", "").split(os.pathsep):
        if not os.path.isabs(entry):
            continue
        found = shutil.which(name, path=entry)
        if found is not None and Path(found).parent.resolve() == Path(entry).resolve():
            return Path(found)
    if name == "ffmpeg":
        raise HelperError(FFMPEG_MISSING)
    raise HelperError(
        "ffprobe was not found. It comes with ffmpeg: install the full ffmpeg package "
        "and make sure its folder is on your PATH."
    )


def _capture(cmd: list[str], what: str) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(
            cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", stdin=subprocess.DEVNULL
        )
    except OSError as exc:
        raise HelperError(f"Could not run {what}: {exc}") from exc


def find_tools() -> Tools:
    tools = Tools(ffmpeg=_locate("ffmpeg"), ffprobe=_locate("ffprobe"))
    filters = _capture([str(tools.ffmpeg), "-hide_banner", "-filters"], "ffmpeg").stdout
    if "libvmaf" not in filters:
        raise HelperError(
            "Your ffmpeg was built without libvmaf, which the helper needs to measure quality. "
            "Install a full ffmpeg build (on Windows, the 'full' build from gyan.dev)."
        )
    # "-enc_time_base demux" arrived in ffmpeg 6.1; without it every encode would stop with an
    # option error, so an older ffmpeg is refused here with a message that says so.
    timing = _capture(
        [str(tools.ffmpeg), "-hide_banner", "-loglevel", "error", "-nostdin", "-f", "lavfi", "-i",
         "nullsrc=size=16x16:duration=0.1", *KEEP_FRAME_TIMES, "-f", "null", "-"],
        "ffmpeg",
    )
    if timing.returncode != 0:
        raise HelperError(TOO_OLD)
    return tools


def _tag(stream: dict, key: str) -> str | None:
    value = stream.get(key)
    return None if value in (None, "", "unknown") else value


def _rotation(stream: dict) -> int:
    for side_data in stream.get("side_data_list", []):
        if "rotation" in side_data:
            return int(round(float(side_data["rotation"])))
    legacy = stream.get("tags", {}).get("rotate")
    return int(legacy) if legacy else 0


def probe(path: Path) -> MediaInfo:
    path = Path(path)
    if not path.is_file():
        raise HelperError(f"The file {path} does not exist.")
    result = _capture(
        [
            str(_locate("ffprobe")), "-v", "error", "-count_packets", "-show_streams", "-show_format",
            "-of", "json", "-f", INPUT_FORMAT, str(path),
        ],
        "ffprobe",
    )
    if result.returncode != 0:
        detail = result.stderr.strip().splitlines()[-1:] or ["unknown error"]
        raise HelperError(f"ffprobe could not read {path.name}: {detail[0]}")
    data = json.loads(result.stdout)

    streams = data.get("streams", [])
    video = next(
        (s for s in streams if s.get("codec_type") == "video" and not s.get("disposition", {}).get("attached_pic")),
        None,
    )
    if video is None:
        raise HelperError(f"{path.name} has no video stream.")

    # One video packet is one frame, and counting packets needs no decode.
    frames = video.get("nb_read_packets") or video.get("nb_frames")
    duration = video.get("duration") or data.get("format", {}).get("duration") or 0
    return MediaInfo(
        video_codec=video["codec_name"],
        width=int(video["width"]),
        height=int(video["height"]),
        pix_fmt=video.get("pix_fmt", ""),
        rotation=_rotation(video),
        color_primaries=_tag(video, "color_primaries"),
        color_trc=_tag(video, "color_transfer"),
        colorspace=_tag(video, "color_space"),
        color_range=_tag(video, "color_range"),
        frame_count=int(frames or 0),
        duration=float(duration),
        audio_codecs=[s["codec_name"] for s in streams if s.get("codec_type") == "audio"],
    )


@dataclass
class Packets:
    """A file's video packets in presentation order: one per frame, no decode needed."""

    start_time: float  # what ffmpeg's -ss counts from
    pts: list[float]
    sizes: list[int]
    cut: int = 0  # frames the edit list leaves out, which ffmpeg would not decode


def video_packets(tools: Tools, path: Path) -> Packets:
    result = _capture(
        [
            str(tools.ffprobe), "-v", "error", "-select_streams", "v:0",
            "-show_entries", "packet=pts_time,size,flags:format=start_time", "-of", "json",
            "-f", INPUT_FORMAT, str(path),
        ],
        "ffprobe",
    )
    if result.returncode != 0:
        detail = result.stderr.strip().splitlines()[-1:] or ["unknown error"]
        raise HelperError(f"ffprobe could not read {Path(path).name}: {detail[0]}")
    try:
        data = json.loads(result.stdout)
        packets = data.get("packets", [])
        frames = sorted((float(p["pts_time"]), int(p["size"])) for p in packets)
        cut = sum("D" in p.get("flags", "") for p in packets)
        start = float(data.get("format", {}).get("start_time", 0) or 0)
    except (KeyError, TypeError, ValueError) as exc:
        raise HelperError(f"ffprobe could not list the frames of {Path(path).name}.") from exc
    return Packets(start_time=start, pts=[t for t, _ in frames], sizes=[s for _, s in frames], cut=cut)


# The phone accepts a frame time that is within 1 ms of the original's.
EVEN_FRAME_GAP_SPREAD = 0.0005


def frame_times_are_even(pts: list[float]) -> bool:
    """Whether every frame is shown for the same time, give or take `EVEN_FRAME_GAP_SPREAD`."""
    gaps = [later - earlier for earlier, later in zip(pts, pts[1:])]
    return not gaps or max(gaps) - min(gaps) <= EVEN_FRAME_GAP_SPREAD


def usable_av1_encoders(tools: Tools) -> list[str]:
    """Hardware encoders that really work on this PC, best first, then libsvtav1 if the build has it.

    ffmpeg lists every encoder it was built with whether or not the matching hardware is
    present, so each one gets a short test encode instead of being trusted.
    """
    usable = [name for name in _HARDWARE_ENCODERS if _test_encode(tools, name)]
    if _lists_encoder(tools, SOFTWARE_ENCODER):
        usable.append(SOFTWARE_ENCODER)
    return usable


def _lists_encoder(tools: Tools, name: str) -> bool:
    listing = _capture([str(tools.ffmpeg), "-hide_banner", "-encoders"], "ffmpeg").stdout
    return any(line.split()[1:2] == [name] for line in listing.splitlines())


def _test_encode(tools: Tools, encoder: str) -> bool:
    cmd = [
        str(tools.ffmpeg), "-hide_banner", "-loglevel", "error", "-nostdin",
        "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=1",
        "-c:v", encoder, "-pix_fmt", "p010le", *KEEP_FRAME_TIMES, "-f", "null", "-",
    ]
    try:
        return subprocess.run(cmd, capture_output=True, stdin=subprocess.DEVNULL, timeout=60).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False
