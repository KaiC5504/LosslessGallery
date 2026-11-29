import shutil
import subprocess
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


@pytest.mark.parametrize("encoder", ["libsvtav1", "av1_nvenc", "av1_qsv", "av1_amf"])
def test_the_encoder_keeps_the_originals_frame_times(encoder):
    cmd = build_command(TOOLS, make_info(), SRC, DST, encoder, 28, 8)
    assert after(cmd, "-enc_time_base") == "demux"
    sample = sample_command(TOOLS, make_info(), SRC, (0.0, 3.0), [(Path("a.mp4"), 28)], encoder, 8)
    assert after(sample, "-enc_time_base") == "demux"


FFMPEG, FFPROBE = shutil.which("ffmpeg"), shutil.which("ffprobe")


def _decode_paths() -> list[tuple[str, bool]]:
    from lgallery_helper.ffmpeg import Tools as RealTools, _lists_encoder, _test_encode

    if FFMPEG is None or FFPROBE is None:
        return []
    tools = RealTools(Path(FFMPEG), Path(FFPROBE))
    paths = [("libsvtav1", False)] if _lists_encoder(tools, "libsvtav1") else []
    if _test_encode(tools, "av1_nvenc"):
        paths += [("av1_nvenc", True), ("av1_nvenc", False)]
    return paths


def _frame_times(path: Path) -> list[float]:
    out = subprocess.run(
        [FFPROBE, "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=best_effort_timestamp_time",
         "-of", "csv=p=0", str(path)], capture_output=True, text=True, check=True,
    ).stdout
    return [float(t.strip(",")) for t in out.split()]


@pytest.mark.integration
@pytest.mark.parametrize("encoder,gpu_decode", _decode_paths())
def test_a_real_encode_keeps_every_frame_time_of_a_variable_frame_timing_original(tmp_path, encoder, gpu_decode):
    from lgallery_helper.encode import _run_encode
    from lgallery_helper.ffmpeg import find_tools, probe

    # Frame gaps of 20 to 40 ms in a microsecond timebase, like a real iPhone original: on the
    # encoder's default 1/frame-rate grid most frames moved by several milliseconds.
    src, dst = tmp_path / "vfr.mp4", tmp_path / "out.mp4"
    subprocess.run(
        [FFMPEG, "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
         "testsrc2=size=640x360:rate=30:duration=4",
         "-vf", "settb=1/1000000,setpts='(N/30+if(eq(mod(N,3),1),-0.0133,0)+if(eq(mod(N,7),4),0.007,0))/TB'",
         "-fps_mode", "passthrough", "-enc_time_base", "1/1000000", "-c:v", "libx264", "-bf", "2",
         "-pix_fmt", "yuv420p", "-video_track_timescale", "1000000", str(src)],
        check=True,
    )
    source = _frame_times(src)
    gaps = [b - a for a, b in zip(source, source[1:])]
    assert min(gaps) < 0.025 and max(gaps) > 0.04, "the generated original should have uneven frame timing"

    tools = find_tools()
    _run_encode(build_command(tools, probe(src), src, dst, encoder, 30, 4, gpu_decode=gpu_decode), 4, {}, None)
    result = _frame_times(dst)
    assert len(result) == len(source)
    assert max(abs(a - b) for a, b in zip(result, source)) < 0.001


def _has_x265() -> bool:
    if FFMPEG is None:
        return False
    out = subprocess.run([FFMPEG, "-hide_banner", "-encoders"], capture_output=True, text=True).stdout
    return " libx265 " in out


@pytest.mark.integration
@pytest.mark.skipif(not _has_x265(), reason="needs ffmpeg with libx265 to make an HLG original")
@pytest.mark.parametrize("gpu_decode", [True, False], ids=["gpu decode", "cpu decode"])
def test_a_real_ten_bit_hlg_original_stays_ten_bit_with_its_colour_tags(tmp_path, gpu_decode):
    from lgallery_helper.encode import _run_encode
    from lgallery_helper.ffmpeg import Tools as RealTools, _test_encode, find_tools, probe

    if not _test_encode(RealTools(Path(FFMPEG), Path(FFPROBE)), "av1_nvenc"):
        pytest.skip("needs a working av1_nvenc")
    src, dst = tmp_path / "hlg.mov", tmp_path / "out.mp4"
    subprocess.run(
        [FFMPEG, "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
         "testsrc2=size=1280x720:rate=30:duration=2", "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
         "-x265-params", "log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:range=limited",
         "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc", "-color_range", "tv",
         "-tag:v", "hvc1", str(src)],
        check=True,
    )
    info = probe(src)
    assert (info.color_primaries, info.color_trc, info.colorspace) == ("bt2020", "arib-std-b67", "bt2020nc")

    _run_encode(build_command(find_tools(), info, src, dst, "av1_nvenc", 31, 4, gpu_decode=gpu_decode), 2, {}, None)
    out = probe(dst)
    assert (out.video_codec, out.pix_fmt) == ("av1", "yuv420p10le")
    assert (out.color_primaries, out.color_trc, out.colorspace, out.color_range) == (
        "bt2020", "arib-std-b67", "bt2020nc", "tv"
    )
    assert out.frame_count == info.frame_count


@pytest.mark.parametrize("encoder", ["av1_nvenc", "av1_qsv", "av1_amf"])
def test_uneven_frame_times_turn_frame_reordering_off(encoder):
    even = build_command(TOOLS, make_info(), SRC, DST, encoder, 30, 8)
    assert "-bf" not in even
    uneven = build_command(TOOLS, make_info(even_frame_times=False), SRC, DST, encoder, 30, 8)
    assert after(uneven, "-bf") == "0"
    assert [a for a in uneven if a != "-bf" and a != "0"] == [a for a in even if a != "0"]


def test_uneven_frame_times_put_svt_in_display_order():
    even = build_command(TOOLS, make_info(), SRC, DST, "libsvtav1", 26, 8)
    assert "pred-struct" not in after(even, "-svtav1-params")
    uneven = build_command(TOOLS, make_info(even_frame_times=False), SRC, DST, "libsvtav1", 26, 8)
    assert after(uneven, "-svtav1-params") == after(even, "-svtav1-params") + ":pred-struct=1"


def test_samples_are_encoded_in_the_same_order_as_the_full_encode():
    cmd = sample_command(
        TOOLS, make_info(even_frame_times=False), SRC, (10.0, 4.0), [(Path("a.mp4"), 30), (Path("b.mp4"), 33)],
        "av1_nvenc", 8,
    )
    assert cmd.count("-bf") == 2
