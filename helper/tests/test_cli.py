import hashlib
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


def test_debug_bad_is_refused_without_the_flag_like_an_unknown_preset(monkeypatch, capsys):
    monkeypatch.setattr(cli, "encode_to_target", lambda *a, **k: pytest.fail("must not encode"))
    with pytest.raises(SystemExit) as unknown:
        cli.main(["encode", "in.mp4", "out.mp4", "--preset", "tiny"])
    unknown_text = capsys.readouterr().err.splitlines()[-1]
    with pytest.raises(SystemExit) as refused:
        cli.main(["encode", "in.mp4", "out.mp4", "--preset", "debug-bad"])
    refused_text = capsys.readouterr().err.splitlines()[-1]
    assert refused.value.code == unknown.value.code == 2
    assert refused_text == unknown_text.replace("'tiny'", "'debug-bad'")


def test_debug_bad_is_accepted_with_the_flag(monkeypatch, capsys):
    seen = {}

    def fake_encode(src, dst, preset, encoder, full_speed, on_progress, allow_debug_presets=False):
        seen.update(preset=preset, allow=allow_debug_presets)
        return EncodeReport("libsvtav1", 58, 1, None, 1000, 90, 2.5, None, None)

    monkeypatch.setattr(cli, "encode_to_target", fake_encode)
    assert cli.main(["encode", "in.mp4", "out.mp4", "--preset", "debug-bad", "--allow-debug-presets"]) == 0
    assert seen == {"preset": "debug-bad", "allow": True}
    report = json.loads(capsys.readouterr().out)
    assert (report["quality"], report["met_target"], report["vmaf_mean"]) == (58, None, None)


def test_the_flag_alone_leaves_the_default_preset_alone(monkeypatch):
    seen = {}

    def fake_encode(src, dst, preset, encoder, full_speed, on_progress, allow_debug_presets=False):
        seen.update(preset=preset)
        return EncodeReport("libsvtav1", 26, 1, True, 1000, 90, 2.5, 97.5, 95.0)

    monkeypatch.setattr(cli, "encode_to_target", fake_encode)
    cli.main(["encode", "in.mp4", "out.mp4", "--allow-debug-presets"])
    assert seen == {"preset": "balanced"}


@pytest.fixture
def lan(monkeypatch):
    monkeypatch.setattr(cli.netcheck, "lan_addresses", lambda: ["192.168.1.20", "10.0.0.4"])
    monkeypatch.setattr(cli.socket, "gethostname", lambda: "OFFICE-PC")
    shown = []
    monkeypatch.setattr(cli.pairing, "qr_text", lambda payload: shown.append(json.loads(payload)) or "<QR>\n")
    return shown


def test_pair_prints_a_fresh_qr_the_server_will_accept(tmp_path, capsys, lan):
    assert cli.main(["pair", "--config-dir", str(tmp_path)]) == 0

    payload = lan[0]
    assert (payload["v"], payload["host"], payload["port"], payload["name"]) == (1, "192.168.1.20", 47815, "OFFICE-PC")
    assert len(payload["fp"]) == 64
    assert cli.pairing.PairingCodes(tmp_path / "pairing-codes.json").consume(payload["code"]) is True
    out = capsys.readouterr().out
    assert "<QR>" in out
    assert payload["code"] not in out
    assert "10 minutes" in out


def test_pair_honours_host_and_port(tmp_path, lan):
    cli.main(["pair", "--config-dir", str(tmp_path), "--host", "10.0.0.4", "--port", "5000"])
    assert (lan[0]["host"], lan[0]["port"]) == ("10.0.0.4", 5000)


def test_pair_refuses_a_public_host(tmp_path, capsys, lan):
    assert cli.main(["pair", "--config-dir", str(tmp_path), "--host", "8.8.8.8"]) == 1
    assert "private" in capsys.readouterr().err
    assert not lan


def test_pair_without_a_network_address_explains(tmp_path, capsys, monkeypatch):
    monkeypatch.setattr(cli.netcheck, "lan_addresses", lambda: [])
    assert cli.main(["pair", "--config-dir", str(tmp_path)]) == 1
    assert "--host" in capsys.readouterr().err


def test_devices_lists_ids_names_and_times(tmp_path, capsys):
    store = cli.pairing.DeviceStore(tmp_path / "devices.json")
    assert cli.main(["devices", "--config-dir", str(tmp_path)]) == 0
    assert "No device is paired" in capsys.readouterr().out

    device = store.add("Kai iPhone", "t" * 64)
    assert cli.main(["devices", "--config-dir", str(tmp_path)]) == 0
    out = capsys.readouterr().out
    assert device.id in out
    assert "Kai iPhone" in out
    assert device.created in out


def test_devices_remove_by_id(tmp_path, capsys):
    store = cli.pairing.DeviceStore(tmp_path / "devices.json")
    keep = store.add("iPhone", "a" * 64)
    drop = store.add("iPhone", "b" * 64)
    assert cli.main(["devices", "--config-dir", str(tmp_path), "--remove", drop.id]) == 0
    assert [d.id for d in store.devices()] == [keep.id]
    assert drop.id in capsys.readouterr().out


def test_devices_remove_by_a_unique_name(tmp_path):
    store = cli.pairing.DeviceStore(tmp_path / "devices.json")
    store.add("Kai iPhone", "a" * 64)
    assert cli.main(["devices", "--config-dir", str(tmp_path), "--remove", "Kai iPhone"]) == 0
    assert store.devices() == []


def test_devices_remove_by_a_shared_name_lists_the_ids_and_removes_nothing(tmp_path, capsys):
    store = cli.pairing.DeviceStore(tmp_path / "devices.json")
    first = store.add("iPhone", "a" * 64)
    second = store.add("iPhone", "b" * 64)
    assert cli.main(["devices", "--config-dir", str(tmp_path), "--remove", "iPhone"]) == 1
    err = capsys.readouterr().err
    assert first.id in err and second.id in err
    assert len(store.devices()) == 2


def test_devices_remove_of_nothing_is_an_error(tmp_path, capsys):
    assert cli.main(["devices", "--config-dir", str(tmp_path), "--remove", "ghost"]) == 1
    assert "No paired device" in capsys.readouterr().err


@pytest.fixture
def fake_serve(monkeypatch):
    seen = {}

    async def serve(app, addresses, port, cert, on_ready):
        seen.update(addresses=addresses, port=port, fingerprint=cert.fingerprint)
        on_ready()

    monkeypatch.setattr(cli.server, "serve", serve)
    monkeypatch.setattr(cli.server, "detect_encoders", lambda: lambda: ["libsvtav1"])
    return seen


def test_serve_prints_where_it_listens_and_a_qr_when_nobody_is_paired(tmp_path, capsys, lan, fake_serve):
    assert cli.main(["serve", "--config-dir", str(tmp_path)]) == 0

    out = capsys.readouterr().out
    assert fake_serve["addresses"] == ["192.168.1.20", "10.0.0.4"]
    assert fake_serve["port"] == 47815
    assert "192.168.1.20:47815" in out
    assert fake_serve["fingerprint"] in out
    assert str(tmp_path / "work") in out
    assert "libsvtav1" in out
    assert "<QR>" in out
    assert lan[0]["host"] == "192.168.1.20"
    assert cli.pairing.PairingCodes(tmp_path / "pairing-codes.json").consume(lan[0]["code"]) is True


def test_serve_shows_no_qr_once_a_device_is_paired(tmp_path, capsys, lan, fake_serve):
    cli.pairing.DeviceStore(tmp_path / "devices.json").add("iPhone", "t" * 64)
    cli.main(["serve", "--config-dir", str(tmp_path)])
    out = capsys.readouterr().out
    assert "<QR>" not in out
    assert "lgallery-helper pair" in out


def test_serve_passes_speed_encoder_and_work_folder_through(tmp_path, monkeypatch, lan, fake_serve):
    seen = {}
    real = cli.jobs.JobRunner

    def spy(store, encode, encoder_name, full_speed, backup=None):
        seen.update(work=store.work_dir, encode=encode, encoder=encoder_name, full_speed=full_speed)
        return real(store, encode, encoder_name, full_speed, backup=backup)

    monkeypatch.setattr(cli.jobs, "JobRunner", spy)
    cli.main(["serve", "--config-dir", str(tmp_path), "--work-dir", str(tmp_path / "elsewhere"),
              "--full-speed", "--encoder", "libsvtav1", "--port", "5001", "--bind", "127.0.0.1"])
    assert seen == {"work": tmp_path / "elsewhere", "encode": cli.encode_to_target, "encoder": "libsvtav1",
                    "full_speed": True}
    assert fake_serve["port"] == 5001
    assert fake_serve["addresses"] == ["127.0.0.1"]


@pytest.fixture
def serve_spy(monkeypatch):
    seen = {}
    real_app, real_runner = cli.server.create_app, cli.jobs.JobRunner

    def spy_app(**kwargs):
        seen["allow"] = kwargs.get("allow_debug_presets", False)
        return real_app(**kwargs)

    def spy_runner(store, encode, encoder_name, full_speed, backup=None):
        seen["encode"] = encode
        return real_runner(store, encode, encoder_name, full_speed, backup=backup)

    monkeypatch.setattr(cli.server, "create_app", spy_app)
    monkeypatch.setattr(cli.jobs, "JobRunner", spy_runner)
    return seen


def test_serve_leaves_debug_presets_off_unless_asked(tmp_path, lan, fake_serve, serve_spy, capsys):
    assert cli.main(["serve", "--config-dir", str(tmp_path)]) == 0
    assert serve_spy == {"allow": False, "encode": cli.encode_to_target}
    assert "Debug presets are on" not in capsys.readouterr().out


def test_serve_with_the_flag_lets_the_server_and_the_encoder_take_debug_presets(
    tmp_path, lan, fake_serve, serve_spy, capsys
):
    assert cli.main(["serve", "--config-dir", str(tmp_path), "--allow-debug-presets"]) == 0
    assert serve_spy["allow"] is True
    assert serve_spy["encode"].func is cli.encode_to_target
    assert serve_spy["encode"].keywords == {"allow_debug_presets": True}
    assert "Debug presets are on" in capsys.readouterr().out


def test_serve_refuses_to_listen_on_a_public_address(tmp_path, capsys, lan, fake_serve):
    assert cli.main(["serve", "--config-dir", str(tmp_path), "--bind", "0.0.0.0"]) == 1
    assert "private" in capsys.readouterr().err
    assert not fake_serve


def test_serve_without_a_network_address_explains(tmp_path, capsys, monkeypatch, fake_serve):
    monkeypatch.setattr(cli.netcheck, "lan_addresses", lambda: [])
    assert cli.main(["serve", "--config-dir", str(tmp_path)]) == 1
    assert "Wi-Fi" in capsys.readouterr().err


@pytest.mark.parametrize("host", ["8.8.8.8", "::1", "fe80::1", "fd12::1", "127.0.0.1", "pc.local", "0.0.0.0"])
def test_pair_only_advertises_a_private_ipv4_address(tmp_path, capsys, lan, host):
    assert cli.main(["pair", "--config-dir", str(tmp_path), "--host", host]) == 1
    assert "private IPv4" in capsys.readouterr().err
    assert not lan


@pytest.mark.parametrize("host", ["8.8.8.8", "fe80::1", "127.0.0.1", "pc.local"])
def test_serve_refuses_a_bad_host_even_with_other_binds(tmp_path, capsys, lan, fake_serve, host):
    assert cli.main(["serve", "--config-dir", str(tmp_path), "--host", host]) == 1
    assert "private IPv4" in capsys.readouterr().err
    assert not fake_serve


def test_loopback_is_advertised_only_together_with_a_loopback_bind(tmp_path, capsys, lan, fake_serve):
    args = ["serve", "--config-dir", str(tmp_path), "--host", "127.0.0.1"]
    assert cli.main([*args, "--bind", "192.168.1.20"]) == 1
    assert cli.main([*args, "--bind", "127.0.0.1"]) == 0
    assert lan[0]["host"] == "127.0.0.1"


def test_a_host_the_helper_is_not_listening_on_is_a_warning(tmp_path, capsys, lan, fake_serve):
    assert cli.main(["serve", "--config-dir", str(tmp_path), "--host", "10.9.9.9", "--bind", "192.168.1.20"]) == 0
    err = capsys.readouterr().err
    assert "10.9.9.9" in err and "192.168.1.20" in err
    assert lan[0]["host"] == "10.9.9.9"


def test_a_host_the_helper_listens_on_is_not_a_warning(tmp_path, capsys, lan, fake_serve):
    assert cli.main(["serve", "--config-dir", str(tmp_path), "--host", "10.0.0.4"]) == 0
    assert capsys.readouterr().err == ""


def test_pair_warns_when_the_host_is_not_an_address_of_this_pc(tmp_path, capsys, lan):
    assert cli.main(["pair", "--config-dir", str(tmp_path), "--host", "10.9.9.9"]) == 0
    assert "10.9.9.9" in capsys.readouterr().err


@pytest.fixture
def runner_backup(monkeypatch):
    seen = []
    real = cli.jobs.JobRunner

    def spy(store, encode, encoder_name, full_speed, backup=None):
        seen.append(backup)
        return real(store, encode, encoder_name, full_speed, backup=backup)

    monkeypatch.setattr(cli.jobs, "JobRunner", spy)
    return seen


def test_serve_with_a_backup_folder_remembers_it_for_later_starts(tmp_path, capsys, lan, fake_serve, runner_backup):
    config_dir, folder = tmp_path / "cfg", tmp_path / "Backups" / "Videos"
    assert cli.main(["serve", "--config-dir", str(config_dir), "--backup-dir", str(folder)]) == 0
    assert folder.is_dir()
    assert runner_backup[0].root == folder.resolve()
    out = capsys.readouterr().out
    assert f"Backup folder: {folder.resolve()}" in out

    assert cli.main(["serve", "--config-dir", str(config_dir)]) == 0
    assert runner_backup[1].root == folder.resolve()
    assert list(folder.iterdir()) == []


def test_no_backup_clears_the_remembered_folder(tmp_path, capsys, lan, fake_serve, runner_backup):
    config_dir = tmp_path / "cfg"
    cli.main(["serve", "--config-dir", str(config_dir), "--backup-dir", str(tmp_path / "B")])
    assert cli.main(["serve", "--config-dir", str(config_dir), "--no-backup"]) == 0
    assert cli.main(["serve", "--config-dir", str(config_dir)]) == 0
    assert runner_backup[1:] == [None, None]
    assert (tmp_path / "B").is_dir()


def test_serve_without_backup_flags_writes_no_config(tmp_path, capsys, lan, fake_serve, runner_backup):
    assert cli.main(["serve", "--config-dir", str(tmp_path)]) == 0
    assert runner_backup == [None]
    assert not (tmp_path / "config.json").exists()
    assert "Backup" not in capsys.readouterr().out


def test_both_backup_flags_at_once_are_refused(tmp_path, lan, fake_serve):
    with pytest.raises(SystemExit):
        cli.main(["serve", "--config-dir", str(tmp_path), "--backup-dir", str(tmp_path / "B"), "--no-backup"])


def test_a_remembered_folder_that_is_gone_stops_the_helper(tmp_path, capsys, lan, fake_serve):
    config_dir, folder = tmp_path / "cfg", tmp_path / "Removable"
    cli.main(["serve", "--config-dir", str(config_dir), "--backup-dir", str(folder)])
    folder.rmdir()
    fake_serve.clear()
    capsys.readouterr()

    assert cli.main(["serve", "--config-dir", str(config_dir)]) == 1
    err = capsys.readouterr().err
    assert "not there" in err and "--no-backup" in err
    assert not fake_serve
    assert not folder.exists()


@pytest.mark.parametrize("where", ["work", "work/backups", ""])
def test_the_backup_folder_must_be_apart_from_the_work_folder(tmp_path, capsys, lan, fake_serve, where):
    config_dir = tmp_path / "cfg"
    target = config_dir / where
    assert cli.main(["serve", "--config-dir", str(config_dir), "--backup-dir", str(target)]) == 1
    assert "work folder" in capsys.readouterr().err
    assert not fake_serve
    assert not (config_dir / "config.json").exists()


def test_backup_show_without_a_folder(tmp_path, capsys):
    assert cli.main(["backup", "show", "--config-dir", str(tmp_path)]) == 0
    assert "--backup-dir" in capsys.readouterr().out


def test_backup_show_prints_the_folder_and_its_free_space(tmp_path, capsys, monkeypatch):
    cli.config.set_backup_dir(tmp_path, tmp_path)
    monkeypatch.setattr(cli.backup, "free_bytes", lambda path: 12_345_678_901)
    assert cli.main(["backup", "show", "--config-dir", str(tmp_path)]) == 0
    out = capsys.readouterr().out
    assert str(tmp_path) in out and "12.3 GB" in out


def test_backup_verify_reports_a_file_changed_afterwards(tmp_path, capsys):
    root = tmp_path / "B"
    root.mkdir()
    folder = cli.backup.BackupFolder(root, "1")
    source = tmp_path / "s.mov"
    source.write_bytes(b"original")
    info = folder.store(source, sha256=hashlib.sha256(b"original").hexdigest(), size=8,
                        job_id="00000000-0000-4000-8000-000000000000", filename="IMG_1.MOV", ext=".mov",
                        capture_date=None, albums=None)
    cli.config.set_backup_dir(tmp_path, root)

    assert cli.main(["backup", "verify", "--config-dir", str(tmp_path)]) == 0
    assert "1" in capsys.readouterr().out

    (root / info.relative_path).write_bytes(b"0riginal")
    assert cli.main(["backup", "verify", "--config-dir", str(tmp_path)]) == 1
    assert info.relative_path in capsys.readouterr().out


def test_backup_verify_lists_a_missing_file(tmp_path, capsys):
    root = tmp_path / "B"
    (root / "undated").mkdir(parents=True)
    (root / "undated" / "gone.mov.json").write_text(json.dumps({
        "sha256": "a" * 64, "size": 3, "original_filename": "gone.mov", "capture_date": None, "albums": None,
        "backed_up_at": "2026-01-01T00:00:00Z", "helper_version": "1",
    }))
    cli.config.set_backup_dir(tmp_path, root)
    assert cli.main(["backup", "verify", "--config-dir", str(tmp_path)]) == 1
    out = capsys.readouterr().out
    assert "undated/gone.mov" in out and "issing" in out


def test_serve_sweeps_partials_left_by_a_crash_once_at_start_up(tmp_path, capsys, lan, fake_serve):
    folder = tmp_path / "B"
    (folder / "2026" / "2026-06").mkdir(parents=True)
    partials = [folder / ".lgallery-partial-" f"{'a' * 32}.tmp", folder / "2026" / "2026-06" / f".lgallery-partial-{'b' * 32}.tmp"]
    for path in partials:
        path.write_bytes(b"half")
    (folder / "2026" / "2026-06" / "IMG.MOV").write_bytes(b"keep")

    assert cli.main(["serve", "--config-dir", str(tmp_path / "cfg"), "--backup-dir", str(folder)]) == 0

    assert not any(p.exists() for p in partials)
    assert (folder / "2026" / "2026-06" / "IMG.MOV").read_bytes() == b"keep"
    assert "2 partial" in capsys.readouterr().out
    assert sorted(p.name for p in folder.iterdir()) == ["2026"]


def test_backup_verify_lists_a_video_without_a_note(tmp_path, capsys):
    root = tmp_path / "B"
    (root / "2026" / "2026-06").mkdir(parents=True)
    (root / "2026" / "2026-06" / "IMG_9.MOV").write_bytes(b"crash before the note")
    cli.config.set_backup_dir(tmp_path, root)
    assert cli.main(["backup", "verify", "--config-dir", str(tmp_path)]) == 1
    out = capsys.readouterr().out
    assert "no note" in out and "2026/2026-06/IMG_9.MOV" in out


def test_backup_verify_without_a_folder_is_an_error(tmp_path, capsys):
    assert cli.main(["backup", "verify", "--config-dir", str(tmp_path)]) == 1
    assert "No backup folder" in capsys.readouterr().err


def test_backup_verify_of_an_empty_folder_says_there_was_nothing_to_check(tmp_path, capsys):
    root = tmp_path / "B"
    root.mkdir()
    cli.config.set_backup_dir(tmp_path, root)
    assert cli.main(["backup", "verify", "--config-dir", str(tmp_path)]) == 1
    out = capsys.readouterr().out
    assert "nothing to check" in out and "Every one matches" not in out


def test_backup_verify_lists_a_corrupt_note_whose_video_is_gone(tmp_path, capsys):
    root = tmp_path / "B"
    (root / "undated").mkdir(parents=True)
    (root / "undated" / "gone.mov.json").write_text("{ nope")
    cli.config.set_backup_dir(tmp_path, root)
    assert cli.main(["backup", "verify", "--config-dir", str(tmp_path)]) == 1
    out = capsys.readouterr().out
    assert "undated/gone.mov.json" in out and "Every one matches" not in out


def test_backup_verify_lists_a_folder_it_could_not_list(tmp_path, capsys, monkeypatch):
    root = tmp_path / "B"
    root.mkdir()
    cli.config.set_backup_dir(tmp_path, root)
    monkeypatch.setattr(
        cli.backup, "verify", lambda folder: cli.backup.VerifyReport(checked=3, unlistable=["2024/locked"])
    )
    assert cli.main(["backup", "verify", "--config-dir", str(tmp_path)]) == 1
    out = capsys.readouterr().out
    assert "2024/locked" in out and "Every one matches" not in out
