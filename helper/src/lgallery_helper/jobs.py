import hashlib
import json
import logging
import os
import queue
import shutil
import threading
import time
import uuid
from collections.abc import Callable
from dataclasses import asdict, dataclass, fields
from pathlib import Path

from .encode import EncodeReport, UnsupportedInput
from .ffmpeg import HelperError

log = logging.getLogger("lgallery_helper.jobs")

ALLOWED_EXTENSIONS = (".mov", ".mp4", ".m4v")
PRESETS = ("balanced", "smaller")
MAX_AGE_SECONDS = 7 * 24 * 3600
SPACE_RESERVE = 1024**3
HASH_CHUNK = 1024 * 1024

RECEIVING, QUEUED, ENCODING, SCORING, DONE, FAILED = (
    "receiving", "queued", "encoding", "scoring", "done", "failed"
)
_UNFINISHED = (QUEUED, ENCODING, SCORING)
RESTART_ERROR = "The helper restarted during this job."


def free_bytes(path: Path) -> int:
    return shutil.disk_usage(path).free


def sha256_of_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while block := handle.read(HASH_CHUNK):
            digest.update(block)
    return digest.hexdigest()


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
        stamp = state_file.stat().st_mtime if state_file.exists() else folder.stat().st_mtime
        if self._now() - stamp > MAX_AGE_SECONDS:
            shutil.rmtree(folder, ignore_errors=True)
            return
        try:
            raw = json.loads(state_file.read_text(encoding="utf-8"))
            known = {f.name for f in fields(Job)} - {"dir"}
            job = Job(dir=folder, **{k: v for k, v in raw.items() if k in known})
        except (OSError, ValueError, TypeError):
            return
        if job.state == RECEIVING:
            job.received = job.source_path.stat().st_size if job.source_path.exists() else 0
        elif job.state in _UNFINISHED:
            job.state, job.error, job.progress = FAILED, RESTART_ERROR, 0.0
            self.save(job)
        elif job.state == DONE and not job.result_path.exists():
            job.state, job.error = FAILED, "The converted video is no longer on this PC."
            self.save(job)
        self._jobs[job.id] = job

    def get(self, raw_id: object) -> Job | None:
        job_id = parse_job_id(raw_id)
        with self._lock:
            return self._jobs.get(job_id) if job_id else None

    def create(self, job_id: str, ext: str, size: int, preset: str) -> Job:
        folder = self.work_dir / job_id
        folder.mkdir(parents=True)
        job = Job(id=job_id, ext=ext, size=size, preset=preset, dir=folder)
        job.source_path.touch()
        self.save(job)
        with self._lock:
            self._jobs[job_id] = job
        return job

    def save(self, job: Job) -> None:
        data = asdict(job)
        del data["dir"]
        with self._lock:
            temp = job.state_path.with_name("state.json.tmp")
            temp.write_text(json.dumps(data), encoding="utf-8")
            os.replace(temp, job.state_path)

    def forget(self, job: Job) -> None:
        with self._lock:
            self._jobs.pop(job.id, None)

    @staticmethod
    def remove_folder(job: Job) -> None:
        # state.json goes first: if a file is still held open (a download in progress on
        # Windows), the leftovers are then not mistaken for a live job at the next start.
        job.state_path.unlink(missing_ok=True)
        shutil.rmtree(job.dir, ignore_errors=True)


class Cancelled(Exception):
    pass


Encode = Callable[..., EncodeReport]


class JobRunner:
    """Runs queued jobs one at a time, first in first out, on a worker thread."""

    def __init__(self, store: JobStore, encode: Encode, encoder_name: str = "auto", full_speed: bool = False):
        self.store = store
        self.encode = encode
        self.encoder_name = encoder_name
        self.full_speed = full_speed
        self._queue: queue.Queue[Job | None] = queue.Queue()
        self._outstanding: set[str] = set()
        self._cancelled: set[str] = set()
        self._stopping = False
        self._lock = threading.Lock()
        self._thread: threading.Thread | None = None

    @property
    def busy(self) -> bool:
        return bool(self._outstanding)

    def start(self) -> None:
        self._stopping = False
        self._thread = threading.Thread(target=self._work, name="encode-worker", daemon=True)
        self._thread.start()

    def stop(self, timeout: float = 10) -> None:
        self._stopping = True
        self._queue.put(None)
        if self._thread:
            self._thread.join(timeout)

    def submit(self, job: Job) -> None:
        job.state, job.progress = QUEUED, 0.0
        self.store.save(job)
        with self._lock:
            self._outstanding.add(job.id)
        self._queue.put(job)

    def cancel(self, job_id: str) -> bool:
        """Mark a queued or running job as deleted; its folder is removed once the worker lets go of it."""
        with self._lock:
            if job_id in self._outstanding:
                self._cancelled.add(job_id)
                return True
            return False

    def _work(self) -> None:
        while (job := self._queue.get()) is not None:
            if not self._stopping and job.id not in self._cancelled:
                self._run(job)
            with self._lock:
                self._outstanding.discard(job.id)
                doomed = job.id in self._cancelled
                self._cancelled.discard(job.id)
            if doomed:
                self.store.remove_folder(job)
            if self._stopping:
                return

    def _run(self, job: Job) -> None:
        def on_progress(fraction: float) -> None:
            if self._stopping or job.id in self._cancelled:
                raise Cancelled
            job.progress = fraction
            job.state = SCORING if fraction >= 1.0 else ENCODING

        job.state = ENCODING
        self.store.save(job)
        try:
            report = self.encode(
                job.source_path, job.result_path, job.preset, self.encoder_name, self.full_speed, on_progress
            )
            job.result_sha256 = sha256_of_file(job.result_path)
        except Cancelled:
            return
        except UnsupportedInput as exc:
            self._fail(job, f"unsupported: {exc}")
        except HelperError as exc:
            self._fail(job, str(exc))
        except Exception:
            log.exception("job %s failed unexpectedly", job.id)
            self._fail(job, "The helper hit an unexpected problem while converting this video.")
        else:
            job.result_size, job.encoder, job.quality = report.size, report.encoder, report.quality
            job.met_target, job.vmaf_mean, job.vmaf_p1 = report.met_target, report.vmaf_mean, report.vmaf_p1
            job.state, job.progress = DONE, 1.0
            job.source_path.unlink(missing_ok=True)
            self.store.save(job)

    def _fail(self, job: Job, message: str) -> None:
        job.state, job.error = FAILED, message
        self.store.save(job)
