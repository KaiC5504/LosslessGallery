import asyncio
import logging
import os
import re
import ssl
import threading
import time
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field
from importlib import metadata

import aiohttp
from aiohttp import web

from . import backup, jobs, netcheck
from .ffmpeg import HelperError, find_tools, usable_av1_encoders
from .pairing import CertInfo, DeviceStore, PairingCodes, new_token

log = logging.getLogger("lgallery_helper.server")

DEFAULT_PORT = 47815
UPLOAD_CHUNK = 1024 * 1024
ACCESS_LOG_FORMAT = '%a "%r" %s'
ENCODER_CACHE_SECONDS = 300

try:
    HELPER_VERSION = metadata.version("lgallery-helper")
except metadata.PackageNotFoundError:
    HELPER_VERSION = "0.0.0"


class ApiError(Exception):
    def __init__(self, status: int, message: str, **extra):
        super().__init__(message)
        self.status = status
        self.message = message
        self.extra = extra


@dataclass
class Context:
    devices: DeviceStore
    codes: PairingCodes
    store: jobs.JobStore
    runner: jobs.JobRunner
    helper_name: str
    encoders: Callable[[], list[str]]
    locks: dict[str, asyncio.Lock] = field(default_factory=dict)
    allow_debug_presets: bool = False
    # Accepting a job reserves room for it, so two requests must not both count the same room.
    admission: asyncio.Lock = field(default_factory=asyncio.Lock)


CONTEXT = web.AppKey("context", Context)

Handler = Callable[[web.Request], Awaitable[web.StreamResponse]]


def _error(status: int, message: str, **extra) -> web.Response:
    return web.json_response({"error": message, **extra}, status=status)


@web.middleware
async def _errors(request: web.Request, handler: Handler) -> web.StreamResponse:
    try:
        return await handler(request)
    except ApiError as exc:
        return _error(exc.status, exc.message, **exc.extra)
    except web.HTTPException as exc:
        if exc.status < 400:
            raise
        messages = {404: "There is nothing at this address.", 405: "This request is not supported."}
        return _error(exc.status, messages.get(exc.status, "The request was refused."))
    except (aiohttp.ClientPayloadError, ConnectionResetError):
        return _error(400, "The upload was interrupted.")
    except Exception:
        log.exception("%s %s failed", request.method, request.path)
        return _error(500, "The helper hit an unexpected problem.")


@web.middleware
async def _local_peers_only(request: web.Request, handler: Handler) -> web.StreamResponse:
    if not netcheck.is_allowed_peer(request.remote):
        raise ApiError(403, "The helper only answers devices on your own network.")
    return await handler(request)


@web.middleware
async def _require_token(request: web.Request, handler: Handler) -> web.StreamResponse:
    if request.path != "/v1/pair":
        scheme, _, token = request.headers.get("Authorization", "").partition(" ")
        paired = scheme.lower() == "bearer" and request.app[CONTEXT].devices.verify(token.strip())
        if not paired:
            raise ApiError(401, "This device is not paired with the helper.")
    return await handler(request)


async def _read_json(request: web.Request) -> dict:
    try:
        body = await request.json()
    except ValueError:
        raise ApiError(400, "The request body must be JSON.") from None
    if not isinstance(body, dict):
        raise ApiError(400, "The request body must be a JSON object.")
    return body


def _job(request: web.Request) -> jobs.Job:
    job = request.app[CONTEXT].store.get(request.match_info["id"])
    if job is None:
        raise ApiError(404, "The helper has no such job.")
    return job


def _lock(request: web.Request, job: jobs.Job) -> asyncio.Lock:
    return request.app[CONTEXT].locks.setdefault(job.id, asyncio.Lock())


def _gone(request: web.Request, job: jobs.Job) -> ApiError:
    """The phone deleted the job while this request was using it: finish removing what it left behind."""
    request.app[CONTEXT].store.remove_folder(job)
    return ApiError(404, "The helper has no such job.")


def _extension(filename: object) -> str | None:
    if not isinstance(filename, str):
        return None
    leaf = filename.replace("\\", "/").rsplit("/", 1)[-1]
    ext = os.path.splitext(leaf)[1].lower()
    return ext if ext in jobs.ALLOWED_EXTENSIONS else None


async def pair(request: web.Request) -> web.Response:
    ctx = request.app[CONTEXT]
    body = await _read_json(request)
    code, name = body.get("code"), body.get("device_name")
    if not isinstance(code, str) or not isinstance(name, str) or not 0 < len(name.strip()) <= 64 or len(code) > 128:
        raise ApiError(400, "A pairing code and a device name are needed.")
    if not ctx.codes.consume(code):
        raise ApiError(403, "That pairing code is wrong, used or expired. Show a new one with `lgallery-helper pair`.")
    token = new_token()
    ctx.devices.add(name.strip(), token)
    return web.json_response({"token": token, "helper_name": ctx.helper_name, "helper_version": HELPER_VERSION})


def _backup_free_bytes(folder: backup.BackupFolder | None) -> int | None:
    if folder is None:
        return None
    try:
        return folder.free_bytes()
    except OSError:
        return None


async def status(request: web.Request) -> web.Response:
    ctx = request.app[CONTEXT]
    return web.json_response({
        "helper_version": HELPER_VERSION,
        "encoders": await asyncio.to_thread(ctx.encoders),
        "busy": ctx.runner.busy,
        "free_bytes": ctx.store.free_bytes(),
        "backup_enabled": ctx.runner.backup is not None,
        # A sleeping network share can take seconds to answer; uploads must not wait on it.
        "backup_free_bytes": await asyncio.to_thread(_backup_free_bytes, ctx.runner.backup),
    })


async def create_job(request: web.Request) -> web.Response:
    ctx = request.app[CONTEXT]
    body = await _read_json(request)
    job_id = jobs.parse_job_id(body.get("job_id"))
    ext, size, preset = _extension(body.get("filename")), body.get("size"), body.get("preset")
    if job_id is None:
        raise ApiError(400, "The job id must be a UUID.")
    if ext is None:
        raise ApiError(400, f"Only {', '.join(jobs.ALLOWED_EXTENSIONS)} videos can be sent to the helper.")
    if type(size) is not int or size <= 0:
        raise ApiError(400, "The size must be a whole number of bytes above zero.")
    presets = jobs.accepted_presets(ctx.allow_debug_presets)
    if preset not in presets:
        raise ApiError(400, f"The preset must be one of: {', '.join(presets)}.")
    try:
        capture_date = backup.parse_capture_date(body.get("capture_date"))
    except ValueError:
        raise ApiError(400, "The capture date must be an ISO 8601 date and time.") from None
    try:
        albums = backup.parse_albums(body.get("albums"))
    except ValueError:
        raise ApiError(400, "The albums must be a list of album names.") from None

    def existing_reply() -> web.Response | None:
        existing = ctx.store.get(job_id)
        if existing is None:
            return None
        if (existing.size, existing.preset, existing.ext) != (size, preset, ext):
            raise ApiError(409, "This job id was already used for a different video.", received=existing.received)
        return web.json_response({"received": existing.received})

    if reply := existing_reply():
        return reply
    async with ctx.admission:
        if reply := existing_reply():
            return reply
        folder = ctx.runner.backup
        work_reserved, backup_reserved = await asyncio.to_thread(
            ctx.store.reserved, folder.written if folder is not None else None
        )
        if ctx.store.free_bytes() - work_reserved < size * 2 + jobs.SPACE_RESERVE:
            raise ApiError(507, "There is not enough free space on this PC to convert this video.")
        if folder is not None:
            try:
                room = await asyncio.to_thread(folder.free_bytes)
            except OSError:
                raise ApiError(503, "The backup folder on this PC cannot be reached. Is its drive connected?") from None
            if room - backup_reserved < size + jobs.SPACE_RESERVE:
                raise ApiError(
                    507, "There is not enough free space on the backup drive of this PC to keep the original."
                )
        leaf = body["filename"].replace("\\", "/").rsplit("/", 1)[-1][-backup.MAX_FILENAME_CHARS:]
        try:
            job = ctx.store.create(job_id, ext, size, preset, filename=leaf, capture_date=capture_date, albums=albums)
        except FileExistsError:
            raise ApiError(409, "This job id is already in use.") from None
    return web.json_response({"received": job.received})


async def upload(request: web.Request) -> web.Response:
    job = _job(request)
    raw_offset = request.query.get("offset", "")
    if not re.fullmatch(r"[0-9]{1,18}", raw_offset):
        raise ApiError(400, "The offset must be a whole number of bytes.")
    offset = int(raw_offset)

    async with _lock(request, job):
        if job.deleted:
            raise ApiError(404, "The helper has no such job.")
        if job.state != jobs.RECEIVING:
            raise ApiError(409, "This job is no longer receiving its video.", received=job.received)
        if offset != job.received:
            raise ApiError(409, "The offset is not where the helper's copy ends.", received=job.received)
        declared = request.content_length
        if declared is not None and offset + declared > job.size:
            raise ApiError(409, "This would be more bytes than the video has.", received=job.received)

        overflow = False
        try:
            with open(job.source_path, "ab") as out:
                total = offset
                async for block in request.content.iter_chunked(UPLOAD_CHUNK):
                    if total + len(block) > job.size:
                        overflow = True
                        break
                    out.write(block)
                    total += len(block)
        finally:
            if not job.deleted:
                job.received = job.source_path.stat().st_size
    if job.deleted:
        raise _gone(request, job)
    if overflow:
        raise ApiError(409, "This would be more bytes than the video has.", received=job.received)
    return web.json_response({"received": job.received})


async def complete(request: web.Request) -> web.Response:
    ctx = request.app[CONTEXT]
    job = _job(request)
    digest = (await _read_json(request)).get("sha256")
    if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", digest):
        raise ApiError(400, "The sha256 must be 64 hexadecimal characters.")
    digest = digest.lower()

    async with _lock(request, job):
        if job.deleted:
            raise ApiError(404, "The helper has no such job.")
        if job.state != jobs.RECEIVING:
            if job.source_sha256 == digest:
                return web.json_response({"state": "queued"})
            raise ApiError(409, "This video was already sent for conversion.", received=job.received)
        if job.received != job.size:
            raise ApiError(409, "The upload is not finished.", received=job.received)
        actual = await asyncio.to_thread(jobs.sha256_of_file, job.source_path)
        if job.deleted:
            raise _gone(request, job)
        if actual != digest:
            job.source_path.write_bytes(b"")
            job.received = 0
            ctx.store.save(job)
            raise ApiError(409, "The received video does not match its hash. Send it again.", received=0)
        job.source_sha256 = digest
        ctx.runner.submit(job)
    return web.json_response({"state": "queued"})


async def job_status(request: web.Request) -> web.Response:
    return web.json_response(_job(request).status())


class _Download(web.FileResponse):
    """The result file; if the phone deletes the job mid-download, the folder goes once the file is closed."""

    def __init__(self, job: jobs.Job, store: jobs.JobStore):
        super().__init__(job.result_path, headers={"Content-Type": "video/mp4"})
        self._job = job
        self._store = store

    async def prepare(self, request: web.BaseRequest):
        try:
            return await super().prepare(request)
        finally:
            if self._job.deleted:
                self._store.remove_folder(self._job)


async def result(request: web.Request) -> web.StreamResponse:
    job = _job(request)
    if job.state != jobs.DONE:
        raise ApiError(409, "The converted video is not ready.")
    return _Download(job, request.app[CONTEXT].store)


async def delete_job(request: web.Request) -> web.Response:
    ctx = request.app[CONTEXT]
    job = _job(request)
    held = ctx.runner.discard(job)
    ctx.locks.pop(job.id, None)
    if not held:
        await asyncio.to_thread(ctx.store.remove_folder, job)
    return web.json_response({})


def create_app(
    *,
    devices: DeviceStore,
    codes: PairingCodes,
    store: jobs.JobStore,
    runner: jobs.JobRunner,
    helper_name: str,
    encoders: Callable[[], list[str]],
    allow_debug_presets: bool = False,
) -> web.Application:
    app = web.Application(middlewares=[_errors, _local_peers_only, _require_token])
    app[CONTEXT] = Context(
        devices, codes, store, runner, helper_name, encoders, allow_debug_presets=allow_debug_presets
    )
    app.add_routes([
        web.post("/v1/pair", pair),
        web.get("/v1/status", status),
        web.post("/v1/jobs", create_job),
        web.get("/v1/jobs/{id}", job_status),
        web.delete("/v1/jobs/{id}", delete_job),
        web.put("/v1/jobs/{id}/source", upload),
        web.post("/v1/jobs/{id}/source/complete", complete),
        web.get("/v1/jobs/{id}/result", result),
    ])

    async def start(_: web.Application) -> None:
        await asyncio.to_thread(store.load)
        runner.start()

    async def stop(_: web.Application) -> None:
        await asyncio.to_thread(runner.stop)

    app.on_startup.append(start)
    app.on_cleanup.append(stop)
    return app


def make_ssl_context(cert: CertInfo) -> ssl.SSLContext:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(cert.cert_path, cert.key_path)
    return context


def detect_encoders() -> Callable[[], list[str]]:
    """The AV1 encoders that work on this PC, remembered for a few minutes: finding them runs test encodes."""
    lock = threading.Lock()
    cached: tuple[float, list[str]] | None = None

    def current() -> list[str]:
        nonlocal cached
        with lock:
            if cached is None or time.monotonic() - cached[0] > ENCODER_CACHE_SECONDS:
                try:
                    found = usable_av1_encoders(find_tools())
                except HelperError:
                    found = []
                cached = (time.monotonic(), found)
            return list(cached[1])

    return current


async def serve(
    app: web.Application,
    addresses: list[str],
    port: int,
    cert: CertInfo,
    on_ready: Callable[[], None] = lambda: None,
) -> None:
    runner = web.AppRunner(app, access_log_format=ACCESS_LOG_FORMAT)
    await runner.setup()
    try:
        context = make_ssl_context(cert)
        for address in addresses:
            await web.TCPSite(runner, address, port, ssl_context=context).start()
        on_ready()
        await asyncio.Event().wait()
    finally:
        await runner.cleanup()
