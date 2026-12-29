"""Process facts on psutil: identity (pid + create_time), liveness, state and cwd."""

from __future__ import annotations

import os
import signal
import time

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


def children(pid: int, *, recursive: bool = False) -> list[int]:
    """Child pids of pid (all descendants when recursive), empty when unreadable."""
    try:
        return [child.pid for child in psutil.Process(pid).children(recursive=recursive)]
    except (psutil.Error, OSError):
        return []


def tree(pid: int) -> list[int]:
    """All descendant pids of pid, empty when unreadable."""
    return children(pid, recursive=True)


def _signal_if_alive(pid: int, started: float, signum: int) -> bool:
    if not is_alive(pid, started):
        return False
    try:
        os.kill(pid, signum)
    except OSError:
        return False
    return True


def _tree_targets(pid: int) -> list[tuple[int, float]]:
    """Root identity first, then descendants, skipping processes that vanish while reading."""
    root_identity = identity(pid)
    if root_identity is None:
        return []
    targets = [root_identity]
    seen = {pid}
    for child_pid in tree(pid):
        child_identity = identity(child_pid)
        if child_identity is not None and child_pid not in seen:
            seen.add(child_pid)
            targets.append(child_identity)
    return targets


def signal_tree(pid: int, signum: int = signal.SIGTERM) -> bool:
    """Send signum to pid and its descendants, signalling pid first.

    Args:
        pid: root process id.
        signum: signal number for every process in the tree.

    Returns:
        True when the root process existed and was signalled; False when it was already gone.
    """
    targets = _tree_targets(pid)
    if not targets:
        return False
    root_pid, root_started = targets[0]
    root_sent = _signal_if_alive(root_pid, root_started, signum)
    for target_pid, started in targets[1:]:
        _signal_if_alive(target_pid, started, signum)
    return root_sent


def terminate_tree(pid: int, *, grace: float = 5.0) -> None:
    """Send SIGTERM to pid and its descendants, then SIGKILL survivors after grace.

    Args:
        pid: root process id.
        grace: seconds to wait after SIGTERM before SIGKILL.
    """
    targets = _tree_targets(pid)
    if not targets:
        return
    for target_pid, started in targets:
        _signal_if_alive(target_pid, started, signal.SIGTERM)
    if grace > 0:
        deadline = time.monotonic() + grace
        while time.monotonic() < deadline and any(is_alive(target_pid, started) for target_pid, started in targets):
            time.sleep(0.05)
    for target_pid, started in targets:
        _signal_if_alive(target_pid, started, signal.SIGKILL)
