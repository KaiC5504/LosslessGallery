import errno
import hashlib
import json
import os
import re
import threading
import uuid

import pytest

from lgallery_helper import backup
from lgallery_helper.backup import BackupFailed, BackupFolder

JOB_ID = "1234abcd-0000-4000-8000-000000000000"
STAMP = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ")


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


@pytest.fixture
def folder(tmp_path):
    (tmp_path / "backup").mkdir()
    return BackupFolder(tmp_path / "backup", "9.9.9")


@pytest.fixture
def source(tmp_path):
    path = tmp_path / "work" / "source.mov"
    path.parent.mkdir()
    path.write_bytes(b"original video bytes")
    return path


def store(folder, source, *, job_id=JOB_ID, filename="IMG_0001.MOV", capture_date="2024-07-15T12:00:00+00:00",
          albums=None, should_stop=lambda: None):
    data = source.read_bytes()
    return folder.store(
        source, sha256=sha(data), size=len(data), job_id=job_id, filename=filename, ext=".mov",
        capture_date=capture_date, albums=albums, should_stop=should_stop,
    )


def files_under(root):
    return sorted(p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file())


def test_the_original_is_stored_by_capture_month_with_a_note(folder, source):
    info = store(folder, source, albums=["Trip", "Family"])

    assert info.relative_path == "2024/2024-07/IMG_0001.MOV"
    stored = folder.root / "2024" / "2024-07" / "IMG_0001.MOV"
    assert stored.read_bytes() == source.read_bytes()
    note = json.loads((folder.root / "2024" / "2024-07" / "IMG_0001.MOV.json").read_text(encoding="utf-8"))
    assert note == {
        "sha256": sha(source.read_bytes()), "size": len(source.read_bytes()), "original_filename": "IMG_0001.MOV",
        "capture_date": "2024-07-15T12:00:00+00:00", "albums": ["Trip", "Family"],
        "backed_up_at": info.backed_up_at, "helper_version": "9.9.9",
    }
    assert STAMP.fullmatch(info.backed_up_at)
    assert info.sha256 == note["sha256"]
    assert files_under(folder.root) == ["2024/2024-07/IMG_0001.MOV", "2024/2024-07/IMG_0001.MOV.json"]


def test_no_capture_date_goes_to_undated(folder, source):
    assert store(folder, source, capture_date=None).relative_path == "undated/IMG_0001.MOV"


def test_the_status_form_has_the_wire_names(folder, source):
    info = store(folder, source)
    assert info.as_dict() == {"relative_path": info.relative_path, "sha256": info.sha256,
                              "backed_up_at": info.backed_up_at}


def test_a_same_name_with_different_content_gets_the_job_suffix_and_the_first_is_untouched(folder, source, tmp_path):
    first = store(folder, source)
    first_note = (folder.root / (first.relative_path + ".json")).read_bytes()
    other = tmp_path / "other.mov"
    other.write_bytes(b"a different video")

    second = store(folder, other, job_id="feedbeef-1111-4111-8111-111111111111")

    assert second.relative_path == "2024/2024-07/IMG_0001-feedbeef.MOV"
    assert (folder.root / first.relative_path).read_bytes() == source.read_bytes()
    assert (folder.root / (first.relative_path + ".json")).read_bytes() == first_note
    assert (folder.root / second.relative_path).read_bytes() == b"a different video"


def test_a_same_hash_is_reused_and_its_note_left_alone(folder, source):
    first = store(folder, source)
    note = folder.root / (first.relative_path + ".json")
    before = (note.read_bytes(), note.stat().st_mtime_ns)

    again = store(folder, source, job_id=str(uuid.uuid4()))

    assert again.relative_path == first.relative_path
    assert (note.read_bytes(), note.stat().st_mtime_ns) == before
    assert len(files_under(folder.root)) == 2


def test_a_reused_file_without_a_note_gets_one(folder, source):
    target = folder.root / "2024" / "2024-07"
    target.mkdir(parents=True)
    (target / "IMG_0001.MOV").write_bytes(source.read_bytes())

    info = store(folder, source)

    assert info.relative_path == "2024/2024-07/IMG_0001.MOV"
    assert json.loads((target / "IMG_0001.MOV.json").read_text(encoding="utf-8"))["sha256"] == info.sha256


def test_a_foreign_note_with_no_video_is_never_overwritten(folder, source):
    target = folder.root / "2024" / "2024-07"
    target.mkdir(parents=True)
    (target / "IMG_0001.MOV.json").write_text("someone else's")

    info = store(folder, source)

    assert info.relative_path == "2024/2024-07/IMG_0001-1234abcd.MOV"
    assert (target / "IMG_0001.MOV.json").read_text() == "someone else's"
    assert not (target / "IMG_0001.MOV").exists()


def test_a_missing_backup_folder_is_not_recreated(tmp_path, source):
    with pytest.raises(BackupFailed, match="missing"):
        store(BackupFolder(tmp_path / "unplugged", "1"), source)
    assert not (tmp_path / "unplugged").exists()


def test_a_same_name_file_that_cannot_be_read_is_skipped_not_touched(folder, source, monkeypatch):
    target = folder.root / "2024" / "2024-07"
    target.mkdir(parents=True)
    locked = target / "IMG_0001.MOV"
    locked.write_bytes(b"x" * len(source.read_bytes()))
    real = backup._hash

    def refuse_locked(path, should_stop=backup._never):
        if path == locked:
            raise PermissionError(13, "in use")
        return real(path, should_stop)

    monkeypatch.setattr(backup, "_hash", refuse_locked)
    assert store(folder, source).relative_path == "2024/2024-07/IMG_0001-1234abcd.MOV"
    assert locked.read_bytes() == b"x" * len(source.read_bytes())


def test_a_folder_with_the_name_is_skipped(folder, source):
    (folder.root / "2024" / "2024-07" / "IMG_0001.MOV").mkdir(parents=True)
    assert store(folder, source).relative_path == "2024/2024-07/IMG_0001-1234abcd.MOV"


def test_when_the_suffixed_name_is_taken_too_a_counter_follows(folder, source, tmp_path):
    target = folder.root / "2024" / "2024-07"
    target.mkdir(parents=True)
    (target / "IMG_0001.MOV").write_bytes(b"one")
    (target / "IMG_0001-1234abcd.MOV").write_bytes(b"two")

    info = store(folder, source)

    assert info.relative_path == "2024/2024-07/IMG_0001-1234abcd-2.MOV"
    assert (target / "IMG_0001.MOV").read_bytes() == b"one"
    assert (target / "IMG_0001-1234abcd.MOV").read_bytes() == b"two"


def test_a_full_drive_fails_before_writing(folder, source, monkeypatch):
    monkeypatch.setattr(backup, "free_bytes", lambda path: 5)
    with pytest.raises(BackupFailed, match="full"):
        store(folder, source)
    assert files_under(folder.root) == []


def test_a_folder_the_helper_may_not_write_fails(folder, source, monkeypatch):
    def refuse(path):
        raise PermissionError(errno.EACCES, "Access is denied", str(path))

    monkeypatch.setattr(backup, "_create", refuse)
    with pytest.raises(BackupFailed, match="may not write"):
        store(folder, source)
    assert files_under(folder.root) == []


def test_running_out_of_space_mid_copy_leaves_nothing_behind(folder, source, monkeypatch):
    real = backup._create

    class Full:
        def __init__(self, handle):
            self.handle = handle

        def __enter__(self):
            return self

        def __exit__(self, *exc):
            self.handle.close()

        def write(self, block):
            self.handle.write(block[:3])
            raise OSError(errno.ENOSPC, "No space left on device")

    monkeypatch.setattr(backup, "_create", lambda path: Full(real(path)))
    with pytest.raises(BackupFailed, match="full"):
        store(folder, source)
    assert files_under(folder.root) == []


def test_a_stored_copy_that_does_not_hash_to_the_upload_is_refused_and_removed(folder, source, monkeypatch):
    monkeypatch.setattr(backup, "_hash", lambda path, should_stop=None: "0" * 64)
    with pytest.raises(BackupFailed, match="does not match"):
        store(folder, source)
    assert files_under(folder.root) == []


def test_a_source_that_is_not_the_declared_video_is_refused(folder, source):
    with pytest.raises(BackupFailed, match="does not match"):
        folder.store(source, sha256="0" * 64, size=len(source.read_bytes()), job_id=JOB_ID, filename="a.mov",
                     ext=".mov", capture_date=None, albums=None)
    assert files_under(folder.root) == []


def test_mid_copy_only_a_partial_name_exists(folder, source, monkeypatch):
    real = backup._create
    writing, release = threading.Event(), threading.Event()
    seen = []

    class Slow:
        def __init__(self, handle):
            self.handle = handle

        def __enter__(self):
            return self

        def __exit__(self, *exc):
            self.handle.close()

        def write(self, block):
            self.handle.write(block)
            writing.set()
            assert release.wait(5)

        def flush(self):
            self.handle.flush()

        def fileno(self):
            return self.handle.fileno()

    monkeypatch.setattr(backup, "_create", lambda path: Slow(real(path)))
    worker = threading.Thread(target=lambda: seen.append(store(folder, source)))
    worker.start()
    assert writing.wait(5)
    names = files_under(folder.root)
    release.set()
    worker.join(5)

    assert len(names) == 1 and re.fullmatch(r"2024/2024-07/\.lgallery-partial-[0-9a-f]{32}\.tmp", names[0])
    assert seen[0].relative_path == "2024/2024-07/IMG_0001.MOV"
    assert files_under(folder.root) == ["2024/2024-07/IMG_0001.MOV", "2024/2024-07/IMG_0001.MOV.json"]


def test_a_cancel_mid_copy_removes_the_partial_and_raises(folder, source):
    class Stop(Exception):
        pass

    calls = []

    def stop_on_second_check():
        calls.append(1)
        if len(calls) >= 2:
            raise Stop

    with pytest.raises(Stop):
        store(folder, source, should_stop=stop_on_second_check)
    assert files_under(folder.root) == []


def test_partials_left_by_a_crash_are_swept_but_nothing_else(folder, source):
    target = folder.root / "2024" / "2024-07"
    target.mkdir(parents=True)
    stale = target / f".lgallery-partial-{uuid.uuid4().hex}.tmp"
    stale.write_bytes(b"half")
    keep = [target / ".lgallery-partial-notours.tmp", target / "holiday.mov", target / "x.lgallery-partial-0.tmp"]
    for path in keep:
        path.write_bytes(b"keep")

    store(folder, source)

    assert not stale.exists()
    assert all(p.read_bytes() == b"keep" for p in keep)


@pytest.mark.parametrize(("filename", "expected"), [
    ("IMG_0001.MOV", "IMG_0001.MOV"),
    ("clip.mov", "clip.mov"),
    ("../../escape.mov", "escape.mov"),
    ("..\\..\\windows\\evil.mov", "evil.mov"),
    ("C:\\Users\\x\\clip.mov", "clip.mov"),
    ("a<b>c:d\"e|f?g*h.mov", "a_b_c_d_e_f_g_h.mov"),
    ("tab\there.mov", "tab_here.mov"),
    ("CON.mov", "_CON.mov"),
    ("con.mov", "_con.mov"),
    ("NUL.tar.mov", "_NUL.tar.mov"),
    ("COM1 .mov", "_COM1.mov"),
    ("LPT9.mov", "_LPT9.mov"),
    ("CONSOLE.mov", "CONSOLE.mov"),
    ("trailing. .mov", "trailing.mov"),
    ("...mov", "video.mov"),
    (".mov", "video.mov"),
    ("  .hidden.mov", "hidden.mov"),
    ("odd\ud800.mov", "odd_.mov"),
    (None, "video.mov"),
])
def test_untrusted_file_names_become_one_safe_leaf(filename, expected):
    assert backup.safe_leaf(filename, ".mov") == expected


def test_the_extension_comes_from_the_job_when_the_name_has_another():
    assert backup.safe_leaf("clip.exe", ".mp4") == "clip.exe.mp4"


def test_a_long_name_is_cut_to_a_bounded_length_on_a_character_boundary():
    leaf = backup.safe_leaf("é" * 400 + ".mov", ".mov")
    assert leaf.endswith(".mov")
    assert len(leaf.encode()) <= backup.MAX_STEM_BYTES + 4
    assert set(leaf[:-4]) == {"é"}


def test_a_name_from_a_mac_is_normalised():
    assert backup.safe_leaf("Cafe\u0301.mov", ".mov") == "Caf\u00e9.mov"


@pytest.mark.parametrize(("raw", "folder"), [
    (None, "undated"),
    ("2024-07-15T12:00:00Z", "2024/2024-07"),
    ("2024-07-15T12:00:00.123Z", "2024/2024-07"),
    ("2024-07-15", "2024/2024-07"),
    ("1969-06-15T12:00:00Z", "1969/1969-06"),
])
def test_capture_dates_pick_the_folder(raw, folder):
    assert backup.dated_folder(backup.parse_capture_date(raw)).as_posix() == folder


@pytest.mark.parametrize("raw", [5, "", "yesterday", "2024-13-01", "0099-01-01", "2024-07-15T12:00:00Z" + " " * 60,
                                 ["2024"], True])
def test_bad_capture_dates_are_refused(raw):
    with pytest.raises(ValueError):
        backup.parse_capture_date(raw)


def test_albums_are_checked():
    assert backup.parse_albums(None) is None
    assert backup.parse_albums([]) == []
    assert backup.parse_albums(["Trip", "Été 2024"]) == ["Trip", "Été 2024"]
    for bad in ["Trip", [1], [None], ["x" * (backup.MAX_ALBUM_CHARS + 1)], ["x"] * (backup.MAX_ALBUMS + 1),
                ["bad\ud800"], {"a": 1}]:
        with pytest.raises(ValueError):
            backup.parse_albums(bad)


def test_verify_finds_changed_and_missing_files_and_ignores_other_json(folder, source, tmp_path):
    good = store(folder, source)
    other = tmp_path / "other.mov"
    other.write_bytes(b"second")
    changed = store(folder, other, capture_date="2023-01-10T08:00:00Z")
    third = tmp_path / "third.mov"
    third.write_bytes(b"third")
    gone = store(folder, third, capture_date=None, filename="gone.mov")
    (folder.root / "notes.json").write_text('{"hello": 1}')
    (folder.root / "broken.json").write_text("{ nope")

    (folder.root / changed.relative_path).write_bytes(b"secoNd")
    (folder.root / gone.relative_path).unlink()

    report = backup.verify(folder.root)
    assert report.checked == 2
    assert report.mismatched == [changed.relative_path]
    assert report.missing == [gone.relative_path]
    assert (folder.root / good.relative_path).exists()


def test_verify_of_an_intact_folder_is_clean(folder, source):
    store(folder, source)
    report = backup.verify(folder.root)
    assert (report.checked, report.mismatched, report.missing) == (1, [], [])


def test_verify_reads_without_changing_anything(folder, source):
    store(folder, source)
    before = {p: (p.read_bytes(), p.stat().st_mtime_ns) for p in folder.root.rglob("*") if p.is_file()}
    backup.verify(folder.root)
    assert {p: (p.read_bytes(), p.stat().st_mtime_ns) for p in folder.root.rglob("*") if p.is_file()} == before


def test_check_usable_accepts_a_writable_folder_and_leaves_no_trace(tmp_path):
    root = tmp_path / "b"
    root.mkdir()
    backup.check_usable(root)
    assert list(root.iterdir()) == []


def test_check_usable_refuses_a_missing_folder(tmp_path):
    with pytest.raises(backup.HelperError, match="not there"):
        backup.check_usable(tmp_path / "nope")


def test_check_usable_refuses_an_unwritable_folder(tmp_path, monkeypatch):
    def refuse(path):
        raise PermissionError(errno.EACCES, "Access is denied")

    monkeypatch.setattr(backup, "_create", refuse)
    with pytest.raises(backup.HelperError, match="cannot write"):
        backup.check_usable(tmp_path)


@pytest.mark.skipif(os.name == "nt", reason="POSIX only: Windows ignores the read-only bit on folders")
def test_a_read_only_folder_fails_for_real(tmp_path, source):
    root = tmp_path / "ro"
    (root / "2024" / "2024-07").mkdir(parents=True)
    os.chmod(root / "2024" / "2024-07", 0o500)
    try:
        with pytest.raises(BackupFailed):
            store(BackupFolder(root, "1"), source)
    finally:
        os.chmod(root / "2024" / "2024-07", 0o700)
