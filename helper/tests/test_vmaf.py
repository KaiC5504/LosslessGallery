import json
import re
import shutil
import subprocess
import sys
import threading
from pathlib import Path

import pytest

from lgallery_helper import vmaf
from lgallery_helper.ffmpeg import HelperError, Packets, Tools

TOOLS = Tools(Path("ffmpeg"), Path("ffprobe"))


def packets(frames: int, fps: float = 30.0, start: float = 0.0) -> Packets:
    return Packets(start_time=start, pts=[start + i / fps for i in range(frames)], sizes=[1000] * frames)


def after(cmd, flag, nth=0):
    return [cmd[i + 1] for i, a in enumerate(cmd) if a == flag][nth]


@pytest.fixture
def fake_ffmpeg(monkeypatch):
    """Answers each libvmaf run with the score frameNum + 1 for every frame it would score."""
    calls = []
    lock = threading.Lock()
    monkeypatch.setattr(vmaf, "video_packets", lambda tools, path: packets(200))

    def run(cmd, cwd, **kwargs):
        with lock:
            calls.append((cmd, kwargs))
        graph = cmd[cmd.index("-lavfi") + 1]
        subsample = int(re.search(r"n_subsample=(\d+)", graph).group(1))
        frames = [{"frameNum": n, "metrics": {"vmaf": float(n + 1)}} for n in range(0, 200, subsample)]
        (Path(cwd) / "vmaf.json").write_text(json.dumps({"frames": frames}), encoding="utf-8")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    monkeypatch.setattr(vmaf.subprocess, "run", run)
    return calls


def test_mean_and_worst_one_percent(fake_ffmpeg):
    result = vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4, subsample=1)
    assert result.frames == 200
    assert result.mean == pytest.approx(100.5)
    assert result.p1 == 3.0  # index int(200 * 0.01) of the sorted scores


def test_a_short_video_is_scored_in_one_pass_from_start_to_end(fake_ffmpeg):
    vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    assert len(fake_ffmpeg) == 1
    cmd, _ = fake_ffmpeg[0]
    assert "-ss" not in cmd and "-t" not in cmd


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


def test_videos_that_do_not_have_the_same_frames_are_not_scored(monkeypatch, fake_ffmpeg):
    monkeypatch.setattr(vmaf, "video_packets", lambda tools, path: packets(200 if path.name == "r.mp4" else 199))
    with pytest.raises(HelperError, match="frames"):
        vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    assert fake_ffmpeg == []


@pytest.mark.parametrize("frames,parts,subsample", [(10_000, 5, 5), (10_007, 3, 5), (999, 4, 1), (12, 5, 5)])
def test_windows_cover_every_frame_once_and_start_on_a_scored_frame(frames, parts, subsample):
    windows = vmaf.plan_windows(frames, parts, subsample)
    covered = [i for w in windows for i in range(w.first, w.first + w.count)]
    assert covered == list(range(frames))
    assert all(w.first % subsample == 0 and w.count > 0 for w in windows)
    assert len(windows) <= parts


class WindowRig:
    """Replaces one window's libvmaf run with slices of one list of per-frame scores."""

    def __init__(self, monkeypatch, frames=10_000):
        self.values = [90.0 + ((i * 37) % 101) / 10 for i in range(frames)]
        self.windows = []
        self.threads = []
        self.fail_first = None
        self.active = 0
        self.most_at_once = 0
        self.lock = threading.Lock()
        monkeypatch.setattr(vmaf, "video_packets", lambda tools, path: packets(frames))
        monkeypatch.setattr(vmaf, "_score_window", self._score_window)

    def _score_window(self, tools, distorted, reference, dist, ref, window, threads, subsample, full_speed):
        with self.lock:
            self.windows.append(window)
            self.threads.append(threads)
            self.active += 1
            self.most_at_once = max(self.most_at_once, self.active)
        try:
            if window.first == self.fail_first:
                raise HelperError("Measuring quality with VMAF failed: boom")
            return [self.values[i] for i in range(window.first, window.first + window.count) if i % subsample == 0]
        finally:
            with self.lock:
                self.active -= 1


def test_windows_pool_into_the_same_numbers_as_one_pass(monkeypatch):
    rig = WindowRig(monkeypatch)
    windowed = vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=10)
    one_pass = vmaf.pooled(rig.values[::5])
    assert len(rig.windows) > 1
    covered = sorted(i for w in rig.windows for i in range(w.first, w.first + w.count))
    assert covered == list(range(10_000))
    assert (windowed.mean, windowed.p1, windowed.frames) == (pytest.approx(one_pass.mean), one_pass.p1, 2000)


@pytest.mark.parametrize("threads", [1, 2, 7, 10, 20])
def test_windows_share_the_thread_budget(monkeypatch, threads):
    rig = WindowRig(monkeypatch)
    vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=threads)
    assert len(set(rig.threads)) == 1
    assert rig.threads[0] * len(rig.windows) <= threads
    assert rig.most_at_once <= len(rig.windows)


def test_a_failed_window_fails_the_score(monkeypatch):
    rig = WindowRig(monkeypatch)
    rig.fail_first = vmaf.plan_windows(10_000, 5, 5)[2].first
    with pytest.raises(HelperError, match="boom"):
        vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=10)


def window_run(monkeypatch, frames_logged):
    calls = []

    def run(cmd, cwd, **kwargs):
        calls.append(cmd)
        log = [{"frameNum": n, "metrics": {"vmaf": 90.0 + n}} for n in frames_logged]
        (Path(cwd) / "vmaf.json").write_text(json.dumps({"frames": log}), encoding="utf-8")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    monkeypatch.setattr(vmaf.subprocess, "run", run)
    return calls


def test_a_window_seeks_both_files_between_frames_and_keeps_only_its_own(monkeypatch):
    # The window is frames 60..89; five frames before it and two after are decoded so that the
    # first and last scored frames have the same neighbours as in a single pass.
    calls = window_run(monkeypatch, range(0, 40, 5))
    dist, ref = packets(300), packets(300, start=0.5)
    values = vmaf._score_window(TOOLS, Path("d.mp4"), Path("r.mp4"), dist, ref, vmaf.Window(60, 30), 2, 5, False)
    assert values == [95.0, 100.0, 105.0, 110.0, 115.0, 120.0]
    cmd = calls[0]
    for nth in (0, 1):
        assert float(after(cmd, "-ss", nth)) == pytest.approx((54 + 55) / 2 / 30, abs=1e-6)
        assert float(after(cmd, "-t", nth)) == pytest.approx((91 + 92) / 2 / 30 - (54 + 55) / 2 / 30, abs=1e-6)
    assert cmd.index("-ss") < cmd.index("-i")


def test_a_window_that_scored_the_wrong_number_of_frames_fails(monkeypatch):
    window_run(monkeypatch, range(0, 30, 5))
    with pytest.raises(HelperError, match="line up"):
        vmaf._score_window(
            TOOLS, Path("d.mp4"), Path("r.mp4"), packets(300), packets(300), vmaf.Window(60, 30), 2, 5, False
        )


def test_samples_are_scored_against_the_same_window_of_the_original_and_pooled(monkeypatch):
    calls = window_run(monkeypatch, range(0, 90))
    samples = [(Path("s1.mp4"), 12.5, 3.0), (Path("s2.mp4"), 40.0, 3.0)]
    result = vmaf.score_samples(TOOLS, samples, Path("r.mp4"), threads=4, full_speed=False)
    assert len(calls) == 2
    for cmd, (_, start, length) in zip(sorted(calls, key=lambda c: after(c, "-ss")), samples):
        inputs = [i for i, a in enumerate(cmd) if a == "-i"]
        assert cmd.index("-ss") > inputs[0], "only the original is cut; the sample is the window already"
        assert (float(after(cmd, "-ss")), float(after(cmd, "-t"))) == (start, length)
        assert "n_subsample=1" in cmd[cmd.index("-lavfi") + 1]
    # The first and last frame of each sample lack a neighbour on one side and are left out.
    assert result.frames == 2 * 88
    assert result.mean == pytest.approx(90.0 + 44.5)


def test_a_failed_sample_fails_the_quick_score(monkeypatch):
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
def test_real_windows_score_the_same_frames_as_one_pass(tmp_path, monkeypatch):
    from lgallery_helper.ffmpeg import find_tools

    # 30 fps in a 1000 timescale jitters by a tick where the encode's 15360 does not: after a seek
    # the two sides' timestamps no longer pair frame for frame, which is what broke an iPhone clip.
    ref, dist = tmp_path / "ref.mov", tmp_path / "dist.mp4"
    run = lambda *a: subprocess.run([FFMPEG, "-hide_banner", "-loglevel", "error", "-y", *a], check=True)
    run("-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=8", "-f", "lavfi", "-i",
        "sine=duration=8", "-c:v", "libx264", "-bf", "2", "-g", "30", "-pix_fmt", "yuv420p", "-c:a", "aac",
        "-video_track_timescale", "1000", str(ref))
    run("-i", str(ref), "-c:v", "libx264", "-crf", "38", "-c:a", "copy", "-fps_mode", "passthrough",
        "-video_track_timescale", "15360", str(dist))
    tools = find_tools()
    one_pass = vmaf.score(tools, dist, ref, threads=1, subsample=1)
    monkeypatch.setattr(vmaf, "WINDOW_MIN_FRAMES", 40)
    windowed = vmaf.score(tools, dist, ref, threads=8, subsample=1)
    assert windowed.frames == one_pass.frames == 240
    assert windowed.mean == pytest.approx(one_pass.mean, abs=0.01)
    assert windowed.p1 == pytest.approx(one_pass.p1, abs=0.01)
