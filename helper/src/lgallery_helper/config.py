import json
from dataclasses import dataclass
from pathlib import Path

from .ffmpeg import HelperError
from .pairing import _locked, _write_atomic

CONFIG_FILE = "config.json"


@dataclass(frozen=True)
class HelperConfig:
    backup_dir: Path | None = None


def _read(path: Path) -> dict:
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return {}
    except OSError as exc:
        raise HelperError(f"Could not read {path}: {exc.strerror or exc}") from exc
    try:
        raw = json.loads(text)
    except ValueError:
        raw = None
    if not isinstance(raw, dict):
        raise HelperError(f"{path} is not a settings file the helper can read. Delete it, or start with --backup-dir.")
    return raw


def load(config_dir: Path) -> HelperConfig:
    """The saved settings. A broken file is an error rather than "no backup", so originals are never quietly dropped."""
    path = config_dir / CONFIG_FILE
    folder = _read(path).get("backup_dir")
    if folder is None:
        return HelperConfig()
    if not isinstance(folder, str) or not folder:
        raise HelperError(f"The backup folder in {path} is not a folder. Start with --backup-dir to set it again.")
    return HelperConfig(backup_dir=Path(folder))


def set_backup_dir(config_dir: Path, folder: Path | None) -> None:
    path = config_dir / CONFIG_FILE
    with _locked(path):
        try:
            raw = _read(path)
        except HelperError:
            raw = {}
        raw["backup_dir"] = str(folder) if folder else None
        _write_atomic(path, json.dumps(raw, indent=2))
