"""Codex quota adapter: reads rate-limit snapshots from local session logs."""

from __future__ import annotations

import datetime as dt
import json
import os
from pathlib import Path
from typing import cast

from .common import JsonDict, QuotaRow, as_dict, iso_reset, now_utc, parse_limit_reset

WINDOW_KEYS = ("primary", "secondary")


def find_rate_limits(value: object) -> JsonDict | None:
    """Find the first nested ``rate_limits`` dict in a parsed log event.

    Args:
        value: parsed JSON value to search depth-first.

    Returns:
        The rate_limits dict, or None when absent.
    """
    mapping = as_dict(value)
    if mapping is not None:
        limits = as_dict(mapping.get("rate_limits"))
        if limits is not None:
            return limits
        children: list[object] = list(mapping.values())
    elif isinstance(value, list):
        children = list(cast("list[object]", value))
    else:
        return None
    for child in children:
        found = find_rate_limits(child)
        if found is not None:
            return found
    return None


def has_windows(limits: JsonDict) -> bool:
    """Report whether a rate_limits dict carries at least one sized window.

    Args:
        limits: rate_limits dict from a session event.
    """
    for key in WINDOW_KEYS:
        window = as_dict(limits.get(key))
        if window is not None and window.get("window_minutes"):
            return True
    return False


def active_limit_reset(event: JsonDict) -> str | None:
    """Return the reset of an unexpired "hit your usage limit" error event.

    Args:
        event: one parsed session log line.

    Returns:
        The reset string ("-" when unknown), or None when the event is not an active limit hit.
    """
    if event.get("type") != "event_msg":
        return None
    payload = as_dict(event.get("payload"))
    if payload is None or payload.get("type") != "error":
        return None
    message = payload.get("message")
    if not isinstance(message, str) or "hit your usage limit" not in message.lower():
        return None
    reset_time, reset_text = parse_limit_reset(message)
    if reset_time is not None and reset_time <= now_utc():
        return None
    return reset_text


def scan_session(lines: list[str]) -> tuple[str | None, JsonDict | None]:
    """Scan session log lines for an active limit hit and the latest rate-limit snapshot.

    Args:
        lines: raw JSONL lines of one session.

    Returns:
        (reset of the last active limit hit or None, latest snapshot with sized windows or None).
    """
    hit_reset: str | None = None
    snapshot: JsonDict | None = None
    for line in lines:
        try:
            event = as_dict(json.loads(line))
        except ValueError:
            continue
        if event is None:
            continue
        reset = active_limit_reset(event)
        if reset is not None:
            hit_reset = reset
        limits = find_rate_limits(event)
        if limits is not None and has_windows(limits):
            snapshot = limits
    return hit_reset, snapshot


def window_row(window: JsonDict) -> QuotaRow:
    """Build the codex row of one rate-limit window.

    Args:
        window: primary/secondary window dict with window_minutes set.
    """
    minutes = window["window_minutes"]
    label = "5h" if minutes == 300 else "weekly" if minutes == 10080 else f"{minutes}m"
    remaining = max(0, min(100, int(100 - float(window.get("used_percent") or 0))))
    reset_at = window.get("resets_at")
    reset = "-"
    if reset_at:
        if float(reset_at) <= now_utc().timestamp():
            remaining = 100
        reset = iso_reset(dt.datetime.fromtimestamp(float(reset_at), dt.UTC))
    return {"pool": "codex", "account": "-", "window": label, "remaining": remaining, "reset": reset}


def snapshot_rows(snapshot: JsonDict) -> list[QuotaRow]:
    """Build codex rows from a rate-limit snapshot.

    Args:
        snapshot: rate_limits dict with primary/secondary windows.
    """
    rows: list[QuotaRow] = []
    for key in WINDOW_KEYS:
        window = as_dict(snapshot.get(key))
        if window is not None and window.get("window_minutes"):
            rows.append(window_row(window))
    return rows


def session_rows(path: Path) -> list[QuotaRow] | None:
    """Read one session file.

    Args:
        path: rollout JSONL file.

    Returns:
        Rows when the session is an openai one with a limit hit or snapshot, else None.
    """
    lines = path.read_text(errors="replace").splitlines()
    if not lines:
        return None
    meta = as_dict(json.loads(lines[0]))
    if meta is None:
        return None
    payload = as_dict(meta.get("payload")) or {}
    # Real session_meta nests the provider in payload; relay (e.g. luna-relay) sessions are skipped.
    if payload.get("model_provider", meta.get("model_provider")) != "openai":
        return None
    hit_reset, snapshot = scan_session(lines)
    if hit_reset is not None:
        return [
            {"pool": "codex", "account": "-", "window": name, "remaining": 0, "reset": hit_reset}
            for name in ("5h", "weekly")
        ]
    if snapshot is None:
        return None
    return snapshot_rows(snapshot) or None


def codex_rows() -> list[QuotaRow]:
    """Read codex quota rows from the newest local sessions (AGENT_QUOTA_CODEX_DIR overrides the root)."""
    root = Path(os.environ.get("AGENT_QUOTA_CODEX_DIR", str(Path.home() / ".codex/sessions")))
    files = sorted(root.glob("**/rollout-*.jsonl"), key=lambda path: path.stat().st_mtime, reverse=True)[:400]
    for path in files:
        try:
            rows = session_rows(path)
        except (OSError, ValueError, TypeError):
            continue
        if rows:
            return rows
    return []
