import hashlib
import itertools
import json
import logging
import os
import queue
import shutil
import threading
import time
import uuid
from collections.abc import Callable
from dataclasses import asdict, dataclass, field, fields
from pathlib import Path

from .backup import UNKNOWN as BACKUP_ERROR
from .backup import VIDEO_EXTENSIONS, BackupFailed, BackupFolder
from .encode import DEBUG_PRESET, EncodeReport, UnsupportedInput
from .ffmpeg import SOFTWARE_ENCODER, HelperError

log = logging.getLogger("lgallery_helper.jobs")

ALLOWED_EXTENSIONS = VIDEO_EXTENSIONS
PRESETS = ("balanced", "smaller")
MAX_AGE_SECONDS = 7 * 24 * 3600
SPACE_RESERVE = 1024**3
HASH_CHUNK = 1024 * 1024
JOB_THREADS = 2
BACKUP_SLOT, GPU_SLOT, CPU_SLOT = "backup", "gpu", "cpu"
# Only a safety net: a stop or a delete wakes a waiting job at once.
SLOT_POLL_SECONDS = 0.25

RECEIVING, QUEUED, ENCODING, SCORING, DONE, FAILED = (
    "receiving", "queued", "encoding", "scoring", "done", "failed"
)
_UNFINISHED = (QUEUED, ENCODING, SCORING)
RESTART_ERROR = "The helper restarted during this job."
RESULT_GONE_ERROR = "The converted video is no longer on this PC."
UNEXPECTED_ERROR = "The helper hit an unexpected problem while converting this video."
UNSUPPORTED_PREFIX = "unsupported: "

RESTARTED, RESULT_GONE, BACKUP_FAILED, UNSUPPORTED, ENCODE_FAILED = (
    "restarted", "result_gone", "backup_failed", "unsupported", "encode_failed"
)


def _code_for_old_failure(error: str | None) -> str:
    """Failures saved before error codes existed only have their sentence."""
    if error == RESTART_ERROR:
        return RESTARTED
    if error == RESULT_GONE_ERROR:
        return RESULT_GONE
    if (error or "").startswith(UNSUPPORTED_PREFIX):
        return UNSUPPORTED
    return ENCODE_FAILED


def _seconds(value: float | None) -> float | None:
    return None if value is None else round(value, 1)


def accepted_presets(allow_debug: bool) -> tuple[str, ...]:
    return (*PRESETS, DEBUG_PRESET) if allow_debug else PRESETS


def free_bytes(path: Path) -> int:
    return shutil.disk_usage(path).free


def sha256_of_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while block := handle.read(HASH_CHUNK):
            digest.update(block)
    return digest.hexdigest()


def _bytes_written(job: "Job") -> int:
    skip = {"state.json", "state.json.tmp"}
    total = 0
    for current, _, names in os.walk(job.dir):
        # A backed-up job's work copy is on its way out (or could not be removed); its room is not the result's.
        left_out = skip | {job.source_path.name} if job.backup is not None and current == str(job.dir) else skip
        for name in names:
            if name not in left_out:
                try:
                    total += os.stat(os.path.join(current, name)).st_size
                except OSError:
                    pass  # gone between listing and asking
    return total


def parse_job_id(text: object) -> str | None:
    """The canonical lowercase form of a hyphenated UUID, or None for anything else.

    Job ids become folder names, so nothing but a UUID may get past here.
    """
    if not isinstance(text, str) or len(text) != 36:
        return None
    try:
        parsed = uuid.UUID(text)
    except ValueError:
        return None
    canonical = str(parsed)
    return canonical if canonical == text.lower() else None


@dataclass
class Job:
    id: str
    ext: str
    size: int
    preset: str
    dir: Path
    state: str = RECEIVING
    received: int = 0
    progress: float = 0.0
    source_sha256: str | None = None
    result_size: int | None = None
    result_sha256: str | None = None
    encoder: str | None = None
    quality: int | None = None
    met_target: bool | None = None
    vmaf_mean: float | None = None
    vmaf_p1: float | None = None
    error: str | None = None
    error_code: str | None = None
    original_filename: str | None = None
    capture_date: str | None = None
    albums: list[str] | None = None
    backup: dict | None = None
    timings: dict | None = None
    # Set the moment the phone deletes the job; from then on nothing may write its state again.
    deleted: bool = field(default=False, repr=False)

    @property
    def source_path(self) -> Path:
        return self.dir / f"source{self.ext}"

    @property
    def result_path(self) -> Path:
        return self.dir / "result.mp4"

    @property
    def state_path(self) -> Path:
        return self.dir / "state.json"

    def status(self) -> dict:
        return {
            "state": self.state, "received": self.received, "progress": self.progress,
            "result_size": self.result_size, "result_sha256": self.result_sha256,
            "encoder": self.encoder, "quality": self.quality, "met_target": self.met_target,
            "vmaf_mean": self.vmaf_mean, "vmaf_p1": self.vmaf_p1, "error": self.error,
            "backup": self.backup, "error_code": self.error_code, "timings": self.timings_status(),
        }

    def timings_status(self) -> dict:
        timings = self.timings if isinstance(self.timings, dict) else {}
        return {
            "backup_s": timings.get("backup_s"), "probe_s": timings.get("probe_s"),
            "encode_s": list(timings.get("encode_s") or []), "score_s": list(timings.get("score_s") or []),
        }


class JobStore:
    """Jobs in memory, mirrored to `<work>/<job_id>/state.json` so a restart can pick them up."""

    def __init__(self, work_dir: Path, now: Callable[[], float] = time.time):
        self.work_dir = work_dir
        self._now = now
        self._jobs: dict[str, Job] = {}
        self._lock = threading.RLock()

    def free_bytes(self) -> int:
        self.work_dir.mkdir(parents=True, exist_ok=True)
        return free_bytes(self.work_dir)

    def load(self) -> None:
        self.work_dir.mkdir(parents=True, exist_ok=True)
        with self._lock:
            self._jobs.clear()
            for folder in self.work_dir.iterdir():
                if folder.is_dir() and parse_job_id(folder.name) == folder.name:
                    self._load_folder(folder)

    def _load_folder(self, folder: Path) -> None:
        state_file = folder / "state.json"
        if not state_file.exists():
            # No state file means the job was deleted (or never got one): nobody can ask for it again.
            shutil.rmtree(folder, ignore_errors=True)
            return
        if self._now() - state_file.stat().st_mtime > MAX_AGE_SECONDS:
            shutil.rmtree(folder, ignore_errors=True)
            return
        try:
            raw = json.loads(state_file.read_text(encoding="utf-8"))
            if not isinstance(raw, dict):
                raise ValueError("state.json is not an object")
            known = {f.name for f in fields(Job)} - {"dir", "deleted"}
            job = Job(dir=folder, **{k: v for k, v in raw.items() if k in known})
        except (OSError, ValueError, TypeError):
            shutil.rmtree(folder, ignore_errors=True)
            return
        if job.state == RECEIVING:
            job.received = job.source_path.stat().st_size if job.source_path.exists() else 0
        elif job.state in _UNFINISHED:
            job.state, job.error, job.error_code, job.progress = FAILED, RESTART_ERROR, RESTARTED, 0.0
            self.save(job)
        elif job.state == DONE and not job.result_path.exists():
            job.state, job.error, job.error_code = FAILED, RESULT_GONE_ERROR, RESULT_GONE
            self.save(job)
        elif job.state == FAILED and job.error_code is None:
            job.error_code = _code_for_old_failure(job.error)
        self._jobs[job.id] = job

    def get(self, raw_id: object) -> Job | None:
        job_id = parse_job_id(raw_id)
        with self._lock:
            return self._jobs.get(job_id) if job_id else None

    def reserved(self, backup_written: Callable[[str], int] | None = None) -> tuple[int, int]:
        """Bytes that accepted, unfinished jobs may still write: (work drive, backup drive).

        `backup_written` is what a job's backup in progress has already put on the backup drive.
        """
        backup_written = backup_written or (lambda job_id: 0)
        with self._lock:
            live = [job for job in self._jobs.values() if job.state in (RECEIVING, *_UNFINISHED)]
        # Once backed up only the result is still to come.
        work = sum(max(0, (2 if job.backup is None else 1) * job.size - _bytes_written(job)) for job in live)
        backup = sum(max(0, job.size - backup_written(job.id)) for job in live if job.backup is None)
        return work, backup

    def create(
        self, job_id: str, ext: str, size: int, preset: str, *,
        filename: str | None = None, capture_date: str | None = None, albums: list[str] | None = None,
    ) -> Job:
        folder = self.work_dir / job_id
        folder.mkdir(parents=True)
        job = Job(
            id=job_id, ext=ext, size=size, preset=preset, dir=folder,
            original_filename=filename, capture_date=capture_date, albums=albums,
        )
        job.source_path.touch()
        self.save(job)
        with self._lock:
            self._jobs[job_id] = job
        return job

    def save(self, job: Job) -> None:
        data = asdict(job)
        del data["dir"], data["deleted"]
        with self._lock:
            if job.deleted:
                return
            temp = job.state_path.with_name("state.json.tmp")
            temp.write_text(json.dumps(data), encoding="utf-8")
            os.replace(temp, job.state_path)

    def discard(self, job: Job) -> None:
        """Delete the job as far as the phone can tell: it stops existing and its state file goes.

        Removing the state file is what makes the delete durable, so a crash before the
        folder is gone cannot bring the job back at the next start.
        """
        with self._lock:
            job.deleted = True
            self._jobs.pop(job.id, None)
            try:
                job.state_path.unlink(missing_ok=True)
            except OSError:
                log.warning("could not remove the state file of deleted job %s", job.id)

    @staticmethod
    def remove_folder(job: Job) -> None:
        """Best effort: on Windows a file still held open survives, so whoever held it calls this again."""
        job.state_path.unlink(missing_ok=True)
        shutil.rmtree(job.dir, ignore_errors=True)


def _encode_slots(encoder: str, gpu_decode: bool) -> frozenset[str]:
    if encoder == SOFTWARE_ENCODER:
        return frozenset({CPU_SLOT})
    # A hardware encoder fed by a CPU decode (qsv, amf, nvenc after a failed GPU decode) decodes
    # with as many threads as a scoring pass uses.
    return frozenset({GPU_SLOT}) if gpu_decode else frozenset({GPU_SLOT, CPU_SLOT})


class Cancelled(Exception):
    pass


Encode = Callable[..., EncodeReport]


class JobRunner:
    """Works on up to JOB_THREADS jobs at once, oldest first, on worker threads.

    The jobs share one backup, one GPU encode and one CPU pass (scoring, or a CPU encode) at a
    time; each is taken at a stage change, and a job waiting for one reports itself queued.
    """

    def __init__(
        self, store: JobStore, encode: Encode, encoder_name: str = "auto", full_speed: bool = False,
        backup: BackupFolder | None = None,
    ):
        self.store = store
        self.encode = encode
        self.encoder_name = encoder_name
        self.full_speed = full_speed
        self.backup = backup
        self._queue: queue.Queue[Job | None] = queue.Queue()
        self._stopping = False
        self._lock = threading.Condition()
        self._threads: list[threading.Thread] = []
        self._tickets = itertools.count()
        # Keyed by job id and guarded by _lock. _order has every job from submit until its
        # thread lets it go, with its place in the queue.
        self._order: dict[str, int] = {}
        self._held: dict[str, frozenset[str]] = {}
        self._waiting: dict[str, frozenset[str]] = {}
        self._backed_up: set[str] = set()
        self._started: set[str] = set()

    @property
    def busy(self) -> bool:
        with self._lock:
            return bool(self._order)

    def start(self) -> None:
        self._stopping = False
        self._threads = [
            threading.Thread(target=self._work, name=f"job-worker-{n}", daemon=True) for n in range(JOB_THREADS)
        ]
        for thread in self._threads:
            thread.start()

    def stop(self, timeout: float = 10) -> None:
        with self._lock:
            self._stopping = True
            self._lock.notify_all()
        for _ in self._threads:
            self._queue.put(None)
        deadline = time.monotonic() + timeout
        for thread in self._threads:
            thread.join(max(0.0, deadline - time.monotonic()))

    def submit(self, job: Job) -> None:
        with self._lock:
            if job.deleted:
                return
            self._order[job.id] = next(self._tickets)
        job.state, job.progress = QUEUED, 0.0
        self._save(job)
        self._queue.put(job)

    def holds(self, job_id: str) -> bool:
        """True while the job is queued or running; the worker then removes the folder of a deleted job."""
        with self._lock:
            return job_id in self._order

    def discard(self, job: Job) -> bool:
        """Delete the job from the store; True when a job thread holds it and will remove its folder.

        It is decided under the lock the thread takes when it lets the job go, so exactly one
        side removes the folder.
        """
        with self._lock:
            self.store.discard(job)
            self._lock.notify_all()
            return job.id in self._order

    def _save(self, job: Job) -> None:
        # A full disk must not take the worker down: the in-memory state stays right for the phone.
        try:
            self.store.save(job)
        except OSError:
            log.exception("could not save the state of job %s", job.id)

    def _work(self) -> None:
        while (job := self._queue.get()) is not None:
            try:
                if not self._stopping and not job.deleted:
                    self._run(job)
            except Exception:
                log.exception("job %s failed unexpectedly", job.id)
                self._fail(job, UNEXPECTED_ERROR, ENCODE_FAILED)
            finally:
                with self._lock:
                    self._order.pop(job.id, None)
                    self._held.pop(job.id, None)
                    self._backed_up.discard(job.id)
                    self._started.discard(job.id)
                    self._lock.notify_all()
                    remove = job.deleted
                if remove:
                    try:
                        self.store.remove_folder(job)
                    except Exception:
                        log.exception("could not remove the folder of deleted job %s", job.id)
            if self._stopping:
                return

    def _claim(
        self, job: Job, slots: frozenset[str], stop_if_asked: Callable[[], None], *,
        encoding: bool = False, backup: bool = False,
    ) -> None:
        """Let go of what the job holds and take `slots`, as queued for as long as they are busy."""
        with self._lock:
            if self._held.get(job.id) == slots and not self._older_waits_for(job.id, slots):
                return
            self._held.pop(job.id, None)
            self._lock.notify_all()
            if not self._may_take(job.id, slots, encoding, backup):
                job.state, job.progress = QUEUED, 0.0
                self._waiting[job.id] = slots
                try:
                    while not self._may_take(job.id, slots, encoding, backup):
                        stop_if_asked()
                        self._lock.wait(SLOT_POLL_SECONDS)
                finally:
                    del self._waiting[job.id]
                    self._lock.notify_all()
            # A slot that came free together with a stop or a delete must not start work that
            # cannot be stopped, such as a scoring pass.
            stop_if_asked()
            self._held[job.id] = slots
            if encoding:
                self._started.add(job.id)

    def _older(self, job_id: str) -> list[str]:
        place = self._order[job_id]
        return [other for other, n in self._order.items() if n < place]

    def _older_waits_for(self, job_id: str, slots: frozenset[str]) -> bool:
        return any(slots & self._waiting.get(other, frozenset()) for other in self._older(job_id))

    def _may_take(self, job_id: str, slots: frozenset[str], encoding: bool, backup: bool) -> bool:
        older = self._older(job_id)
        # Backups and first encodes go in submission order; after that the older job goes first.
        if backup and not self._backed_up.issuperset(older):
            return False
        if encoding and job_id not in self._started and not self._started.issuperset(older):
            return False
        if any(slots & held for other, held in self._held.items() if other != job_id):
            return False
        return not self._older_waits_for(job_id, slots)

    def _release(self, job: Job, *, backed_up: bool = False) -> None:
        with self._lock:
            self._held.pop(job.id, None)
            if backed_up:
                self._backed_up.add(job.id)
            self._lock.notify_all()

    def _run(self, job: Job) -> None:
        def stop_if_asked() -> None:
            if self._stopping or job.deleted:
                raise Cancelled

        # Until the encoder says which one runs, the configured one is taken at its word.
        named = SOFTWARE_ENCODER if job.preset == DEBUG_PRESET else self.encoder_name
        encode_slots = _encode_slots(named, named in ("auto", "av1_nvenc"))

        def on_encoder(encoder: str, gpu_decode: bool) -> None:
            nonlocal encode_slots
            encode_slots = _encode_slots(encoder, gpu_decode)

        def on_stage(stage: str) -> None:
            stop_if_asked()
            scoring = stage == "scoring"
            self._claim(job, frozenset({CPU_SLOT}) if scoring else encode_slots, stop_if_asked, encoding=not scoring)
            job.state = SCORING if scoring else ENCODING
            job.progress = 1.0 if scoring else 0.0

        def on_progress(fraction: float) -> None:
            stop_if_asked()
            job.progress = fraction

        source = job.source_path
        if self.backup is not None:
            try:
                self._claim(job, frozenset({BACKUP_SLOT}), stop_if_asked, backup=True)
            except Cancelled:
                return
            try:
                source = self._back_up(job, stop_if_asked)
            finally:
                self._release(job, backed_up=True)
            # The note is written even after a delete, so the delete may have landed meanwhile.
            if source is None or self._stopping or job.deleted:
                return

        job.state = ENCODING
        self._save(job)
        try:
            try:
                report = self.encode(
                    source, job.result_path, job.preset, self.encoder_name, self.full_speed,
                    on_progress, on_stage, on_encoder=on_encoder,
                )
            finally:
                self._release(job)
            job.result_sha256 = sha256_of_file(job.result_path)
        except Cancelled:
            return
        except UnsupportedInput as exc:
            self._fail(job, f"{UNSUPPORTED_PREFIX}{exc}", UNSUPPORTED)
        except HelperError as exc:
            self._fail(job, str(exc), ENCODE_FAILED)
        except Exception:
            log.exception("job %s failed unexpectedly", job.id)
            self._fail(job, UNEXPECTED_ERROR, ENCODE_FAILED)
        else:
            job.result_size, job.encoder, job.quality = report.size, report.encoder, report.quality
            job.met_target, job.vmaf_mean, job.vmaf_p1 = report.met_target, report.vmaf_mean, report.vmaf_p1
            job.timings = {
                **job.timings_status(), "probe_s": _seconds(report.probe_seconds),
                "encode_s": [_seconds(s) for s in report.encode_seconds],
                "score_s": [_seconds(s) for s in report.score_seconds],
            }
            job.state, job.progress = DONE, 1.0
            job.source_path.unlink(missing_ok=True)
            self._save(job)

    def _back_up(self, job: Job, stop_if_asked: Callable[[], None]) -> Path | None:
        """The stored copy the encoder should read, or None when the job failed or was deleted."""
        began = time.monotonic()
        try:
            info = self.backup.store(
                job.source_path, sha256=job.source_sha256, size=job.size, job_id=job.id,
                filename=job.original_filename, ext=job.ext, capture_date=job.capture_date, albums=job.albums,
                should_stop=stop_if_asked,
            )
        except Cancelled:
            return None
        except BackupFailed as exc:
            self._fail(job, exc.message, BACKUP_FAILED)
            return None
        except Exception:
            log.exception("backing up job %s failed unexpectedly", job.id)
            self._fail(job, BACKUP_ERROR, BACKUP_FAILED)
            return None
        job.backup = info.as_dict()
        job.timings = {**job.timings_status(), "backup_s": _seconds(time.monotonic() - began)}
        self._save(job)
        try:
            job.source_path.unlink(missing_ok=True)
        except OSError:
            log.warning("could not remove the work copy of job %s", job.id)
        return self.backup.root / info.relative_path

    def _fail(self, job: Job, message: str, code: str) -> None:
        job.state, job.error, job.error_code = FAILED, message, code
        self._save(job)
