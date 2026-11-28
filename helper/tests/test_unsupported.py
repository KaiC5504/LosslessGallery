from pathlib import Path

import pytest

from lgallery_helper import encode
from lgallery_helper.encode import UnsupportedInput, encode_to_target
from lgallery_helper.ffmpeg import HelperError, MediaInfo


def make_info(**changes) -> MediaInfo:
    fields = dict(
        video_codec="h264", width=1920, height=1080, pix_fmt="yuv420p", rotation=0,
        color_primaries=None, color_trc=None, colorspace=None, color_range=None,
        frame_count=90, duration=3.0, audio_codecs=["aac"],
    )
    fields.update(changes)
    return MediaInfo(**fields)


@pytest.fixture
def refuses_before_encoding(monkeypatch):
    """Probing is mocked, and find_tools fails the test if validation lets the clip through."""

    def install(info):
        monkeypatch.setattr(encode, "probe", lambda path: info)

        def not_reached():
            raise AssertionError("the input should have been refused before looking for ffmpeg")

        monkeypatch.setattr(encode, "find_tools", not_reached)

    return install


def run(tmp_path: Path):
    return encode_to_target(tmp_path / "in.mp4", tmp_path / "out.mp4", "balanced")


def test_two_audio_streams(refuses_before_encoding, tmp_path):
    refuses_before_encoding(make_info(audio_codecs=["aac", "aac"]))
    with pytest.raises(UnsupportedInput, match="audio"):
        run(tmp_path)


def test_audio_that_is_not_aac(refuses_before_encoding, tmp_path):
    refuses_before_encoding(make_info(audio_codecs=["opus"]))
    with pytest.raises(UnsupportedInput, match="opus"):
        run(tmp_path)


@pytest.mark.parametrize("codec", ["av1", "vp9", "prores", "mpeg4"])
def test_video_codec_other_than_hevc_or_h264(refuses_before_encoding, tmp_path, codec):
    refuses_before_encoding(make_info(video_codec=codec))
    with pytest.raises(UnsupportedInput, match=codec):
        run(tmp_path)


def test_unsupported_input_is_a_helper_error():
    assert issubclass(UnsupportedInput, HelperError)


def test_nothing_is_left_behind(refuses_before_encoding, tmp_path):
    refuses_before_encoding(make_info(audio_codecs=["aac", "aac"]))
    with pytest.raises(UnsupportedInput):
        run(tmp_path)
    assert list(tmp_path.iterdir()) == []
