import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from lgallery_helper import ffmpeg


def test_missing_ffmpeg_says_what_to_install(monkeypatch, tmp_path):
    monkeypatch.setenv("PATH", str(tmp_path))
    with pytest.raises(ffmpeg.HelperError, match="ffmpeg was not found. Install ffmpeg with SVT-AV1 and libvmaf"):
        ffmpeg.find_tools()


def _fake_ffmpeg_build(monkeypatch, keeps_frame_times: bool):
    monkeypatch.setattr(ffmpeg, "_locate", lambda name: Path(name))
    seen = []

    def capture(cmd, what):
        seen.append(cmd)
        if "-filters" in cmd:
            return subprocess.CompletedProcess(cmd, 0, " ... libvmaf  VV->V  Calculate the VMAF\n", "")
        ok = keeps_frame_times or "demux" not in cmd
        return subprocess.CompletedProcess(cmd, 0 if ok else 1, "", "" if ok else "Invalid encoder timebase")

    monkeypatch.setattr(ffmpeg, "_capture", capture)
    return seen


def test_an_ffmpeg_older_than_6_1_is_refused_with_its_reason(monkeypatch):
    _fake_ffmpeg_build(monkeypatch, keeps_frame_times=False)
    with pytest.raises(ffmpeg.HelperError) as caught:
        ffmpeg.find_tools()
    assert str(caught.value) == ffmpeg.TOO_OLD
    assert "6.1" in ffmpeg.TOO_OLD


def test_a_current_ffmpeg_is_accepted_after_trying_the_frame_time_option(monkeypatch):
    seen = _fake_ffmpeg_build(monkeypatch, keeps_frame_times=True)
    assert ffmpeg.find_tools() == ffmpeg.Tools(Path("ffmpeg"), Path("ffprobe"))
    assert any(list(ffmpeg.KEEP_FRAME_TIMES) == cmd[i:i + 2] for cmd in seen for i in range(len(cmd)))


def test_the_encoder_self_test_uses_the_frame_time_option(monkeypatch):
    seen = []
    monkeypatch.setattr(
        ffmpeg.subprocess, "run", lambda cmd, **kw: seen.append(cmd) or subprocess.CompletedProcess(cmd, 0)
    )
    assert ffmpeg._test_encode(ffmpeg.Tools(Path("ffmpeg"), Path("ffprobe")), "av1_nvenc")
    cmd = seen[0]
    assert cmd[cmd.index("-enc_time_base") + 1] == "demux"


def test_probe_of_a_missing_file_names_it(tmp_path):
    with pytest.raises(ffmpeg.HelperError, match="missing.mp4"):
        ffmpeg.probe(tmp_path / "missing.mp4")


def test_rotation_from_the_display_matrix_and_the_legacy_tag():
    assert ffmpeg._rotation({"side_data_list": [{"side_data_type": "Display Matrix", "rotation": -90.0}]}) == -90
    assert ffmpeg._rotation({"tags": {"rotate": "270"}}) == 270
    assert ffmpeg._rotation({}) == 0


def _fake_listing(monkeypatch, encoders: str):
    monkeypatch.setattr(
        ffmpeg, "_capture", lambda cmd, what: subprocess.CompletedProcess(cmd, 0, encoders, "")
    )


def test_software_encoder_is_appended_only_when_the_build_lists_it(monkeypatch):
    tools = ffmpeg.Tools(Path("ffmpeg"), Path("ffprobe"))
    monkeypatch.setattr(ffmpeg, "_test_encode", lambda t, name: name == "av1_nvenc")

    _fake_listing(monkeypatch, " V..... libsvtav1            SVT-AV1 encoder\n V....D av1_nvenc  NVENC\n")
    assert ffmpeg.usable_av1_encoders(tools) == ["av1_nvenc", "libsvtav1"]

    _fake_listing(monkeypatch, " V....D libaom-av1           libaom AV1\n V....D av1_nvenc  NVENC\n")
    assert ffmpeg.usable_av1_encoders(tools) == ["av1_nvenc"]


def test_no_gpu_and_no_software_encoder_gives_an_empty_list(monkeypatch):
    monkeypatch.setattr(ffmpeg, "_test_encode", lambda t, name: False)
    _fake_listing(monkeypatch, " V....D libaom-av1           libaom AV1\n")
    assert ffmpeg.usable_av1_encoders(ffmpeg.Tools(Path("ffmpeg"), Path("ffprobe"))) == []


def _fake_tool(folder: Path, name: str) -> Path:
    folder.mkdir(exist_ok=True)
    path = folder / (name + (".exe" if sys.platform == "win32" else ""))
    path.write_bytes(b"")
    path.chmod(0o755)
    return path


def test_a_tool_found_only_in_the_current_folder_is_not_used(monkeypatch, tmp_path):
    here, elsewhere = tmp_path / "here", tmp_path / "elsewhere"
    _fake_tool(here, "ffprobe")
    elsewhere.mkdir()
    monkeypatch.chdir(here)
    monkeypatch.setenv("PATH", os.pathsep.join([".", str(elsewhere)]))
    with pytest.raises(ffmpeg.HelperError, match="ffprobe was not found"):
        ffmpeg._locate("ffprobe")


def test_a_tool_on_the_path_is_found_past_a_look_alike_in_the_current_folder(monkeypatch, tmp_path):
    here, real = tmp_path / "here", tmp_path / "real"
    _fake_tool(here, "ffprobe")
    expected = _fake_tool(real, "ffprobe")
    monkeypatch.chdir(here)
    monkeypatch.setenv("PATH", os.pathsep.join([".", str(real)]))
    assert ffmpeg._locate("ffprobe") == expected


@pytest.mark.skipif(shutil.which("ffprobe") is None or shutil.which("ffmpeg") is None, reason="needs ffmpeg")
def test_another_container_named_mp4_is_refused_not_opened_by_content(tmp_path):
    avi = tmp_path / "clip.avi"
    subprocess.run(
        [shutil.which("ffmpeg"), "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=64x64:rate=10:duration=1",
         "-c:v", "mpeg4", str(avi)],
        check=True,
    )
    disguised = avi.rename(tmp_path / "clip.mp4")
    with pytest.raises(ffmpeg.HelperError, match="could not read clip.mp4"):
        ffmpeg.probe(disguised)


def test_frame_times_are_even_within_half_a_millisecond():
    assert ffmpeg.frame_times_are_even([])
    assert ffmpeg.frame_times_are_even([0.0])
    steady = [i / 30 for i in range(300)]
    assert ffmpeg.frame_times_are_even(steady)
    # Times stored in microseconds alternate between 33333 and 33334.
    assert ffmpeg.frame_times_are_even([round(t, 6) for t in steady])
    assert ffmpeg.frame_times_are_even([0.0, 0.0333, 0.0666 + 0.0004])
    assert not ffmpeg.frame_times_are_even([0.0, 0.02, 0.04, 0.073333, 0.106667])
    assert not ffmpeg.frame_times_are_even([0.0, 0.033333, 0.066667, 0.101667])


def test_the_packet_list_counts_the_frames_the_edit_list_cuts_off(monkeypatch):
    listing = (
        '{"packets": [{"pts_time": "0.033333", "size": "20", "flags": "___"},'
        ' {"pts_time": "0.000000", "size": "900", "flags": "K__"},'
        ' {"pts_time": "0.066667", "size": "30", "flags": "_D_"}], "format": {"start_time": "0.000000"}}'
    )
    monkeypatch.setattr(ffmpeg, "_capture", lambda cmd, what: subprocess.CompletedProcess(cmd, 0, listing, ""))
    packets = ffmpeg.video_packets(ffmpeg.Tools(Path("ffmpeg"), Path("ffprobe")), Path("in.mp4"))
    assert packets.pts == [0.0, 0.033333, 0.066667]
    assert packets.sizes == [900, 20, 30]
    assert packets.cut == 1
