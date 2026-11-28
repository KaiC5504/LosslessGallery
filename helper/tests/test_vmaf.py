import json
import subprocess
import sys
from pathlib import Path

import pytest

from lgallery_helper import vmaf
from lgallery_helper.ffmpeg import Tools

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
