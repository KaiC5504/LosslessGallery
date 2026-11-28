import hashlib
import hmac
import io
import ipaddress
import json
import os
import secrets
import subprocess
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path

import qrcode
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

CODE_LIFETIME_SECONDS = 10 * 60
CERT_LIFETIME_DAYS = 3650
PAYLOAD_VERSION = 1


def config_dir() -> Path:
    if sys.platform == "win32":
        base = Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData" / "Local")
        return base / "LosslessGallery" / "helper"
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "LosslessGallery" / "helper"
    base = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    return base / "lossless-gallery" / "helper"


def _write_atomic(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(f".{path.name}.tmp")
    temp.write_text(text, encoding="utf-8")
    os.replace(temp, path)


def _restrict_to_user(path: Path) -> None:
    if sys.platform != "win32":
        os.chmod(path, 0o600)
        return
    # The profile folder is already per-user; dropping inherited rights is the extra step, so a
    # failure here is not worth refusing to start for.
    user = os.environ.get("USERNAME")
    if user:
        subprocess.run(
            ["icacls", str(path), "/inheritance:r", "/grant:r", f"{user}:F"],
            capture_output=True, stdin=subprocess.DEVNULL, check=False,
        )


@dataclass(frozen=True)
class CertInfo:
    cert_path: Path
    key_path: Path
    fingerprint: str


def _fingerprint(cert: x509.Certificate) -> str:
    return hashlib.sha256(cert.public_bytes(serialization.Encoding.DER)).hexdigest()


def _still_usable(cert_path: Path, key_path: Path) -> CertInfo | None:
    try:
        cert = x509.load_pem_x509_certificate(cert_path.read_bytes())
        serialization.load_pem_private_key(key_path.read_bytes(), password=None)
    except (OSError, ValueError):
        return None
    if cert.not_valid_after_utc <= datetime.now(UTC) + timedelta(days=1):
        return None
    return CertInfo(cert_path, key_path, _fingerprint(cert))


def ensure_certificate(
    directory: Path, hostname: str, addresses: list[str], now: datetime | None = None
) -> CertInfo:
    """Load the helper's certificate, creating it on first run.

    An existing certificate is kept when the PC's address changes: the phone pins the
    fingerprint, not the address, and a new certificate would force every phone to pair again.
    """
    directory.mkdir(parents=True, exist_ok=True)
    cert_path, key_path = directory / "cert.pem", directory / "key.pem"
    existing = _still_usable(cert_path, key_path)
    if existing:
        return existing

    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, hostname)])
    start = now or datetime.now(UTC)
    names: list[x509.GeneralName] = [x509.DNSName(hostname)]
    names += [x509.IPAddress(ipaddress.ip_address(a)) for a in addresses]
    cert = (
        x509.CertificateBuilder()
        .subject_name(name)
        .issuer_name(name)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(start - timedelta(days=1))
        .not_valid_after(start + timedelta(days=CERT_LIFETIME_DAYS))
        .add_extension(x509.SubjectAlternativeName(names), critical=False)
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .sign(key, hashes.SHA256())
    )

    key_path.unlink(missing_ok=True)
    key_path.touch()
    _restrict_to_user(key_path)
    key_path.write_bytes(
        key.private_bytes(
            serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()
        )
    )
    cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    return CertInfo(cert_path, key_path, _fingerprint(cert))


def new_token() -> str:
    return secrets.token_hex(32)


def _sha256(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


@dataclass(frozen=True)
class Device:
    name: str
    created: str


class DeviceStore:
    """Paired phones in devices.json. Only a hash of each token is kept, so the file cannot be replayed."""

    def __init__(self, path: Path):
        self.path = path

    def _load(self) -> list[dict]:
        try:
            entries = json.loads(self.path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return []
        if not isinstance(entries, list):
            return []
        needed = {"name", "token_sha256", "created"}
        return [e for e in entries if isinstance(e, dict) and needed <= e.keys()]

    def _save(self, entries: list[dict]) -> None:
        _write_atomic(self.path, json.dumps(entries, indent=2))

    def devices(self) -> list[Device]:
        return [Device(e["name"], e["created"]) for e in self._load()]

    def add(self, name: str, token: str) -> None:
        entries = [e for e in self._load() if e["name"] != name]
        entries.append({
            "name": name,
            "token_sha256": _sha256(token),
            "created": datetime.now(UTC).isoformat(timespec="seconds"),
        })
        self._save(entries)

    def remove(self, name: str) -> bool:
        entries = self._load()
        kept = [e for e in entries if e["name"] != name]
        if len(kept) == len(entries):
            return False
        self._save(kept)
        return True

    def verify(self, token: str) -> str | None:
        """The device name for a valid token. Every entry is compared, so timing reveals nothing."""
        digest = _sha256(token)
        match = None
        for entry in self._load():
            if hmac.compare_digest(digest, entry["token_sha256"]):
                match = entry["name"]
        return match


class PairingCodes:
    """Single-use pairing codes in a small file shared by `serve` and `pair`; only hashes are stored."""

    def __init__(self, path: Path, clock: Callable[[], float] = time.time):
        self.path = path
        self.clock = clock

    def _load(self) -> dict[str, float]:
        try:
            stored = json.loads(self.path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return {}
        if not isinstance(stored, dict):
            return {}
        now = self.clock()
        return {h: t for h, t in stored.items() if isinstance(t, (int, float)) and t > now}

    def _save(self, codes: dict[str, float]) -> None:
        _write_atomic(self.path, json.dumps(codes))

    def issue(self) -> str:
        code = secrets.token_hex(16)
        codes = self._load()
        codes[_sha256(code)] = self.clock() + CODE_LIFETIME_SECONDS
        self._save(codes)
        return code

    def consume(self, code: str) -> bool:
        codes = self._load()
        digest = _sha256(code)
        hit = None
        for stored in codes:
            if hmac.compare_digest(digest, stored):
                hit = stored
        if hit is None:
            return False
        del codes[hit]
        self._save(codes)
        return True


def pairing_payload(host: str, port: int, fingerprint: str, code: str, name: str) -> str:
    return json.dumps(
        {"v": PAYLOAD_VERSION, "host": host, "port": port, "fp": fingerprint, "code": code, "name": name},
        separators=(",", ":"),
    )


def qr_text(payload: str) -> str:
    """Block-character QR for a dark terminal: the quiet zone and background are the light parts."""
    code = qrcode.QRCode(border=2, error_correction=qrcode.constants.ERROR_CORRECT_L)
    code.add_data(payload)
    out = io.StringIO()
    code.print_ascii(out=out, invert=True)
    return out.getvalue()
