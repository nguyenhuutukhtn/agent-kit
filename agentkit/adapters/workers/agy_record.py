"""Run-record reads and atomic field updates for the agy adapter (paths come from the StateStore port)."""

from __future__ import annotations

import json
import os
import stat
import tempfile
from contextlib import suppress
from dataclasses import dataclass
from datetime import datetime
from typing import Any, cast

from agentkit.ports.worker import StateStore


@dataclass
class Verdict:
    holder: int
    final_code: int
    blocked: str | None = None
    interrupted: str | None = None
    resumes_used: int = 0
    minutes: int = 0


def record_text(record: dict[str, Any], key: str) -> str:
    value = record.get(key)
    if isinstance(value, str):
        return value
    if isinstance(value, int) and not isinstance(value, bool):
        return str(value)
    return ""


def carry_policy_flags(record: dict[str, Any], root: str, options: Any) -> None:
    """Carry unset pnpm, go, and preset flags from a same-checkout run record.

    Args:
        record: Loaded run registry dictionary.
        root: Resolved repository or workspace root.
        options: Mutable parsed AgyArgs instance.
    """
    cwd = record.get("cwd")
    if cwd and (not isinstance(cwd, str) or os.path.realpath(cwd) != os.path.realpath(root)):
        return
    if not options.pnpm_set:
        options.pnpm = record.get("pnpm") is True
    if not options.go_set:
        options.go = "go" in str(record.get("flags") or "").split(",")
    if not options.preset_set:
        preset = record.get("preset")
        options.preset = preset if isinstance(preset, str) and preset == "worktree" else ""


def load_record(store: StateStore | None, path: str, run_id: str) -> tuple[dict[str, Any], bool]:
    if store is not None:
        try:
            loaded = cast("dict[str, Any]", store.load_run(run_id).data)
            data = dict(loaded)
            if data:
                return data, True
        except (OSError, ValueError):
            pass
    try:
        with open(path, encoding="utf-8") as handle:
            raw = json.load(handle)
    except (OSError, ValueError):
        return {}, False
    if isinstance(raw, dict):
        return cast("dict[str, Any]", raw), True
    return {}, False


def update_extras(path: str, account: str, edit_only: bool, pnpm: bool, preset: str) -> None:
    temporary = None
    try:
        with open(path, encoding="utf-8") as handle:
            record = json.load(handle)
        if not isinstance(record, dict):
            raise ValueError("registry record is not an object")
        typed = cast("dict[str, Any]", record)
        typed["account"] = account
        typed["edit_only"] = edit_only
        typed["pnpm"] = pnpm
        typed["preset"] = preset
        mode = os.stat(path).st_mode
        descriptor, temporary = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".agy-account-")
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                json.dump(typed, handle)
            os.chmod(temporary, mode & 0o777)
            os.replace(temporary, path)
            temporary = None
        except OSError:
            with suppress(OSError):
                os.unlink(temporary)
            raise
    except (OSError, ValueError):
        pass


def set_verdict(path: str, verdict: Verdict) -> None:
    temporary = None
    try:
        with open(path, encoding="utf-8") as handle:
            record = json.load(handle)
        if not isinstance(record, dict):
            raise ValueError("record is not an object")
        typed = cast("dict[str, Any]", record)
        if typed.get("holder") != verdict.holder:
            raise ValueError("different holder")
        code = str(verdict.final_code)
        status = "exit " + code
        sub_status = typed.get("sub_status", "")
        if code == "124" and isinstance(sub_status, str) and sub_status.startswith("killed:"):
            status = sub_status
        elif code == "5" and verdict.blocked is not None:
            status = verdict.blocked
        elif code == "7" and verdict.interrupted is not None:
            status = "interrupted: " + verdict.interrupted.strip()
        typed["status"] = status
        typed["ended"] = datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")
        typed.pop("holder", None)
        if verdict.resumes_used > 0:
            typed["capMinutes"] = verdict.minutes
        mode = stat.S_IMODE(os.stat(path).st_mode)
        descriptor, temporary = tempfile.mkstemp(prefix=".agy-verdict-", dir=os.path.dirname(path))
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(typed, handle)
        os.chmod(temporary, mode)
        os.replace(temporary, path)
        temporary = None
    except (OSError, ValueError, TypeError):
        pass
    finally:
        if temporary is not None:
            with suppress(OSError):
                os.unlink(temporary)
