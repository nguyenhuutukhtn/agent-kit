"""Typed common state for providers that build their own flow on WorkerProvider (claude, opencode)."""

from __future__ import annotations

import sys
from typing import TextIO, cast

from agentkit.adapters.workers.base import Context, Row, WorkerProvider
from agentkit.adapters.workers.contract import WorkContext
from agentkit.ports.worker import LogFiles, StateStore


class TypedWorker(WorkerProvider):
    """Shared, typed constructor state; subclasses add their own fields after `super().__init__`."""

    def __init__(self, ctx: Context, row: Row) -> None:  # pyright: ignore[reportMissingSuperCall]
        context = cast(WorkContext, ctx)
        self.row: Row = row
        self.agent: str = row.agent
        self.env: dict[str, str] = context.env
        self._context = context
        self._runner = context.runner
        self._out: TextIO = cast("TextIO", context.out) if context.out is not None else sys.stdout
        self._err: TextIO = cast("TextIO", context.err) if context.err is not None else sys.stderr
        self.root: str | None = None
        self.logs: LogFiles | None = None
        self.store: StateStore | None = None
        self.gated = False
