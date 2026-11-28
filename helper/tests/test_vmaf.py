import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from lgallery_helper import vmaf
from lgallery_helper.ffmpeg import HelperError, Packets, Tools

TOOLS = Tools(Path("ffmpeg"), Path("ffprobe"))


@pytest.fixture
def fake_ffmpeg(monkeypatch):
    calls = []

    def run(cmd, cwd, **kwargs):
        calls.append((cmd, kwargs))
        frames = [{"metrics": {"vmaf": float(v)}} for v in range(1, 201)]
        (Path(cwd) / "vmaf.json").write_text(json.dumps({"frames": frames}), encoding="utf-8")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    monkeypatch.setattr(vmaf.subprocess, "run", run)
    return calls


def test_mean_and_worst_one_percent(fake_ffmpeg):
    result = vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    assert result.frames == 200
    assert result.mean == pytest.approx(100.5)
    assert result.p1 == 3.0  # index int(200 * 0.01) of the sorted scores


def test_a_full_score_is_one_pass_over_both_whole_files(fake_ffmpeg):
    vmaf.score(TOOLS, Path("d.mp4"), Path("r.mp4"), threads=4)
    assert len(fake_ffmpeg) == 1
    cmd, _ = fake_ffmpeg[0]
    assert "-ss" not in cmd and "-t" not in cmd
    assert cmd[cmd.index("-lavfi") + 1].count("setpts=PTS-STARTPTS") == 2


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


def sample_run(monkeypatch, logged=90, sample_frames=90):
    calls = []

    def run(cmd, cwd, **kwargs):
        calls.append((cmd, kwargs))
        log = [{"frameNum": n, "metrics": {"vmaf": 90.0 + n}} for n in range(logged)]
        (Path(cwd) / "vmaf.json").write_text(json.dumps({"frames": log}), encoding="utf-8")
        return subprocess.CompletedProcess(cmd, 0, "", "")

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
