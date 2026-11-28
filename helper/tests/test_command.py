from pathlib import Path

import pytest

from lgallery_helper.encode import build_command
from lgallery_helper.ffmpeg import MediaInfo, Tools

TOOLS = Tools(ffmpeg=Path("ffmpeg"), ffprobe=Path("ffprobe"))
SRC, DST = Path("in.mp4"), Path("out.mp4")


def make_info(**changes) -> MediaInfo:
    fields = dict(
        video_codec="h264", width=1920, height=1080, pix_fmt="yuv420p", rotation=0,
        color_primaries=None, color_trc=None, colorspace=None, color_range=None,
        frame_count=90, duration=3.0, audio_codecs=["aac"],
    )
    fields.update(changes)
    return MediaInfo(**fields)


def after(cmd: list[str], flag: str) -> str:
    return cmd[cmd.index(flag) + 1]


def test_always_present_flags():
    cmd = build_command(TOOLS, make_info(), SRC, DST, "libsvtav1", 26, 8)
    assert "-noautorotate" in cmd
    assert after(cmd, "-i") == str(SRC)
    assert cmd.index("-noautorotate") < cmd.index("-i")
    assert cmd[cmd.index("-i") - 2:cmd.index("-i")] == ["-f", "mov"]
    maps = [cmd[i + 1] for i, a in enumerate(cmd) if a == "-map"]
    assert maps == ["0:v:0", "0:a?"]
    assert after(cmd, "-c:a") == "copy"
    assert after(cmd, "-g") == "300"
    assert after(cmd, "-fps_mode") == "passthrough"
    assert after(cmd, "-map_metadata") == "0"
    assert after(cmd, "-movflags") == "+faststart+use_metadata_tags"
    assert cmd[-1] == str(DST)


def test_colour_tags_are_copied_only_when_present():
    bare = build_command(TOOLS, make_info(), SRC, DST, "libsvtav1", 26, 8)
    for flag in ("-color_primaries", "-color_trc", "-colorspace", "-color_range"):
        assert flag not in bare

    hlg = make_info(
        color_primaries="bt2020", color_trc="arib-std-b67", colorspace="bt2020nc", color_range="tv"
    )
    cmd = build_command(TOOLS, hlg, SRC, DST, "libsvtav1", 26, 8)
    assert after(cmd, "-color_primaries") == "bt2020"
    assert after(cmd, "-color_trc") == "arib-std-b67"
    assert after(cmd, "-colorspace") == "bt2020nc"
    assert after(cmd, "-color_range") == "tv"


def test_only_the_tags_the_source_has_are_copied():
    cmd = build_command(TOOLS, make_info(color_range="tv"), SRC, DST, "libsvtav1", 26, 8)
    assert after(cmd, "-color_range") == "tv"
    assert "-color_trc" not in cmd


@pytest.mark.parametrize(
    "encoder,pix_fmt",
    [("libsvtav1", "yuv420p10le"), ("av1_nvenc", "p010le"), ("av1_qsv", "p010le"), ("av1_amf", "p010le")],
)
def test_ten_bit_output_per_encoder(encoder, pix_fmt):
    cmd = build_command(TOOLS, make_info(), SRC, DST, encoder, 28, 8)
    assert after(cmd, "-c:v") == encoder
    assert after(cmd, "-pix_fmt") == pix_fmt


def test_svtav1_quality_flags():
    cmd = build_command(TOOLS, make_info(), SRC, DST, "libsvtav1", 26, 6)
    assert after(cmd, "-preset") == "6"
    assert after(cmd, "-crf") == "26"
    assert after(cmd, "-svtav1-params") == "lp=6"


def test_the_svtav1_preset_can_be_chosen_and_defaults_to_six():
    cmd = build_command(TOOLS, make_info(), SRC, DST, "libsvtav1", 58, 4, svt_preset=10)
    assert (after(cmd, "-preset"), after(cmd, "-crf"), after(cmd, "-svtav1-params")) == ("10", "58", "lp=4")
    assert after(build_command(TOOLS, make_info(), SRC, DST, "libsvtav1", 26, 4), "-preset") == "6"


def test_nvenc_quality_flags():
    cmd = build_command(TOOLS, make_info(), SRC, DST, "av1_nvenc", 28, 6)
    assert after(cmd, "-preset") == "p7"
    assert after(cmd, "-tune") == "hq"
    assert after(cmd, "-rc") == "vbr"
    assert after(cmd, "-cq") == "28"
    assert after(cmd, "-b:v") == "0"
    assert after(cmd, "-multipass") == "fullres"


def test_no_scaling_anywhere():
    cmd = build_command(TOOLS, make_info(), SRC, DST, "libsvtav1", 26, 8)
    assert "-vf" not in cmd and "-s" not in cmd and "-filter:v" not in cmd


def test_unknown_encoder_is_refused():
    from lgallery_helper.ffmpeg import HelperError

    with pytest.raises(HelperError):
        build_command(TOOLS, make_info(), SRC, DST, "libx264", 26, 8)
