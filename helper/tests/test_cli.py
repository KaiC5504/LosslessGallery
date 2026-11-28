import json

import pytest

from lgallery_helper import cli
from lgallery_helper.encode import EncodeReport
from lgallery_helper.ffmpeg import HelperError


def test_encode_passes_the_options_and_prints_the_report(monkeypatch, capsys, tmp_path):
    seen = {}

    def fake_encode(src, dst, preset, encoder, full_speed, on_progress):
        seen.update(src=src, dst=dst, preset=preset, encoder=encoder, full_speed=full_speed)
        return EncodeReport("libsvtav1", 26, 1, True, 1000, 90, 2.5, 97.5, 95.0)

    monkeypatch.setattr(cli, "encode_to_target", fake_encode)
    code = cli.main(["encode", "in.mp4", "out.mp4", "--preset", "smaller", "--encoder", "libsvtav1", "--full-speed"])

    assert code == 0
    assert (seen["preset"], seen["encoder"], seen["full_speed"]) == ("smaller", "libsvtav1", True)
    assert json.loads(capsys.readouterr().out)["met_target"] is True


def test_defaults_are_balanced_auto_and_background(monkeypatch):
    seen = {}

    def fake_encode(src, dst, preset, encoder, full_speed, on_progress):
        seen.update(preset=preset, encoder=encoder, full_speed=full_speed)
        return EncodeReport("libsvtav1", 26, 1, True, 1000, 90, 2.5, 97.5, 95.0)

    monkeypatch.setattr(cli, "encode_to_target", fake_encode)
    cli.main(["encode", "in.mp4", "out.mp4"])
    assert seen == {"preset": "balanced", "encoder": "auto", "full_speed": False}


def test_helper_errors_become_a_message_and_exit_code_1(monkeypatch, capsys):
    def fail(path):
        raise HelperError("ffmpeg was not found.")

    monkeypatch.setattr(cli, "probe", fail)
    assert cli.main(["probe", "x.mp4"]) == 1
    assert "ffmpeg was not found." in capsys.readouterr().err


def test_unknown_preset_is_rejected():
    with pytest.raises(SystemExit):
        cli.main(["encode", "in.mp4", "out.mp4", "--preset", "tiny"])
