"""Process facts on psutil: identity (pid + create_time), liveness, state and cwd."""

from __future__ import annotations

import os

import psutil


def create_time(pid: int) -> float | None:
    """The process start time as an epoch timestamp, or None when unreadable."""
    try:
        return float(psutil.Process(pid).create_time())
    except (psutil.Error, OSError):
        return None


def identity(pid: int) -> tuple[int, float] | None:
    """The (pid, create_time) identity, or None when the process cannot be read."""
    started = create_time(pid)
    return None if started is None else (pid, started)


def is_alive(pid: int, expected: float | None = None) -> bool:
    """True when pid exists, is not a zombie, and matches the expected create_time."""
    try:
        process = psutil.Process(pid)
        if process.status() == psutil.STATUS_ZOMBIE:
            return False
        if expected is not None and process.create_time() != expected:
            return False
    except psutil.ZombieProcess:
        return False
    except psutil.NoSuchProcess:
        return False
    except psutil.AccessDenied:
        return expected is None
    except OSError:
        return False
    return True


def is_zombie(pid: int) -> bool:
    """True when pid exists as a zombie process."""
    try:
        return psutil.Process(pid).status() == psutil.STATUS_ZOMBIE
    except psutil.ZombieProcess:
        return True
    except (psutil.Error, OSError):
        return False


def cwd(pid: int) -> str | None:
    """The process cwd (realpath), or None when it cannot be read."""
    try:
        path = psutil.Process(pid).cwd()
    except (psutil.Error, OSError):
        return None
    if not path:
        return None
    return os.path.realpath(path)
