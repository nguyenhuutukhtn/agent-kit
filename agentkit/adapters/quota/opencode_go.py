"""OpenCode Go quota adapter: reads the usage API with a 10 minute file cache."""

from __future__ import annotations

import datetime as dt
import http.client
import json
import math
import os
from pathlib import Path

from .common import (
    JsonDict,
    QuotaRow,
    as_dict,
    cache_dir,
    fetch_json,
    is_number,
    iso_reset,
    na_row,
    now_utc,
    write_json_atomic,
)

WINDOWS = (("rolling", "5h"), ("weekly", "weekly"), ("monthly", "monthly"))
CACHE_TTL_SECONDS = 600


def read_key() -> str | None:
    """Read the opencode-go API key from the auth file (AGENT_KIT_OPENCODE_AUTH overrides the path)."""
    auth_path = Path(os.environ.get("AGENT_KIT_OPENCODE_AUTH") or Path.home() / ".local/share/opencode/auth.json")
    try:
        auth = as_dict(json.loads(auth_path.read_text(encoding="utf-8"))) or {}
        entry = as_dict(auth.get("opencode-go")) or {}
    except (OSError, ValueError, TypeError, AttributeError):
        return None
    key = entry.get("key")
    return key if isinstance(key, str) and key else None


def read_cached(path: Path) -> JsonDict | None:
    """Load a cached usage snapshot.

    Args:
        path: cache file.

    Returns:
        The snapshot when it has a numeric ``updated`` and a ``windows`` dict, else None.
    """
    try:
        cached = as_dict(json.loads(path.read_text(encoding="utf-8")))
    except (OSError, ValueError, TypeError, AttributeError):
        return None
    if cached is not None and is_number(cached.get("updated")) and isinstance(cached.get("windows"), dict):
        return cached
    return None


def reset_epoch(reset_at: object) -> int | None:
    """Convert an API ``resetsAt`` ISO string to epoch seconds (None when absent or invalid).

    Args:
        reset_at: raw API value.
    """
    if not isinstance(reset_at, str):
        return None
    try:
        parsed = dt.datetime.fromisoformat(reset_at.replace("Z", "+00:00"))
    except ValueError:
        return None
    return int((parsed.replace(tzinfo=dt.UTC) if parsed.tzinfo is None else parsed).timestamp())


def fetch_windows(key: str) -> dict[str, JsonDict]:
    """Fetch remaining percentages per window from the usage API.

    Args:
        key: opencode-go API key.

    Returns:
        Window label to {"remaining", "resets_at"}; empty when the payload has no usable window.
    """
    url = os.environ.get("AGENT_KIT_OPENCODE_GO_USAGE_URL", "https://opencode.ai/inference/go/v1/usage")
    payload = as_dict(
        fetch_json(url, {"Authorization": f"Bearer {key}", "Accept": "application/json", "User-Agent": "agent-kit"})
    )
    usage = as_dict(payload.get("usage")) if payload is not None else None
    windows: dict[str, JsonDict] = {}
    for name, label in WINDOWS:
        window = as_dict(usage.get(name)) if usage is not None else None
        if window is None:
            continue
        percent = window.get("percent")
        if not is_number(percent):
            continue
        windows[label] = {
            "remaining": max(0, min(100, 100 - math.ceil(percent))),
            "resets_at": reset_epoch(window.get("resetsAt")),
        }
    return windows


def window_row(label: str, window: JsonDict, now_ts: int, age: int) -> QuotaRow:
    """Build the row of one cached window.

    Args:
        label: window name.
        window: cached {"remaining", "resets_at"}.
        now_ts: current epoch seconds.
        age: seconds since the snapshot was taken.
    """
    remaining, reset_at = window["remaining"], window.get("resets_at")
    if isinstance(reset_at, bool) or not isinstance(reset_at, int):
        reset = "-"
    elif reset_at <= now_ts:
        remaining, reset = 100, "-"
    else:
        reset = iso_reset(reset_at)
    return {"pool": "opencode-go", "account": "-", "window": label, "remaining": remaining, "reset": reset, "age": age}


def opencode_go_rows() -> list[QuotaRow]:
    """Read opencode-go quota rows, refreshing the snapshot cache when it is 10 minutes old."""
    key = read_key()
    if key is None:
        return [na_row("opencode-go")]
    path = cache_dir() / "opencode-go-usage.json"
    now_ts = int(now_utc().timestamp())
    snapshot: JsonDict | None = read_cached(path)
    if snapshot is None or (now_ts - snapshot["updated"]) >= CACHE_TTL_SECONDS:
        try:
            windows = fetch_windows(key)
            if windows:
                snapshot = {"updated": now_ts, "windows": windows}
                write_json_atomic(path, snapshot)
        except (OSError, ValueError, http.client.HTTPException):
            pass
    if snapshot is None:
        return [na_row("opencode-go")]
    age = max(0, now_ts - snapshot["updated"])
    rows: list[QuotaRow] = []
    for _, label in WINDOWS:
        window = as_dict(snapshot["windows"].get(label))
        if window is not None and isinstance(window.get("remaining"), int):
            rows.append(window_row(label, window, now_ts, age))
    return rows or [na_row("opencode-go")]
