"""Shared quota row shape and helpers used by every provider adapter."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import math
import os
import re
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, NotRequired, TypedDict, TypeGuard, cast

LIB_DIR = Path(__file__).resolve().parents[3] / "lib"

JsonDict = dict[str, Any]


class QuotaRow(TypedDict):
    """One quota row; optional keys appear only for the providers that report them."""

    pool: str
    account: str
    window: str
    remaining: int | str
    reset: str
    age: NotRequired[int | float]
    balance_usd: NotRequired[float]
    label: NotRequired[str]


def as_dict(value: object) -> JsonDict | None:
    """Narrow a parsed JSON value.

    Args:
        value: any parsed JSON value.

    Returns:
        The value as a string-keyed dict, or None when it is not a dict.
    """
    return cast("JsonDict", value) if isinstance(value, dict) else None


def is_number(value: object) -> TypeGuard[float]:
    """Report whether a JSON value is a finite int or float (bool excluded).

    Args:
        value: any parsed JSON value.

    Returns:
        True for a finite, non-bool number.
    """
    return not isinstance(value, bool) and isinstance(value, (int, float)) and math.isfinite(value)


def now_utc() -> dt.datetime:
    """Return the current UTC time, or AGENT_KIT_NOW (must carry a timezone) when set."""
    text = os.environ.get("AGENT_KIT_NOW")
    value = dt.datetime.fromisoformat(text.replace("Z", "+00:00")) if text else dt.datetime.now(dt.UTC)
    if value.utcoffset() is None:
        raise ValueError("AGENT_KIT_NOW must include a timezone")
    return value.astimezone(dt.UTC)


def iso_reset(value: float | str | dt.datetime) -> str:
    """Format a reset moment as an ISO UTC string with a Z suffix.

    Args:
        value: epoch seconds, ISO string, or datetime; naive values count as UTC.

    Returns:
        The reset time as ``YYYY-MM-DDTHH:MM:SSZ``.
    """
    if isinstance(value, (int, float)):
        value = dt.datetime.fromtimestamp(value, dt.UTC)
    elif isinstance(value, str):
        value = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if value.tzinfo is None:
        value = value.replace(tzinfo=dt.UTC)
    return value.astimezone(dt.UTC).isoformat(timespec="seconds").replace("+00:00", "Z")


def parse_limit_reset(message: str) -> tuple[dt.datetime | None, str]:
    """Extract the "try again at" time from a usage-limit message.

    Args:
        message: error text reported by the provider.

    Returns:
        The parsed datetime and its ISO string, or (None, "-") when absent or invalid.
    """
    match = re.search(r"try again at\s+(\S+)", message, re.I)
    if not match:
        return None, "-"
    raw = match.group(1).rstrip("'\".,;)")
    try:
        parsed = dt.datetime.fromisoformat(raw.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.UTC)
        return parsed, iso_reset(parsed)
    except (ValueError, OverflowError, OSError):
        return None, "-"


def cache_dir() -> Path:
    """Return the agent-kit cache directory (AGENT_KIT_CACHE, else XDG cache)."""
    return Path(
        os.environ.get("AGENT_KIT_CACHE")
        or Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "agent-kit"
    )


def write_json_atomic(path: Path, data: object) -> None:
    """Write JSON through a temp file and rename; I/O errors are ignored.

    Args:
        path: destination file; parent directories are created.
        data: JSON-serializable payload.
    """
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        temp_path = path.with_name(path.name + f".{os.getpid()}.tmp")
        temp_path.write_text(json.dumps(data), encoding="utf-8")
        os.replace(temp_path, path)
    except OSError:
        pass


def fetch_json(url: str, headers: dict[str, str]) -> Any:
    """GET a URL and parse its JSON body (5 second timeout; localhost bypasses proxies).

    Args:
        url: endpoint to read.
        headers: request headers.

    Returns:
        The parsed JSON document.
    """
    request = urllib.request.Request(url, headers=headers)
    if urllib.parse.urlsplit(url).hostname in ("127.0.0.1", "localhost"):
        response = urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=5)
    else:
        response = urllib.request.urlopen(request, timeout=5)
    with response:
        return json.loads(response.read().decode("utf-8"))


def resolve_claude_account(config_dir: str | None) -> tuple[str, str, bool]:
    """Normalize a Claude config directory.

    Args:
        config_dir: configured directory; empty or None means the default account.

    Returns:
        (account label, hash key, is_default).
    """
    if not config_dir:
        return "-", "default", True
    norm = os.path.realpath(os.path.expanduser(config_dir))
    default_dir = os.path.realpath(os.path.expanduser("~/.claude"))
    if norm == default_dir:
        return "-", "default", True
    raw_base = os.path.basename(os.path.normpath(config_dir))
    stripped = raw_base.lstrip(".") if len(raw_base) > 1 and raw_base.startswith(".") else raw_base
    return stripped or norm, norm, False


def claude_cache_tag(config_dir: str | None) -> tuple[str, str, bool]:
    """Compute the cache tag of a Claude config directory.

    Args:
        config_dir: configured directory; empty or None means the default account.

    Returns:
        (account label, 16-hex tag used in claude-rate.<tag>.json, is_default).
    """
    account, key, is_default = resolve_claude_account(config_dir)
    tag = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    return account, tag, is_default


def na_row(pool: str) -> QuotaRow:
    """Build the n/a placeholder row of a pool.

    Args:
        pool: quota pool name.

    Returns:
        A row with remaining "n/a".
    """
    return {"pool": pool, "account": "-", "window": "-", "remaining": "n/a", "reset": "-"}
