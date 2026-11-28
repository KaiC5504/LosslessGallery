import json

import pytest

from lgallery_helper import config
from lgallery_helper.ffmpeg import HelperError


def test_no_file_means_no_backup_folder(tmp_path):
    assert config.load(tmp_path).backup_dir is None


def test_the_backup_folder_survives_a_restart(tmp_path):
    config.set_backup_dir(tmp_path, tmp_path / "Backups")
    assert config.load(tmp_path).backup_dir == tmp_path / "Backups"
    assert json.loads((tmp_path / "config.json").read_text(encoding="utf-8"))["backup_dir"] == str(tmp_path / "Backups")


def test_clearing_the_backup_folder(tmp_path):
    config.set_backup_dir(tmp_path, tmp_path / "Backups")
    config.set_backup_dir(tmp_path, None)
    assert config.load(tmp_path).backup_dir is None


def test_keys_from_a_later_version_are_kept(tmp_path):
    (tmp_path / "config.json").write_text(json.dumps({"backup_dir": None, "future": 3}), encoding="utf-8")
    config.set_backup_dir(tmp_path, tmp_path / "B")
    assert json.loads((tmp_path / "config.json").read_text(encoding="utf-8"))["future"] == 3


@pytest.mark.parametrize("text", ["{ nope", "[]", '{"backup_dir": 5}', '{"backup_dir": ""}'])
def test_an_unreadable_config_stops_the_helper_instead_of_quietly_not_backing_up(tmp_path, text):
    (tmp_path / "config.json").write_text(text, encoding="utf-8")
    with pytest.raises(HelperError, match="config.json"):
        config.load(tmp_path)


def test_setting_a_folder_replaces_a_broken_config(tmp_path):
    (tmp_path / "config.json").write_text("{ nope", encoding="utf-8")
    config.set_backup_dir(tmp_path, tmp_path / "B")
    assert config.load(tmp_path).backup_dir == tmp_path / "B"
