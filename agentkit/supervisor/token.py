"""Token sweep and live token probing for the watchdog."""

from __future__ import annotations

import contextlib
import importlib.util
import os
import signal
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Protocol, cast

TOKEN_ENV = b"AGENT_RUN_TOKEN="


def token_pids(token: str, proc_root: str = "/proc") -> list[int]:
    """Pids whose environment carries AGENT_RUN_TOKEN=token under proc_root."""
    needle = TOKEN_ENV + token.encode()
    matches: list[int] = []
    try:
        names = os.listdir(proc_root)
    except OSError:
        return matches
    for name in names:
        if not name.isdigit():
            continue
        try:
            with open(f"{proc_root}/{name}/environ", "rb") as handle:
                if needle in handle.read().split(b"\0"):
                    matches.append(int(name))
        except OSError:
            pass
    return matches


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


@dataclass
class TokenSweepOptions:
    """Injected environment for TokenSweep (tests use fakes)."""

    exclude: int = 0
    platform: str = sys.platform
    proc_root: str = "/proc"
    now: Callable[[], float] = time.time
    sleep: Callable[[float], None] = time.sleep
    signal_process: Callable[[int, int], None] = os.kill
    scan: Callable[[str, str], list[int]] = token_pids
    alive: Callable[[int], bool] = _pid_alive


class TokenSweep:
    """Terminate processes that carry one run's AGENT_RUN_TOKEN environment marker."""

    def __init__(self, token: str, options: TokenSweepOptions | None = None) -> None:
        """Create a sweeper for token with optional injected environment."""
        self.token = token
        self.options = options or TokenSweepOptions()

    def sweep(self) -> None:
        """Send SIGTERM to matching processes, wait up to 2 s, then SIGKILL survivors."""
        options = self.options
        if options.platform.startswith("darwin"):
            return
        pids = [pid for pid in options.scan(self.token, options.proc_root) if pid not in (options.exclude, os.getpid())]
        for pid in pids:
            self._signal(pid, signal.SIGTERM)
        if pids:
            deadline = options.now() + 2
            while options.now() < deadline and any(options.alive(pid) for pid in pids):
                options.sleep(0.05)
            for pid in pids:
                self._signal(pid, signal.SIGKILL)
        for pid in options.scan(self.token, options.proc_root):
            if pid not in (options.exclude, os.getpid()):
                self._signal(pid, signal.SIGKILL)

    def _signal(self, pid: int, signum: int) -> None:
        with contextlib.suppress(OSError):
            self.options.signal_process(pid, signum)


class TokencapModule(Protocol):
    """The subset of lib/tokencap.py used by the watchdog."""

    def thread_from_log(self, path: str) -> str | None:
        """Return the latest thread.started id from a log."""
        ...

    def live(self, thread: str, since: float, home: str) -> int | None:
        """Return uncached tokens for thread since the given epoch time."""
        ...


def load_tokencap(path: str) -> TokencapModule:
    """Load lib/tokencap.py from path as the module used by TokencapProbe."""
    spec = importlib.util.spec_from_file_location("agentkit_supervisor_tokencap", path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load tokencap from {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return cast(TokencapModule, module)


class TokencapProbe:
    """TokenProbe backed by lib/tokencap.py and a run log read through fd 9."""

    def __init__(self, module: TokencapModule, log_path: str, home: str) -> None:
        """Store the token helper module, log path and codex home directory."""
        self.module = module
        self.log_path = log_path
        self.home = home

    def thread(self) -> str:
        """Return the current thread id from the run log, or an empty string."""
        value = self.module.thread_from_log(self.log_path)
        return value or ""

    def live(self, thread: str, since: int) -> int | None:
        """Return uncached token count since the run started, or None when unknown."""
        try:
            value = self.module.live(thread, float(since), self.home)
        except (OSError, ValueError):
            return None
        return value if isinstance(value, int) and not isinstance(value, bool) else None
