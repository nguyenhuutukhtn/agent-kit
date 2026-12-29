"""Pure review-log session, start-failure and retry policy helpers."""

from __future__ import annotations

import json
import os
import sys
from typing import Any, cast

_START_FAILED = "FAILED: deepcode start failed"


def session_from_text(text: str, reviewer: str) -> str:
    """Return the last recorded session id for the reviewer kind.

    Args:
        text: Reviewer log text belonging to the current run.
        reviewer: Reviewer spec (deepseek, opencode or opencode:<model>, ...).

    Returns:
        The last non-empty session id, or an empty string.
    """
    found = ""
    opencode = reviewer == "opencode" or reviewer.startswith("opencode:")
    for line in text.splitlines():
        if opencode:
            try:
                event = json.loads(line)
            except ValueError:
                event = None
            candidate = ""
            if isinstance(event, dict):
                candidate = cast(dict[str, Any], event).get("sessionID", "")
            candidate = candidate.strip() if isinstance(candidate, str) else ""
        else:
            if not line.startswith("session: "):
                continue
            candidate = line[len("session: ") :].strip()
        if candidate:
            found = candidate
    return found


def review_session(root: str, ident: str, offset: int, reviewer: str) -> str:
    """Find a session recorded after a byte offset in the review log.

    Args:
        root: Repository root holding build/logs.
        ident: Task id.
        offset: Log byte size before this review run; a shorter log resets it to 0.
        reviewer: Reviewer spec.

    Returns:
        Session id or an empty string.
    """
    path = os.path.join(root, "build", "logs", ident + "-review.log")
    try:
        with open(path, "rb") as handle:
            if os.fstat(handle.fileno()).st_size < offset:
                offset = 0  # this run replaced the log, so all of it belongs to the run
            handle.seek(offset)
            # Cap the read at 1 MiB: a truncated log only yields a session found in its prefix;
            # without one the review falls back to a fresh run.
            data = handle.read(1024 * 1024)
    except OSError:
        # A missing or unreadable log has no session, so the caller falls back to a fresh run.
        data = b""
    return session_from_text(data.decode("utf-8", "replace"), reviewer)


def has_start_failure(text: str) -> bool:
    """Tell whether reviewer output records a deepcode start failure.

    Args:
        text: Contents of the review result file.

    Returns:
        True when a line starts with the start-failure marker.
    """
    return any(line.startswith(_START_FAILED) for line in text.splitlines())


def should_retry_start_failed(verdict: str, session: str, start_failed: bool) -> bool:
    """Tell whether a no-verdict deepseek review retries fresh after start failure.

    Args:
        verdict: Reviewer verdict (``none`` when missing).
        session: Session id found for this run, or empty.
        start_failed: True when the result file holds the start-failure marker.

    Returns:
        True only for a missing verdict, no session and a recorded start failure.
    """
    return verdict == "none" and not session and start_failed


def missing_verdict_message(provider_down: bool = False, start_failed: bool = False) -> str:
    """Return the NEEDS-PM message for a reviewer run without a verdict.

    Args:
        provider_down: True after a provider-down retry also produced no verdict.
        start_failed: True after a start-failure retry also produced no verdict.

    Returns:
        The state message written to the chain log.
    """
    if provider_down:
        return "NEEDS-PM: no reviewer verdict (provider down)"
    if start_failed:
        return "NEEDS-PM: no reviewer verdict (reviewer start failed)"
    return "NEEDS-PM: no reviewer verdict"


def _read(path: str) -> str:
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        # Missing or unreadable output has no marker, so the caller treats it as no output.
        return ""


def main(argv: list[str]) -> int:
    """Run one review-policy query for the shell review stage.

    Args:
        argv: Subcommand and its arguments.

    Returns:
        Process exit code; 0 means true or printed output, 1 false, 2 usage error.
    """
    if not argv:
        return 2
    command, args = argv[0], argv[1:]
    if command == "session" and len(args) == 4:
        try:
            offset = int(args[2])
        except ValueError:
            return 2
        print(review_session(args[0], args[1], offset, args[3]))
        return 0
    if command == "start-failed" and len(args) == 1:
        return 0 if has_start_failure(_read(args[0])) else 1
    if command == "should-retry" and len(args) == 3:
        failed = args[2] == "1"
        return 0 if should_retry_start_failed(args[0], args[1], failed) else 1
    if command == "missing-error" and len(args) <= 1:
        if args == ["provider"]:
            message = missing_verdict_message(provider_down=True)
        elif args == ["start"]:
            message = missing_verdict_message(start_failed=True)
        elif not args:
            message = missing_verdict_message()
        else:
            return 2
        print(message)
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
