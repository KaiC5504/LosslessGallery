import json
import re
import shutil
import subprocess
from pathlib import Path

import pytest

from lgallery_helper.encode import encode_to_target
from lgallery_helper.ffmpeg import probe

FFMPEG = shutil.which("ffmpeg")
FFPROBE = shutil.which("ffprobe")


def _ffmpeg_has(kind: str, name: str) -> bool:
    if FFMPEG is None:
        return False
    out = subprocess.run([FFMPEG, "-hide_banner", f"-{kind}"], capture_output=True, text=True).stdout
    return re.search(rf"\s{re.escape(name)}\s", out) is not None


_missing = (
    "ffmpeg and ffprobe are not on PATH"
    if FFMPEG is None or FFPROBE is None
    else next(
        (
            f"this ffmpeg has no {name}"
            for kind, name in (("encoders", "libsvtav1"), ("encoders", "libx264"), ("filters", "libvmaf"))
            if not _ffmpeg_has(kind, name)
        ),
        None,
    )
)

pytestmark = [
    pytest.mark.integration,
    pytest.mark.skipif(_missing is not None, reason=f"integration tests need ffmpeg with SVT-AV1, x264 and libvmaf: {_missing}"),
]


def run_ffmpeg(*args: str) -> None:
    subprocess.run([FFMPEG, "-hide_banner", "-loglevel", "error", "-y", *args], check=True)


def make_clip(path: Path, *, audio: bool = True, video_filter: str | None = None, extra=()) -> Path:
    cmd = ["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=3"]
    if audio:
        cmd += ["-f", "lavfi", "-i", "sine=frequency=440:duration=3"]
    if video_filter:
        cmd += ["-vf", video_filter]
    cmd += ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-fps_mode", "passthrough"]
    cmd += ["-c:a", "aac"] if audio else ["-an"]
    run_ffmpeg(*cmd, *extra, str(path))
    return path


def audio_md5(path: Path) -> str:
    out = subprocess.run(
        [FFMPEG, "-hide_banner", "-loglevel", "error", "-i", str(path), "-map", "0:a", "-c", "copy", "-f", "md5", "-"],
        capture_output=True, text=True, check=True,
    ).stdout
    return out.strip()


def frame_times(path: Path) -> list[float]:
    out = subprocess.run(
        [FFPROBE, "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of", "json", str(path)],
        capture_output=True, text=True, check=True,
    ).stdout
    return sorted(float(p["pts_time"]) for p in json.loads(out)["packets"])


def format_tags(path: Path) -> dict[str, str]:
    out = subprocess.run(
        [FFPROBE, "-v", "error", "-show_format", "-of", "json", str(path)], capture_output=True, text=True, check=True
    ).stdout
    return json.loads(out)["format"].get("tags", {})


@pytest.fixture(scope="module")
def clip(tmp_path_factory) -> Path:
    return make_clip(tmp_path_factory.mktemp("clips") / "plain.mp4")


@pytest.fixture(scope="module")
def encoded(clip, tmp_path_factory):
    dst = tmp_path_factory.mktemp("out") / "plain.mp4"
    report = encode_to_target(clip, dst, "balanced", encoder="libsvtav1")
    return report, dst


def test_output_is_ten_bit_av1_with_every_frame(clip, encoded):
    report, dst = encoded
    src_info, out_info = probe(clip), probe(dst)
    assert out_info.video_codec == "av1"
    assert out_info.pix_fmt in ("yuv420p10le", "yuv420p10")
    assert out_info.frame_count == src_info.frame_count == 90
    assert (out_info.width, out_info.height) == (1280, 720)
    assert report.frames == 90
    assert report.encoder == "libsvtav1"
    assert report.size == dst.stat().st_size
    assert 1 <= report.attempts <= 3
    assert report.vmaf_mean > 0 and report.vmaf_p1 > 0


def test_audio_packets_are_copied_untouched(clip, encoded):
    _, dst = encoded
    assert audio_md5(dst) == audio_md5(clip)
    assert probe(dst).audio_codecs == ["aac"]


def test_only_the_final_file_is_left(encoded):
    _, dst = encoded
    assert [p.name for p in dst.parent.iterdir()] == [dst.name]


def test_rotation_is_kept_with_stored_dimensions(tmp_path):
    upright = make_clip(tmp_path / "upright.mp4")
    rotated = tmp_path / "rotated.mp4"
    run_ffmpeg("-display_rotation", "90", "-i", str(upright), "-c", "copy", str(rotated))
    src = probe(rotated)
    assert src.rotation != 0, "the generated source should carry a rotation"

    dst = tmp_path / "out.mp4"
    encode_to_target(rotated, dst, "balanced", encoder="libsvtav1")
    out = probe(dst)
    assert (out.width, out.height, out.rotation) == (src.width, src.height, src.rotation)


def test_variable_frame_rate_keeps_every_timestamp(tmp_path):
    vfr = make_clip(tmp_path / "vfr.mp4", video_filter="select='not(mod(n,4))+not(mod(n,7))'")
    src_times = frame_times(vfr)
    assert 0 < len(src_times) < 90

    dst = tmp_path / "out.mp4"
    encode_to_target(vfr, dst, "balanced", encoder="libsvtav1")
    out_times = frame_times(dst)
    assert len(out_times) == len(src_times)
    assert max(abs(a - b) for a, b in zip(src_times, out_times)) < 0.001


def test_source_without_audio(tmp_path):
    silent = make_clip(tmp_path / "silent.mp4", audio=False)
    assert probe(silent).audio_codecs == []
    dst = tmp_path / "out.mp4"
    report = encode_to_target(silent, dst, "balanced", encoder="libsvtav1")
    assert probe(dst).audio_codecs == []
    assert report.frames == 90


def test_debug_bad_makes_one_small_poor_pass_that_keeps_frames_and_audio(clip, encoded, tmp_path):
    dst = tmp_path / "bad.mp4"
    report = encode_to_target(clip, dst, "debug-bad", allow_debug_presets=True)
    out = probe(dst)
    assert (report.encoder, report.quality, report.attempts) == ("libsvtav1", 58, 1)
    assert (report.met_target, report.vmaf_mean, report.vmaf_p1) == (None, None, None)
    assert out.video_codec == "av1"
    assert out.frame_count == report.frames == 90
    assert audio_md5(dst) == audio_md5(clip)
    assert dst.stat().st_size < encoded[1].stat().st_size
    assert [p.name for p in dst.parent.iterdir()] == [dst.name]


def test_quicktime_metadata_keys_survive_the_conversion(tmp_path):
    keys = {
        "com.apple.quicktime.make": "Apple",
        "com.apple.quicktime.location.ISO6709": "+37.3349-122.0090/",
        "com.apple.quicktime.creationdate": "2024-05-06T07:08:09+0200",
    }
    tags = [arg for key, value in keys.items() for arg in ("-metadata", f"{key}={value}")]
    src = make_clip(tmp_path / "apple.mov", extra=["-movflags", "use_metadata_tags", *tags])
    assert set(keys) <= set(format_tags(src)), "the generated source should carry the keys"

    dst = tmp_path / "out.mp4"
    encode_to_target(src, dst, "balanced", encoder="libsvtav1")
    assert {k: v for k, v in format_tags(dst).items() if k in keys} == keys
