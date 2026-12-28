"""Claude quota adapter: refreshes per-account usage caches and reads them into rows."""

from __future__ import annotations

import concurrent.futures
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
    claude_cache_tag,
    fetch_json,
    is_number,
    iso_reset,
    na_row,
    now_utc,
    resolve_claude_account,
    write_json_atomic,
)

DEFAULT_CACHE_NAMES = ("claude-rate.json", "claude-rate.default.json")
REFRESH_AFTER_SECONDS = 600
WINDOWS = (("five_hour", "5h"), ("seven_day", "weekly"))


def claude_account_dirs() -> list[str]:
    """List configured Claude config directories: ~/.claude first, then the accounts file, deduplicated."""
    dirs = [os.path.expanduser("~/.claude")]
    accounts_path = os.environ.get("AGENT_KIT_CLAUDE_ACCOUNTS")
    if not accounts_path:
        accounts_path = os.path.expanduser("~/.config/claude-accounts/accounts.json")
    try:
        data = as_dict(json.loads(Path(accounts_path).read_text(encoding="utf-8")))
        for directory in (data or {}).values():
            if isinstance(directory, str) and directory.strip():
                dirs.append(os.path.expanduser(directory))
    except (OSError, ValueError, TypeError):
        pass
    seen: set[str] = set()
    result: list[str] = []
    for directory in dirs:
        real = os.path.realpath(directory)
        if real not in seen:
            seen.add(real)
            result.append(directory)
    return result


def write_claude_cache(root: Path, tag: str, is_default: bool, snapshot: JsonDict) -> None:
    """Write a usage snapshot to claude-rate.<tag>.json (and claude-rate.json for the default account).

    Args:
        root: cache directory.
        tag: account cache tag.
        is_default: whether the snapshot belongs to the default account.
        snapshot: usage snapshot to store.
    """
    write_json_atomic(root / f"claude-rate.{tag}.json", snapshot)
    if is_default:
        write_json_atomic(root / "claude-rate.json", snapshot)


def cache_updated(path: Path) -> float | None:
    """Read the ``updated`` stamp of a cache file (None when missing or invalid).

    Args:
        path: cache file.
    """
    try:
        data = as_dict(json.loads(path.read_text(encoding="utf-8")))
    except (OSError, ValueError):
        return None
    updated = data.get("updated") if data is not None else None
    return float(updated) if is_number(updated) else None


def matches_account(path: Path, norm: str, account: str) -> bool:
    """Report whether a cache file belongs to an account.

    Args:
        path: cache file.
        norm: real path of the account config directory.
        account: account label, used when the file records no config_dir.
    """
    try:
        data = as_dict(json.loads(path.read_text(encoding="utf-8")))
        if data is None:
            return False
        config_dir = data.get("config_dir")
        if isinstance(config_dir, str) and config_dir:
            return os.path.realpath(os.path.expanduser(config_dir)) == norm
        return data.get("account") == account
    except (OSError, ValueError):
        return False


def claude_account_newest_cache(config_dir: str, root: Path) -> float | None:
    """Find the newest cache stamp of an account.

    Args:
        config_dir: account config directory.
        root: cache directory.

    Returns:
        The newest ``updated`` epoch across the account's cache files, or None.
    """
    account, tag, is_default = claude_cache_tag(config_dir)
    norm = os.path.realpath(os.path.expanduser(config_dir))
    candidates = [root / f"claude-rate.{tag}.json"]
    if is_default:
        candidates.extend([root / name for name in DEFAULT_CACHE_NAMES])
    stamps = [cache_updated(path) for path in candidates if path.is_file()]
    if root.is_dir():
        for path in root.glob("claude-rate.*.json"):
            if path not in candidates and path.is_file() and matches_account(path, norm, account):
                stamps.append(cache_updated(path))
    known = [stamp for stamp in stamps if stamp is not None]
    return max(known) if known else None


def read_oauth_token(config_dir: str, now_ts: int) -> str | None:
    """Read an unexpired OAuth access token.

    Args:
        config_dir: account config directory.
        now_ts: current epoch seconds.

    Returns:
        The access token, or None when missing, malformed or expired.
    """
    cred_path = Path(os.path.expanduser(config_dir)) / ".credentials.json"
    if not cred_path.is_file():
        return None
    try:
        credentials = as_dict(json.loads(cred_path.read_text(encoding="utf-8")))
    except (OSError, ValueError):
        return None
    oauth = as_dict(credentials.get("claudeAiOauth")) if credentials is not None else None
    if oauth is None:
        return None
    token = oauth.get("accessToken")
    expires_at = oauth.get("expiresAt")
    if not isinstance(token, str) or not token or not is_number(expires_at) or (expires_at / 1000.0) <= now_ts:
        return None
    return token


def reset_epoch(reset_raw: object) -> tuple[bool, int | None]:
    """Convert an API reset value to epoch seconds.

    Args:
        reset_raw: ISO string, epoch number, or None.

    Returns:
        (valid, epoch); valid is False for unparsable or unsupported values.
    """
    if isinstance(reset_raw, str):
        try:
            parsed = dt.datetime.fromisoformat(reset_raw.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=dt.UTC)
            return True, int(parsed.timestamp())
        except (ValueError, OverflowError, OSError):
            return False, None
    if is_number(reset_raw):
        return True, int(reset_raw)
    return reset_raw is None, None


def usage_windows(payload: JsonDict) -> dict[str, JsonDict]:
    """Extract the usable usage windows of an API payload.

    Args:
        payload: parsed oauth usage response.

    Returns:
        Window key (five_hour/seven_day) to {"used_percentage", "resets_at"}.
    """
    windows: dict[str, JsonDict] = {}
    for key, _ in WINDOWS:
        window = as_dict(payload.get(key))
        if window is None or not is_number(window.get("utilization")):
            continue
        valid, epoch = reset_epoch(window.get("resets_at"))
        if valid:
            windows[key] = {"used_percentage": window["utilization"], "resets_at": epoch}
    return windows


def refresh_claude_account(config_dir: str, root: Path, now_ts: int) -> None:
    """Refresh one account's usage cache from the API when it is older than 10 minutes.

    Args:
        config_dir: account config directory.
        root: cache directory.
        now_ts: current epoch seconds.
    """
    newest = claude_account_newest_cache(config_dir, root)
    if newest is not None and (now_ts - newest) < REFRESH_AFTER_SECONDS:
        return
    token = read_oauth_token(config_dir, now_ts)
    if token is None:
        return
    try:
        payload = as_dict(
            fetch_json(
                os.environ.get("AGENT_KIT_CLAUDE_USAGE_URL", "https://api.anthropic.com/api/oauth/usage"),
                {
                    "Authorization": f"Bearer {token}",
                    "Accept": "application/json",
                    "anthropic-beta": "oauth-2025-04-20",
                },
            )
        )
    except (OSError, ValueError, http.client.HTTPException):
        return
    if payload is None:
        return
    account, tag, is_default = claude_cache_tag(config_dir)
    windows = usage_windows(payload)
    if windows:
        snapshot: JsonDict = {"updated": now_ts, "account": account, "config_dir": config_dir, "source": "api"}
        snapshot.update(windows)
        write_claude_cache(root, tag, is_default, snapshot)


def refresh_claude_accounts(root: Path, now_ts: int) -> None:
    """Refresh every configured account in parallel (6 second overall wait).

    Args:
        root: cache directory.
        now_ts: current epoch seconds.
    """
    dirs = claude_account_dirs()
    if len(dirs) == 1:
        refresh_claude_account(dirs[0], root, now_ts)
    elif dirs:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(dirs), 8)) as executor:
            futures = [executor.submit(refresh_claude_account, directory, root, now_ts) for directory in dirs]
            concurrent.futures.wait(futures, timeout=6)


def cache_account(data: JsonDict, path: Path) -> str:
    """Resolve the account label of a cache file.

    Args:
        data: parsed cache file.
        path: the cache file, whose name supplies a fallback label.
    """
    config_dir = data.get("config_dir")
    if isinstance(config_dir, str) and config_dir:
        return resolve_claude_account(config_dir)[0]
    account = data.get("account")
    if isinstance(account, str) and account:
        return account if account == "-" else resolve_claude_account(account)[0]
    name = path.name
    if name in DEFAULT_CACHE_NAMES or not (name.startswith("claude-rate.") and name.endswith(".json")):
        return "-"
    part = name[len("claude-rate.") : -len(".json")]
    return "-" if part == "default" else part


def window_row(data: JsonDict, key: str, label: str, account: str, age: int) -> QuotaRow | None:
    """Build the row of one cached window.

    Args:
        data: parsed cache file.
        key: window key in the file.
        label: window name for the row.
        account: account label.
        age: seconds since the cache was written.

    Returns:
        The row, or None when the window is missing or invalid.
    """
    try:
        window = data[key]
        used, reset = window["used_percentage"], window["resets_at"]
        if not is_number(used) or (reset is not None and not is_number(reset)):
            return None
        remaining = 100
        reset_text = "-"
        if reset is None or reset > now_utc().timestamp():
            remaining = max(0, min(100, 100 - math.ceil(used)))
            reset_text = "-" if reset is None else iso_reset(reset)
    except (KeyError, TypeError, ValueError, OverflowError, OSError):
        return None
    return {
        "pool": "claude",
        "account": account,
        "window": label,
        "remaining": remaining,
        "reset": reset_text,
        "age": age,
    }


def age_text(age_seconds: int) -> str:
    """Format an age as minutes, hours (under 48h) or days.

    Args:
        age_seconds: age in seconds.
    """
    if age_seconds < 3600:
        return f"{age_seconds // 60}m"
    if age_seconds < 48 * 3600:
        return f"{age_seconds // 3600}h"
    return f"{age_seconds // 86400}d"


def read_account_cache(path: Path) -> tuple[float, str, list[QuotaRow]] | None:
    """Read one cache file into rows.

    Args:
        path: cache file.

    Returns:
        (updated, account, rows) or None when the file is unreadable or has no valid stamp.
    """
    try:
        data = as_dict(json.loads(path.read_text(encoding="utf-8")))
        updated = data.get("updated") if data is not None else None
        if data is None or not is_number(updated):
            return None
        age = max(0, int(now_utc().timestamp() - updated))
        account = cache_account(data, path)
    except (OSError, ValueError, TypeError, KeyError, OverflowError):
        return None
    rows = [row for key, label in WINDOWS if (row := window_row(data, key, label, account, age)) is not None]
    return updated, account, rows


def claude_rows() -> list[QuotaRow]:
    """Refresh and read claude quota rows, one account at a time (default account first)."""
    root = cache_dir()
    refresh_claude_accounts(root, int(now_utc().timestamp()))
    if not root.exists():
        return [na_row("claude")]
    candidates = [root / "claude-rate.json"] if (root / "claude-rate.json").is_file() else []
    candidates.extend(path for path in sorted(root.glob("claude-rate.*.json")) if path.is_file())
    accounts: dict[str, tuple[float, list[QuotaRow]]] = {}
    newest_updated: float | None = None
    for path in candidates:
        parsed = read_account_cache(path)
        if parsed is None:
            continue
        updated, account, rows = parsed
        if newest_updated is None or updated > newest_updated:
            newest_updated = updated
        if rows and (account not in accounts or updated > accounts[account][0]):
            accounts[account] = (updated, rows)
    if not accounts and newest_updated is not None:
        age = age_text(max(0, int(now_utc().timestamp() - newest_updated)))
        return [
            {
                "pool": "claude",
                "account": "-",
                "window": "-",
                "remaining": f"n/a (last snapshot {age} ago)",
                "reset": "-",
            }
        ]
    ordered = sorted(accounts, key=lambda name: (0 if name == "-" else 1, name))
    return [row for name in ordered for row in accounts[name][1]] or [na_row("claude")]
