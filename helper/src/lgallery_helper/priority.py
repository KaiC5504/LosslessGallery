import os
import subprocess
import sys


def worker_threads(full_speed: bool) -> int:
    cores = os.cpu_count() or 1
    return cores if full_speed else max(1, cores // 2)


def background_popen_kwargs(full_speed: bool) -> dict:
    """Popen arguments that keep a long-running ffmpeg from slowing down the owner's PC."""
    if full_speed:
        return {}
    if sys.platform == "win32":
        return {"creationflags": subprocess.IDLE_PRIORITY_CLASS}
    return {"preexec_fn": lambda: os.nice(19)}
