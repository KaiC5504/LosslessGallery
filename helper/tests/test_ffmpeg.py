import subprocess
from pathlib import Path

import pytest

from lgallery_helper import ffmpeg


def test_missing_ffmpeg_says_what_to_install(monkeypatch):
    monkeypatch.setattr(ffmpeg.shutil, "which", lambda name: None)
    with pytest.raises(ffmpeg.HelperError, match="ffmpeg was not found. Install ffmpeg with SVT-AV1 and libvmaf"):
        ffmpeg.find_tools()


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
