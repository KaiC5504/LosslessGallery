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


def test_devices_lists_and_removes(tmp_path, capsys):
    store = cli.pairing.DeviceStore(tmp_path / "devices.json")
    assert cli.main(["devices", "--config-dir", str(tmp_path)]) == 0
    assert "No device is paired" in capsys.readouterr().out

    store.add("Kai iPhone", "t" * 64)
    assert cli.main(["devices", "--config-dir", str(tmp_path)]) == 0
    assert "Kai iPhone" in capsys.readouterr().out

    assert cli.main(["devices", "--config-dir", str(tmp_path), "--remove", "Kai iPhone"]) == 0
    assert store.devices() == []
    assert cli.main(["devices", "--config-dir", str(tmp_path), "--remove", "Kai iPhone"]) == 1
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

    def spy(store, encode, encoder_name, full_speed):
        seen.update(work=store.work_dir, encode=encode, encoder=encoder_name, full_speed=full_speed)
        return real(store, encode, encoder_name, full_speed)

    monkeypatch.setattr(cli.jobs, "JobRunner", spy)
    cli.main(["serve", "--config-dir", str(tmp_path), "--work-dir", str(tmp_path / "elsewhere"),
              "--full-speed", "--encoder", "libsvtav1", "--port", "5001", "--bind", "127.0.0.1"])
    assert seen == {"work": tmp_path / "elsewhere", "encode": cli.encode_to_target, "encoder": "libsvtav1",
                    "full_speed": True}
    assert fake_serve["port"] == 5001
    assert fake_serve["addresses"] == ["127.0.0.1"]


def test_serve_refuses_to_listen_on_a_public_address(tmp_path, capsys, lan, fake_serve):
    assert cli.main(["serve", "--config-dir", str(tmp_path), "--bind", "0.0.0.0"]) == 1
    assert "private" in capsys.readouterr().err
    assert not fake_serve


def test_serve_without_a_network_address_explains(tmp_path, capsys, monkeypatch, fake_serve):
    monkeypatch.setattr(cli.netcheck, "lan_addresses", lambda: [])
    assert cli.main(["serve", "--config-dir", str(tmp_path)]) == 1
    assert "Wi-Fi" in capsys.readouterr().err
