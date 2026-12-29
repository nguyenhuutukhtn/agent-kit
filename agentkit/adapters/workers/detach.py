"""Detached default launch for worker wrappers: a new session owns the worker flow and post-run work."""

from __future__ import annotations

import contextlib
import os
import signal
import subprocess
import sys
import tempfile
import time
from collections.abc import Mapping, Sequence
from typing import IO, TextIO

ATTACHED_ENV = "AGENT_RUN_ATTACHED"
CHILD_ENV = "AGENT_KIT_WORKER_DETACHED"
HOLDER_ENV = "AGENT_KIT_WORKER_HOLDER"
POLL_SECONDS = 0.02


def is_attached(env: Mapping[str, str] | None = None) -> bool:
    """True when --attached or AGENT_RUN_ATTACHED=1 selected the attached flow.

    Args:
        env: environment mapping to inspect; defaults to os.environ.
    """
    source = os.environ if env is None else env
    return source.get(ATTACHED_ENV) == "1"


def attached_flag(args: Sequence[str]) -> bool:
    """True when the launcher arguments include ``--attached`` before the prompt.

    Args:
        args: launcher arguments after the executable name (ID, flags, prompt).
    """
    return any(item == "--attached" for item in args[1:])


def strip_attached(args: Sequence[str]) -> list[str]:
    """Remove ``--attached`` flag tokens, keeping the ID, other flags and prompt.

    Args:
        args: launcher arguments after the executable name.
    """
    if not args:
        return list(args)
    return [args[0]] + [item for item in args[1:] if item != "--attached"]


def is_child(env: Mapping[str, str] | None = None) -> bool:
    """True when this process is already the detached child of a launcher.

    Args:
        env: environment mapping to inspect; defaults to os.environ.
    """
    source = os.environ if env is None else env
    return source.get(CHILD_ENV) == "1"


def _temp_stream() -> tuple[int, int]:
    """Create an unlinked temporary file with separate write and read descriptors."""
    descriptor, path = tempfile.mkstemp(prefix="agent-kit-detach.")
    os.close(descriptor)
    try:
        write_fd = os.open(path, os.O_WRONLY | os.O_APPEND)
        read_fd = os.open(path, os.O_RDONLY)
    finally:
        with contextlib.suppress(OSError):
            os.unlink(path)
    return write_fd, read_fd


def _pump(read_fd: int, stream: TextIO) -> None:
    """Copy currently available bytes from read_fd to stream and flush them."""
    while True:
        data = os.read(read_fd, 65536)
        if not data:
            return
        buffer: IO[bytes] | None = getattr(stream, "buffer", None)
        if buffer is not None:
            buffer.write(data)
            buffer.flush()
        else:
            stream.write(data.decode("utf-8", "replace"))
            stream.flush()


def run_detached(argv: Sequence[str], env: Mapping[str, str], poll_seconds: float = POLL_SECONDS) -> int:
    """Run argv in a new session, relay its output, and return its exit code.

    Args:
        argv: child command line; normally the same worker.py invocation.
        env: environment for the child process.
        poll_seconds: delay between output relays while the child runs.

    Returns:
        Shell-style exit code (128 + signal when the child died from a signal).
    """
    out_write, out_read = _temp_stream()
    error_write, error_read = _temp_stream()
    try:
        process = subprocess.Popen(
            list(argv),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=out_write,
            stderr=error_write,
            start_new_session=True,
            close_fds=True,
        )
    finally:
        os.close(out_write)
        os.close(error_write)
    previous = signal.getsignal(signal.SIGTERM)

    def forward_term(_signum: int, _frame: object) -> None:
        """Forward SIGTERM to the detached child's process group.

        Args:
            _signum: received signal number.
            _frame: interrupted stack frame.
        """
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(process.pid, signal.SIGTERM)

    signal.signal(signal.SIGTERM, forward_term)
    try:
        while process.poll() is None:
            _pump(out_read, sys.stdout)
            _pump(error_read, sys.stderr)
            time.sleep(poll_seconds)
        _pump(out_read, sys.stdout)
        _pump(error_read, sys.stderr)
        code = process.wait()
    finally:
        signal.signal(signal.SIGTERM, previous)
        os.close(out_read)
        os.close(error_read)
    return code if code >= 0 else 128 - code
