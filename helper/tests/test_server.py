import asyncio
import hashlib
import json
import os
import shutil
import ssl
import threading
import time
import uuid
from types import SimpleNamespace

import aiohttp
import pytest
from aiohttp import web

from lgallery_helper import jobs, pairing, server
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
        self.report: EncodeReport | None = None
        self.stopped = threading.Event()
        self._active = 0
        self.max_active = 0
        self._lock = threading.Lock()

    def __call__(self, src, dst, preset, encoder, full_speed, on_progress, on_stage):
        with self._lock:
            self._active += 1
            self.max_active = max(self.max_active, self._active)
        self.calls.append((src.name, preset, encoder, full_speed))
        try:
            self.started.set()
            for stage in self.report_stages:
                on_stage(stage)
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
            with self._lock:
                self._active -= 1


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
    assert set(body) == {"helper_version", "encoders", "busy", "free_bytes"}
    assert body["encoders"] == ["av1_nvenc", "libsvtav1"]
    assert body["busy"] is False
    assert body["free_bytes"] == 123_456_789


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
        "met_target": True, "vmaf_mean": 97.4, "vmaf_p1": 94.8, "error": None,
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

    second_payload = b"second"
    second = await upload_all(client, auth, second_payload)
    await complete(client, auth, second, second_payload)
    assert (await (await client.get(f"/v1/jobs/{second}", headers=auth)).json())["state"] == "queued"

    env.encoder.spin_until_stopped = False
    assert (await client.delete(f"/v1/jobs/{first}", headers=auth)).status == 200
    assert (await client.get(f"/v1/jobs/{first}", headers=auth)).status == 404
    assert await asyncio.to_thread(env.encoder.stopped.wait, 5)

    assert (await wait_for_state(client, auth, second, "done"))["state"] == "done"
    for _ in range(100):
        if not (env.work / first).exists():
            break
        await asyncio.sleep(0.05)
    assert not (env.work / first).exists()


async def test_a_queued_job_that_is_deleted_never_runs(client, auth, env):
    env.encoder.gate.clear()
    a, b = b"aaaa", b"bbbb"
    first = await upload_all(client, auth, a)
    await complete(client, auth, first, a)
    await asyncio.to_thread(env.encoder.started.wait, 5)
    second = await upload_all(client, auth, b)
    await complete(client, auth, second, b)

    assert (await client.delete(f"/v1/jobs/{second}", headers=auth)).status == 200
    env.encoder.gate.set()
    await wait_for_state(client, auth, first, "done")
    await asyncio.sleep(0.2)
    assert len(env.encoder.calls) == 1
    assert not (env.work / second).exists()


async def test_one_encode_runs_at_a_time_in_the_order_they_were_queued(client, auth, env):
    env.encoder.gate.clear()
    ids = []
    for index in range(3):
        payload = f"clip {index}".encode()
        job_id = await upload_all(client, auth, payload)
        await complete(client, auth, job_id, payload)
        ids.append(job_id)
        await asyncio.sleep(0.02)
    assert (await (await client.get("/v1/status", headers=auth)).json())["busy"] is True
    env.encoder.gate.set()
    for job_id in ids:
        await wait_for_state(client, auth, job_id, "done")

    assert env.encoder.max_active == 1
    assert [c[0] for c in env.encoder.calls] == ["source.mov"] * 3
    assert (await (await client.get("/v1/status", headers=auth)).json())["busy"] is False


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
    assert body["result_size"] is None


async def test_other_failures_carry_the_helper_message(client, auth, env):
    env.encoder.fail = HelperError("ffmpeg was not found.")
    _, body = await run_to_done(client, auth)
    assert (body["state"], body["error"]) == ("failed", "ffmpeg was not found.")


async def test_a_crash_in_the_encoder_is_a_plain_failure_not_a_dead_worker(client, auth, env):
    env.encoder.fail = RuntimeError("boom with /secret/path")
    _, body = await run_to_done(client, auth)
    assert body["state"] == "failed"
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
