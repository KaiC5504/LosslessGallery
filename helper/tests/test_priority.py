import os
import subprocess
import sys

import pytest

from lgallery_helper import priority


@pytest.mark.parametrize("cores,expected", [(20, 10), (1, 1), (2, 1), (3, 1)])
def test_half_the_cores_by_default(monkeypatch, cores, expected):
    monkeypatch.setattr(os, "cpu_count", lambda: cores)
    assert priority.worker_threads(False) == expected


def test_full_speed_uses_every_core(monkeypatch):
    monkeypatch.setattr(os, "cpu_count", lambda: 20)
    assert priority.worker_threads(True) == 20


def test_unknown_core_count_still_gives_one_thread(monkeypatch):
    monkeypatch.setattr(os, "cpu_count", lambda: None)
    assert priority.worker_threads(False) == 1


def test_full_speed_changes_nothing_about_the_process():
    assert priority.background_popen_kwargs(True) == {}


@pytest.mark.skipif(sys.platform != "win32", reason="Windows priority classes")
def test_windows_background_is_idle_priority():
    kwargs = priority.background_popen_kwargs(False)
    assert kwargs["creationflags"] == subprocess.IDLE_PRIORITY_CLASS


def test_posix_background_niceness(monkeypatch):
    monkeypatch.setattr(sys, "platform", "linux")
    kwargs = priority.background_popen_kwargs(False)
    assert callable(kwargs["preexec_fn"])
    assert "creationflags" not in kwargs
