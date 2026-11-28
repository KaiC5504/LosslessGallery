import hashlib
import hmac
import json
import re
import sys
import threading
from datetime import UTC, datetime, timedelta

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

from lgallery_helper import pairing


def load(info):
    return x509.load_pem_x509_certificate(info.cert_path.read_bytes())


def test_certificate_is_self_signed_p256_for_the_host_and_its_addresses(tmp_path):
    info = pairing.ensure_certificate(tmp_path, "OFFICE-PC", ["192.168.1.20", "10.0.0.7"])
    cert = load(info)

    assert isinstance(cert.public_key(), ec.EllipticCurvePublicKey)
    assert cert.public_key().curve.name == "secp256r1"
    assert isinstance(cert.signature_hash_algorithm, hashes.SHA256)
    assert cert.subject == cert.issuer
    assert cert.subject.get_attributes_for_oid(x509.NameOID.COMMON_NAME)[0].value == "OFFICE-PC"
    assert (cert.not_valid_after_utc - cert.not_valid_before_utc).days >= 3650

    san = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
    assert san.get_values_for_type(x509.DNSName) == ["OFFICE-PC"]
    assert sorted(str(a) for a in san.get_values_for_type(x509.IPAddress)) == ["10.0.0.7", "192.168.1.20"]


def test_fingerprint_is_the_lowercase_sha256_of_the_der(tmp_path):
    info = pairing.ensure_certificate(tmp_path, "pc", ["192.168.1.20"])
    der = load(info).public_bytes(serialization.Encoding.DER)
    assert info.fingerprint == hashlib.sha256(der).hexdigest()
    assert re.fullmatch(r"[0-9a-f]{64}", info.fingerprint)


def test_the_certificate_is_kept_across_runs_even_if_the_address_changes(tmp_path):
    first = pairing.ensure_certificate(tmp_path, "pc", ["192.168.1.20"])
    second = pairing.ensure_certificate(tmp_path, "pc", ["192.168.1.99"])
    assert second.fingerprint == first.fingerprint


def test_an_unreadable_certificate_is_replaced(tmp_path):
    first = pairing.ensure_certificate(tmp_path, "pc", ["192.168.1.20"])
    first.cert_path.write_text("not a certificate")
    assert pairing.ensure_certificate(tmp_path, "pc", ["192.168.1.20"]).fingerprint != first.fingerprint


def test_an_expired_certificate_is_replaced(tmp_path):
    expired = pairing.ensure_certificate(
        tmp_path, "pc", ["192.168.1.20"], now=datetime.now(UTC) - timedelta(days=4000)
    )
    renewed = pairing.ensure_certificate(tmp_path, "pc", ["192.168.1.20"])
    assert renewed.fingerprint != expired.fingerprint


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX permission bits")
def test_the_private_key_is_readable_by_the_user_only(tmp_path):
    info = pairing.ensure_certificate(tmp_path, "pc", ["192.168.1.20"])
    assert info.key_path.stat().st_mode & 0o077 == 0


def test_tokens_are_64_hex_characters_and_never_repeat():
    tokens = {pairing.new_token() for _ in range(50)}
    assert len(tokens) == 50
    assert all(re.fullmatch(r"[0-9a-f]{64}", t) for t in tokens)


def test_a_device_token_is_stored_only_as_a_hash(tmp_path):
    store = pairing.DeviceStore(tmp_path / "devices.json")
    token = pairing.new_token()
    device = store.add("Kai's iPhone", token)

    raw = (tmp_path / "devices.json").read_text()
    assert token not in raw
    entry = json.loads(raw)[0]
    assert entry["token_sha256"] == hashlib.sha256(token.encode()).hexdigest()
    assert entry["name"] == "Kai's iPhone"
    assert entry["id"] == device.id
    assert re.fullmatch(r"[0-9a-f]{8}", device.id)
    assert datetime.fromisoformat(entry["created"]).tzinfo is not None


def test_verify_accepts_the_token_and_nothing_else(tmp_path):
    store = pairing.DeviceStore(tmp_path / "devices.json")
    token = pairing.new_token()
    store.add("iPhone", token)
    assert store.verify(token) == "iPhone"
    assert store.verify(pairing.new_token()) is None
    assert store.verify("") is None


def test_tokens_are_compared_in_constant_time(tmp_path, monkeypatch):
    calls = []
    real = hmac.compare_digest
    monkeypatch.setattr(pairing.hmac, "compare_digest", lambda a, b: calls.append(1) or real(a, b))
    store = pairing.DeviceStore(tmp_path / "devices.json")
    token = pairing.new_token()
    store.add("iPhone", token)
    store.verify(token)
    assert calls


def test_two_phones_with_the_same_name_both_stay_paired(tmp_path):
    store = pairing.DeviceStore(tmp_path / "devices.json")
    first, second = pairing.new_token(), pairing.new_token()
    a = store.add("iPhone", first)
    b = store.add("iPhone", second)
    assert a.id != b.id
    assert store.verify(first) == "iPhone"
    assert store.verify(second) == "iPhone"
    assert [d.id for d in store.devices()] == [a.id, b.id]


def test_removing_one_of_two_same_named_devices_by_id_revokes_only_that_one(tmp_path):
    store = pairing.DeviceStore(tmp_path / "devices.json")
    first, second = pairing.new_token(), pairing.new_token()
    a = store.add("iPhone", first)
    store.add("iPhone", second)
    assert store.remove(a.id) is True
    assert store.remove(a.id) is False
    assert store.verify(first) is None
    assert store.verify(second) == "iPhone"


def test_find_matches_an_id_first_and_otherwise_every_device_with_that_name(tmp_path):
    store = pairing.DeviceStore(tmp_path / "devices.json")
    a = store.add("iPhone", pairing.new_token())
    b = store.add("iPhone", pairing.new_token())
    c = store.add("iPad", pairing.new_token())
    assert [d.id for d in store.find(a.id)] == [a.id]
    assert [d.id for d in store.find("iPhone")] == [a.id, b.id]
    assert [d.id for d in store.find("iPad")] == [c.id]
    assert store.find("nothing") == []


def test_entries_from_before_ids_existed_get_a_stable_id(tmp_path):
    path = tmp_path / "devices.json"
    token = pairing.new_token()
    digest = hashlib.sha256(token.encode()).hexdigest()
    path.write_text(json.dumps([{"name": "Old", "token_sha256": digest, "created": "2026-11-28T12:00:00+00:00"}]))
    store = pairing.DeviceStore(path)
    assert store.devices()[0].id == digest[:8]
    assert store.verify(token) == "Old"
    assert store.remove(digest[:8]) is True


def test_other_stores_see_a_removal(tmp_path):
    path = tmp_path / "devices.json"
    server_side, cli_side = pairing.DeviceStore(path), pairing.DeviceStore(path)
    token = pairing.new_token()
    device = server_side.add("iPhone", token)
    assert cli_side.remove(device.id) is True
    assert server_side.verify(token) is None
    assert not server_side.devices()


@pytest.mark.parametrize("damage", ["{ nope", "{}", "[1, {}, null]", '[{"name": "x"}]'])
def test_a_missing_or_damaged_device_file_means_nobody_is_paired(tmp_path, damage):
    path = tmp_path / "devices.json"
    assert pairing.DeviceStore(path).devices() == []
    path.write_text(damage)
    store = pairing.DeviceStore(path)
    assert store.devices() == []
    assert store.verify("anything") is None


def test_a_damaged_code_file_means_no_codes(tmp_path):
    path = tmp_path / "codes.json"
    path.write_text("[1, 2]")
    codes = pairing.PairingCodes(path, Clock())
    assert codes.consume("0" * 32) is False
    assert re.fullmatch(r"[0-9a-f]{32}", codes.issue())


class Clock:
    def __init__(self):
        self.now = 1_000_000.0

    def __call__(self):
        return self.now


def test_a_code_is_32_hex_characters_and_works_once(tmp_path):
    codes = pairing.PairingCodes(tmp_path / "codes.json", Clock())
    code = codes.issue()
    assert re.fullmatch(r"[0-9a-f]{32}", code)
    assert codes.consume(code) is True
    assert codes.consume(code) is False


def test_a_code_dies_after_ten_minutes(tmp_path):
    clock = Clock()
    codes = pairing.PairingCodes(tmp_path / "codes.json", clock)
    fresh, stale = codes.issue(), codes.issue()
    clock.now += 9 * 60
    assert codes.consume(fresh) is True
    clock.now += 2 * 60
    assert codes.consume(stale) is False


def test_an_unknown_code_is_refused(tmp_path):
    codes = pairing.PairingCodes(tmp_path / "codes.json", Clock())
    codes.issue()
    assert codes.consume("0" * 32) is False
    assert codes.consume("") is False


def test_codes_are_shared_between_processes_through_the_file_and_stored_hashed(tmp_path):
    path = tmp_path / "codes.json"
    clock = Clock()
    code = pairing.PairingCodes(path, clock).issue()
    assert code not in path.read_text()
    assert pairing.PairingCodes(path, clock).consume(code) is True
    assert pairing.PairingCodes(path, clock).consume(code) is False


def test_expired_codes_are_dropped_from_the_file(tmp_path):
    path = tmp_path / "codes.json"
    clock = Clock()
    codes = pairing.PairingCodes(path, clock)
    codes.issue()
    clock.now += 11 * 60
    codes.issue()
    assert len(json.loads(path.read_text())) == 1


def test_the_qr_payload_has_exactly_the_fields_the_phone_reads():
    text = pairing.pairing_payload("192.168.1.20", 47815, "ab" * 32, "cd" * 16, "OFFICE-PC")
    assert json.loads(text) == {
        "v": 1, "host": "192.168.1.20", "port": 47815, "fp": "ab" * 32, "code": "cd" * 16, "name": "OFFICE-PC",
    }
    assert " " not in text


def test_the_qr_renders_as_text_a_terminal_can_show():
    art = pairing.qr_text(pairing.pairing_payload("192.168.1.20", 47815, "ab" * 32, "cd" * 16, "pc"))
    assert art.count("\n") > 10
    assert set(art) <= {"\xa0", "\n", "▀", "▄", "█"}


def test_the_config_folder_follows_the_platform(monkeypatch, tmp_path):
    monkeypatch.setattr(sys, "platform", "win32")
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path))
    assert pairing.config_dir() == tmp_path / "LosslessGallery" / "helper"


def test_a_used_code_cannot_come_back_when_pair_and_serve_overlap(tmp_path):
    path = tmp_path / "codes.json"
    clock = Clock()
    code_a = pairing.PairingCodes(path, clock).issue()

    pair_side, server_side = pairing.PairingCodes(path, clock), pairing.PairingCodes(path, clock)
    loaded, go = threading.Event(), threading.Event()
    real_save = pair_side._save

    def slow_save(codes):
        loaded.set()
        go.wait(5)
        real_save(codes)

    pair_side._save = slow_save
    issuing = threading.Thread(target=pair_side.issue)
    issuing.start()
    assert loaded.wait(5)

    consumed = []
    consuming = threading.Thread(target=lambda: consumed.append(server_side.consume(code_a)))
    consuming.start()
    consuming.join(0.5)
    assert consuming.is_alive(), "consume must wait for the other process to finish its write"

    go.set()
    issuing.join(5)
    consuming.join(5)
    assert consumed == [True]
    assert server_side.consume(code_a) is False


def test_the_device_file_is_locked_the_same_way(tmp_path):
    path = tmp_path / "devices.json"
    adder, remover = pairing.DeviceStore(path), pairing.DeviceStore(path)
    keep = adder.add("keep", pairing.new_token())
    loaded, go = threading.Event(), threading.Event()
    real_save = adder._save

    def slow_save(entries):
        loaded.set()
        go.wait(5)
        real_save(entries)

    adder._save = slow_save
    adding = threading.Thread(target=lambda: adder.add("new", pairing.new_token()))
    adding.start()
    assert loaded.wait(5)
    removing = threading.Thread(target=lambda: remover.remove(keep.id))
    removing.start()
    removing.join(0.5)
    assert removing.is_alive()
    go.set()
    adding.join(5)
    removing.join(5)
    assert [d.name for d in adder.devices()] == ["new"]
