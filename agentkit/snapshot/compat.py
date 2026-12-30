"""Typed lazy loaders for legacy ``lib/`` modules used by ``agentkit.snapshot``."""

from __future__ import annotations

import importlib
import os
import sys
from typing import Any, Protocol, cast


class ChainRegistryModule(Protocol):
    """Subset of ``lib/chain_registry.py`` used by snapshot."""

    def read(self, path: str) -> dict[str, Any]:
        """Read and validate one chain JSON record from ``path``.

        Args:
            path: filesystem path to the chain JSON file.
        """
        ...


class CloseModule(Protocol):
    """Subset of ``lib/close.py`` used by token snapshot aggregation."""

    CACHED_OUTSIDE_PROMPT: set[str] | frozenset[str] | tuple[str, ...]

    def ledger_number(self, usage: dict[str, Any], key: str) -> int:
        """Extract a non-negative integer usage counter for ``key``.

        Args:
            usage: usage dictionary from a ``.usage.jsonl`` entry.
            key: counter field name.
        """
        ...


class ConfigModule(Protocol):
    """Subset of ``lib/config.py`` used to locate PM files."""

    ConfigError: type[Exception]

    def workspace_header(self, path: str) -> bool:
        """Return whether a config file declares ``[workspace]``.

        Args:
            path: path to ``.agent-kit.toml``.
        """
        ...

    def load(self, root: str, mode: str) -> dict[str, Any]:
        """Return effective config values for ``root``.

        Args:
            root: repository or workspace root.
            mode: ``repo`` or ``workspace``.
        """
        ...


class RedactModule(Protocol):
    """Subset of ``lib/redact.py`` used by snapshot presentation."""

    def redact(self, text: str, limit: int | None = None) -> str:
        """Redact secrets from ``text`` and optionally truncate to ``limit``.

        Args:
            text: input text to sanitise.
            limit: optional maximum character length.
        """
        ...


class RunStatusModule(Protocol):
    """Subset of ``lib/runstatus.py`` used by snapshot."""

    def derive(self, record: dict[str, Any]) -> str:
        """Derive effective live/stale/done status for a run record.

        Args:
            record: run record dictionary.
        """
        ...

    def read_record(self, ident: str) -> dict[str, Any] | None:
        """Load one run record by identifier, or ``None`` if absent/invalid.

        Args:
            ident: run identifier.
        """
        ...

    def wait_state(self, record: dict[str, Any]) -> str:
        """Return the agent-wait state, adding stale for dead recorded pids.

        Args:
            record: run record dictionary.
        """
        ...

    def log_idle_seconds(self, record: dict[str, Any], now: float | None = None) -> float | None:
        """Return seconds since the run log changed, or None when unknown.

        Args:
            record: run record dictionary.
            now: current Unix time; None uses the clock.
        """
        ...


class SafeFileModule(Protocol):
    """Subset of ``lib/safefile.py`` used for symlink-safe log reads."""

    DIRECTORY: int
    NOFOLLOW: int

    def open_file(self, directory: int, name: str, flags: int) -> int:
        """Open a regular file inside ``directory`` without following symlinks.

        Args:
            directory: open directory file descriptor.
            name: filename inside ``directory``.
            flags: ``os.open`` flags.
        """
        ...


def _ensure_lib_on_path() -> None:
    repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    for directory in (os.environ.get("AGENT_KIT_LIB", ""), os.path.join(repo_root, "lib")):
        if directory and os.path.isfile(os.path.join(directory, "safefile.py")):
            if directory not in sys.path:
                sys.path.insert(0, directory)
            break


_ensure_lib_on_path()

chain_registry = cast(ChainRegistryModule, importlib.import_module("chain_registry"))
close = cast(CloseModule, importlib.import_module("close"))
config = cast(ConfigModule, importlib.import_module("config"))
redact = cast(RedactModule, importlib.import_module("redact"))
runstatus = cast(RunStatusModule, importlib.import_module("runstatus"))
safefile = cast(SafeFileModule, importlib.import_module("safefile"))
