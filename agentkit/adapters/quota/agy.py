"""Antigravity (agy) quota adapter: parses `agent-agy --quota --account all` output."""

from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path

from .common import QuotaRow, as_dict

LOG_TAIL_BYTES = 1024 * 1024
FAMILY_POOLS = {"Gemini Models": "agy-gemini", "Claude and GPT models": "agy-claude", "Gemini 4 Argon": "agy-gemini"}


def newest_logs(root: Path) -> list[Path]:
    """List the 20 most recently modified entries of a log directory, newest first.

    Args:
        root: directory holding agy log files.
    """
    files: list[tuple[float, Path]] = []
    for path in root.glob("*"):
        try:
            files.append((path.stat().st_mtime, path))
        except OSError:
            continue
    files.sort(key=lambda item: item[0], reverse=True)
    return [path for _, path in files[:20]]


def logged_in_email() -> str | None:
    """Find the latest "authenticated successfully as" email in recent default-account logs."""
    root = Path(os.environ.get("AGENT_AGY_LOG_DIR") or Path.home() / ".gemini/antigravity-cli/log")
    for path in newest_logs(root):
        try:
            with path.open("rb") as log:
                log.seek(0, os.SEEK_END)
                log.seek(max(0, log.tell() - LOG_TAIL_BYTES))
                tail = log.read(LOG_TAIL_BYTES).decode("utf-8", errors="replace")
        except OSError:
            continue
        matches = re.findall(r"authenticated successfully as ([^\s]+@[^\s]+)", tail)
        if matches:
            return matches[-1]
    return None


def token_email(account: str) -> str | None:
    """Read the OAuth token email of a named account (None for an unsafe account name).

    Args:
        account: account directory name under the agy accounts root.
    """
    root = Path(os.environ.get("AGENT_AGY_ACCOUNTS_DIR") or Path.home() / ".config/agent-kit/agy-accounts")
    if account in (".", "..") or Path(account).name != account:
        return None
    token = as_dict(
        json.loads((root / account / ".gemini/antigravity-cli/antigravity-oauth-token").read_text(encoding="utf-8"))
    )
    email = token.get("id_token_email") if token is not None else None
    return email if isinstance(email, str) else None


def agy_label(account: str) -> str | None:
    """Return the email local part labelling an agy account.

    Args:
        account: account name, or "default" for the logged-in CLI account.

    Returns:
        The local part of a well-formed email, or None when unknown.
    """
    try:
        email = logged_in_email() if account == "default" else token_email(account)
        if isinstance(email, str) and email.count("@") == 1:
            local, domain = email.split("@")
            if local and domain and not any(char.isspace() for char in email):
                return local
    except (OSError, ValueError, TypeError, AttributeError):
        pass
    return None


def window_name(family: str, label: str) -> str | None:
    """Map a quota line to its window name.

    Args:
        family: model family column.
        label: window description column.

    Returns:
        "argon-weekly", "weekly", "5h", or None when the window is unknown.
    """
    if family == "Gemini 4 Argon":
        return "argon-weekly"
    if "Weekly" in label:
        return "weekly"
    if "Five Hour" in label:
        return "5h"
    return None


def line_row(line: str, account: str) -> QuotaRow | None:
    """Parse one tab-separated quota line.

    Args:
        line: output line from agent-agy.
        account: account the line belongs to.

    Returns:
        The row, or None for unknown families, windows, or unparsable percentages.
    """
    fields = line.split("\t")
    if len(fields) < 4:
        return None
    family, label, percent, reset = fields[:4]
    pool = FAMILY_POOLS.get(family)
    window = window_name(family, label)
    if not pool or not window:
        return None
    try:
        remaining = int(float(percent.rstrip("%")))
    except ValueError:
        return None
    return {"pool": pool, "account": account, "window": window, "remaining": remaining, "reset": reset}


def parse_quota(output: str) -> list[QuotaRow]:
    """Parse the full `agent-agy --quota --account all` output.

    Args:
        output: stdout of agent-agy.
    """
    rows: list[QuotaRow] = []
    account: str | None = None
    for line in output.splitlines():
        if line.startswith("== "):
            header = line[3:]
            account = header.split(":", 1)[0]
            if header.endswith(": not logged in"):
                rows.extend(
                    {"pool": pool, "account": account, "window": "-", "remaining": "not-logged-in", "reset": "-"}
                    for pool in ("agy-gemini", "agy-claude")
                )
        elif account is not None:
            row = line_row(line, account)
            if row is not None:
                rows.append(row)
    return rows


def agy_rows() -> list[QuotaRow]:
    """Read agy quota rows for every account (AGENT_QUOTA_AGY overrides the command).

    Raises:
        RuntimeError: when agent-agy fails without producing account output.
    """
    command = os.environ.get("AGENT_QUOTA_AGY", "agent-agy")
    result = subprocess.run([command, "--quota", "--account", "all"], text=True, capture_output=True)
    # --account all exits 1 when one account is not logged in; its output is still complete.
    if result.returncode and "== " not in result.stdout:
        raise RuntimeError((result.stderr.strip() or f"agent-agy exited {result.returncode}")[:120])
    rows = parse_quota(result.stdout)
    labels: dict[str, str | None] = {}
    for row in rows:
        account = row["account"]
        if account not in labels:
            labels[account] = agy_label(account)
        label = labels[account]
        if label:
            row["label"] = label
    return rows
