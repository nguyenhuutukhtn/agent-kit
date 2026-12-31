"""Read release pins from live run and chain records (no imports from ``lib/``)."""

from __future__ import annotations

import contextlib
import json
import os
import re
import time
from pathlib import Path
from typing import Any, cast

from agentkit.shared import chain_state

CLAUDE_ID_RE = re.compile(r"^claude-[A-Za-z0-9._-]+\Z")
GHOST_IDLE_SECONDS = 30 * 60
_TERMINAL_STATES = frozenset(
    {"merged", "closed", "abandoned", "done", "failed", "cancelled", "canceled", "error", "stopped"}
)
_TERMINAL_PREFIXES = ("READY", "NEEDS-PM", "merged", "closed", "abandoned")


def _runs_dir(runs_dir: str | Path | None) -> Path:
    if runs_dir is not None:
        return Path(runs_dir)
    return Path(os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs"))


def _pid_alive(value: object) -> bool:
    if isinstance(value, bool) or value is None or not isinstance(value, (int, float, str)):
        return False
    try:
        number = float(value)
        if number > 0 and number.is_integer():
            os.kill(int(number), 0)
            return True
    except PermissionError:
        return True
    except (OSError, OverflowError, ValueError, TypeError):
        pass
    return False


def _ghost_ended(record: dict[str, Any], directory: Path) -> bool:
    run_id = record.get("id")
    if not isinstance(run_id, str) or CLAUDE_ID_RE.match(run_id) is None:
        return False
    if _pid_alive(record.get("pid")):
        return False
    try:
        registry_mtime = os.stat(os.path.join(directory, run_id + ".run.json")).st_mtime
    except OSError:
        return False
    log_mtime = 0
    log = record.get("log")
    if isinstance(log, str) and log:
        with contextlib.suppress(OSError):
            log_mtime = os.stat(log).st_mtime
    return time.time() - max(registry_mtime, log_mtime) >= GHOST_IDLE_SECONDS


def run_is_live(record: dict[str, Any], directory: Path | None = None) -> bool:
    """True when the run status derives to ``running`` (same rule as lib/runstatus.py)."""
    status = record.get("status")
    if status == "running" and _pid_alive(record.get("holder")):
        return True
    runner = record.get("runner")
    try:
        number = int(float(runner)) if not isinstance(runner, bool) and runner is not None else 0
    except (TypeError, ValueError, OverflowError):
        number = 0
    if status == "running" and number > 0:
        try:
            os.kill(number, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        except OSError:
            return True
    if status == "running" and _ghost_ended(record, directory or _runs_dir(None)):
        return False
    return status == "running"


def chain_is_live(record: dict[str, Any], directory: str | Path | None = None) -> bool:
    """Return True when a chain record is not in a terminal state.

    Args:
        record: Parsed chain registry record.
        directory: Optional directory holding chain records, used to read the pipeline state.
    """
    state = record.get("state")
    ident = record.get("id")
    if directory is not None and isinstance(ident, str) and ident:
        state = chain_state.effective_state(ident, str(directory), state)
    if not isinstance(state, str) or not state:
        return False
    return not (state in _TERMINAL_STATES or state.startswith(_TERMINAL_PREFIXES))


def _read_record(path: Path) -> dict[str, Any] | None:
    try:
        with open(path, encoding="utf-8") as handle:
            raw: object = json.load(handle)
    except (OSError, ValueError, TypeError):
        return None
    return cast("dict[str, Any]", raw) if isinstance(raw, dict) else None


def _release_of(record: dict[str, Any]) -> str | None:
    release = record.get("release")
    return release if isinstance(release, str) and release else None


def _live_run_pins(directory: Path) -> set[str]:
    pins: set[str] = set()
    try:
        entries = sorted(directory.iterdir(), key=lambda entry: entry.name)
    except OSError:
        return pins
    for entry in entries:
        if not entry.name.endswith(".run.json") or not entry.is_file():
            continue
        record = _read_record(entry)
        if record is not None and run_is_live(record, directory):
            release = _release_of(record)
            if release:
                pins.add(release)
    return pins


def _is_chain_record(name: str) -> bool:
    return name.endswith(".json") and not name.endswith((".pipeline.json", ".check.json"))


def _live_chain_pins(directory: Path) -> set[str]:
    """Return release names pinned by live chain records.

    Args:
        directory: Runs directory containing the chains subdirectory.

    Returns:
        Release names pinned by non-terminal chain records.
    """
    pins: set[str] = set()
    chains = directory / "chains"
    try:
        entries = sorted(chains.iterdir(), key=lambda entry: entry.name)
    except OSError:
        return pins
    for entry in entries:
        if not _is_chain_record(entry.name) or not entry.is_file():
            continue
        record = _read_record(entry)
        if record is not None and chain_is_live(record, chains):
            release = _release_of(record)
            if release:
                pins.add(release)
    return pins


def live_releases(runs_dir: str | Path | None = None) -> set[str]:
    """Release names pinned by live runs or non-terminal chain records."""
    directory = _runs_dir(runs_dir)
    return _live_run_pins(directory) | _live_chain_pins(directory)
