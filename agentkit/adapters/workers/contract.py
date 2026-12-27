"""Shared protocols for worker adapters: the process runner and the typed Context they cast to."""

from __future__ import annotations

from collections.abc import Callable, Sequence
from typing import Protocol

from agentkit.ports.worker import Clock, LogFiles, ProcessResult, StateStore


class Runner(Protocol):
    def run(
        self,
        argv: Sequence[str],
        *,
        env: dict[str, str],
        stdin: bytes | None = None,
        stdout: str = "inherit",
        stderr: str = "inherit",
    ) -> ProcessResult: ...


class WorkContext(Protocol):
    runner: Runner
    clock: Clock
    env: dict[str, str]
    script_root: str
    self_path: str
    store_factory: Callable[[str], StateStore]
    logs_factory: Callable[[str, str], LogFiles]
    out: object
    err: object
    chdir: Callable[[str], None]
    pid: int
