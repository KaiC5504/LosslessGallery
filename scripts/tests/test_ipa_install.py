import ipa

PHRASE = "correct-horse-battery"


def _install(monkeypatch, tmp_path):
    monkeypatch.setenv("LG_IPA_PASSPHRASE", PHRASE)
    monkeypatch.setenv("IPA_PASSPHRASE", PHRASE)
    monkeypatch.setenv("UNRELATED_SETTING", "kept")
    monkeypatch.setattr(ipa, "WORK_DIR", tmp_path / "work")
    monkeypatch.setattr(ipa, "view", lambda run_id: {
        "status": "completed", "conclusion": "success", "displayTitle": f"{ipa.BUILD} 7",
    })
    monkeypatch.setattr(ipa.shutil, "which", lambda name: f"/bin/{name}")

    def fake_gh(*args):
        download = ipa.WORK_DIR / "download"
        download.mkdir(parents=True)
        (download / "LosslessGallery.ipa.enc").write_bytes(b"x")
        return ""

    calls = []

    class Done:
        returncode = 0

    def fake_run(command, **kwargs):
        calls.append((command, kwargs))
        return Done()

    monkeypatch.setattr(ipa, "run", fake_gh)
    monkeypatch.setattr(ipa, "decrypt", lambda encrypted, plain, secret: plain.write_bytes(b"ipa"))
    monkeypatch.setattr(ipa.subprocess, "run", fake_run)
    assert ipa.cmd_install("7") == 0
    return calls


def test_the_installer_runs_a_pinned_version_without_the_passphrase_in_its_environment(monkeypatch, tmp_path):
    (command, kwargs), = _install(monkeypatch, tmp_path)

    assert command[:4] == ["/bin/uvx", "--from", ipa.PYMOBILEDEVICE3, "pymobiledevice3"]
    assert "==" in ipa.PYMOBILEDEVICE3
    assert command[4:6] == ["apps", "install"]
    child = kwargs["env"]
    assert "LG_IPA_PASSPHRASE" not in child and "IPA_PASSPHRASE" not in child
    assert PHRASE not in child.values()
    assert child["UNRELATED_SETTING"] == "kept"


def test_decrypting_gets_the_passphrase_only_under_the_name_openssl_reads(monkeypatch, tmp_path):
    seen = {}

    class Done:
        returncode = 0
        stderr = ""

    def fake_run(command, **kwargs):
        seen.update(kwargs["env"])
        seen["command"] = command
        return Done()

    monkeypatch.setenv("LG_IPA_PASSPHRASE", PHRASE)
    monkeypatch.setattr(ipa, "openssl", lambda: "openssl")
    monkeypatch.setattr(ipa.subprocess, "run", fake_run)

    ipa.decrypt(tmp_path / "a.enc", tmp_path / "a.ipa", PHRASE)

    assert seen["IPA_PASSPHRASE"] == PHRASE
    assert "LG_IPA_PASSPHRASE" not in seen
    assert PHRASE not in " ".join(seen["command"])


def test_wifi_finds_the_phone_by_bonjour_and_usb_does_not():
    usb = ipa.install_command("uvx", ipa.Path("a.ipa"))
    wifi = ipa.install_command("uvx", ipa.Path("a.ipa"), wifi=True)
    assert "--mobdev2" not in usb
    assert wifi == usb + ["--mobdev2"]
