import asyncio
import hashlib
import json
import os
import re
import shutil
import ssl
import threading
import time
import uuid
from collections.abc import Callable
from types import SimpleNamespace

import aiohttp
import pytest
from aiohttp import web

from lgallery_helper import backup, jobs, pairing, server
from lgallery_helper.backup import BackupFolder
from lgallery_helper.encode import EncodeReport, UnsupportedInput
from lgallery_helper.ffmpeg import HelperError

GB = 1024**3


class Clock:
    def __init__(self):
        self.now = 1_000_000.0

    def __call__(self):
        return self.now


class FakeEncoder:
    """Stands in for encode_to_target: copies the source, optionally blocking or failing first."""

    def __init__(self):
        self.gate = threading.Event()
        self.gate.set()
        self.started = threading.Event()
        self.fail: Exception | None = None
        self.report_progress: list[float] = []
        self.report_stages: list[str] = []
        self.spin_until_stopped = False
        self.calls: list[tuple] = []
        self.sources: list = []
        self.report: EncodeReport | None = None
        self.stopped = threading.Event()
        self._active = 0
        self.max_active = 0
        self._lock = threading.Lock()
        # Called with (source, stage) once a stage is under way; a test may block in it.
        self.in_stage: Callable[[object, str], None] | None = None
        self.entered: list[tuple[object, str]] = []
        self.max_in_stage = {"encoding": 0, "scoring": 0}
        self._in_stage = {"encoding": 0, "scoring": 0}
        # Per source, in place of report_stages. An (encoder, gpu_decode) entry goes to on_encoder.
        self.scripts: dict = {}
        # Calls doing CPU-heavy work at once: scoring, or encoding on the CPU or with a CPU decode.
        self.max_cpu_users = 0
        self._cpu_users = 0

    def __call__(self, src, dst, preset, encoder, full_speed, on_progress, on_stage, on_encoder=None):
        with self._lock:
            self._active += 1
            self.max_active = max(self.max_active, self._active)
        self.calls.append((src.name, preset, encoder, full_speed))
        self.sources.append(src)
        current, heavy, cpu_user = None, False, False

        def leave():
            nonlocal current, cpu_user
            with self._lock:
                if current:
                    self._in_stage[current] -= 1
                self._cpu_users -= cpu_user
                current, cpu_user = None, False

        try:
            self.started.set()
            for stage in self.scripts.get(src, self.report_stages):
                if isinstance(stage, tuple):
                    on_encoder(*stage)
                    heavy = stage[0] == "libsvtav1" or not stage[1]
                    continue
                # The work of a stage is over once the next one is announced.
                leave()
                on_stage(stage)
                with self._lock:
                    current, cpu_user = stage, stage == "scoring" or heavy
                    self._in_stage[stage] += 1
                    self.max_in_stage[stage] = max(self.max_in_stage[stage], self._in_stage[stage])
                    self._cpu_users += cpu_user
                    self.max_cpu_users = max(self.max_cpu_users, self._cpu_users)
                    self.entered.append((src, stage))
                if self.in_stage:
                    self.in_stage(src, stage)
            for fraction in self.report_progress:
                on_progress(fraction)
            if self.spin_until_stopped:
                try:
                    while True:
                        on_stage("encoding")
                        on_progress(0.1)
                        time.sleep(0.005)
                except BaseException:
                    self.stopped.set()
                    raise
            assert self.gate.wait(10), "test forgot to open the gate"
            if self.fail:
                raise self.fail
            shutil.copyfile(src, dst)
            return self.report or EncodeReport("libsvtav1", 28, 2, True, dst.stat().st_size, 90, 1.5, 97.4, 94.8)
        finally:
            leave()
            with self._lock:
                self._active -= 1


class StageGates:
    """FakeEncoder.in_stage that holds each (source, stage) until the test lets it go."""

    def __init__(self):
        self._cond = threading.Condition()
        self._reached: set = set()
        self._open: set = set()

    def __call__(self, src, stage):
        with self._cond:
            key = (src, stage, 1 + sum(1 for s, g, _ in self._reached if (s, g) == (src, stage)))
            self._reached.add(key)
            self._cond.notify_all()
            assert self._cond.wait_for(lambda: key in self._open, 10), f"{stage} of {src} never let go"

    def let_go(self, src, stage, nth=1):
        with self._cond:
            self._open.add((src, stage, nth))
            self._cond.notify_all()

    def reached(self, src, stage, nth=1, timeout=5) -> bool:
        with self._cond:
            return self._cond.wait_for(lambda: (src, stage, nth) in self._reached, timeout)


@pytest.fixture
def env(tmp_path):
    clock = Clock()
    encoder = FakeEncoder()
    store = jobs.JobStore(tmp_path / "work")
    return SimpleNamespace(
        clock=clock,
        encoder=encoder,
        work=tmp_path / "work",
        devices=pairing.DeviceStore(tmp_path / "devices.json"),
        codes=pairing.PairingCodes(tmp_path / "codes.json", clock),
        store=store,
        runner=jobs.JobRunner(store, encoder, encoder_name="auto", full_speed=False),
    )


def build_app(env, **options):
    return server.create_app(
        devices=env.devices, codes=env.codes, store=env.store, runner=env.runner,
        helper_name="TEST-PC", encoders=lambda: ["av1_nvenc", "libsvtav1"], **options,
    )


@pytest.fixture
async def client(aiohttp_client, env):
    return await aiohttp_client(build_app(env))


@pytest.fixture
async def debug_client(aiohttp_client, env):
    return await aiohttp_client(build_app(env, allow_debug_presets=True))


async def pair(client, env, name="iPhone"):
    response = await client.post("/v1/pair", json={"code": env.codes.issue(), "device_name": name})
    assert response.status == 200
    return {"Authorization": f"Bearer {(await response.json())['token']}"}


@pytest.fixture
async def auth(client, env):
    return await pair(client, env)


async def create_job(client, auth, size, job_id=None, filename="IMG_0001.MOV", preset="balanced"):
    job_id = job_id or str(uuid.uuid4())
    response = await client.post(
        "/v1/jobs", json={"job_id": job_id, "filename": filename, "size": size, "preset": preset}, headers=auth
    )
    return job_id, response


async def put(client, auth, job_id, data, offset):
    return await client.put(f"/v1/jobs/{job_id}/source", params={"offset": offset}, data=data, headers=auth)


async def complete(client, auth, job_id, payload):
    return await client.post(
        f"/v1/jobs/{job_id}/source/complete", json={"sha256": hashlib.sha256(payload).hexdigest()}, headers=auth
    )


async def wait_for_state(client, auth, job_id, *states, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        body = await (await client.get(f"/v1/jobs/{job_id}", headers=auth)).json()
        if body["state"] in states:
            return body
        await asyncio.sleep(0.02)
    raise AssertionError(f"job never reached {states}; last state {body['state']}")


async def upload_all(client, auth, payload, job_id=None, **kw):
    job_id, response = await create_job(client, auth, len(payload), job_id, **kw)
    assert response.status == 200
    assert (await put(client, auth, job_id, payload, 0)).status == 200
    return job_id


async def run_to_done(client, auth, payload=b"video bytes"):
    job_id = await upload_all(client, auth, payload)
    assert (await complete(client, auth, job_id, payload)).status == 200
    return job_id, await wait_for_state(client, auth, job_id, "done", "failed")


async def test_pairing_gives_a_token_that_works(client, env):
    code = env.codes.issue()
    response = await client.post("/v1/pair", json={"code": code, "device_name": "Kai's iPhone"})
    body = await response.json()

    assert response.status == 200
    assert set(body) == {"token", "helper_name", "helper_version"}
    assert body["helper_name"] == "TEST-PC"
    assert len(body["token"]) == 64
    assert env.devices.verify(body["token"]) == "Kai's iPhone"
    assert (await client.get("/v1/status", headers={"Authorization": f"Bearer {body['token']}"})).status == 200


async def test_a_code_works_once(client, env):
    code = env.codes.issue()
    body = {"code": code, "device_name": "iPhone"}
    assert (await client.post("/v1/pair", json=body)).status == 200
    again = await client.post("/v1/pair", json=body)
    assert again.status == 403
    assert "error" in await again.json()


async def test_an_eleven_minute_old_code_is_refused(client, env):
    code = env.codes.issue()
    env.clock.now += 11 * 60
    assert (await client.post("/v1/pair", json={"code": code, "device_name": "iPhone"})).status == 403
    assert not env.devices.devices()


async def test_a_made_up_code_is_refused(client):
    response = await client.post("/v1/pair", json={"code": "0" * 32, "device_name": "iPhone"})
    assert response.status == 403


@pytest.mark.parametrize("body", [b"not json", b"[]", b'{"code": 5, "device_name": "x"}', b'{"code": "ab"}',
                                  b'{"code": "ab", "device_name": ""}'])
async def test_a_malformed_pair_request_is_a_400(client, body):
    response = await client.post("/v1/pair", data=body, headers={"Content-Type": "application/json"})
    assert response.status == 400
    assert "error" in await response.json()


@pytest.mark.parametrize("headers", [
    {}, {"Authorization": "Bearer " + "0" * 64}, {"Authorization": "Bearer"}, {"Authorization": "Basic abc"},
    {"Authorization": "Bearer "},
])
async def test_routes_need_a_valid_token(client, env, headers):
    await pair(client, env)
    for method, path in [("get", "/v1/status"), ("post", "/v1/jobs"), ("get", f"/v1/jobs/{uuid.uuid4()}"),
                         ("delete", f"/v1/jobs/{uuid.uuid4()}"), ("get", "/v1/nothing")]:
        response = await getattr(client, method)(path, headers=headers)
        assert response.status == 401, path
        assert "error" in await response.json()


async def test_a_removed_device_loses_access(client, env):
    auth = await pair(client, env, "iPhone")
    assert (await client.get("/v1/status", headers=auth)).status == 200
    env.devices.remove(env.devices.devices()[0].id)
    assert (await client.get("/v1/status", headers=auth)).status == 401


async def test_status_reports_the_helper(client, auth, monkeypatch):
    monkeypatch.setattr(jobs, "free_bytes", lambda path: 123_456_789)
    body = await (await client.get("/v1/status", headers=auth)).json()
    assert set(body) == {"helper_version", "encoders", "busy", "free_bytes", "backup_enabled", "backup_free_bytes"}
    assert body["encoders"] == ["av1_nvenc", "libsvtav1"]
    assert body["busy"] is False
    assert body["free_bytes"] == 123_456_789
    assert (body["backup_enabled"], body["backup_free_bytes"]) == (False, None)


async def test_a_job_is_uploaded_in_chunks_encoded_and_downloaded(client, auth, env):
    payload = bytes(range(256)) * 40
    job_id, response = await create_job(client, auth, len(payload))
    assert (response.status, await response.json()) == (200, {"received": 0})

    for offset, end in [(0, 3000), (3000, 7000), (7000, len(payload))]:
        response = await put(client, auth, job_id, payload[offset:end], offset)
        assert (response.status, await response.json()) == (200, {"received": end})

    status = await (await client.get(f"/v1/jobs/{job_id}", headers=auth)).json()
    assert (status["state"], status["received"]) == ("receiving", len(payload))

    response = await complete(client, auth, job_id, payload)
    assert response.status == 200

    done = await wait_for_state(client, auth, job_id, "done")
    assert done == {
        "state": "done", "received": len(payload), "progress": 1.0, "result_size": len(payload),
        "result_sha256": hashlib.sha256(payload).hexdigest(), "encoder": "libsvtav1", "quality": 28,
        "met_target": True, "vmaf_mean": 97.4, "vmaf_p1": 94.8, "error": None, "backup": None, "error_code": None,
        "timings": {"backup_s": None, "probe_s": None, "encode_s": [], "score_s": []},
    }
    result = await client.get(f"/v1/jobs/{job_id}/result", headers=auth)
    assert (result.status, await result.read()) == (200, payload)
    assert result.headers["Content-Type"] == "video/mp4"
    assert env.encoder.calls == [("source.mov", "balanced", "auto", False)]


async def test_the_result_honours_a_range_request(client, auth):
    payload = b"0123456789ABCDEF"
    job_id, done = await run_to_done(client, auth, payload)
    assert done["state"] == "done"

    part = await client.get(f"/v1/jobs/{job_id}/result", headers={**auth, "Range": "bytes=2-5"})
    assert part.status == 206
    assert await part.read() == b"2345"
    assert part.headers["Content-Range"] == "bytes 2-5/16"

    tail = await client.get(f"/v1/jobs/{job_id}/result", headers={**auth, "Range": "bytes=10-"})
    assert (tail.status, await tail.read()) == (206, b"ABCDEF")


async def test_a_range_past_the_end_is_a_416(client, auth):
    job_id, _ = await run_to_done(client, auth, b"0123456789")
    response = await client.get(f"/v1/jobs/{job_id}/result", headers={**auth, "Range": "bytes=50-60"})
    assert response.status == 416


async def test_the_result_needs_a_token_and_a_finished_job(client, auth, env):
    env.encoder.gate.clear()
    payload = b"abcdef"
    job_id = await upload_all(client, auth, payload)
    assert (await client.get(f"/v1/jobs/{job_id}/result", headers=auth)).status == 409
    await complete(client, auth, job_id, payload)
    await wait_for_state(client, auth, job_id, "encoding")
    assert (await client.get(f"/v1/jobs/{job_id}/result", headers=auth)).status == 409
    assert (await client.get(f"/v1/jobs/{job_id}/result")).status == 401
    env.encoder.gate.set()


async def test_a_wrong_offset_is_a_409_with_the_true_offset(client, auth):
    job_id, _ = await create_job(client, auth, 100)
    await put(client, auth, job_id, b"x" * 40, 0)
    for wrong in (0, 10, 41, 100):
        response = await put(client, auth, job_id, b"y" * 10, wrong)
        assert response.status == 409
        assert (await response.json())["received"] == 40
    ok = await put(client, auth, job_id, b"z" * 10, 40)
    assert (await ok.json()) == {"received": 50}


@pytest.mark.parametrize("query", ["", "?offset=abc", "?offset=-1", "?offset=1.5"])
async def test_a_missing_or_bad_offset_is_a_400(client, auth, query):
    job_id, _ = await create_job(client, auth, 100)
    response = await client.put(f"/v1/jobs/{job_id}/source{query}", data=b"x", headers=auth)
    assert response.status == 400


async def test_a_body_larger_than_the_declared_size_is_refused(client, auth, env):
    job_id, _ = await create_job(client, auth, 10)
    response = await put(client, auth, job_id, b"x" * 11, 0)
    assert response.status == 409
    assert (await response.json())["received"] == 0
    assert (env.work / job_id / "source.mov").stat().st_size == 0


async def test_a_streamed_body_that_overruns_the_size_stops_at_the_limit(client, auth, env):
    job_id, _ = await create_job(client, auth, 10)

    async def body():
        yield b"x" * 6
        yield b"y" * 6

    response = await put(client, auth, job_id, body(), 0)
    assert response.status == 409
    received = (await response.json())["received"]
    assert received <= 10
    assert (env.work / job_id / "source.mov").stat().st_size == received


async def test_a_dropped_upload_keeps_what_arrived_and_resumes(client, auth, env):
    job_id, _ = await create_job(client, auth, 100)
    await put(client, auth, job_id, b"a" * 30, 0)
    again = await client.post(
        "/v1/jobs", json={"job_id": job_id, "filename": "IMG_0001.MOV", "size": 100, "preset": "balanced"},
        headers=auth,
    )
    assert (again.status, await again.json()) == (200, {"received": 30})


async def test_repeating_create_with_different_details_is_a_409(client, auth):
    job_id, _ = await create_job(client, auth, 100)
    _, other = await create_job(client, auth, 200, job_id)
    assert other.status == 409


async def test_a_wrong_hash_is_a_409_and_the_upload_can_start_again(client, auth):
    payload = b"hello world"
    job_id = await upload_all(client, auth, payload)
    response = await client.post(
        f"/v1/jobs/{job_id}/source/complete", json={"sha256": "0" * 64}, headers=auth
    )
    assert response.status == 409
    assert (await response.json())["received"] == 0
    assert (await put(client, auth, job_id, payload, 0)).status == 200
    assert (await complete(client, auth, job_id, payload)).status == 200


async def test_completing_an_unfinished_upload_is_a_409(client, auth):
    job_id, _ = await create_job(client, auth, 100)
    await put(client, auth, job_id, b"x" * 40, 0)
    response = await complete(client, auth, job_id, b"x" * 100)
    assert response.status == 409
    assert (await response.json())["received"] == 40


async def test_completing_twice_is_harmless_and_uploading_after_it_is_refused(client, auth, env):
    env.encoder.gate.clear()
    payload = b"some video"
    job_id = await upload_all(client, auth, payload)
    assert (await complete(client, auth, job_id, payload)).status == 200
    assert (await complete(client, auth, job_id, payload)).status == 200
    assert (await put(client, auth, job_id, b"more", len(payload))).status == 409
    assert (await client.post(
        f"/v1/jobs/{job_id}/source/complete", json={"sha256": "1" * 64}, headers=auth)).status == 409
    env.encoder.gate.set()


async def test_the_hash_check_runs_off_the_event_loop(client, auth, env, monkeypatch):
    seen = []
    real = jobs.sha256_of_file
    loop_thread = threading.get_ident()
    monkeypatch.setattr(jobs, "sha256_of_file", lambda p: seen.append(threading.get_ident()) or real(p))
    payload = b"hash me"
    job_id = await upload_all(client, auth, payload)
    await complete(client, auth, job_id, payload)
    assert seen and all(t != loop_thread for t in seen)


async def test_delete_removes_the_work_folder_and_the_job_is_then_unknown(client, auth, env):
    job_id, done = await run_to_done(client, auth)
    assert (env.work / job_id).is_dir()

    response = await client.delete(f"/v1/jobs/{job_id}", headers=auth)
    assert response.status == 200
    assert not (env.work / job_id).exists()
    for method, path in [("get", f"/v1/jobs/{job_id}"), ("get", f"/v1/jobs/{job_id}/result"),
                         ("delete", f"/v1/jobs/{job_id}")]:
        assert (await getattr(client, method)(path, headers=auth)).status == 404


async def test_deleting_a_job_that_is_encoding_stops_the_encode_and_lets_the_next_one_run(client, auth, env):
    env.encoder.spin_until_stopped = True
    payload = b"first"
    first = await upload_all(client, auth, payload)
    await complete(client, auth, first, payload)
    await wait_for_state(client, auth, first, "encoding")

    env.encoder.spin_until_stopped = False
    env.encoder.report_stages = ["encoding"]
    second_payload = b"second"
    second = await upload_all(client, auth, second_payload)
    await complete(client, auth, second, second_payload)
    await wait_until(lambda: waiting_for(env, second) == {"gpu"})
    assert await state_of(client, auth, second) == "queued"

    assert (await client.delete(f"/v1/jobs/{first}", headers=auth)).status == 200
    assert (await client.get(f"/v1/jobs/{first}", headers=auth)).status == 404
    assert await asyncio.to_thread(env.encoder.stopped.wait, 5)

    assert (await wait_for_state(client, auth, second, "done"))["state"] == "done"
    for _ in range(100):
        if not (env.work / first).exists():
            break
        await asyncio.sleep(0.05)
    assert not (env.work / first).exists()


def source_of(env, job_id):
    return env.work / job_id / "source.mov"


def waiting_for(env, job_id):
    """The slots a job thread is waiting for, or None when it is not waiting."""
    with env.runner._lock:
        return env.runner._waiting.get(job_id)


async def state_of(client, auth, job_id):
    return (await (await client.get(f"/v1/jobs/{job_id}", headers=auth)).json())["state"]


async def submit_all(client, auth, count, job_ids=None):
    ids = []
    for index in range(count):
        payload = f"clip {index}".encode()
        job_id = await upload_all(client, auth, payload, job_ids[index] if job_ids else None)
        assert (await complete(client, auth, job_id, payload)).status == 200
        ids.append(job_id)
    return ids


async def test_a_queued_job_that_is_deleted_never_runs(client, auth, env):
    env.encoder.gate.clear()
    env.encoder.report_stages = ["encoding"]
    first, second, third = await submit_all(client, auth, 3)
    await wait_until(lambda: waiting_for(env, second) == {"gpu"})

    assert (await client.delete(f"/v1/jobs/{third}", headers=auth)).status == 200
    env.encoder.gate.set()
    for job_id in (first, second):
        await wait_for_state(client, auth, job_id, "done")
    await wait_until(lambda: env.runner.busy is False)
    assert len(env.encoder.calls) == 2
    assert not (env.work / third).exists()


async def test_encodes_start_in_submission_order(client, auth, env):
    env.encoder.gate.clear()
    env.encoder.report_stages = ["encoding"]
    ids = await submit_all(client, auth, 3)
    assert (await (await client.get("/v1/status", headers=auth)).json())["busy"] is True
    env.encoder.gate.set()
    for job_id in ids:
        await wait_for_state(client, auth, job_id, "done")

    assert [src for src, _ in env.encoder.entered] == [source_of(env, job_id) for job_id in ids]
    assert env.encoder.max_in_stage["encoding"] == 1
    assert (await (await client.get("/v1/status", headers=auth)).json())["busy"] is False


async def test_one_job_encodes_while_the_other_is_scored_and_neither_stage_doubles_up(client, auth, env):
    gates = StageGates()
    env.encoder.report_stages = ["encoding", "scoring"]
    env.encoder.in_stage = gates
    first, second = await submit_all(client, auth, 2)
    a, b = source_of(env, first), source_of(env, second)

    assert await asyncio.to_thread(gates.reached, a, "encoding")
    await wait_until(lambda: waiting_for(env, second) == {"gpu"})
    assert await state_of(client, auth, second) == "queued"

    gates.let_go(a, "encoding")
    assert await asyncio.to_thread(gates.reached, a, "scoring")
    assert await asyncio.to_thread(gates.reached, b, "encoding")
    assert [await state_of(client, auth, job_id) for job_id in (first, second)] == ["scoring", "encoding"]

    gates.let_go(b, "encoding")
    await wait_until(lambda: waiting_for(env, second) == {"cpu"})
    assert await state_of(client, auth, second) == "queued"
    gates.let_go(a, "scoring")
    assert await asyncio.to_thread(gates.reached, b, "scoring")
    gates.let_go(b, "scoring")
    for job_id in (first, second):
        assert (await wait_for_state(client, auth, job_id, "done", "failed"))["state"] == "done"
    assert env.encoder.max_in_stage == {"encoding": 1, "scoring": 1}


async def test_a_third_job_waits_as_queued_while_two_are_in_hand(client, auth, env):
    gates = StageGates()
    env.encoder.report_stages = ["encoding"]
    env.encoder.in_stage = gates
    ids = await submit_all(client, auth, 3)
    a, b, c = (source_of(env, job_id) for job_id in ids)

    assert await asyncio.to_thread(gates.reached, a, "encoding")
    await wait_until(lambda: waiting_for(env, ids[1]) == {"gpu"})
    assert await state_of(client, auth, ids[2]) == "queued"
    assert sorted(env.encoder.sources) == sorted([a, b])

    for src in (a, b, c):
        assert await asyncio.to_thread(gates.reached, src, "encoding")
        gates.let_go(src, "encoding")
    for job_id in ids:
        await wait_for_state(client, auth, job_id, "done")


async def test_a_job_deleted_while_it_waits_for_a_slot_stops_and_its_folder_goes_once(
    client, auth, env, monkeypatch
):
    gates = StageGates()
    env.encoder.report_stages = ["encoding"]
    env.encoder.in_stage = gates
    removed = []
    real_remove = env.store.remove_folder
    monkeypatch.setattr(env.store, "remove_folder", lambda job: removed.append(job.id) or real_remove(job))
    first, second = await submit_all(client, auth, 2)
    assert await asyncio.to_thread(gates.reached, source_of(env, first), "encoding")
    await wait_until(lambda: waiting_for(env, second) == {"gpu"})

    assert (await client.delete(f"/v1/jobs/{second}", headers=auth)).status == 200
    await wait_until(lambda: not (env.work / second).exists() and not env.runner.holds(second))
    assert waiting_for(env, second) is None
    gates.let_go(source_of(env, first), "encoding")
    await wait_for_state(client, auth, first, "done")
    await wait_until(lambda: env.runner.busy is False)
    assert [src for src, _ in env.encoder.entered] == [source_of(env, first)]
    assert removed.count(second) == 1


async def test_stop_joins_every_job_thread(client, auth, env):
    env.encoder.spin_until_stopped = True
    _, second, _ = await submit_all(client, auth, 3)
    await wait_until(lambda: waiting_for(env, second) == {"gpu"})
    threads = list(env.runner._threads)
    assert len(threads) == 2 and all(thread.is_alive() for thread in threads)

    await asyncio.to_thread(env.runner.stop)
    assert not any(thread.is_alive() for thread in threads)


async def test_a_restart_fails_every_unfinished_job_as_restarted(client, auth, env):
    env.encoder.spin_until_stopped = True
    ids = await submit_all(client, auth, 3)
    await wait_until(lambda: waiting_for(env, ids[1]) == {"gpu"})
    await asyncio.to_thread(env.runner.stop)

    revived = jobs.JobStore(env.work)
    revived.load()
    for job_id in ids:
        status = revived.get(job_id).status()
        assert (status["state"], status["error_code"]) == ("failed", "restarted")


async def test_a_cpu_encoder_takes_the_scoring_slot_instead_of_the_gpu(client, auth, env):
    env.runner.encoder_name = "libsvtav1"
    gates = StageGates()
    env.encoder.report_stages = ["encoding", "scoring"]
    env.encoder.in_stage = gates
    first, second = await submit_all(client, auth, 2)
    a, b = source_of(env, first), source_of(env, second)

    assert await asyncio.to_thread(gates.reached, a, "encoding")
    await wait_until(lambda: waiting_for(env, second) == {"cpu"})
    gates.let_go(a, "encoding")
    assert await asyncio.to_thread(gates.reached, a, "scoring")
    assert waiting_for(env, second) == {"cpu"}
    gates.let_go(a, "scoring")
    for stage in ("encoding", "scoring"):
        assert await asyncio.to_thread(gates.reached, b, stage)
        gates.let_go(b, stage)
    for job_id in (first, second):
        await wait_for_state(client, auth, job_id, "done")
    assert env.encoder.entered == [(a, "encoding"), (a, "scoring"), (b, "encoding"), (b, "scoring")]


async def test_a_cpu_encode_and_a_gpu_encode_run_side_by_side(debug_client, env):
    auth = await pair(debug_client, env)
    gates = StageGates()
    env.encoder.report_stages = ["encoding"]
    env.encoder.in_stage = gates
    ids = []
    for preset in ("debug-bad", "balanced"):
        payload = preset.encode()
        job_id = await upload_all(debug_client, auth, payload, preset=preset)
        await complete(debug_client, auth, job_id, payload)
        ids.append(job_id)

    for job_id in ids:
        assert await asyncio.to_thread(gates.reached, source_of(env, job_id), "encoding")
    assert env.encoder.max_in_stage["encoding"] == 2
    for job_id in ids:
        gates.let_go(source_of(env, job_id), "encoding")
        await wait_for_state(debug_client, auth, job_id, "done")


GPU_DECODED = ("av1_nvenc", True)
CPU_DECODED = ("av1_nvenc", False)
HANDED_TO_SVT = ("libsvtav1", False)


async def start_a_move_onto_the_cpu(client, auth, env, switch):
    """The first job scores while the second's encode moves onto the CPU and so has to wait."""
    gates = StageGates()
    env.encoder.in_stage = gates
    first, second = str(uuid.uuid4()), str(uuid.uuid4())
    a, b = source_of(env, first), source_of(env, second)
    env.encoder.scripts = {
        a: [GPU_DECODED, "encoding", "scoring"],
        b: [GPU_DECODED, "encoding", switch, "encoding", "scoring"],
    }
    await submit_all(client, auth, 2, [first, second])
    assert await asyncio.to_thread(gates.reached, a, "encoding")
    gates.let_go(a, "encoding")
    assert await asyncio.to_thread(gates.reached, a, "scoring")
    assert await asyncio.to_thread(gates.reached, b, "encoding")
    gates.let_go(b, "encoding")
    return gates, first, second


@pytest.mark.parametrize(("switch", "wanted"), [(CPU_DECODED, {"gpu", "cpu"}), (HANDED_TO_SVT, {"cpu"})])
async def test_an_encode_that_moves_onto_the_cpu_midway_never_runs_beside_a_scoring_pass(
    client, auth, env, switch, wanted
):
    gates, first, second = await start_a_move_onto_the_cpu(client, auth, env, switch)
    a, b = source_of(env, first), source_of(env, second)
    await wait_until(lambda: waiting_for(env, second) == wanted)
    assert await state_of(client, auth, second) == "queued"

    gates.let_go(a, "scoring")
    assert await asyncio.to_thread(gates.reached, b, "encoding", 2)
    gates.let_go(b, "encoding", 2)
    assert await asyncio.to_thread(gates.reached, b, "scoring")
    gates.let_go(b, "scoring")
    for job_id in (first, second):
        assert (await wait_for_state(client, auth, job_id, "done", "failed"))["state"] == "done"
    await wait_until(lambda: env.runner.busy is False)
    assert env.encoder.max_cpu_users == 1
    assert (env.runner._held, env.runner._waiting) == ({}, {})


async def test_a_stop_while_an_encode_waits_to_move_onto_the_cpu_leaks_no_slot(client, auth, env):
    gates, first, second = await start_a_move_onto_the_cpu(client, auth, env, CPU_DECODED)
    await wait_until(lambda: waiting_for(env, second) == {"gpu", "cpu"})

    stopping = asyncio.create_task(asyncio.to_thread(env.runner.stop))
    await wait_until(lambda: not env.runner.holds(second))
    with env.runner._lock:
        assert second not in env.runner._held and second not in env.runner._waiting
    gates.let_go(source_of(env, first), "scoring")
    await stopping
    assert not any(thread.is_alive() for thread in env.runner._threads)
    assert (env.runner._held, env.runner._waiting) == ({}, {})

    revived = jobs.JobStore(env.work)
    revived.load()
    assert revived.get(first).state == "done"
    assert (revived.get(second).state, revived.get(second).error_code) == ("failed", "restarted")


async def test_a_younger_job_hands_its_slot_to_an_older_waiting_one_at_its_next_stage(client, auth, env):
    gates = StageGates()
    env.encoder.in_stage = gates
    first, second = str(uuid.uuid4()), str(uuid.uuid4())
    a, b = source_of(env, first), source_of(env, second)
    env.encoder.scripts = {
        a: [GPU_DECODED, "encoding", "scoring"],
        b: [HANDED_TO_SVT, "encoding", "scoring", "encoding", "scoring"],
    }
    await submit_all(client, auth, 2, [first, second])
    assert await asyncio.to_thread(gates.reached, a, "encoding")
    assert await asyncio.to_thread(gates.reached, b, "encoding")
    gates.let_go(a, "encoding")
    await wait_until(lambda: waiting_for(env, first) == {"cpu"})

    # b's scoring needs the CPU it already holds, but the older job has waited for it longer.
    gates.let_go(b, "encoding")
    assert await asyncio.to_thread(gates.reached, a, "scoring")
    assert waiting_for(env, second) == {"cpu"}
    gates.let_go(a, "scoring")
    for stage, nth in (("scoring", 1), ("encoding", 2), ("scoring", 2)):
        assert await asyncio.to_thread(gates.reached, b, stage, nth)
        gates.let_go(b, stage, nth)
    for job_id in (first, second):
        assert (await wait_for_state(client, auth, job_id, "done", "failed"))["state"] == "done"
    assert env.encoder.max_cpu_users == 1


async def test_a_slot_that_comes_free_as_its_waiting_job_is_deleted_is_not_taken(client, auth, env, monkeypatch):
    # Only a notification wakes the waiting job, so nothing but the freed slot can wake it.
    monkeypatch.setattr(jobs, "SLOT_POLL_SECONDS", 30)
    gates = StageGates()
    env.encoder.report_stages = ["encoding", "scoring"]
    env.encoder.in_stage = gates
    first, second = await submit_all(client, auth, 2)
    a, b = source_of(env, first), source_of(env, second)
    assert await asyncio.to_thread(gates.reached, a, "encoding")
    await wait_until(lambda: waiting_for(env, second) == {"gpu"})

    env.store.discard(env.store.get(second))
    gates.let_go(a, "encoding")
    await wait_until(lambda: not env.runner.holds(second) and not (env.work / second).exists())
    assert (b, "encoding") not in env.encoder.entered
    assert await asyncio.to_thread(gates.reached, a, "scoring")
    gates.let_go(a, "scoring")
    await wait_for_state(client, auth, first, "done")


async def test_progress_and_state_follow_the_encoder(client, auth, env):
    env.encoder.gate.clear()
    env.encoder.report_stages = ["encoding"]
    env.encoder.report_progress = [0.25, 0.5]
    payload = b"progress"
    job_id = await upload_all(client, auth, payload)
    await complete(client, auth, job_id, payload)
    await asyncio.to_thread(env.encoder.started.wait, 5)
    await asyncio.sleep(0.05)
    body = await (await client.get(f"/v1/jobs/{job_id}", headers=auth)).json()
    assert (body["state"], body["progress"]) == ("encoding", 0.5)

    env.encoder.gate.set()
    await wait_for_state(client, auth, job_id, "done")


async def test_the_scoring_state_comes_from_the_stage_hook_not_from_progress(client, auth, env):
    env.encoder.gate.clear()
    env.encoder.report_stages = ["encoding", "scoring"]
    payload = b"score me"
    job_id = await upload_all(client, auth, payload)
    await complete(client, auth, job_id, payload)
    await asyncio.to_thread(env.encoder.started.wait, 5)
    await asyncio.sleep(0.05)
    body = await (await client.get(f"/v1/jobs/{job_id}", headers=auth)).json()
    assert body["state"] == "scoring"

    env.encoder.gate.set()
    await wait_for_state(client, auth, job_id, "done")


async def test_a_retry_attempt_goes_back_to_encoding_with_zero_progress(client, auth, env):
    env.encoder.gate.clear()
    env.encoder.report_stages = ["encoding", "scoring", "encoding"]
    payload = b"retry"
    job_id = await upload_all(client, auth, payload)
    await complete(client, auth, job_id, payload)
    await asyncio.to_thread(env.encoder.started.wait, 5)
    await asyncio.sleep(0.05)
    body = await (await client.get(f"/v1/jobs/{job_id}", headers=auth)).json()
    assert (body["state"], body["progress"]) == ("encoding", 0.0)
    env.encoder.gate.set()
    await wait_for_state(client, auth, job_id, "done")


async def test_the_encoder_is_told_the_preset_and_speed(client, auth, env):
    env.runner.full_speed = True
    env.runner.encoder_name = "libsvtav1"
    payload = b"speed"
    job_id = await upload_all(client, auth, payload, preset="smaller", filename="clip.mp4")
    await complete(client, auth, job_id, payload)
    await wait_for_state(client, auth, job_id, "done")
    assert env.encoder.calls == [("source.mp4", "smaller", "libsvtav1", True)]


async def test_an_unsupported_input_fails_with_the_unsupported_prefix(client, auth, env):
    env.encoder.fail = UnsupportedInput("This video is vp9; the helper only converts HEVC and H.264 videos.")
    _, body = await run_to_done(client, auth)
    assert body["state"] == "failed"
    assert body["error"].startswith("unsupported: This video is vp9")
    assert body["error_code"] == "unsupported"
    assert body["result_size"] is None


async def test_other_failures_carry_the_helper_message(client, auth, env):
    env.encoder.fail = HelperError("ffmpeg was not found.")
    _, body = await run_to_done(client, auth)
    assert (body["state"], body["error"], body["error_code"]) == ("failed", "ffmpeg was not found.", "encode_failed")


async def test_a_crash_in_the_encoder_is_a_plain_failure_not_a_dead_worker(client, auth, env):
    env.encoder.fail = RuntimeError("boom with /secret/path")
    _, body = await run_to_done(client, auth)
    assert body["state"] == "failed"
    assert body["error_code"] == "encode_failed"
    assert "secret" not in body["error"]

    env.encoder.fail = None
    _, body = await run_to_done(client, auth)
    assert body["state"] == "done"


@pytest.mark.parametrize("filename", ["IMG.mov", "IMG.MOV", "clip.mp4", "clip.M4V"])
async def test_allowed_extensions(client, auth, filename):
    _, response = await create_job(client, auth, 10, filename=filename)
    assert response.status == 200


@pytest.mark.parametrize("filename", ["a.exe", "a.mkv", "a", "", "a.mov.exe", "..\\..\\evil.bat", "x.mov/../../y.py"])
async def test_other_extensions_are_a_400(client, auth, filename):
    _, response = await create_job(client, auth, 10, filename=filename)
    assert response.status == 400


async def test_the_file_name_never_reaches_the_disk(client, auth, env):
    job_id, response = await create_job(client, auth, 10, filename="../../escape.mov")
    assert response.status == 200
    assert sorted(p.name for p in (env.work / job_id).iterdir()) == ["source.mov", "state.json"]
    assert not (env.work.parent / "escape.mov").exists()


@pytest.mark.parametrize("preset", ["fast", "", "debug", "Balanced", None, 3, "debug-bad"])
async def test_only_known_presets_are_accepted(client, auth, preset):
    _, response = await create_job(client, auth, 10, preset=preset)
    assert response.status == 400


async def test_debug_bad_is_refused_exactly_like_an_unknown_preset_by_default(client, auth, env):
    _, unknown = await create_job(client, auth, 10, preset="fast")
    job_id, refused = await create_job(client, auth, 10, preset="debug-bad")
    assert (refused.status, await refused.json()) == (unknown.status, await unknown.json())
    assert "debug-bad" not in (await refused.json())["error"]
    assert env.store.get(job_id) is None


async def test_debug_bad_is_accepted_when_the_helper_allows_debug_presets(debug_client, env):
    auth = await pair(debug_client, env)
    job_id, response = await create_job(debug_client, auth, 10, preset="debug-bad")
    assert response.status == 200
    assert env.store.get(job_id).preset == "debug-bad"


async def test_the_normal_presets_still_work_when_debug_presets_are_allowed(debug_client, env):
    auth = await pair(debug_client, env)
    for preset in ("balanced", "smaller"):
        assert (await create_job(debug_client, auth, 10, preset=preset))[1].status == 200


@pytest.mark.parametrize("preset", ["fast", "", "debug", "Debug-Bad", "debug-bad ", None, 3])
async def test_other_presets_stay_refused_when_debug_presets_are_allowed(debug_client, env, preset):
    auth = await pair(debug_client, env)
    _, response = await create_job(debug_client, auth, 10, preset=preset)
    assert response.status == 400
    assert "debug-bad" in (await response.json())["error"]


async def test_a_debug_job_reaches_the_encoder_with_its_preset_and_reports_no_vmaf(debug_client, env):
    auth = await pair(debug_client, env)
    env.encoder.report = EncodeReport("libsvtav1", 58, 1, None, 7, 90, 1.0, None, None)
    payload = b"bad on purpose"
    job_id = await upload_all(debug_client, auth, payload, preset="debug-bad")
    await complete(debug_client, auth, job_id, payload)
    body = await wait_for_state(debug_client, auth, job_id, "done", "failed")
    assert env.encoder.calls == [("source.mov", "debug-bad", "auto", False)]
    assert (body["state"], body["encoder"], body["quality"]) == ("done", "libsvtav1", 58)
    assert (body["met_target"], body["vmaf_mean"], body["vmaf_p1"], body["error"]) == (None, None, None, None)
    assert body["result_size"] == 7 and body["result_sha256"]


async def test_a_debug_job_from_an_earlier_run_cannot_be_resumed_once_the_flag_is_off(client, auth, env):
    job_id = str(uuid.uuid4())
    env.store.create(job_id, ".mov", 10, "debug-bad")
    _, response = await create_job(client, auth, 10, job_id=job_id, preset="debug-bad")
    assert response.status == 400


@pytest.mark.parametrize("size", [0, -5, "10", 1.5, None, True])
async def test_the_size_must_be_a_positive_integer(client, auth, size):
    _, response = await create_job(client, auth, size)
    assert response.status == 400


@pytest.mark.parametrize("job_id", ["../x", "not-a-uuid", "", "1234", "{" + str(uuid.uuid4()) + "}", None, 7])
async def test_the_job_id_in_the_body_must_be_a_uuid(client, auth, job_id):
    response = await client.post(
        "/v1/jobs", json={"job_id": job_id, "filename": "a.mov", "size": 10, "preset": "balanced"}, headers=auth
    )
    assert response.status == 400


@pytest.mark.parametrize("bad", ["..", "..%2F..%2Fetc", "not-a-uuid", "%2e%2e", "..%5C..%5Cwindows",
                                 str(uuid.uuid4()).replace("-", "")])
async def test_a_job_id_that_is_not_a_uuid_is_unknown_and_never_touches_the_disk(client, auth, env, bad):
    marker = env.work.parent / "outside.txt"
    marker.write_text("keep")
    for method, suffix in [("get", ""), ("delete", ""), ("get", "/result"), ("put", "/source?offset=0"),
                           ("post", "/source/complete")]:
        response = await client.request(method, f"/v1/jobs/{bad}{suffix}", headers=auth, data=b"{}")
        assert response.status == 404, (method, suffix)
    assert marker.read_text() == "keep"


async def test_an_unknown_but_valid_job_id_is_404(client, auth):
    unknown = uuid.uuid4()
    assert (await client.get(f"/v1/jobs/{unknown}", headers=auth)).status == 404
    assert (await put(client, auth, unknown, b"x", 0)).status == 404
    assert (await complete(client, auth, unknown, b"x")).status == 404


async def test_an_uppercase_uuid_from_swift_is_the_same_job(client, auth, env):
    job_id = str(uuid.uuid4()).upper()
    _, response = await create_job(client, auth, 10, job_id)
    assert response.status == 200
    assert (env.work / job_id.lower()).is_dir()
    assert (await client.get(f"/v1/jobs/{job_id.lower()}", headers=auth)).status == 200


async def test_not_enough_free_space_is_a_507(client, auth, env, monkeypatch):
    monkeypatch.setattr(jobs, "free_bytes", lambda path: 3 * GB)
    _, fits = await create_job(client, auth, 1 * GB)
    assert fits.status == 200
    job_id, refused = await create_job(client, auth, 1 * GB + 1)
    assert refused.status == 507
    assert "error" in await refused.json()
    assert not (env.work / job_id).exists()


async def test_repeating_create_does_not_need_new_space(client, auth, monkeypatch):
    monkeypatch.setattr(jobs, "free_bytes", lambda path: 3 * GB)
    job_id, first = await create_job(client, auth, 1 * GB)
    assert first.status == 200
    monkeypatch.setattr(jobs, "free_bytes", lambda path: 0)
    again = await client.post(
        "/v1/jobs", json={"job_id": job_id, "filename": "IMG_0001.MOV", "size": 1 * GB, "preset": "balanced"},
        headers=auth,
    )
    assert again.status == 200


async def test_creating_a_job_reserves_room_for_every_unfinished_job_on_the_work_drive(client, auth, env, monkeypatch):
    monkeypatch.setattr(jobs, "free_bytes", lambda path: jobs.SPACE_RESERVE + 400)
    first, response = await create_job(client, auth, 100)
    assert response.status == 200
    second, response = await create_job(client, auth, 100)
    assert response.status == 200
    third, refused = await create_job(client, auth, 1)
    assert refused.status == 507
    assert "error" in await refused.json()
    assert env.store.get(third) is None and not (env.work / third).exists()

    # What a job already holds on the drive is no longer room it still needs.
    assert (await put(client, auth, first, b"x" * 100, 0)).status == 200
    assert (await create_job(client, auth, 1))[1].status == 200
    fourth, refused = await create_job(client, auth, 50)
    assert refused.status == 507
    env.store.get(second).state = "failed"
    assert (await create_job(client, auth, 50, fourth))[1].status == 200


async def test_a_peer_that_is_not_on_the_local_network_gets_403_before_anything_else(env, aiohttp_client):
    @web.middleware
    async def from_the_internet(request, handler):
        return await handler(request.clone(remote="8.8.8.8"))

    app = build_app(env)
    app.middlewares.insert(0, from_the_internet)
    client = await aiohttp_client(app)

    code = env.codes.issue()
    pair_response = await client.post("/v1/pair", json={"code": code, "device_name": "iPhone"})
    assert pair_response.status == 403
    assert not env.devices.devices()
    assert (await client.get("/v1/status")).status == 403
    assert (await client.get("/v1/nothing")).status == 403
    assert env.codes.consume(code) is True


async def test_a_private_peer_is_served(env, aiohttp_client):
    @web.middleware
    async def from_the_lan(request, handler):
        return await handler(request.clone(remote="192.168.1.50"))

    app = build_app(env)
    app.middlewares.insert(0, from_the_lan)
    client = await aiohttp_client(app)
    assert (await client.get("/v1/status")).status == 401


async def test_unexpected_errors_are_a_plain_500_that_leaks_nothing(env, aiohttp_client, monkeypatch):
    def explode(path):
        raise RuntimeError("secret detail")

    monkeypatch.setattr(jobs, "free_bytes", explode)
    client = await aiohttp_client(build_app(env))
    response = await client.get("/v1/status", headers=await pair(client, env))
    assert response.status == 500
    body = await response.text()
    assert "secret" not in body
    assert "error" in json.loads(body)


def test_a_restart_leaves_no_half_states(tmp_path):
    work = tmp_path / "work"
    store = jobs.JobStore(work)
    ids = {}
    for state in ("receiving", "queued", "encoding", "scoring", "done", "failed"):
        job = store.create(str(uuid.uuid4()), ".mov", 100, "balanced")
        job.state = state
        job.received = 40 if state == "receiving" else 100
        store.save(job)
        ids[state] = job
    (work / ids["receiving"].id).joinpath("source.mov").write_bytes(b"x" * 40)
    (work / ids["done"].id).joinpath("result.mp4").write_bytes(b"result")
    ids["done"].result_size = 6
    store.save(ids["done"])

    revived = jobs.JobStore(work)
    revived.load()

    assert revived.get(ids["receiving"].id).state == "receiving"
    assert revived.get(ids["receiving"].id).received == 40
    for state in ("queued", "encoding", "scoring"):
        job = revived.get(ids[state].id)
        assert (job.state, job.error) == ("failed", "The helper restarted during this job.")
        assert job.status()["error_code"] == "restarted"
    assert revived.get(ids["done"].id).state == "done"
    assert revived.get(ids["done"].id).result_path.read_bytes() == b"result"
    assert revived.get(ids["failed"].id).state == "failed"


def test_a_job_that_was_failed_by_a_restart_stays_failed_on_disk(tmp_path):
    store = jobs.JobStore(tmp_path)
    job = store.create(str(uuid.uuid4()), ".mov", 1, "balanced")
    job.state = "encoding"
    store.save(job)
    jobs.JobStore(tmp_path).load()
    assert json.loads(job.state_path.read_text())["state"] == "failed"


def test_old_work_folders_are_purged_at_start_up(tmp_path):
    clock = Clock()
    clock.now = time.time()
    store = jobs.JobStore(tmp_path, now=clock)
    old = store.create(str(uuid.uuid4()), ".mov", 1, "balanced")
    fresh = store.create(str(uuid.uuid4()), ".mov", 1, "balanced")
    foreign = tmp_path / "keep-me"
    foreign.mkdir()
    eight_days_ago = clock.now - 8 * 86400
    os.utime(old.state_path, (eight_days_ago, eight_days_ago))
    os.utime(old.dir, (eight_days_ago, eight_days_ago))
    os.utime(foreign, (eight_days_ago, eight_days_ago))

    revived = jobs.JobStore(tmp_path, now=clock)
    revived.load()

    assert not old.dir.exists()
    assert fresh.dir.exists()
    assert foreign.exists()
    assert revived.get(old.id) is None
    assert revived.get(fresh.id) is not None


def test_start_up_removes_folders_that_have_no_live_state_at_once(tmp_path):
    stateless = tmp_path / str(uuid.uuid4())
    stateless.mkdir()
    (stateless / "source.mov").write_bytes(b"private bytes")
    unreadable = tmp_path / str(uuid.uuid4())
    unreadable.mkdir()
    (unreadable / "state.json").write_text("{ nope")
    (unreadable / "source.mov").write_bytes(b"private bytes")
    foreign = tmp_path / "not-a-job"
    foreign.mkdir()
    (foreign / "keep.txt").write_text("mine")
    live = jobs.JobStore(tmp_path).create(str(uuid.uuid4()), ".mov", 5, "balanced")

    store = jobs.JobStore(tmp_path)
    store.load()

    assert not stateless.exists()
    assert not unreadable.exists()
    assert (foreign / "keep.txt").exists()
    assert store.get(live.id) is not None


@pytest.mark.parametrize("content", ["[]", "null", "42", '"text"'])
def test_a_state_file_that_is_not_an_object_is_treated_as_unreadable(tmp_path, content):
    odd = tmp_path / str(uuid.uuid4())
    odd.mkdir()
    (odd / "state.json").write_text(content)
    (odd / "source.mov").write_bytes(b"private bytes")
    live = jobs.JobStore(tmp_path).create(str(uuid.uuid4()), ".mov", 5, "balanced")

    store = jobs.JobStore(tmp_path)
    store.load()

    assert not odd.exists()
    assert store.get(live.id) is not None


def test_a_discarded_job_has_no_state_file_and_is_never_saved_again(tmp_path):
    store = jobs.JobStore(tmp_path)
    job = store.create(str(uuid.uuid4()), ".mov", 5, "balanced")
    store.discard(job)
    assert not job.state_path.exists()
    assert store.get(job.id) is None
    job.state = "done"
    store.save(job)
    assert not job.state_path.exists()


def test_a_job_deleted_while_encoding_is_swept_at_the_next_start_even_if_the_helper_died(tmp_path):
    store = jobs.JobStore(tmp_path)
    job = store.create(str(uuid.uuid4()), ".mov", 5, "balanced")
    job.state = "encoding"
    store.save(job)
    store.discard(job)
    job.source_path.write_bytes(b"private bytes")

    revived = jobs.JobStore(tmp_path)
    revived.load()
    assert not job.dir.exists()
    assert revived.get(job.id) is None


@pytest.mark.skipif(os.name != "nt", reason="only Windows refuses to delete an open file")
def test_a_folder_that_could_not_be_removed_is_removed_by_a_second_attempt(tmp_path):
    store = jobs.JobStore(tmp_path)
    job = store.create(str(uuid.uuid4()), ".mov", 5, "balanced")
    store.discard(job)
    with open(job.source_path, "rb"):
        store.remove_folder(job)
        assert job.dir.exists()
        assert not job.state_path.exists()
    store.remove_folder(job)
    assert not job.dir.exists()


async def test_the_tls_server_is_pinned_by_fingerprint(tmp_path, env):
    info = pairing.ensure_certificate(tmp_path / "cfg", "pc", ["127.0.0.1"])
    context = server.make_ssl_context(info)
    assert context.minimum_version == ssl.TLSVersion.TLSv1_2

    runner = web.AppRunner(build_app(env))
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0, ssl_context=context)
    await site.start()
    port = site._server.sockets[0].getsockname()[1]
    try:
        async with aiohttp.ClientSession() as session:
            good = aiohttp.Fingerprint(bytes.fromhex(info.fingerprint))
            response = await session.get(f"https://127.0.0.1:{port}/v1/status", ssl=good)
            assert response.status == 401
            with pytest.raises(aiohttp.ServerFingerprintMismatch):
                await session.get(f"https://127.0.0.1:{port}/v1/status", ssl=aiohttp.Fingerprint(b"\0" * 32))
            with pytest.raises(aiohttp.ClientConnectorCertificateError):
                await session.get(f"https://127.0.0.1:{port}/v1/status")
    finally:
        await runner.cleanup()


async def wait_until(condition, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if condition():
            return
        await asyncio.sleep(0.02)
    raise AssertionError("condition never became true")


async def test_delete_while_complete_is_hashing_means_the_job_never_runs(client, auth, env, monkeypatch):
    real = jobs.sha256_of_file
    hashing, release = threading.Event(), threading.Event()

    def hold_the_source_open(path):
        with open(path, "rb"):
            hashing.set()
            assert release.wait(10)
        return real(path)

    monkeypatch.setattr(jobs, "sha256_of_file", hold_the_source_open)
    payload = b"private video"
    job_id = await upload_all(client, auth, payload)
    task = asyncio.create_task(complete(client, auth, job_id, payload))
    assert await asyncio.to_thread(hashing.wait, 5)

    assert (await client.delete(f"/v1/jobs/{job_id}", headers=auth)).status == 200
    assert not (env.work / job_id / "state.json").exists()

    release.set()
    assert (await task).status == 404
    await wait_until(lambda: not (env.work / job_id).exists())
    assert env.encoder.calls == []
    assert env.runner.busy is False
    assert (await client.get(f"/v1/jobs/{job_id}", headers=auth)).status == 404


async def test_delete_during_an_upload_removes_everything_when_the_upload_ends(client, auth, env):
    job_id, _ = await create_job(client, auth, 100)
    first_sent, release = asyncio.Event(), asyncio.Event()

    async def body():
        yield b"a" * 40
        first_sent.set()
        await release.wait()
        yield b"b" * 10

    task = asyncio.create_task(put(client, auth, job_id, body(), 0))
    await first_sent.wait()
    await asyncio.sleep(0.2)

    assert (await client.delete(f"/v1/jobs/{job_id}", headers=auth)).status == 200
    assert not (env.work / job_id / "state.json").exists()

    release.set()
    assert (await task).status == 404
    await wait_until(lambda: not (env.work / job_id).exists())
    assert (await client.get(f"/v1/jobs/{job_id}", headers=auth)).status == 404


async def test_delete_during_a_download_removes_everything_when_the_download_ends(client, auth, env):
    payload = b"v" * (48 * 1024 * 1024)
    job_id, done = await run_to_done(client, auth, payload)
    assert done["state"] == "done"

    response = await client.get(f"/v1/jobs/{job_id}/result", headers=auth)
    first = await response.content.read(1024)
    assert (await client.delete(f"/v1/jobs/{job_id}", headers=auth)).status == 200
    assert not (env.work / job_id / "state.json").exists()

    rest = await response.content.read()
    assert len(first) + len(rest) == len(payload)
    await wait_until(lambda: not (env.work / job_id).exists())
    assert (await client.get(f"/v1/jobs/{job_id}/result", headers=auth)).status == 404


async def test_a_deleted_job_is_never_saved_again_by_the_worker(client, auth, env):
    env.encoder.gate.clear()
    payload = b"going away"
    job_id = await upload_all(client, auth, payload)
    await complete(client, auth, job_id, payload)
    await asyncio.to_thread(env.encoder.started.wait, 5)

    assert (await client.delete(f"/v1/jobs/{job_id}", headers=auth)).status == 200
    assert not (env.work / job_id / "state.json").exists()
    env.encoder.gate.set()
    await wait_until(lambda: not (env.work / job_id).exists())
    assert env.runner.busy is False


@pytest.mark.parametrize("failure", [None, HelperError("It failed.")])
async def test_a_state_file_that_cannot_be_written_does_not_kill_the_worker(client, auth, env, monkeypatch, failure):
    env.encoder.fail = failure
    payload = b"disk full"
    job_id = await upload_all(client, auth, payload)
    real_save = env.store.save

    def disk_full(job):
        raise OSError(28, "No space left on device")

    monkeypatch.setattr(env.store, "save", disk_full)
    await complete(client, auth, job_id, payload)
    body = await wait_for_state(client, auth, job_id, "done", "failed")
    assert body["state"] == ("failed" if failure else "done")
    await wait_until(lambda: env.runner.busy is False)

    monkeypatch.setattr(env.store, "save", real_save)
    env.encoder.fail = None
    _, second = await run_to_done(client, auth, b"next one")
    assert second["state"] == "done"
    assert env.runner.busy is False


async def test_a_failure_while_cleaning_up_after_a_deleted_job_does_not_kill_the_worker(
    client, auth, env, monkeypatch
):
    env.encoder.spin_until_stopped = True
    payload = b"first"
    first = await upload_all(client, auth, payload)
    await complete(client, auth, first, payload)
    await wait_for_state(client, auth, first, "encoding")
    real_remove = env.store.remove_folder

    def broken(job):
        raise PermissionError("antivirus has it")

    monkeypatch.setattr(env.store, "remove_folder", broken)
    env.encoder.spin_until_stopped = False
    assert (await client.delete(f"/v1/jobs/{first}", headers=auth)).status == 200
    await wait_until(lambda: env.runner.busy is False)

    monkeypatch.setattr(env.store, "remove_folder", real_remove)
    _, second = await run_to_done(client, auth, b"second")
    assert second["state"] == "done"


STAMP = r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"


@pytest.fixture
def backup_root(tmp_path):
    root = tmp_path / "backup"
    root.mkdir()
    return root


@pytest.fixture
async def bclient(aiohttp_client, env, backup_root):
    env.runner = jobs.JobRunner(
        env.store, env.encoder, encoder_name="auto", full_speed=False, backup=BackupFolder(backup_root, "9.9.9")
    )
    return await aiohttp_client(build_app(env))


@pytest.fixture
async def bauth(bclient, env):
    return await pair(bclient, env)


async def create_backed(client, auth, payload, *, filename="IMG_0001.MOV", capture_date="2026-06-27T12:26:44Z",
                        albums=None, job_id=None):
    job_id = job_id or str(uuid.uuid4())
    body = {"job_id": job_id, "filename": filename, "size": len(payload), "preset": "balanced"}
    if capture_date is not None:
        body["capture_date"] = capture_date
    if albums is not None:
        body["albums"] = albums
    response = await client.post("/v1/jobs", json=body, headers=auth)
    assert response.status == 200, await response.text()
    assert (await put(client, auth, job_id, payload, 0)).status == 200
    return job_id


async def send_backed(client, auth, payload, **kw):
    job_id = await create_backed(client, auth, payload, **kw)
    assert (await complete(client, auth, job_id, payload)).status == 200
    return job_id, await wait_for_state(client, auth, job_id, "done", "failed")


def backup_files(root):
    return sorted(p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file())


async def test_the_original_is_backed_up_before_encoding_and_the_encoder_reads_the_stored_copy(
    bclient, bauth, env, backup_root
):
    env.encoder.gate.clear()
    payload = b"the only original" * 100
    job_id = await create_backed(bclient, bauth, payload, albums=["Trip"])
    await complete(bclient, bauth, job_id, payload)
    assert await asyncio.to_thread(env.encoder.started.wait, 5)

    stored = backup_root / "2026" / "2026-06" / "IMG_0001.MOV"
    assert stored.read_bytes() == payload
    assert env.encoder.sources == [stored]
    assert not (env.work / job_id / "source.mov").exists()
    env.encoder.gate.set()

    done = await wait_for_state(bclient, bauth, job_id, "done")
    digest = hashlib.sha256(payload).hexdigest()
    assert set(done["backup"]) == {"relative_path", "sha256", "backed_up_at"}
    assert (done["backup"]["relative_path"], done["backup"]["sha256"]) == ("2026/2026-06/IMG_0001.MOV", digest)
    assert isinstance(done["backup"]["backed_up_at"], str)
    assert re.fullmatch(STAMP, done["backup"]["backed_up_at"])
    assert done["error_code"] is None
    note = json.loads((backup_root / "2026" / "2026-06" / "IMG_0001.MOV.json").read_text(encoding="utf-8"))
    assert note == {
        "sha256": digest, "size": len(payload), "original_filename": "IMG_0001.MOV",
        "capture_date": "2026-06-27T12:26:44+00:00", "albums": ["Trip"],
        "backed_up_at": done["backup"]["backed_up_at"], "helper_version": "9.9.9",
    }
    result = await bclient.get(f"/v1/jobs/{job_id}/result", headers=bauth)
    assert await result.read() == payload
    assert stored.read_bytes() == payload


async def test_status_reports_the_backup_folder(bclient, bauth, monkeypatch):
    monkeypatch.setattr(backup, "free_bytes", lambda path: 77 * GB)
    body = await (await bclient.get("/v1/status", headers=bauth)).json()
    assert (body["backup_enabled"], body["backup_free_bytes"]) == (True, 77 * GB)


async def test_status_says_null_free_bytes_when_the_backup_drive_is_gone(bclient, bauth, monkeypatch):
    def gone(path):
        raise FileNotFoundError(path)

    monkeypatch.setattr(backup, "free_bytes", gone)
    body = await (await bclient.get("/v1/status", headers=bauth)).json()
    assert (body["backup_enabled"], body["backup_free_bytes"]) == (True, None)


async def test_without_a_capture_date_the_original_goes_to_undated(bclient, bauth, backup_root):
    _, done = await send_backed(bclient, bauth, b"no date", capture_date=None)
    assert done["backup"]["relative_path"] == "undated/IMG_0001.MOV"
    note = json.loads((backup_root / "undated" / "IMG_0001.MOV.json").read_text(encoding="utf-8"))
    assert (note["capture_date"], note["albums"]) == (None, None)


async def test_a_same_name_with_other_content_gets_a_suffix_and_a_same_hash_is_reused(bclient, bauth, backup_root):
    _, first = await send_backed(bclient, bauth, b"first video")
    second_id, second = await send_backed(bclient, bauth, b"second video")
    _, again = await send_backed(bclient, bauth, b"first video")

    assert first["backup"]["relative_path"] == "2026/2026-06/IMG_0001.MOV"
    assert second["backup"]["relative_path"] == f"2026/2026-06/IMG_0001-{second_id[:8]}.MOV"
    assert again["backup"]["relative_path"] == first["backup"]["relative_path"]
    assert (backup_root / "2026" / "2026-06" / "IMG_0001.MOV").read_bytes() == b"first video"
    assert backup_files(backup_root) == sorted([
        "2026/2026-06/IMG_0001.MOV", "2026/2026-06/IMG_0001.MOV.json",
        f"2026/2026-06/IMG_0001-{second_id[:8]}.MOV", f"2026/2026-06/IMG_0001-{second_id[:8]}.MOV.json",
    ])


async def test_an_untrusted_file_name_stays_inside_the_backup_folder(bclient, bauth, backup_root, tmp_path):
    _, done = await send_backed(bclient, bauth, b"sneaky", filename="..\\..\\evil.mov")
    assert done["backup"]["relative_path"] == "2026/2026-06/evil.mov"
    assert not (tmp_path / "evil.mov").exists()
    assert backup_files(backup_root) == ["2026/2026-06/evil.mov", "2026/2026-06/evil.mov.json"]


async def test_a_full_backup_drive_fails_the_job_before_any_encode(bclient, bauth, env, backup_root, monkeypatch):
    payload = b"too big for the drive"
    job_id = await create_backed(bclient, bauth, payload)
    monkeypatch.setattr(backup, "free_bytes", lambda path: 3)
    await complete(bclient, bauth, job_id, payload)
    body = await wait_for_state(bclient, bauth, job_id, "done", "failed")

    assert (body["state"], body["error_code"], body["backup"]) == ("failed", "backup_failed", None)
    assert "full" in body["error"]
    assert env.encoder.calls == []
    assert backup_files(backup_root) == []
    assert (env.work / job_id / "source.mov").read_bytes() == payload


async def test_a_backup_folder_the_helper_may_not_write_fails_the_job(bclient, bauth, env, backup_root, monkeypatch):
    def refuse(path):
        raise PermissionError(13, "Access is denied", str(path))

    monkeypatch.setattr(backup, "_create", refuse)
    _, body = await send_backed(bclient, bauth, b"read-only")
    assert (body["state"], body["error_code"]) == ("failed", "backup_failed")
    assert "may not write" in body["error"]
    assert str(backup_root) not in body["error"]
    assert env.encoder.calls == []
    assert backup_files(backup_root) == []


async def test_an_unexpected_backup_crash_is_a_backup_failure(bclient, bauth, env, monkeypatch):
    def boom(*args, **kwargs):
        raise RuntimeError("secret detail")

    monkeypatch.setattr(BackupFolder, "store", boom)
    _, body = await send_backed(bclient, bauth, b"crash")
    assert (body["state"], body["error_code"]) == ("failed", "backup_failed")
    assert "secret" not in body["error"]
    assert env.encoder.calls == []


async def test_creating_a_job_is_a_507_when_the_backup_drive_is_short(bclient, bauth, env, monkeypatch):
    monkeypatch.setattr(jobs, "free_bytes", lambda path: 100 * GB)
    monkeypatch.setattr(backup, "free_bytes", lambda path: 2 * GB)
    _, fits = await create_job(bclient, bauth, 1 * GB)
    assert fits.status == 200
    job_id, refused = await create_job(bclient, bauth, 1 * GB + 1)
    assert refused.status == 507
    assert "backup" in (await refused.json())["error"]
    assert env.store.get(job_id) is None


async def test_creating_a_job_reserves_backup_room_for_every_job_not_yet_backed_up(bclient, bauth, env, monkeypatch):
    monkeypatch.setattr(jobs, "free_bytes", lambda path: 100 * GB)
    monkeypatch.setattr(backup, "free_bytes", lambda path: jobs.SPACE_RESERVE + 150)
    payload = b"a" * 100
    first = await create_backed(bclient, bauth, payload)
    assert (await create_job(bclient, bauth, 50))[1].status == 200
    job_id, refused = await create_job(bclient, bauth, 1)
    assert refused.status == 507
    assert "backup" in (await refused.json())["error"]
    assert env.store.get(job_id) is None

    await complete(bclient, bauth, first, payload)
    assert (await wait_for_state(bclient, bauth, first, "done", "failed"))["state"] == "done"
    assert (await create_job(bclient, bauth, 1, job_id))[1].status == 200


async def test_once_backed_up_a_job_reserves_only_room_for_its_result_on_the_work_drive(
    bclient, bauth, env, monkeypatch
):
    monkeypatch.setattr(jobs, "free_bytes", lambda path: jobs.SPACE_RESERVE + 300)
    env.encoder.gate.clear()
    payload = b"v" * 100
    first, response = await create_job(bclient, bauth, len(payload))
    assert response.status == 200
    seen = [env.store.reserved()[0]]
    assert (await put(bclient, bauth, first, payload, 0)).status == 200
    seen.append(env.store.reserved()[0])
    await complete(bclient, bauth, first, payload)
    assert await asyncio.to_thread(env.encoder.started.wait, 5)
    assert env.store.get(first).backup is not None and not (env.work / first / "source.mov").exists()
    seen.append(env.store.reserved()[0])
    assert seen == [200, 100, 100]

    assert (await create_job(bclient, bauth, 100))[1].status == 200
    env.encoder.gate.set()
    await wait_for_state(bclient, bauth, first, "done")


def test_a_backed_up_job_whose_work_copy_is_still_there_reserves_room_for_its_result(tmp_path):
    store = jobs.JobStore(tmp_path)
    job = store.create(str(uuid.uuid4()), ".mov", 100, "balanced")
    job.source_path.write_bytes(b"x" * 100)
    job.state = "encoding"
    assert store.reserved()[0] == 100

    # The unlink of the work copy failed, or has not happened yet.
    job.backup = {"relative_path": "undated/a.mov", "sha256": "ab" * 32, "backed_up_at": "2026-11-29T10:00:00Z"}
    assert store.reserved()[0] == 100
    job.result_path.write_bytes(b"r" * 40)
    assert store.reserved()[0] == 60


async def test_a_backup_in_progress_reserves_only_what_it_has_still_to_write(bclient, bauth, env, monkeypatch):
    real = backup._create
    writing, release = threading.Event(), threading.Event()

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
    payload = b"p" * (backup.CHUNK + backup.CHUNK // 2)
    job_id = await create_backed(bclient, bauth, payload)
    assert env.store.reserved(env.runner.backup.written)[1] == len(payload)
    await complete(bclient, bauth, job_id, payload)
    assert await asyncio.to_thread(writing.wait, 5)

    assert env.store.reserved(env.runner.backup.written)[1] == len(payload) - backup.CHUNK
    release.set()
    assert (await wait_for_state(bclient, bauth, job_id, "done", "failed"))["state"] == "done"
    assert env.store.reserved(env.runner.backup.written)[1] == 0


async def test_two_backups_never_run_at_once_and_go_in_submission_order(bclient, bauth, env, monkeypatch):
    real = BackupFolder.store
    first, second = str(uuid.uuid4()), str(uuid.uuid4())
    first_in, let_first_go = threading.Event(), threading.Event()
    log = []

    def tracked(self, source, **kwargs):
        log.append(("start", kwargs["job_id"]))
        if kwargs["job_id"] == first:
            first_in.set()
            assert let_first_go.wait(10)
        try:
            return real(self, source, **kwargs)
        finally:
            log.append(("end", kwargs["job_id"]))

    monkeypatch.setattr(BackupFolder, "store", tracked)
    for job_id, name in ((first, "A.MOV"), (second, "B.MOV")):
        payload = name.encode() * 10
        await create_backed(bclient, bauth, payload, filename=name, job_id=job_id)
        assert (await complete(bclient, bauth, job_id, payload)).status == 200

    assert await asyncio.to_thread(first_in.wait, 5)
    await wait_until(lambda: waiting_for(env, second) == {"backup"})
    assert await state_of(bclient, bauth, second) == "queued"
    let_first_go.set()
    for job_id in (first, second):
        assert (await wait_for_state(bclient, bauth, job_id, "done", "failed"))["state"] == "done"
    assert log == [("start", first), ("end", first), ("start", second), ("end", second)]


async def test_creating_a_job_is_refused_when_the_backup_drive_is_unreachable(bclient, bauth, env, monkeypatch):
    def gone(path):
        raise FileNotFoundError(path)

    monkeypatch.setattr(backup, "free_bytes", gone)
    job_id, refused = await create_job(bclient, bauth, 10)
    assert refused.status == 503
    assert env.store.get(job_id) is None


async def test_without_a_backup_folder_the_backup_drive_is_never_asked(client, auth, monkeypatch):
    monkeypatch.setattr(backup, "free_bytes", lambda path: pytest.fail("no backup folder is set"))
    _, response = await create_job(client, auth, 10)
    assert response.status == 200


async def test_deleting_a_job_leaves_its_backup(bclient, bauth, env, backup_root):
    job_id, done = await send_backed(bclient, bauth, b"keep me")
    before = {p: p.read_bytes() for p in backup_root.rglob("*") if p.is_file()}
    assert (await bclient.delete(f"/v1/jobs/{job_id}", headers=bauth)).status == 200
    assert not (env.work / job_id).exists()
    assert {p: p.read_bytes() for p in backup_root.rglob("*") if p.is_file()} == before
    assert len(before) == 2


async def test_deleting_a_job_while_it_is_being_backed_up_leaves_no_partial_and_never_encodes(
    bclient, bauth, env, backup_root, monkeypatch
):
    real = backup._create
    writing, release = threading.Event(), threading.Event()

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
    payload = b"deleted mid-copy"
    job_id = await create_backed(bclient, bauth, payload)
    await complete(bclient, bauth, job_id, payload)
    assert await asyncio.to_thread(writing.wait, 5)

    assert (await bclient.delete(f"/v1/jobs/{job_id}", headers=bauth)).status == 200
    release.set()
    await wait_until(lambda: not (env.work / job_id).exists() and env.runner.busy is False)
    assert backup_files(backup_root) == []
    assert env.encoder.calls == []


@pytest.mark.parametrize("extra", [
    {"capture_date": 1719490000}, {"capture_date": ["2026"]}, {"albums": "Trip"}, {"albums": [1]}, {"albums": {}},
])
async def test_a_capture_date_or_album_list_of_the_wrong_json_type_is_a_400(client, auth, env, extra):
    job_id = str(uuid.uuid4())
    body = {"job_id": job_id, "filename": "a.mov", "size": 10, "preset": "balanced", **extra}
    assert (await client.post("/v1/jobs", json=body, headers=auth)).status == 400
    assert env.store.get(job_id) is None


@pytest.mark.parametrize("extra", [
    {"capture_date": "yesterday"}, {"capture_date": "2026-13-01T00:00:00Z"}, {"capture_date": "0001-01-01T00:00:00Z"},
    {"albums": ["x" * 5000]}, {"albums": [f"a{n}" for n in range(1500)]},
])
async def test_unusual_metadata_never_blocks_a_conversion(client, auth, extra):
    body = {"job_id": str(uuid.uuid4()), "filename": "a.mov", "size": 10, "preset": "balanced", **extra}
    assert (await client.post("/v1/jobs", json=body, headers=auth)).status == 200


async def test_a_corrupt_capture_date_is_backed_up_as_undated_with_trimmed_albums(bclient, bauth, backup_root):
    _, done = await send_backed(bclient, bauth, b"odd metadata", capture_date="2026-13-45T99:00:00Z",
                                albums=["y" * 5000, "Trip"])
    assert (done["state"], done["backup"]["relative_path"]) == ("done", "undated/IMG_0001.MOV")
    note = json.loads((backup_root / "undated" / "IMG_0001.MOV.json").read_text(encoding="utf-8"))
    assert note["capture_date"] is None
    assert note["albums"] == ["y" * backup.MAX_ALBUM_CHARS, "Trip"]


async def test_the_backup_drive_is_asked_for_free_space_off_the_event_loop(bclient, bauth, monkeypatch):
    loop_thread = threading.get_ident()
    seen = []
    monkeypatch.setattr(backup, "free_bytes", lambda path: seen.append(threading.get_ident()) or 50 * GB)
    monkeypatch.setattr(jobs, "free_bytes", lambda path: 50 * GB)
    assert (await bclient.get("/v1/status", headers=bauth)).status == 200
    assert (await create_job(bclient, bauth, 10))[1].status == 200
    assert len(seen) == 2 and loop_thread not in seen


async def test_a_repeated_create_while_the_backup_drive_answers_slowly_is_still_a_200(bclient, bauth, monkeypatch):
    def slow(path):
        time.sleep(0.2)
        return 50 * GB

    monkeypatch.setattr(backup, "free_bytes", slow)
    monkeypatch.setattr(jobs, "free_bytes", lambda path: 50 * GB)
    job_id = str(uuid.uuid4())
    body = {"job_id": job_id, "filename": "a.mov", "size": 10, "preset": "balanced"}
    first, second = await asyncio.gather(
        bclient.post("/v1/jobs", json=body, headers=bauth), bclient.post("/v1/jobs", json=body, headers=bauth)
    )
    assert (first.status, second.status) == (200, 200)
    assert await first.json() == await second.json() == {"received": 0}


async def test_deleting_a_job_while_its_note_is_written_leaves_the_backup_and_never_encodes(
    bclient, bauth, env, backup_root, monkeypatch
):
    real = BackupFolder._write_note
    writing, release = threading.Event(), threading.Event()

    def slow_note(self, path, note):
        writing.set()
        assert release.wait(5)
        return real(self, path, note)

    monkeypatch.setattr(BackupFolder, "_write_note", slow_note)
    payload = b"note in progress"
    job_id = await create_backed(bclient, bauth, payload)
    await complete(bclient, bauth, job_id, payload)
    assert await asyncio.to_thread(writing.wait, 5)

    assert (await bclient.delete(f"/v1/jobs/{job_id}", headers=bauth)).status == 200
    release.set()
    await wait_until(lambda: not (env.work / job_id).exists() and env.runner.busy is False)
    assert env.encoder.calls == []
    assert backup_files(backup_root) == ["2026/2026-06/IMG_0001.MOV", "2026/2026-06/IMG_0001.MOV.json"]
    assert (backup_root / "2026" / "2026-06" / "IMG_0001.MOV").read_bytes() == payload


async def test_deleting_a_job_during_its_encode_leaves_the_backup(bclient, bauth, env, backup_root):
    env.encoder.spin_until_stopped = True
    payload = b"encoding now"
    job_id = await create_backed(bclient, bauth, payload)
    await complete(bclient, bauth, job_id, payload)
    await wait_for_state(bclient, bauth, job_id, "encoding")

    assert (await bclient.delete(f"/v1/jobs/{job_id}", headers=bauth)).status == 200
    assert await asyncio.to_thread(env.encoder.stopped.wait, 5)
    await wait_until(lambda: not (env.work / job_id).exists() and env.runner.busy is False)
    assert backup_files(backup_root) == ["2026/2026-06/IMG_0001.MOV", "2026/2026-06/IMG_0001.MOV.json"]
    assert (backup_root / "2026" / "2026-06" / "IMG_0001.MOV").read_bytes() == payload


async def test_a_null_capture_date_and_albums_are_accepted(client, auth):
    body = {"job_id": str(uuid.uuid4()), "filename": "a.mov", "size": 10, "preset": "balanced",
            "capture_date": None, "albums": None}
    assert (await client.post("/v1/jobs", json=body, headers=auth)).status == 200


async def test_without_a_backup_folder_the_capture_date_and_albums_change_nothing(client, auth, env, tmp_path):
    payload = b"plain"
    job_id = str(uuid.uuid4())
    body = {"job_id": job_id, "filename": "IMG.MOV", "size": len(payload), "preset": "balanced",
            "capture_date": "2026-06-27T12:26:44Z", "albums": ["Trip"]}
    assert (await client.post("/v1/jobs", json=body, headers=auth)).status == 200
    await put(client, auth, job_id, payload, 0)
    await complete(client, auth, job_id, payload)
    done = await wait_for_state(client, auth, job_id, "done")
    assert (done["backup"], done["error_code"]) == (None, None)
    assert env.encoder.sources == [env.work / job_id / "source.mov"]
    assert not (tmp_path / "2026").exists()


TIMINGS_KEYS = {"backup_s", "probe_s", "encode_s", "score_s"}


async def test_the_status_carries_the_time_each_stage_took(client, auth, env):
    env.encoder.report = EncodeReport(
        "av1_nvenc", 31, 2, True, 11, 90, 300.0, 97.4, 94.8,
        probe_seconds=21.04, encode_seconds=[30.51, 29.9], score_seconds=[40.0, 41.26],
    )
    _, done = await run_to_done(client, auth, b"timed video")
    assert done["state"] == "done"
    assert done["timings"] == {"backup_s": None, "probe_s": 21.0, "encode_s": [30.5, 29.9], "score_s": [40.0, 41.3]}
    assert (done["encoder"], done["quality"], done["vmaf_mean"], done["vmaf_p1"]) == ("av1_nvenc", 31, 97.4, 94.8)


async def test_the_backup_is_timed_as_soon_as_it_is_done(bclient, bauth, env):
    env.encoder.gate.clear()
    payload = b"original" * 100
    job_id = await create_backed(bclient, bauth, payload)
    await complete(bclient, bauth, job_id, payload)
    assert await asyncio.to_thread(env.encoder.started.wait, 5)
    encoding = await (await bclient.get(f"/v1/jobs/{job_id}", headers=bauth)).json()
    env.encoder.gate.set()
    done = await wait_for_state(bclient, bauth, job_id, "done")
    for body in (encoding, done):
        assert set(body["timings"]) == TIMINGS_KEYS
        assert isinstance(body["timings"]["backup_s"], float) and body["timings"]["backup_s"] >= 0
    assert done["timings"]["backup_s"] == encoding["timings"]["backup_s"]
    assert (encoding["timings"]["encode_s"], encoding["timings"]["score_s"]) == ([], [])


async def test_a_failed_job_still_reports_the_timings_shape(client, auth, env):
    env.encoder.fail = HelperError("ffmpeg stopped with an error while encoding: boom")
    _, body = await run_to_done(client, auth)
    assert body["state"] == "failed"
    assert body["timings"] == {"backup_s": None, "probe_s": None, "encode_s": [], "score_s": []}


def test_timings_survive_a_restart_and_old_state_files_have_none(tmp_path):
    store = jobs.JobStore(tmp_path)
    timed = store.create(str(uuid.uuid4()), ".mov", 5, "balanced")
    timed.state, timed.timings = "failed", {"backup_s": 1.5, "probe_s": None, "encode_s": [2.0], "score_s": [3.0]}
    store.save(timed)
    old = store.create(str(uuid.uuid4()), ".mov", 5, "balanced")
    raw = json.loads(old.state_path.read_text())
    raw.pop("timings", None)
    old.state_path.write_text(json.dumps(raw))
    revived = jobs.JobStore(tmp_path)
    revived.load()
    assert revived.get(timed.id).status()["timings"] == timed.timings
    assert revived.get(old.id).status()["timings"] == {"backup_s": None, "probe_s": None, "encode_s": [], "score_s": []}


def test_a_restart_after_the_backup_keeps_reporting_it_and_never_touches_the_folder(tmp_path, backup_root):
    store = jobs.JobStore(tmp_path / "work")
    job = store.create(str(uuid.uuid4()), ".mov", 5, "balanced", filename="a.mov")
    stored = backup_root / "undated" / "a.mov"
    stored.parent.mkdir()
    stored.write_bytes(b"12345")
    job.state = "encoding"
    job.backup = {"relative_path": "undated/a.mov", "sha256": "ab" * 32, "backed_up_at": "2026-11-29T10:00:00Z"}
    store.save(job)

    revived = jobs.JobStore(tmp_path / "work")
    revived.load()

    status = revived.get(job.id).status()
    assert (status["state"], status["error_code"]) == ("failed", "restarted")
    assert status["backup"] == job.backup
    assert stored.read_bytes() == b"12345"


def test_a_lost_result_is_result_gone(tmp_path):
    store = jobs.JobStore(tmp_path)
    job = store.create(str(uuid.uuid4()), ".mov", 5, "balanced")
    job.state = "done"
    store.save(job)
    revived = jobs.JobStore(tmp_path)
    revived.load()
    status = revived.get(job.id).status()
    assert (status["state"], status["error"], status["error_code"]) == (
        "failed", "The converted video is no longer on this PC.", "result_gone"
    )


@pytest.mark.parametrize(("error", "code"), [
    ("The helper restarted during this job.", "restarted"),
    ("The converted video is no longer on this PC.", "result_gone"),
    ("unsupported: This video is vp9.", "unsupported"),
    ("ffmpeg was not found.", "encode_failed"),
])
def test_a_failure_saved_before_error_codes_existed_gets_one(tmp_path, error, code):
    store = jobs.JobStore(tmp_path)
    job = store.create(str(uuid.uuid4()), ".mov", 5, "balanced")
    raw = json.loads(job.state_path.read_text())
    raw.update(state="failed", error=error)
    raw.pop("error_code", None)
    job.state_path.write_text(json.dumps(raw))
    revived = jobs.JobStore(tmp_path)
    revived.load()
    assert revived.get(job.id).status()["error_code"] == code
