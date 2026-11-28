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
