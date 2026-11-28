"""Copies of uploaded originals, kept in a folder the owner chose.

A copy here may be the only one left once the phone deletes the original, so nothing in this
module ever deletes or rewrites a file in the backup folder, except a partial file of its own.
"""

import ctypes
import errno
import hashlib
import json
import logging
import os
import re
import shutil
import stat
import sys
import threading
import unicodedata
import uuid
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path, PurePosixPath

from .ffmpeg import HelperError

log = logging.getLogger("lgallery_helper.backup")

VIDEO_EXTENSIONS = (".mov", ".mp4", ".m4v")
CHUNK = 1024 * 1024
MAX_STEM_BYTES = 150
MAX_FILENAME_CHARS = 1024
MAX_DATE_CHARS = 64
MAX_ALBUMS = 1000
MAX_ALBUM_CHARS = 1024
MAX_NAME_ATTEMPTS = 100
YEARS = range(1900, 3000)

PARTIAL = re.compile(r"\.lgallery-partial-[0-9a-f]{32}\.tmp")
_FORBIDDEN = re.compile(r'[<>:"/\\|?*\x00-\x1f\x7f\ud800-\udfff]')
_RESERVED = {
    "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$",
    *(f"{port}{n}" for port in ("COM", "LPT") for n in "123456789¹²³"),
}

FAILED_PREFIX = "The original could not be backed up on this PC"
FULL = f"{FAILED_PREFIX}: the backup drive is full."
NOT_ALLOWED = f"{FAILED_PREFIX}: the helper may not write to the backup folder."
MISSING = f"{FAILED_PREFIX}: the backup folder is missing. Is its drive connected?"
MISMATCH = f"{FAILED_PREFIX}: the stored copy does not match the video that was sent."
NAMES_TAKEN = f"{FAILED_PREFIX}: every name for it in the backup folder is taken."
NO_SAFE_RENAME = (
    f"{FAILED_PREFIX}: the backup drive cannot add a file without risking replacing another. "
    "Use a drive formatted as NTFS, APFS or ext4."
)
UNKNOWN = f"{FAILED_PREFIX}."


class BackupFailed(Exception):
    def __init__(self, message: str):
        super().__init__(message)
        self.message = message


@dataclass(frozen=True)
class BackupInfo:
    relative_path: str
    sha256: str
    backed_up_at: str

    def as_dict(self) -> dict:
        return {"relative_path": self.relative_path, "sha256": self.sha256, "backed_up_at": self.backed_up_at}


@dataclass
class VerifyReport:
    checked: int = 0
    mismatched: list[str] = field(default_factory=list)
    missing: list[str] = field(default_factory=list)
    unnoted: list[str] = field(default_factory=list)
    bad_notes: list[str] = field(default_factory=list)
    unlistable: list[str] = field(default_factory=list)


def free_bytes(path: Path) -> int:
    return shutil.disk_usage(path).free


def _create(path: Path):
    return open(path, "xb")


def _never() -> None:
    pass


def _hash(path: Path, should_stop: Callable[[], None] = _never) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            should_stop()
            block = handle.read(CHUNK)
            if not block:
                return digest.hexdigest()
            digest.update(block)


def _now_stamp() -> str:
    # Whole seconds and a Z: what Swift's plain .iso8601 date strategy reads.
    return datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _without_surrogates(text: str) -> str:
    return re.sub(r"[\ud800-\udfff]", "�", text)


def parse_capture_date(raw: object) -> str | None:
    """The phone's capture date in a normal ISO 8601 form, or None when there is no usable one.

    ValueError only for a value that is not text at all: a corrupt date must not stop a conversion.
    """
    if raw is None:
        return None
    if not isinstance(raw, str):
        raise ValueError("not text")
    if len(raw) > MAX_DATE_CHARS:
        return None
    try:
        moment = datetime.fromisoformat(raw)
    except ValueError:
        return None
    return moment.isoformat() if moment.year in YEARS else None


def parse_albums(raw: object) -> list[str] | None:
    """Album titles, trimmed to bounded sizes; ValueError only for the wrong JSON types."""
    if raw is None:
        return None
    if not isinstance(raw, list) or not all(isinstance(title, str) for title in raw):
        raise ValueError("not a list of album titles")
    return [_without_surrogates(title)[:MAX_ALBUM_CHARS] for title in raw[:MAX_ALBUMS]]


def dated_folder(capture_date: str | None) -> PurePosixPath:
    if not capture_date:
        return PurePosixPath("undated")
    moment = datetime.fromisoformat(capture_date)
    if moment.tzinfo is not None:
        try:
            # The month the owner saw on the phone, which shares this PC's time zone.
            moment = moment.astimezone()
        except (OverflowError, OSError, ValueError):
            pass  # Windows cannot localise dates before 1970.
    return PurePosixPath(f"{moment.year:04d}", f"{moment.year:04d}-{moment.month:02d}")


def _cut(text: str, max_bytes: int) -> str:
    return text.encode("utf-8")[:max_bytes].decode("utf-8", "ignore")


def safe_leaf(filename: str | None, ext: str) -> str:
    """One file name, safe on Windows and elsewhere, made from whatever name the phone sent."""
    leaf = (filename or "").replace("\\", "/").rsplit("/", 1)[-1]
    leaf = unicodedata.normalize("NFC", _without_surrogates(leaf).replace("�", "_"))
    if leaf.lower().endswith(ext):
        stem, suffix = leaf[: -len(ext)], leaf[-len(ext):]
    else:
        stem, suffix = leaf, ext
    stem = _FORBIDDEN.sub("_", stem).strip(" .")
    stem = _cut(stem, MAX_STEM_BYTES).rstrip(" .") or "video"
    # Windows reserves these names whatever follows the first dot.
    if stem.split(".", 1)[0].rstrip(" ").upper() in _RESERVED:
        stem = "_" + stem
    return stem + suffix


def _candidates(leaf: str, job_id: str):
    stem, ext = os.path.splitext(leaf)
    yield leaf
    tag = job_id.replace("-", "")[:8]
    yield f"{stem}-{tag}{ext}"
    for n in range(2, MAX_NAME_ATTEMPTS):
        yield f"{stem}-{tag}-{n}{ext}"


def _partial(folder: Path) -> Path:
    return folder / f".lgallery-partial-{uuid.uuid4().hex}.tmp"


def _remove_quietly(path: Path) -> None:
    try:
        path.unlink(missing_ok=True)
    except OSError:
        log.warning("could not remove the partial backup file %s", path)


ExclusiveRename = Callable[[Path, Path], None]


def _native_exclusive_rename() -> ExclusiveRename | None:
    """The kernel's rename that refuses an existing target, where ctypes can reach one."""
    try:
        libc = ctypes.CDLL(None, use_errno=True)
    except OSError:
        return None
    if sys.platform.startswith("linux"):
        call = getattr(libc, "renameat2", None)
        if call is None:
            return None
        call.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        at_fdcwd, rename_noreplace = -100, 1

        def invoke(src: bytes, dst: bytes) -> int:
            return call(at_fdcwd, src, at_fdcwd, dst, rename_noreplace)
    elif sys.platform == "darwin":
        call = getattr(libc, "renamex_np", None)
        if call is None:
            return None
        call.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        rename_excl = 0x4

        def invoke(src: bytes, dst: bytes) -> int:
            return call(src, dst, rename_excl)
    else:
        return None
    call.restype = ctypes.c_int

    def rename(src: Path, dst: Path) -> None:
        if invoke(os.fsencode(src), os.fsencode(dst)) != 0:
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code), str(dst))

    return rename


_UNSUPPORTED = {errno.EINVAL, errno.ENOSYS, getattr(errno, "ENOTSUP", errno.EINVAL),
                getattr(errno, "EOPNOTSUPP", errno.EINVAL)}


def _posix_rename_no_replace(src: Path, dst: Path, exclusive: ExclusiveRename | None) -> None:
    try:
        os.link(src, dst)
    except FileExistsError:
        raise
    except OSError:
        # exFAT and FAT have no hard links. A plain rename would replace dst on POSIX, so it is never used.
        if exclusive is None:
            raise BackupFailed(NO_SAFE_RENAME) from None
        try:
            exclusive(src, dst)
        except FileExistsError:
            raise
        except OSError as exc:
            if exc.errno in _UNSUPPORTED:
                raise BackupFailed(NO_SAFE_RENAME) from exc
            raise
        return
    os.unlink(src)


if sys.platform == "win32":
    def _rename_no_replace(src: Path, dst: Path) -> None:
        os.rename(src, dst)  # Windows refuses when dst exists.

    def _fsync_dir(folder: Path) -> None:
        pass
else:
    _EXCLUSIVE_RENAME = _native_exclusive_rename()

    def _rename_no_replace(src: Path, dst: Path) -> None:
        _posix_rename_no_replace(src, dst, _EXCLUSIVE_RENAME)

    def _fsync_dir(folder: Path) -> None:
        fd = os.open(folder, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


def _reason(exc: OSError) -> str:
    full = {errno.ENOSPC, getattr(errno, "EDQUOT", errno.ENOSPC)}
    if exc.errno in full or getattr(exc, "winerror", None) in (39, 112):
        return FULL
    if isinstance(exc, PermissionError) or exc.errno == errno.EROFS:
        return NOT_ALLOWED
    if isinstance(exc, FileNotFoundError):
        return MISSING
    return UNKNOWN


_FREE, _SAME, _OTHER = "free", "same", "other"


class BackupFolder:
    def __init__(self, root: Path, helper_version: str):
        self.root = Path(root)
        self.helper_version = helper_version
        self._writers = 0
        self._writers_lock = threading.Lock()
        # Per job id, the file its backup in progress has written its bytes to.
        self._copies: dict[str, Path] = {}

    def free_bytes(self) -> int:
        return free_bytes(self.root)

    def written(self, job_id: str) -> int:
        """Bytes the backup of `job_id`, while it runs, has already put in the backup folder."""
        with self._writers_lock:
            path = self._copies.get(job_id)
        try:
            return path.stat().st_size if path else 0
        except OSError:
            return 0

    def _track(self, job_id: str, path: Path) -> None:
        with self._writers_lock:
            self._copies[job_id] = path

    def store(
        self, source: Path, *, sha256: str, size: int, job_id: str, filename: str | None, ext: str,
        capture_date: str | None, albums: list[str] | None, should_stop: Callable[[], None] = _never,
    ) -> BackupInfo:
        """Copy `source` in, or find an identical copy already there, and return where it is.

        Raises BackupFailed; whatever `should_stop` raises passes through, with no partial left.
        """
        relative_dir = dated_folder(capture_date)
        folder = self.root.joinpath(*relative_dir.parts)
        note = {
            "sha256": sha256, "size": size,
            "original_filename": _without_surrogates(filename)[-MAX_FILENAME_CHARS:] if filename else None,
            "capture_date": capture_date, "albums": albums,
        }
        try:
            if not self.root.is_dir():
                raise BackupFailed(MISSING)
            folder.mkdir(parents=True, exist_ok=True)
            with self._writers_lock:
                if not self._writers:
                    self._sweep_partials(folder)
                self._writers += 1
            try:
                name = self._place(source, folder, safe_leaf(filename, ext), job_id, note, should_stop)
            finally:
                with self._writers_lock:
                    self._writers -= 1
                    self._copies.pop(job_id, None)
        except OSError as exc:
            log.warning("backing up job %s failed: %s", job_id, exc)
            raise BackupFailed(_reason(exc)) from exc
        return BackupInfo((relative_dir / name).as_posix(), sha256, note["backed_up_at"])

    @staticmethod
    def _sweep_partials(folder: Path) -> None:
        # Only called while no other backup is being written, so any partial here is left over from a crash.
        with os.scandir(folder) as entries:
            for entry in entries:
                if PARTIAL.fullmatch(entry.name) and entry.is_file(follow_symlinks=False):
                    _remove_quietly(Path(entry.path))

    def _place(self, source, folder, leaf, job_id, note, should_stop) -> str:
        sha256, size = note["sha256"], note["size"]
        copied = None
        try:
            for name in _candidates(leaf, job_id):
                video, note_path = folder / name, folder / f"{name}.json"
                found = _compare(video, sha256, size, should_stop)
                if found == _OTHER:
                    continue
                if found == _FREE:
                    if os.path.lexists(note_path):
                        continue
                    if copied is None:
                        temp = _partial(folder)
                        self._track(job_id, temp)
                        copied = _copy_checked(source, temp, sha256, size, should_stop)
                    try:
                        _rename_no_replace(copied, video)
                    except FileExistsError:
                        if _compare(video, sha256, size, should_stop) != _SAME:
                            continue
                    else:
                        copied = None
                        self._track(job_id, video)
                        _fsync_dir(folder)
                note["backed_up_at"] = _now_stamp()
                if not os.path.lexists(note_path):
                    self._write_note(note_path, note)
                return name
            raise BackupFailed(NAMES_TAKEN)
        finally:
            if copied is not None:
                _remove_quietly(copied)

    def _write_note(self, path: Path, note: dict) -> None:
        temp = _partial(path.parent)
        body = {**note, "helper_version": self.helper_version}
        try:
            with _create(temp) as out:
                out.write(json.dumps(body, indent=2, ensure_ascii=False).encode("utf-8"))
                out.flush()
                os.fsync(out.fileno())
            try:
                _rename_no_replace(temp, path)
            except FileExistsError:
                pass  # Someone else's note arrived first; theirs stays.
            _fsync_dir(path.parent)
        finally:
            if temp.exists():
                _remove_quietly(temp)


def _compare(video: Path, sha256: str, size: int, should_stop) -> str:
    try:
        info = os.lstat(video)
    except FileNotFoundError:
        return _FREE
    if not stat.S_ISREG(info.st_mode) or info.st_size != size:
        return _OTHER
    try:
        return _SAME if _hash(video, should_stop) == sha256 else _OTHER
    except OSError:
        return _OTHER  # Held open by another program, say: not provably ours, so leave it be.


def _copy_checked(source: Path, temp: Path, sha256: str, size: int, should_stop) -> Path:
    """A flushed copy at the partial name `temp` whose bytes were read back and hash to `sha256`."""
    if free_bytes(temp.parent) < size:
        raise BackupFailed(FULL)
    try:
        with open(source, "rb") as src, _create(temp) as out:
            while True:
                should_stop()
                block = src.read(CHUNK)
                if not block:
                    break
                out.write(block)
            out.flush()
            os.fsync(out.fileno())
        if temp.stat().st_size != size or _hash(temp, should_stop) != sha256:
            raise BackupFailed(MISMATCH)
    except BaseException:
        _remove_quietly(temp)
        raise
    return temp


def check_usable(root: Path) -> None:
    """Refuse a backup folder that is missing or cannot take a file, before any job relies on it."""
    if not root.is_dir():
        raise HelperError(
            f"The backup folder {root} is not there. Connect its drive, choose another with --backup-dir, "
            "or start with --no-backup to stop keeping originals."
        )
    probe = _partial(root)
    try:
        with _create(probe):
            pass
        probe.unlink()
    except OSError as exc:
        raise HelperError(f"The helper cannot write to the backup folder {root}: {exc.strerror or exc}") from exc
    finally:
        # A probe that could not be removed (antivirus holding it, say) is swept at the next start.
        if probe.exists():
            _remove_quietly(probe)


def _is_link(path: str) -> bool:
    # Junctions are not symlinks to os.walk, and one pointing back up would loop forever.
    return os.path.islink(path) or os.path.isjunction(path)


def _walk(root: Path, on_error=None):
    for current, folders, names in os.walk(root, onerror=on_error):
        folders[:] = sorted(f for f in folders if not _is_link(os.path.join(current, f)))
        yield Path(current), sorted(names)


def sweep_partials(root: Path) -> int:
    """Remove this helper's own partial files left anywhere in the backup folder by a crash."""
    removed = 0
    for current, names in _walk(root):
        for name in names:
            path = current / name
            if PARTIAL.fullmatch(name) and not _is_link(str(path)) and path.is_file():
                _remove_quietly(path)
                removed += not path.exists()
    return removed


def _read_note(path: Path) -> dict | None:
    try:
        note = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(note, dict):
        return None
    digest, size = note.get("sha256"), note.get("size")
    if not (isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest)):
        return None
    if type(size) is not int or not isinstance(note.get("backed_up_at"), str) or "helper_version" not in note:
        return None
    return note


def _is_video(name: str) -> bool:
    return os.path.splitext(name)[1].lower() in VIDEO_EXTENSIONS


def verify(root: Path) -> VerifyReport:
    """Re-hash every backed-up file against its note. Reads only."""
    report = VerifyReport()

    def folder_failed(exc: OSError) -> None:
        where = Path(exc.filename) if exc.filename else root
        try:
            report.unlistable.append(where.relative_to(root).as_posix())
        except ValueError:
            report.unlistable.append(str(where))

    for current, names in _walk(root, folder_failed):
        for name in names:
            note_path = current / f"{name}.json"
            if _is_video(name) and not note_path.exists():
                report.unnoted.append((current / name).relative_to(root).as_posix())
            if not name.endswith(".json"):
                continue
            note = _read_note(current / name)
            if note is None:
                if _is_video(name[: -len(".json")]):
                    report.bad_notes.append((current / name).relative_to(root).as_posix())
                continue
            video = current / name[: -len(".json")]
            relative = video.relative_to(root).as_posix()
            if not video.is_file():
                report.missing.append(relative)
                continue
            report.checked += 1
            try:
                intact = video.stat().st_size == note["size"] and _hash(video) == note["sha256"]
            except OSError:
                intact = False
            if not intact:
                report.mismatched.append(relative)
    return report
