"""Run registry writes, resume carry-over lookups and record-extra validation."""

from __future__ import annotations

import contextlib
import glob
import importlib
import json
import os
import re
import sys
from dataclasses import dataclass
from typing import Protocol, cast

_EXTRA_TYPES: dict[str, type] = {"account": str, "attached": bool, "edit_only": bool, "pnpm": bool, "preset": str}


def record_extra_fragment(value: str) -> str:
    """Validate AGENT_RUN_RECORD_EXTRA and return a comma-prefixed JSON object fragment."""
    try:
        decoded = json.loads(value)
        if not isinstance(decoded, dict):
            raise ValueError()
        mapping = cast(dict[object, object], decoded)
        if any(key not in _EXTRA_TYPES or type(item) is not _EXTRA_TYPES[str(key)] for key, item in mapping.items()):
            raise ValueError()
        encoded = json.dumps(mapping, ensure_ascii=True, separators=(",", ":"))
    except (ValueError, TypeError) as error:
        raise ValueError("invalid AGENT_RUN_RECORD_EXTRA") from error
    return f",{encoded[1:-1]}" if mapping else ""


def carry_record(runfile: str, run_id: str, cwd: str) -> str:
    """Brief, role and launcher carried from a same-checkout registry record."""
    record: object = None
    try:
        with open(runfile, encoding="utf-8") as handle:
            record = json.load(handle)
    except FileNotFoundError:
        archive = os.path.join(os.path.dirname(runfile), "archive")
        if not os.path.islink(archive):
            name = os.path.basename(runfile)
            candidates = glob.glob(os.path.join(glob.escape(archive), glob.escape(name[:-9]) + "-*.run.json"))
            candidates.append(os.path.join(archive, name))
            candidates = [candidate for candidate in candidates if os.path.isfile(candidate)]
            for candidate in sorted(candidates, key=lambda item: os.stat(item).st_mtime, reverse=True):
                try:
                    with open(candidate, encoding="utf-8") as handle:
                        record = json.load(handle)
                    break
                except (OSError, ValueError):
                    continue
    except (OSError, ValueError):
        pass
    mapping: dict[str, object] = cast(dict[str, object], record) if isinstance(record, dict) else {}
    recorded_cwd = mapping.get("cwd")
    if isinstance(recorded_cwd, str) and recorded_cwd and os.path.realpath(recorded_cwd) != os.path.realpath(cwd):
        sys.stderr.write(f"agent-run: ignoring registry of {run_id} from another repo ({recorded_cwd})\n")
        mapping = {}
    lines: list[str] = []
    for key in ("brief", "role", "launcher"):
        item = mapping.get(key)
        lines.append(item if isinstance(item, str) else "")
    return "\n".join(lines)


class _RunStatusModule(Protocol):
    def derive(self, record: dict[str, object]) -> str:
        """Derive the display status of a registry record."""
        ...


def resume_live_pid(runfile: str, runstatus_lib: str) -> str:
    """Return the pid of a still-running registry record, or an empty string."""
    try:
        with open(runfile, encoding="utf-8") as handle:
            loaded = json.load(handle)
    except (OSError, ValueError):
        loaded = None
    if not isinstance(loaded, dict):
        return ""
    record = cast(dict[str, object], loaded)
    sys.path.insert(0, runstatus_lib)
    module = cast(_RunStatusModule, importlib.import_module("runstatus"))
    if module.derive(record) != "running":
        return ""
    pid = record.get("pid")
    if isinstance(pid, int) and not isinstance(pid, bool) and pid > 1:
        return str(pid)
    return ""


@dataclass(frozen=True)
class RecordFields:
    """Values recorded in one run.json write."""

    run_id: str
    agent: str
    pid: int
    runner: int
    cwd: str
    started: str
    log: str
    status: str
    ended: str = ""
    brief: str = ""
    role: str = ""
    model: str = ""
    effort: str = ""
    sandbox: str = ""
    flags: str = ""
    provider: str = ""
    launcher: str = ""
    release: str = ""
    minutes: str = ""
    holder: str = ""
    jail_requested: bool = False
    jail_active: bool = False
    jail_reason: str = ""
    record_extra: str = ""


def build_record(fields: RecordFields) -> dict[str, object]:
    """Build the ordered run.json mapping from fields, matching the bash writer."""
    status = fields.status
    sub_status = ""
    ended = ""
    if fields.holder and status != "running":
        sub_status = status
        status = "running"
    elif fields.ended:
        ended = fields.ended
    record: dict[str, object] = {
        "id": fields.run_id,
        "agent": fields.agent,
        "pid": fields.pid,
        "runner": fields.runner,
        "cwd": fields.cwd,
        "started": fields.started,
        "log": fields.log,
        "status": status,
    }
    if ended:
        record["ended"] = ended
    _add_optional(record, fields)
    if sub_status:
        record["sub_status"] = sub_status
    if fields.record_extra:
        extras = cast(dict[str, object], json.loads("{" + fields.record_extra[1:] + "}"))
        record.update(extras)
    if fields.jail_requested:
        record["jail"] = fields.jail_active
        record["jailReason"] = fields.jail_reason
    return record


def _add_optional(record: dict[str, object], fields: RecordFields) -> None:
    for key, value in (
        ("brief", fields.brief),
        ("role", fields.role),
        ("model", fields.model),
        ("effort", fields.effort),
        ("sandbox", fields.sandbox),
        ("flags", fields.flags),
        ("provider", fields.provider),
        ("launcher", fields.launcher),
        ("release", fields.release),
    ):
        if value:
            record[key] = value
    if re.fullmatch(r"[0-9]+", fields.minutes):
        record["capMinutes"] = int(fields.minutes)
    if fields.holder:
        record["holder"] = int(fields.holder)


def write_record(runfile: str, record: dict[str, object], runner_pid: int) -> None:
    """Write a registry record atomically through a temporary file in the same directory."""
    temporary = f"{runfile}.tmp.{runner_pid}"
    try:
        with open(temporary, "w", encoding="utf-8", newline="\n") as handle:
            json.dump(record, handle, ensure_ascii=False, separators=(",", ":"))
            handle.write("\n")
        os.replace(temporary, runfile)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(temporary)
        raise
