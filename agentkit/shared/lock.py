"""Advisory file locks (flock) with symlink-safe, non-truncating opens."""

from __future__ import annotations

import contextlib
import errno
import fcntl
import os
import time
from collections.abc import Generator

POLL_SECONDS = 0.05


class LockTimeoutError(TimeoutError):
    """A lock could not be acquired within the requested timeout."""


def open_lock(path: str, *, mode: int = 0o666, readwrite: bool = False) -> int:
    """Open a lock file with O_NOFOLLOW, creating it when missing and never truncating."""
    flags = (os.O_RDWR if readwrite else os.O_WRONLY | os.O_APPEND) | os.O_CREAT
    flags |= getattr(os, "O_NOFOLLOW", 0)
    return os.open(path, flags, mode)


def try_acquire(fd: int) -> bool:
    """Take an exclusive flock without waiting; True when acquired."""
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        if exc.errno in (errno.EACCES, errno.EAGAIN):
            return False
        raise
    return True


def acquire(fd: int, *, timeout: float | None = None, poll: float = POLL_SECONDS) -> None:
    """Take an exclusive flock, waiting forever or until timeout seconds pass."""
    if timeout is None:
        fcntl.flock(fd, fcntl.LOCK_EX)
        return
    deadline = time.monotonic() + timeout
    while not try_acquire(fd):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise LockTimeoutError(f"lock not acquired within {timeout:g}s")
        time.sleep(min(poll, remaining))


def release(fd: int) -> None:
    """Release the exclusive flock held on fd."""
    fcntl.flock(fd, fcntl.LOCK_UN)


@contextlib.contextmanager
def locked(
    path: str,
    *,
    mode: int = 0o666,
    readwrite: bool = False,
    timeout: float | None = None,
    poll: float = POLL_SECONDS,
) -> Generator[int]:
    """Open path, take its exclusive flock, yield the fd, and release and close on exit."""
    fd = open_lock(path, mode=mode, readwrite=readwrite)
    acquired = False
    try:
        acquire(fd, timeout=timeout, poll=poll)
        acquired = True
        yield fd
    finally:
        try:
            if acquired:
                release(fd)
        finally:
            os.close(fd)
