import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from lgallery_helper import vmaf
from lgallery_helper.ffmpeg import HelperError, Packets, Tools

TOOLS = Tools(Path("ffmpeg"), Path("ffprobe"))


def packets(frames: int) -> Packets:
    return Packets(0.0, [i / 30 for i in range(frames)], [1] * frames)


class FakeFfmpeg:
    """Answers each libvmaf run with the score frameNum + 1 for every frame it would score."""

    def __init__(self, monkeypatch):
        self.calls = []
        self.frames = {"d.mp4": 200, "r.mp4": 200}
        self.scored: int | None = None
        self.paired = 200  # what ffmpeg's progress reports: frame pairs that went through libvmaf
        monkeypatch.setattr(vmaf.subprocess, "run", self._run)
        monkeypatch.setattr(vmaf, "video_packets", lambda tools, path: packets(self.frames[Path(path).name]))

    def _run(self, cmd, cwd, **kwargs):
        self.calls.append((cmd, kwargs))
        subsample = int(cmd[cmd.index("-lavfi") + 1].split("n_subsample=")[1].split(":")[0])
        numbers = list(range(0, self.paired, subsample))[: self.scored]
        frames = [{"frameNum": n, "metrics": {"vmaf": float(n + 1)}} for n in numbers]
        (Path(cwd) / "vmaf.json").write_text(json.dumps({"frames": frames}), encoding="utf-8")
        progress = f"frame={self.paired // 2}\nprogress=continue\nframe={self.paired}\nprogress=end\n"
        return subprocess.CompletedProcess(cmd, 0, progress, "")

    def __getitem__(self, i):
        return self.calls[i]

    def __len__(self):
        return len(self.calls)


@pytest.fixture
def fake_ffmpeg(monkeypatch):
    return FakeFfmpeg(monkeypatch)


def test_mean_and_worst_one_percent(fake_ffmpeg):
    result = vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4, subsample=1)
    assert result.frames == 200
    assert result.mean == pytest.approx(100.5)
    assert result.p1 == 3.0  # index int(200 * 0.01) of the sorted scores


def test_a_full_score_is_one_pass_over_both_whole_files_pairing_frames_by_position(fake_ffmpeg):
    result = vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    assert result.frames == 40
    assert len(fake_ffmpeg) == 1
    cmd, _ = fake_ffmpeg[0]
    assert "-ss" not in cmd and "-t" not in cmd
    graph = cmd[cmd.index("-lavfi") + 1]
    assert graph.count("settb=1/30,setpts=N") == 2 and "STARTPTS" not in graph
    assert "shortest=1" in graph


def test_a_video_whose_edit_list_cuts_frames_off_is_read_whole_on_both_sides(fake_ffmpeg):
    vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    assert "-advanced_editlist" not in fake_ffmpeg[0][0]
    vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4, all_frames=True)
    cmd, _ = fake_ffmpeg[1]
    inputs = [i for i, a in enumerate(cmd) if a == "-i"]
    reader = [i for i, a in enumerate(cmd) if a == "-advanced_editlist"]
    assert len(reader) == 2 and reader[0] < inputs[0] < reader[1] < inputs[1]
    assert [cmd[i + 1] for i in reader] == ["0", "0"]


def test_videos_with_different_frame_counts_are_not_scored(fake_ffmpeg):
    fake_ffmpeg.frames["d.mp4"] = 199
    with pytest.raises(HelperError, match="same number of frames"):
        vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    assert len(fake_ffmpeg) == 0


def test_a_score_that_missed_frames_fails_instead_of_giving_a_number(fake_ffmpeg):
    fake_ffmpeg.scored = 39
    with pytest.raises(HelperError, match="every frame"):
        vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)


def test_one_frame_lost_in_decoding_fails_even_where_the_scored_count_hides_it(fake_ffmpeg):
    # 199 pairs on every 5th frame still give 40 scored frames, the same as 200 would.
    fake_ffmpeg.paired = 199
    with pytest.raises(HelperError, match="every frame"):
        vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)


def test_the_pairs_are_counted_from_ffmpegs_progress(fake_ffmpeg):
    vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    cmd, _ = fake_ffmpeg[0]
    assert after(cmd, "-progress") == "pipe:1"
    assert cmd.index("-progress") < cmd.index("-i")


def test_every_stage_is_capped_to_the_given_threads(fake_ffmpeg):
    vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    cmd, _ = fake_ffmpeg[0]
    assert cmd[cmd.index("-filter_threads") + 1] == "4"
    assert cmd[cmd.index("-filter_complex_threads") + 1] == "4"
    inputs = [i for i, a in enumerate(cmd) if a == "-i"]
    assert [cmd[i - 3 : i - 1] for i in inputs] == [["-threads", "4"]] * 2
    assert "n_threads=4" in cmd[cmd.index("-lavfi") + 1]


@pytest.mark.skipif(sys.platform != "win32", reason="Windows priority classes")
def test_background_priority_is_the_default(fake_ffmpeg):
    vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    assert fake_ffmpeg[0][1]["creationflags"] == subprocess.IDLE_PRIORITY_CLASS


def test_full_speed_lifts_the_priority(fake_ffmpeg):
    vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4, full_speed=True)
    assert "creationflags" not in fake_ffmpeg[0][1]
    assert "preexec_fn" not in fake_ffmpeg[0][1]


def after(cmd, flag):
    return cmd[cmd.index(flag) + 1]


def sample_run(monkeypatch, logged=90, sample_frames=90, paired=None):
    calls = []

    def run(cmd, cwd, **kwargs):
        calls.append((cmd, kwargs))
        log = [{"frameNum": n, "metrics": {"vmaf": 90.0 + n}} for n in range(logged)]
        (Path(cwd) / "vmaf.json").write_text(json.dumps({"frames": log}), encoding="utf-8")
        return subprocess.CompletedProcess(cmd, 0, f"frame={logged if paired is None else paired}\nprogress=end\n", "")

    monkeypatch.setattr(vmaf.subprocess, "run", run)
    monkeypatch.setattr(
        vmaf, "video_packets",
        lambda tools, path: Packets(0.0, [i / 30 for i in range(sample_frames)], [1] * sample_frames),
    )
    return calls


def test_samples_are_scored_against_the_same_stretch_of_the_original_and_pooled(monkeypatch):
    calls = sample_run(monkeypatch)
    samples = [(Path("s1.mp4"), 12.5, 3.0), (Path("s2.mp4"), 40.0, 3.0)]
    result = vmaf.score_samples(TOOLS, samples, Path("r.mp4"), threads=4, full_speed=False)
    assert len(calls) == 2
    for (cmd, _), (_, start, length) in zip(sorted(calls, key=lambda c: after(c[0], "-ss")), samples):
        inputs = [i for i, a in enumerate(cmd) if a == "-i"]
        assert cmd.index("-ss") > inputs[0], "only the original is cut; the sample is that stretch already"
        assert (float(after(cmd, "-ss")), float(after(cmd, "-t"))) == (start, length)
        graph = after(cmd, "-lavfi")
        assert "n_subsample=1" in graph and "shortest=1" in graph
        assert graph.count("setpts=N") == 2 and "STARTPTS" not in graph
    # The first and last frame of each sample lack a neighbour on one side and are left out.
    assert result.frames == 2 * 88
    assert result.mean == pytest.approx(90.0 + 44.5)


def test_sample_scoring_shares_the_thread_budget(monkeypatch):
    calls = sample_run(monkeypatch)
    samples = [(Path(f"s{i}.mp4"), 10.0 * i, 3.0) for i in range(8)]
    vmaf.score_samples(TOOLS, samples, Path("r.mp4"), threads=10, full_speed=False)
    per = {int(after(cmd, "-filter_threads")) for cmd, _ in calls}
    assert per == {vmaf.THREADS_PER_SAMPLE}
    assert all(kwargs.get("creationflags", 0) == subprocess.IDLE_PRIORITY_CLASS for _, kwargs in calls) or (
        sys.platform != "win32"
    )


def test_a_sample_that_does_not_line_up_fails_the_quick_score(monkeypatch):
    sample_run(monkeypatch, logged=89, sample_frames=90)
    with pytest.raises(HelperError, match="line up"):
        vmaf.score_samples(TOOLS, [(Path("s1.mp4"), 0.0, 3.0)], Path("r.mp4"), threads=4, full_speed=False)


def test_a_sample_with_fewer_pairs_than_frames_fails_the_quick_score(monkeypatch):
    sample_run(monkeypatch, logged=90, sample_frames=90, paired=89)
    with pytest.raises(HelperError, match="line up"):
        vmaf.score_samples(TOOLS, [(Path("s1.mp4"), 0.0, 3.0)], Path("r.mp4"), threads=4, full_speed=False)


def test_a_stop_between_samples_stops_the_scoring(monkeypatch):
    calls = sample_run(monkeypatch)

    class Stop(Exception):
        pass

    checks = []

    def before_each():  # like the job's progress hook: once stopped, it raises every time
        checks.append(1)
        if len(checks) >= 2:
            raise Stop

    samples = [(Path(f"s{i}.mp4"), 10.0 * i, 3.0) for i in range(4)]
    with pytest.raises(Stop):
        vmaf.score_samples(TOOLS, samples, Path("r.mp4"), threads=2, full_speed=False, before_each=before_each)
    assert len(calls) == 1


def test_a_failed_sample_fails_the_quick_score(monkeypatch):
    sample_run(monkeypatch)

    def run(cmd, cwd, **kwargs):
        return subprocess.CompletedProcess(cmd, 1, "", "boom")

    monkeypatch.setattr(vmaf.subprocess, "run", run)
    with pytest.raises(HelperError, match="boom"):
        vmaf.score_samples(TOOLS, [(Path("s1.mp4"), 0.0, 3.0)], Path("r.mp4"), threads=4, full_speed=False)


FFMPEG = shutil.which("ffmpeg")


def _has_libvmaf() -> bool:
    if FFMPEG is None or shutil.which("ffprobe") is None:
        return False
    out = subprocess.run([FFMPEG, "-hide_banner", "-filters"], capture_output=True, text=True).stdout
    return "libvmaf" in out


@pytest.mark.integration
@pytest.mark.skipif(not _has_libvmaf(), reason="needs ffmpeg and ffprobe with libvmaf")
def test_a_real_sample_lines_up_with_the_original_after_a_seek(tmp_path):
    from lgallery_helper.ffmpeg import find_tools

    # 30 fps in a 1000 timescale jitters by a tick where the encode's 15360 does not: after a seek
    # timestamps no longer pair the two sides frame for frame, which is what broke an iPhone clip.
    ref, sample = tmp_path / "ref.mov", tmp_path / "sample.mp4"
    run = lambda *a: subprocess.run([FFMPEG, "-hide_banner", "-loglevel", "error", "-y", *a], check=True)
    run("-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=8", "-c:v", "libx264", "-bf", "2",
        "-g", "30", "-pix_fmt", "yuv420p", "-video_track_timescale", "1000", str(ref))
    run("-ss", "2.5", "-t", "3", "-i", str(ref), "-c:v", "libx264", "-crf", "16", "-fps_mode", "passthrough",
        "-video_track_timescale", "15360", str(sample))
    result = vmaf.score_samples(find_tools(), [(sample, 2.5, 3.0)], ref, threads=2, full_speed=False)
    assert result.frames == 90 - 2
    assert result.p1 > 90


@pytest.mark.integration
@pytest.mark.skipif(not _has_libvmaf(), reason="needs ffmpeg and ffprobe with libvmaf")
def test_a_real_video_with_variable_frame_timing_is_scored_frame_for_frame(tmp_path):
    from lgallery_helper.ffmpeg import find_tools

    # Frame gaps of 20 to 40 ms, as on an iPhone original, and a result whose times are rounded
    # to a 1/60 s grid: paired by timestamp, frames met their neighbours and the score collapsed.
    ref, dist = tmp_path / "ref.mov", tmp_path / "dist.mp4"
    run = lambda *a: subprocess.run([FFMPEG, "-hide_banner", "-loglevel", "error", "-y", *a], check=True)
    run("-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=6",
        "-vf", "settb=1/1000000,setpts='(N/30+if(eq(mod(N,3),1),-0.0133,0)+if(eq(mod(N,7),4),0.007,0))/TB'",
        "-fps_mode", "passthrough", "-enc_time_base", "1/1000000", "-c:v", "libx264", "-bf", "2",
        "-pix_fmt", "yuv420p", "-video_track_timescale", "1000000", str(ref))
    run("-i", str(ref), "-c:v", "libx264", "-crf", "16", "-fps_mode", "passthrough",
        "-video_track_timescale", "60", str(dist))
    result = vmaf.score(find_tools(), dist, ref, threads=2, subsample=1)
    assert result.frames == 180
    assert result.p1 > 90


@pytest.mark.integration
@pytest.mark.skipif(not _has_libvmaf(), reason="needs ffmpeg and ffprobe with libvmaf")
def test_a_real_side_one_frame_short_fails_the_score_where_the_scored_count_would_hide_it(tmp_path, monkeypatch):
    from lgallery_helper import ffmpeg as real_ffmpeg

    # 200 frames on every 5th: 199 pairs also give 40 scored frames. The packet counts are made to
    # agree, as when a decoder loses a frame the container still lists.
    ref, dist = tmp_path / "ref.mp4", tmp_path / "dist.mp4"
    run = lambda *a: subprocess.run([FFMPEG, "-hide_banner", "-loglevel", "error", "-y", *a], check=True)
    run("-f", "lavfi", "-i", "testsrc2=size=160x120:rate=30", "-frames:v", "200", "-c:v", "libx264",
        "-pix_fmt", "yuv420p", str(ref))
    run("-i", str(ref), "-frames:v", "199", "-c:v", "libx264", "-crf", "20", str(dist))
    tools = real_ffmpeg.find_tools()
    real = real_ffmpeg.video_packets
    reference_packets = real(tools, ref)
    monkeypatch.setattr(vmaf, "video_packets", lambda t, path: reference_packets if path == dist else real(t, path))
    with pytest.raises(HelperError, match="every frame"):
        vmaf.score(tools, dist, ref, threads=2, subsample=5)
    monkeypatch.setattr(vmaf, "video_packets", real)
    assert vmaf.score(tools, ref, ref, threads=2, subsample=5).frames == 40
