from pathlib import Path

import pytest

from lgallery_helper.encode import build_command, sample_command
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
    [("libsvtav1", "yuv420p10le"), ("av1_qsv", "p010le"), ("av1_amf", "p010le")],
)
def test_ten_bit_output_per_encoder(encoder, pix_fmt):
    cmd = build_command(TOOLS, make_info(), SRC, DST, encoder, 28, 8)
    assert after(cmd, "-c:v") == encoder
    assert after(cmd, "-pix_fmt") == pix_fmt
    assert "-hwaccel" not in cmd and "-vf" not in cmd


def test_nvenc_decodes_on_the_gpu_and_converts_to_ten_bit_there():
    cmd = build_command(TOOLS, make_info(), SRC, DST, "av1_nvenc", 28, 8)
    assert cmd[cmd.index("-hwaccel"):cmd.index("-hwaccel") + 4] == ["-hwaccel", "cuda", "-hwaccel_output_format", "cuda"]
    assert cmd.index("-hwaccel") < cmd.index("-i")
    assert after(cmd, "-vf") == "scale_cuda=format=p010le"
    assert "-pix_fmt" not in cmd


def test_nvenc_can_still_decode_on_the_cpu():
    cmd = build_command(TOOLS, make_info(), SRC, DST, "av1_nvenc", 28, 8, gpu_decode=False)
    assert "-hwaccel" not in cmd and "-vf" not in cmd
    assert after(cmd, "-pix_fmt") == "p010le"
    assert after(cmd, "-preset") == "p5"


@pytest.mark.parametrize("gpu_decode", [True, False])
def test_nvenc_keeps_every_flag_that_preserves_the_original(gpu_decode):
    hlg = make_info(color_primaries="bt2020", color_trc="arib-std-b67", colorspace="bt2020nc", color_range="tv")
    cmd = build_command(TOOLS, hlg, SRC, DST, "av1_nvenc", 28, 8, gpu_decode=gpu_decode)
    assert cmd.index("-noautorotate") < cmd.index("-i")
    assert cmd[cmd.index("-i") - 2:cmd.index("-i")] == ["-f", "mov"]
    assert [cmd[i + 1] for i, a in enumerate(cmd) if a == "-map"] == ["0:v:0", "0:a?"]
    assert after(cmd, "-c:a") == "copy"
    assert after(cmd, "-fps_mode") == "passthrough"
    assert after(cmd, "-map_metadata") == "0"
    assert after(cmd, "-movflags") == "+faststart+use_metadata_tags"
    assert (after(cmd, "-color_primaries"), after(cmd, "-color_trc")) == ("bt2020", "arib-std-b67")
    assert (after(cmd, "-colorspace"), after(cmd, "-color_range")) == ("bt2020nc", "tv")
    assert cmd[-1] == str(DST)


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
    assert after(cmd, "-preset") == "p5"
    assert after(cmd, "-tune") == "hq"
    assert after(cmd, "-rc") == "vbr"
    assert after(cmd, "-cq") == "28"
    assert after(cmd, "-b:v") == "0"
    assert "-multipass" not in cmd


def test_no_scaling_anywhere():
    cmd = build_command(TOOLS, make_info(), SRC, DST, "libsvtav1", 26, 8)
    assert "-vf" not in cmd and "-s" not in cmd and "-filter:v" not in cmd


def test_unknown_encoder_is_refused():
    from lgallery_helper.ffmpeg import HelperError

    with pytest.raises(HelperError):
        build_command(TOOLS, make_info(), SRC, DST, "libx264", 26, 8)


def outputs(cmd: list[str]) -> list[list[str]]:
    """The argument groups after the input, one per output file."""
    groups, current = [], []
    for arg in cmd[cmd.index("-i") + 2:]:
        current.append(arg)
        if arg.endswith(".mp4"):
            groups.append(current)
            current = []
    return groups


def test_a_sample_encodes_one_window_at_several_qualities_from_one_decode():
    hlg = make_info(color_primaries="bt2020", color_trc="arib-std-b67", colorspace="bt2020nc", color_range="tv")
    dsts = [Path("q34.mp4"), Path("q31.mp4"), Path("q28.mp4")]
    cmd = sample_command(TOOLS, hlg, SRC, (12.5, 3.0), list(zip(dsts, (34, 31, 28))), "av1_nvenc", 8)
    assert cmd.count("-i") == 1
    assert (after(cmd, "-ss"), after(cmd, "-t")) == ("12.500", "3.000")
    assert cmd.index("-hwaccel") < cmd.index("-ss") < cmd.index("-i")
    assert cmd.index("-noautorotate") < cmd.index("-i")
    groups = outputs(cmd)
    assert [g[-1] for g in groups] == [str(d) for d in dsts]
    for group, quality in zip(groups, (34, 31, 28)):
        assert after(group, "-map") == "0:v:0" and "-an" in group
        assert after(group, "-c:v") == "av1_nvenc" and after(group, "-cq") == str(quality)
        assert after(group, "-preset") == "p5" and after(group, "-vf") == "scale_cuda=format=p010le"
        assert after(group, "-fps_mode") == "passthrough"
        assert after(group, "-color_trc") == "arib-std-b67"


def test_svtav1_samples_share_the_thread_budget():
    cmd = sample_command(TOOLS, make_info(), SRC, (0.0, 3.0), [(Path("a.mp4"), 29), (Path("b.mp4"), 26)], "libsvtav1", 8)
    assert [after(g, "-svtav1-params") for g in outputs(cmd)] == ["lp=4", "lp=4"]
    assert "-hwaccel" not in cmd
