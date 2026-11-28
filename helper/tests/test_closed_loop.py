from pathlib import Path

import pytest

from lgallery_helper import encode
from lgallery_helper.encode import EncodeFailed, encode_to_target
from lgallery_helper.priority import background_popen_kwargs, worker_threads
from lgallery_helper.ffmpeg import NO_AV1_ENCODER, HelperError, MediaInfo, Tools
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

        monkeypatch.setattr(encode, "find_tools", lambda: Tools(Path("ffmpeg"), Path("ffprobe")))
        monkeypatch.setattr(encode, "probe", self._probe)
        monkeypatch.setattr(encode, "_run_encode", self._run_encode)
        monkeypatch.setattr(encode.vmaf, "score", self._score)
        monkeypatch.setattr(encode, "usable_av1_encoders", self._usable)

    def _usable(self, tools):
        self.usable_calls += 1
        return list(self.usable)

    def _probe(self, path):
        return make_info() if Path(path) == self.src else make_info(frame_count=self.frames, video_codec="av1")

    def _run_encode(self, cmd, duration, popen_kwargs, on_progress):
        encoder = cmd[cmd.index("-c:v") + 1]
        quality = int(cmd[cmd.index("-crf" if encoder == "libsvtav1" else "-cq") + 1])
        self.encodes.append((encoder, quality))
        self.commands.append(cmd)
        self.popen_kwargs.append(popen_kwargs)
        if encoder in self.fail_encoders or self.fail_on_call == len(self.encodes):
            raise EncodeFailed("ffmpeg stopped with an error while encoding: boom")
        Path(cmd[-1]).write_bytes(f"{encoder}-q{quality}".encode())

    def _score(self, tools, distorted, reference, threads, subsample=5, full_speed=False):
        self.vmaf_priorities.append(full_speed)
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


def short(mean=96.0, p1=93.0):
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


def test_missing_the_target_lowers_the_quality_number_by_three(rig):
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
    rig.scores = [short(95.0, 92.0), short(95.5, 92.5), short(96.5, 93.0)]
    report = encode_to_target(rig.src, rig.dst, "balanced")
    assert rig.qualities() == [26, 23, 20]
    assert (report.attempts, report.quality, report.met_target) == (3, 20, False)
    assert (report.vmaf_mean, report.vmaf_p1) == (96.5, 93.0)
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
    assert rig.encodes == [("av1_nvenc", NVENC_START), ("libsvtav1", 26)]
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
    assert rig.encodes == [("av1_nvenc", NVENC_START)]
    assert rig.usable_calls == 0
    assert not rig.dst.exists()


def test_when_every_encoder_fails_the_last_error_is_raised(rig):
    rig.usable = ["av1_nvenc", "libsvtav1"]
    rig.fail_encoders = {"av1_nvenc", "libsvtav1"}
    with pytest.raises(HelperError, match="boom"):
        encode_to_target(rig.src, rig.dst, "balanced")
    assert [e for e, _ in rig.encodes] == ["av1_nvenc", "libsvtav1"]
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
