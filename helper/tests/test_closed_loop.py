from pathlib import Path
from types import SimpleNamespace

import pytest

from lgallery_helper import encode
from lgallery_helper.encode import EncodeFailed, encode_to_target
from lgallery_helper.priority import background_popen_kwargs, worker_threads
from lgallery_helper.ffmpeg import NO_AV1_ENCODER, HelperError, MediaInfo, Packets, Tools
from lgallery_helper.vmaf import VmafScore

SOURCE_FRAMES = 90
BALANCED = (97.0, 94.5)
NVENC_START = encode.START_QUALITY["av1_nvenc"]["balanced"]


def make_info(**changes) -> MediaInfo:
    fields = dict(
        video_codec="h264", width=1280, height=720, pix_fmt="yuv420p", rotation=0,
        color_primaries=None, color_trc=None, colorspace=None, color_range=None,
        frame_count=SOURCE_FRAMES, duration=3.0, audio_codecs=["aac"],
    )
    fields.update(changes)
    return MediaInfo(**fields)


class Rig:
    """Replaces ffmpeg, ffprobe and VMAF so only the closed loop and the clean-up run."""

    def __init__(self, monkeypatch, tmp_path):
        self.src = tmp_path / "in.mp4"
        self.src.write_bytes(b"original")
        self.dst = tmp_path / "out.mp4"
        self.folder = tmp_path
        self.scores: list[VmafScore] = []
        self.encodes: list[tuple[str, int]] = []
        self.frames = SOURCE_FRAMES
        self.fail_encoders: set[str] = set()
        self.fail_on_call: int | None = None
        self.vmaf_error: Exception | None = None
        self.usable = ["libsvtav1"]
        self.usable_calls = 0
        self.vmaf_priorities: list[bool] = []
        self.commands: list[list[str]] = []
        self.popen_kwargs: list[dict] = []
        self.stages: list[str] = []
        self.duration = 3.0
        self.frame_counts: list[int] = []
        self.frame_times = [i / 30 for i in range(SOURCE_FRAMES)]
        self.cut = 0
        self.all_frames: list[bool] = []

        monkeypatch.setattr(encode, "find_tools", lambda: Tools(Path("ffmpeg"), Path("ffprobe")))
        monkeypatch.setattr(encode, "probe", self._probe)
        monkeypatch.setattr(encode, "_run_encode", self._run_encode)
        monkeypatch.setattr(encode.vmaf, "score", self._score)
        monkeypatch.setattr(encode, "usable_av1_encoders", self._usable)
        monkeypatch.setattr(
            encode, "video_packets",
            lambda tools, path: Packets(0.0, list(self.frame_times), [1] * len(self.frame_times), self.cut),
        )

    def _usable(self, tools):
        self.usable_calls += 1
        return list(self.usable)

    def _probe(self, path):
        if Path(path) == self.src:
            return make_info(duration=self.duration)
        frames = self.frame_counts.pop(0) if self.frame_counts else self.frames
        return make_info(frame_count=frames, video_codec="av1")

    def _run_encode(self, cmd, duration, popen_kwargs, on_progress):
        encoder = cmd[cmd.index("-c:v") + 1]
        quality = int(cmd[cmd.index("-crf" if encoder == "libsvtav1" else "-cq") + 1])
        self.encodes.append((encoder, quality))
        self.commands.append(cmd)
        self.popen_kwargs.append(popen_kwargs)
        if encoder in self.fail_encoders or self.fail_on_call == len(self.encodes):
            raise EncodeFailed("ffmpeg stopped with an error while encoding: boom")
        Path(cmd[-1]).write_bytes(f"{encoder}-q{quality}".encode())

    def _score(self, tools, distorted, reference, threads, subsample=5, full_speed=False, all_frames=False):
        self.vmaf_priorities.append(full_speed)
        self.all_frames.append(all_frames)
        if self.vmaf_error:
            raise self.vmaf_error
        return self.scores.pop(0)

    def qualities(self):
        return [q for _, q in self.encodes]

    def leftovers(self):
        return sorted(p.name for p in self.folder.iterdir() if p.name not in ("in.mp4", "out.mp4"))


@pytest.fixture
def rig(monkeypatch, tmp_path):
    return Rig(monkeypatch, tmp_path)


def good():
    return VmafScore(mean=98.0, p1=96.0, frames=18)


def short(mean=96.8, p1=94.2):
    return VmafScore(mean=mean, p1=p1, frames=18)


def test_first_attempt_that_meets_the_target_is_returned_as_is(rig):
    rig.scores = [good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.encodes == [("libsvtav1", 26)]
    assert (report.attempts, report.quality, report.met_target) == (1, 26, True)
    assert (report.vmaf_mean, report.vmaf_p1, report.frames) == (98.0, 96.0, SOURCE_FRAMES)
    assert report.size == rig.dst.stat().st_size
    assert rig.dst.read_bytes() == b"libsvtav1-q26"
    assert rig.leftovers() == []


def test_each_attempt_gets_the_originals_audio_edits_before_it_is_checked(rig, monkeypatch):
    rig.scores = [short(), good()]
    seen = []
    monkeypatch.setattr(
        encode, "copy_edits", lambda src, part: seen.append((src, part.name, part.read_bytes()))
    )
    encode_to_target(rig.src, rig.dst, "balanced")
    assert seen == [
        (rig.src, ".out.attempt1.mp4", b"libsvtav1-q26"),
        (rig.src, ".out.attempt2.mp4", b"libsvtav1-q23"),
    ]


def test_a_video_whose_edit_list_cuts_frames_off_is_read_and_scored_whole(rig):
    rig.scores = [good()]
    rig.cut = 1
    encode_to_target(rig.src, rig.dst, "balanced")
    reader = list(encode.ALL_FRAMES)
    at = rig.commands[0].index("-i")
    assert reader == [flag for flag in rig.commands[0][:at] if flag in reader]
    assert rig.all_frames == [True]


def test_other_videos_are_read_as_ffmpeg_reads_them(rig):
    rig.scores = [good()]
    encode_to_target(rig.src, rig.dst, "balanced")
    assert encode.ALL_FRAMES[0] not in rig.commands[0]
    assert rig.all_frames == [False]


def test_each_attempt_announces_encoding_then_scoring(rig):
    rig.scores = [short(), good()]
    stages = []
    encode_to_target(rig.src, rig.dst, "balanced", on_stage=stages.append)
    assert stages == ["encoding", "scoring", "encoding", "scoring"]


def test_a_stage_hook_that_raises_stops_the_encode_and_cleans_up(rig):
    class Stop(Exception):
        pass

    def hook(stage):
        if stage == "scoring":
            raise Stop

    with pytest.raises(Stop):
        encode_to_target(rig.src, rig.dst, "balanced", on_stage=hook)
    assert rig.leftovers() == []
    assert not rig.dst.exists()


def test_a_narrow_miss_lowers_the_quality_number_by_one_step(rig):
    rig.scores = [short(), good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.qualities() == [26, 23]
    assert (report.attempts, report.quality, report.met_target) == (2, 23, True)
    assert rig.dst.read_bytes() == b"libsvtav1-q23"
    assert rig.leftovers() == []


def test_third_attempt_can_still_meet_the_target(rig):
    rig.scores = [short(), short(), good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.qualities() == [26, 23, 20]
    assert (report.attempts, report.met_target) == (3, True)


def test_target_never_met_returns_the_last_attempt_and_says_so(rig):
    rig.scores = [short(96.5, 94.0), short(96.6, 94.1), short(96.7, 94.2)]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.qualities() == [26, 23, 20]
    assert (report.attempts, report.quality, report.met_target) == (3, 20, False)
    assert (report.vmaf_mean, report.vmaf_p1) == (96.7, 94.2)
    assert rig.dst.read_bytes() == b"libsvtav1-q20"
    assert rig.leftovers() == []


@pytest.mark.parametrize(
    "mean,p1",
    [(96.9, 99.0), (99.0, 94.4), (97.0, 94.5)],
    ids=["mean misses", "worst 1% misses", "exactly on target meets"],
)
def test_each_number_is_judged_on_its_own(rig, mean, p1):
    rig.scores = [VmafScore(mean, p1, 18), good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert report.attempts == (1 if (mean, p1) == BALANCED else 2)


def test_quality_never_goes_below_ten_and_the_loop_stops_there(rig, monkeypatch):
    monkeypatch.setitem(encode.START_QUALITY, "libsvtav1", {"balanced": 12, "smaller": 12})
    rig.scores = [short(), short(), short()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.qualities() == [12, 10]
    assert (report.attempts, report.quality, report.met_target) == (2, 10, False)
    assert rig.leftovers() == []


def test_smaller_preset_has_its_own_start_and_target(rig):
    rig.scores = [VmafScore(96.2, 93.6, 18)]
    report = encode_to_target(rig.src, rig.dst, "smaller")
    assert rig.qualities() == [30]
    assert report.met_target is True


def test_ffmpeg_failure_leaves_no_dst_and_no_leftovers(rig):
    rig.fail_on_call = 2
    rig.scores = [short()]
    with pytest.raises(HelperError, match="boom"):
        encode_to_target(rig.src, rig.dst, "balanced")
    assert not rig.dst.exists()
    assert rig.leftovers() == []


def test_a_failed_run_does_not_touch_an_existing_dst(rig):
    rig.dst.write_bytes(b"earlier result")
    rig.fail_on_call = 2
    rig.scores = [short()]
    with pytest.raises(HelperError):
        encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.dst.read_bytes() == b"earlier result"
    assert rig.leftovers() == []


def test_a_successful_run_replaces_an_existing_dst(rig):
    rig.dst.write_bytes(b"earlier result")
    rig.scores = [good()]
    encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.dst.read_bytes() == b"libsvtav1-q26"


def test_vmaf_failure_leaves_nothing_behind(rig):
    rig.vmaf_error = HelperError("Measuring quality with VMAF failed: boom")
    with pytest.raises(HelperError, match="VMAF"):
        encode_to_target(rig.src, rig.dst, "balanced")
    assert not rig.dst.exists()
    assert rig.leftovers() == []


def test_frame_count_mismatch_discards_the_result(rig):
    rig.frames = SOURCE_FRAMES - 1
    with pytest.raises(HelperError, match="89 frames but the original has 90"):
        encode_to_target(rig.src, rig.dst, "balanced")
    assert not rig.dst.exists()
    assert rig.leftovers() == []


def test_an_interrupt_cleans_up_too(rig, monkeypatch):
    def interrupted(cmd, duration, popen_kwargs, on_progress):
        Path(cmd[-1]).write_bytes(b"half")
        raise KeyboardInterrupt

    monkeypatch.setattr(encode, "_run_encode", interrupted)
    with pytest.raises(KeyboardInterrupt):
        encode_to_target(rig.src, rig.dst, "balanced")
    assert not rig.dst.exists()
    assert rig.leftovers() == []


def test_quality_check_runs_at_background_priority_unless_full_speed(rig):
    rig.scores = [good(), good()]
    encode_to_target(rig.src, rig.dst, "balanced")
    encode_to_target(rig.src, rig.dst, "balanced", full_speed=True)
    assert rig.vmaf_priorities == [False, True]


def test_output_over_the_original_is_refused(rig):
    with pytest.raises(HelperError, match="different file"):
        encode_to_target(rig.src, rig.src, "balanced")
    assert rig.src.read_bytes() == b"original"
    assert rig.encodes == []


def test_the_same_file_under_another_spelling_is_refused(rig):
    elsewhere = rig.folder / "sub" / ".." / "in.mp4"
    (rig.folder / "sub").mkdir()
    with pytest.raises(HelperError, match="different file"):
        encode_to_target(rig.src, elsewhere, "balanced")
    assert rig.src.read_bytes() == b"original"


def test_output_name_without_an_extension_is_refused(rig):
    with pytest.raises(HelperError, match="extension"):
        encode_to_target(rig.src, rig.folder / "out", "balanced")
    assert rig.encodes == []


def test_auto_falls_back_to_the_next_encoder_when_the_gpu_fails(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.fail_encoders = {"av1_nvenc"}
    rig.scores = [good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.encodes == [("av1_nvenc", NVENC_START), ("av1_nvenc", NVENC_START), ("libsvtav1", 26)]
    assert report.encoder == "libsvtav1"
    assert (report.quality, report.attempts) == (26, 1)
    assert rig.dst.read_bytes() == b"libsvtav1-q26"
    assert rig.leftovers() == []


def test_auto_uses_the_first_encoder_when_it_works(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.scores = [good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert report.encoder == "av1_nvenc"
    assert rig.encodes == [("av1_nvenc", NVENC_START)]


def test_a_named_encoder_never_falls_back(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.fail_encoders = {"av1_nvenc"}
    with pytest.raises(HelperError, match="boom"):
        encode_to_target(rig.src, rig.dst, "balanced", encoder="av1_nvenc")
    assert rig.encodes == [("av1_nvenc", NVENC_START), ("av1_nvenc", NVENC_START)]
    assert rig.usable_calls == 0
    assert not rig.dst.exists()


def test_when_every_encoder_fails_the_last_error_is_raised(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.fail_encoders = {"av1_nvenc", "libsvtav1"}
    with pytest.raises(HelperError, match="boom"):
        encode_to_target(rig.src, rig.dst, "balanced")
    assert [e for e, _ in rig.encodes] == ["av1_nvenc", "av1_nvenc", "libsvtav1"]
    assert rig.leftovers() == []


def test_no_usable_encoder_says_what_to_install(rig):
    rig.usable = []
    with pytest.raises(HelperError) as caught:
        encode_to_target(rig.src, rig.dst, "balanced")
    assert str(caught.value) == NO_AV1_ENCODER
    assert "libsvtav1" in NO_AV1_ENCODER
    assert rig.encodes == []


def debug(rig, **kwargs):
    return encode_to_target(rig.src, rig.dst, "debug-bad", allow_debug_presets=True, on_stage=rig.stages.append, **kwargs)


def after(cmd, flag):
    return cmd[cmd.index(flag) + 1]


def test_debug_bad_is_refused_like_an_unknown_preset_without_the_flag(rig):
    with pytest.raises(HelperError) as unknown:
        encode_to_target(rig.src, rig.dst, "tiny")
    with pytest.raises(HelperError) as refused:
        encode_to_target(rig.src, rig.dst, "debug-bad")
    assert str(refused.value) == str(unknown.value).replace("'tiny'", "'debug-bad'")
    assert "debug" not in str(refused.value).replace("'debug-bad'", "")
    assert rig.encodes == []
    assert not rig.dst.exists()


def test_debug_bad_is_one_svtav1_pass_at_preset_10_crf_58(rig):
    report = debug(rig)
    assert rig.encodes == [("libsvtav1", 58)]
    cmd = rig.commands[0]
    assert after(cmd, "-c:v") == "libsvtav1"
    assert (after(cmd, "-preset"), after(cmd, "-crf")) == ("10", "58")
    assert rig.dst.read_bytes() == b"libsvtav1-q58"
    assert (report.encoder, report.quality, report.attempts) == ("libsvtav1", 58, 1)
    assert (report.size, report.frames) == (rig.dst.stat().st_size, SOURCE_FRAMES)
    assert rig.leftovers() == []


def test_debug_bad_is_not_scored_and_says_so(rig):
    report = debug(rig)
    assert rig.vmaf_priorities == []
    assert (report.met_target, report.vmaf_mean, report.vmaf_p1) == (None, None, None)
    assert rig.stages == ["encoding"]


def test_debug_bad_never_tries_the_gpu_even_when_one_is_named_or_present(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    debug(rig)
    debug(rig, encoder="av1_nvenc")
    assert rig.encodes == [("libsvtav1", 58), ("libsvtav1", 58)]
    assert rig.usable_calls == 0


def test_a_failed_debug_pass_is_not_retried_or_handed_to_another_encoder(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.fail_encoders = {"libsvtav1"}
    with pytest.raises(EncodeFailed, match="boom"):
        debug(rig)
    assert rig.encodes == [("libsvtav1", 58)]
    assert not rig.dst.exists()
    assert rig.leftovers() == []


def test_debug_bad_keeps_the_audio_and_metadata_handling_of_a_normal_encode(rig):
    debug(rig)
    cmd = rig.commands[0]
    assert [cmd[i + 1] for i, a in enumerate(cmd) if a == "-map"] == ["0:v:0", "0:a?"]
    assert after(cmd, "-c:a") == "copy"
    assert after(cmd, "-map_metadata") == "0"
    assert after(cmd, "-fps_mode") == "passthrough"
    assert after(cmd, "-pix_fmt") == "yuv420p10le"
    assert cmd.index("-noautorotate") < cmd.index("-i")


@pytest.mark.parametrize("full_speed", [False, True])
def test_debug_bad_runs_at_the_same_priority_and_thread_count_as_a_normal_encode(rig, full_speed):
    debug(rig, full_speed=full_speed)
    assert rig.popen_kwargs == [background_popen_kwargs(full_speed)]
    assert after(rig.commands[0], "-svtav1-params") == f"lp={worker_threads(full_speed)}"


def test_debug_bad_result_with_the_wrong_frame_count_is_discarded(rig):
    rig.frames = SOURCE_FRAMES - 1
    with pytest.raises(HelperError, match="89 frames but the original has 90"):
        debug(rig)
    assert not rig.dst.exists()
    assert rig.leftovers() == []


def test_a_stage_hook_that_raises_stops_a_debug_encode_and_cleans_up(rig):
    class Stop(Exception):
        pass

    def hook(stage):
        raise Stop

    with pytest.raises(Stop):
        encode_to_target(rig.src, rig.dst, "debug-bad", allow_debug_presets=True, on_stage=hook)
    assert rig.leftovers() == []
    assert not rig.dst.exists()


def test_the_flag_changes_nothing_for_the_normal_presets(rig):
    rig.scores = [short(), good()]
    report = encode_to_target(rig.src, rig.dst, "balanced", allow_debug_presets=True)
    assert rig.qualities() == [26, 23]
    assert (report.attempts, report.met_target, report.vmaf_mean) == (2, True, 98.0)


def test_the_flag_does_not_make_other_unknown_presets_valid(rig):
    with pytest.raises(HelperError, match="Unknown preset 'tiny'"):
        encode_to_target(rig.src, rig.dst, "tiny", allow_debug_presets=True)
    assert rig.encodes == []


def gpu_decoded(cmd):
    return "-hwaccel" in cmd


def test_a_failed_gpu_decode_runs_the_same_attempt_again_decoding_on_the_cpu(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.fail_on_call = 1
    rig.scores = [good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.encodes == [("av1_nvenc", NVENC_START), ("av1_nvenc", NVENC_START)]
    assert [gpu_decoded(c) for c in rig.commands] == [True, False]
    assert (report.encoder, report.attempts, report.met_target) == ("av1_nvenc", 1, True)
    assert len(report.encode_seconds) == 1
    assert rig.dst.read_bytes() == f"av1_nvenc-q{NVENC_START}".encode()
    assert rig.leftovers() == []


def test_after_a_failed_gpu_decode_the_job_keeps_decoding_on_the_cpu(rig):
    rig.usable = ["av1_nvenc"]
    rig.fail_on_call = 1
    rig.scores = [short(), good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert [gpu_decoded(c) for c in rig.commands] == [True, False, False]
    assert rig.qualities() == [NVENC_START, NVENC_START, NVENC_START - encode.QUALITY_STEP]
    assert report.attempts == 2


def test_a_gpu_decode_that_loses_frames_is_retried_on_the_cpu(rig):
    rig.usable = ["av1_nvenc"]
    rig.frame_counts = [SOURCE_FRAMES - 1]
    rig.scores = [good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert [gpu_decoded(c) for c in rig.commands] == [True, False]
    assert (report.attempts, report.frames) == (1, SOURCE_FRAMES)


def test_the_cpu_decode_failing_too_fails_the_job(rig):
    rig.usable = ["av1_nvenc"]
    rig.fail_encoders = {"av1_nvenc"}
    with pytest.raises(EncodeFailed, match="boom"):
        encode_to_target(rig.src, rig.dst, "balanced")
    assert [gpu_decoded(c) for c in rig.commands] == [True, False]
    assert not rig.dst.exists()
    assert rig.leftovers() == []


def test_a_large_miss_steps_down_further(rig):
    rig.scores = [short(95.0, 92.0), good()]
    encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.qualities() == [26, 26 - 2 * encode.QUALITY_STEP]


def test_a_large_worst_moments_miss_alone_steps_down_further(rig):
    rig.scores = [short(98.0, 92.5), good()]
    encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.qualities() == [26, 26 - 2 * encode.QUALITY_STEP]


def test_the_step_down_is_capped(rig):
    rig.scores = [short(80.0, 60.0), short(80.0, 60.0), good()]
    encode_to_target(rig.src, rig.dst, "balanced")
    step = encode.MAX_STEPS_PER_MISS * encode.QUALITY_STEP
    assert rig.qualities() == [26, 26 - step, 26 - 2 * step]


def test_a_large_step_still_stops_at_the_floor(rig, monkeypatch):
    monkeypatch.setitem(encode.START_QUALITY, "libsvtav1", {"balanced": 14, "smaller": 14})
    rig.scores = [short(90.0, 80.0), short()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.qualities() == [14, encode.QUALITY_FLOOR]
    assert report.attempts == 2


def test_each_full_attempt_is_timed(rig):
    rig.scores = [short(), short(), good()]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert len(report.encode_seconds) == len(report.score_seconds) == 3
    assert all(isinstance(t, float) and t >= 0 for t in report.encode_seconds + report.score_seconds)
    assert report.probe_seconds is None  # too short a video for the quick test


class Quick:
    """Fakes the quick test's sample encodes and scores: samples at or below `edge` clear with margin."""

    def __init__(self, rig, monkeypatch, edge):
        self.rig = rig
        self.edge = edge
        self.encoded: list[list[int]] = []
        self.scored: list[int] = []
        self.fail: Exception | None = None
        self.encode_fail: Exception | None = None
        self.stages_seen: list[str | None] = []
        rig.duration = 600.0
        monkeypatch.setattr(encode, "_sample_windows", lambda tools, src, duration: [(30.0, 3.0), (300.0, 3.0)])
        monkeypatch.setattr(encode, "_encode_samples", self._encode)
        monkeypatch.setattr(encode.vmaf, "score_samples", self._score)

    def _stage(self):
        return self.rig.stages[-1] if self.rig.stages else None

    def _encode(self, job, encoder, windows, qualities, folder):
        self.stages_seen.append(self._stage())
        self.encoded.append(list(qualities))
        if self.encode_fail:
            raise self.encode_fail
        out = {}
        for q in qualities:
            out[q] = []
            for i, (start, length) in enumerate(windows):
                path = folder / f"q{q}-{i}.mp4"
                path.write_bytes(b"sample")
                out[q].append((path, start, length))
        return out

    def _score(self, tools, samples, reference, threads, full_speed, before_each=None, all_frames=False):
        self.stages_seen.append(self._stage())
        self.rig.all_frames.append(all_frames)
        quality = int(samples[0][0].name[1:].split("-")[0])
        self.scored.append(quality)
        if self.fail:
            raise self.fail
        return good() if quality <= self.edge else short()


def quick_run(rig, **kwargs):
    return encode_to_target(rig.src, rig.dst, "balanced", on_stage=rig.stages.append, **kwargs)


@pytest.mark.parametrize("edge,chosen", [(40, 29), (29, 29), (27, 26), (26, 26), (23, 23), (0, 23)])
def test_the_quick_test_picks_the_highest_value_that_clears_with_margin(rig, monkeypatch, edge, chosen):
    quick = Quick(rig, monkeypatch, edge)
    rig.scores = [good()]
    report = quick_run(rig)
    assert quick.encoded == [[29, 26, 23]]
    assert rig.qualities() == [chosen]
    assert (report.quality, report.attempts) == (chosen, 1)
    assert isinstance(report.probe_seconds, float)


def test_the_quick_test_never_goes_below_the_floor(rig, monkeypatch):
    monkeypatch.setitem(encode.START_QUALITY, "libsvtav1", {"balanced": 12, "smaller": 12})
    quick = Quick(rig, monkeypatch, edge=0)
    rig.scores = [good()]
    quick_run(rig)
    assert quick.encoded == [[15, 12, encode.QUALITY_FLOOR]]
    assert rig.qualities() == [encode.QUALITY_FLOOR]


def test_clearing_the_target_without_the_margin_is_not_enough(rig, monkeypatch):
    quick = Quick(rig, monkeypatch, edge=26)
    exact = VmafScore(mean=BALANCED[0], p1=BALANCED[1], frames=100)
    real_score = quick._score
    monkeypatch.setattr(
        encode.vmaf, "score_samples",
        lambda tools, samples, *a, **k: exact if samples[0][0].name.startswith("q29") else real_score(tools, samples, *a),
    )
    rig.scores = [good()]
    quick_run(rig)
    assert rig.qualities() == [26]


def test_at_the_presets_start_meeting_the_target_is_enough(rig, monkeypatch):
    quick = Quick(rig, monkeypatch, edge=23)
    exact = VmafScore(mean=BALANCED[0], p1=BALANCED[1], frames=100)
    real_score = quick._score
    monkeypatch.setattr(
        encode.vmaf, "score_samples",
        lambda tools, samples, *a, **k: exact if samples[0][0].name.startswith("q26") else real_score(tools, samples, *a),
    )
    rig.scores = [good()]
    quick_run(rig)
    assert rig.qualities() == [26]


def test_a_stop_between_sample_encodes_stops_the_job(rig, monkeypatch):
    class Stop(Exception):
        pass

    rig.duration = 600.0
    monkeypatch.setattr(encode, "_sample_windows", lambda tools, src, duration: [(30.0, 3.0), (300.0, 3.0)])
    calls = []

    def on_progress(fraction):
        calls.append(fraction)
        if len(calls) >= 2:
            raise Stop

    with pytest.raises(Stop):
        encode_to_target(rig.src, rig.dst, "balanced", on_progress=on_progress)
    assert len(rig.commands) == 1 and "-ss" in rig.commands[0]
    assert rig.leftovers() == []


def test_the_quick_test_time_adds_up_over_every_encoder_tried(rig, monkeypatch):
    clock = [1000.0]
    monkeypatch.setattr(encode, "time", SimpleNamespace(monotonic=lambda: clock[0]))
    quick = Quick(rig, monkeypatch, edge=40)
    real_encode = quick._encode

    def slow_encode(*args):
        clock[0] += 5.0
        return real_encode(*args)

    monkeypatch.setattr(encode, "_encode_samples", slow_encode)
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.fail_encoders = {"av1_nvenc"}
    rig.scores = [good()]
    report = quick_run(rig)
    assert len(quick.encoded) == 2
    assert report.encoder == "libsvtav1"
    assert report.probe_seconds == pytest.approx(10.0)


@pytest.mark.parametrize("where", ["score", "encode"])
def test_a_failed_quick_test_falls_back_to_the_preset_start(rig, monkeypatch, where):
    quick = Quick(rig, monkeypatch, edge=40)
    if where == "score":
        quick.fail = HelperError("Measuring quality with VMAF failed: boom")
    else:
        quick.encode_fail = EncodeFailed("ffmpeg stopped with an error while encoding: boom")
    rig.scores = [good()]
    report = quick_run(rig)
    assert rig.qualities() == [26]
    assert report.met_target is True
    assert rig.leftovers() == []


def test_the_quick_test_is_not_an_attempt(rig, monkeypatch):
    Quick(rig, monkeypatch, edge=40)
    rig.scores = [short(), short(), short()]
    report = quick_run(rig)
    assert rig.qualities() == [29, 26, 23]
    assert (report.attempts, report.met_target) == (3, False)
    assert len(report.encode_seconds) == 3


def test_the_quick_test_runs_inside_the_encoding_and_scoring_stages(rig, monkeypatch):
    quick = Quick(rig, monkeypatch, edge=40)
    rig.scores = [good()]
    quick_run(rig)
    assert rig.stages == ["encoding", "scoring", "encoding", "scoring"]
    assert quick.stages_seen[0] == "encoding"
    assert set(quick.stages_seen[1:]) == {"scoring"}


def test_the_quick_test_samples_leave_nothing_behind(rig, monkeypatch):
    Quick(rig, monkeypatch, edge=26)
    rig.scores = [good()]
    quick_run(rig)
    assert rig.leftovers() == []


def test_a_stop_during_the_quick_test_stops_the_job(rig, monkeypatch):
    class Stop(Exception):
        pass

    quick = Quick(rig, monkeypatch, edge=40)

    def hook(stage):
        if stage == "scoring":
            raise Stop

    with pytest.raises(Stop):
        encode_to_target(rig.src, rig.dst, "balanced", on_stage=hook)
    assert quick.scored == []
    assert rig.encodes == []
    assert rig.leftovers() == []


def test_the_quick_test_is_skipped_for_a_short_video(rig, monkeypatch):
    quick = Quick(rig, monkeypatch, edge=40)
    rig.duration = 30.0
    rig.scores = [good()]
    report = quick_run(rig)
    assert quick.encoded == []
    assert rig.qualities() == [26]
    assert report.probe_seconds is None


def test_the_debug_preset_has_no_quick_test(rig, monkeypatch):
    quick = Quick(rig, monkeypatch, edge=40)
    debug(rig)
    assert quick.encoded == []


class Clock:
    """encode's own clock (only encode's name for the time module is replaced), moved on only
    by what a test says took time."""

    def __init__(self, monkeypatch):
        self.now = 1000.0
        monkeypatch.setattr(encode, "time", SimpleNamespace(monotonic=lambda: self.now))

    def taking(self, seconds, work):
        def run(*args, **kwargs):
            self.now += seconds
            return work(*args, **kwargs)
        return run


def test_time_spent_waiting_in_the_stage_hook_is_not_counted_in_any_timing(rig, monkeypatch):
    clock = Clock(monkeypatch)
    quick = Quick(rig, monkeypatch, edge=40)
    monkeypatch.setattr(encode, "_encode_samples", clock.taking(3.0, quick._encode))
    monkeypatch.setattr(encode.vmaf, "score_samples", clock.taking(2.0, quick._score))
    monkeypatch.setattr(encode, "_run_encode", clock.taking(5.0, rig._run_encode))
    monkeypatch.setattr(encode.vmaf, "score", clock.taking(7.0, rig._score))
    rig.scores = [short(), good()]

    report = encode_to_target(rig.src, rig.dst, "balanced", on_stage=clock.taking(100.0, rig.stages.append))

    assert rig.stages == ["encoding", "scoring"] * 3
    assert report.probe_seconds == pytest.approx(5.0)
    assert report.encode_seconds == [pytest.approx(5.0)] * 2
    assert report.score_seconds == [pytest.approx(7.0)] * 2


def recorder(events):
    return {"on_stage": events.append, "on_encoder": lambda name, gpu: events.append((name, gpu))}


def test_each_encode_is_told_its_encoder_and_whether_the_gpu_decodes(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.scores = [short(), good()]
    events = []
    encode_to_target(rig.src, rig.dst, "balanced", **recorder(events))
    assert events == [("av1_nvenc", True), "encoding", "scoring", ("av1_nvenc", True), "encoding", "scoring"]


def test_a_failed_gpu_decode_announces_the_cpu_decode_before_it_runs_and_its_wait_is_not_timed(rig, monkeypatch):
    clock = Clock(monkeypatch)
    monkeypatch.setattr(encode, "_run_encode", clock.taking(5.0, rig._run_encode))
    rig.usable = ["av1_nvenc"]
    rig.fail_on_call = 1
    rig.scores = [good()]
    events = []
    hooks = recorder(events)
    hooks["on_stage"] = clock.taking(100.0, events.append)

    report = encode_to_target(rig.src, rig.dst, "balanced", **hooks)

    assert events == [("av1_nvenc", True), "encoding", ("av1_nvenc", False), "encoding", "scoring"]
    assert [gpu_decoded(c) for c in rig.commands] == [True, False]
    assert report.encode_seconds == [pytest.approx(10.0)]


def test_auto_handing_over_to_libsvtav1_tells_the_caller_before_its_encode(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.fail_encoders = {"av1_nvenc"}
    rig.scores = [good()]
    events = []
    report = encode_to_target(rig.src, rig.dst, "balanced", **recorder(events))
    assert report.encoder == "libsvtav1"
    assert events == [
        ("av1_nvenc", True), "encoding", ("av1_nvenc", False), "encoding", ("libsvtav1", False), "encoding", "scoring",
    ]


def test_the_debug_pass_is_announced_as_libsvtav1(rig):
    events = []
    encode_to_target(rig.src, rig.dst, "debug-bad", allow_debug_presets=True, encoder="av1_nvenc", **recorder(events))
    assert events == [("libsvtav1", False), "encoding"]


def test_a_video_with_uneven_frame_times_is_encoded_in_display_order(rig):
    rig.scores = [good()]
    encode_to_target(rig.src, rig.dst, "balanced")
    assert "pred-struct" not in rig.commands[0][rig.commands[0].index("-svtav1-params") + 1]

    rig.commands.clear()
    rig.dst.unlink()
    rig.scores = [good()]
    rig.frame_times[5] += 0.004
    encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.commands[0][rig.commands[0].index("-svtav1-params") + 1].endswith(":pred-struct=1")
