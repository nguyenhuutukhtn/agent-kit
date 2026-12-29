"""Pure review-log session, start-failure and retry policy helpers."""

from __future__ import annotations

import json
import os
import re
import stat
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


def session_from_log_file(path: str, offset: int, reviewer: str) -> str:
    """Find a session recorded after a byte offset in a worker log file.

    Args:
        path: Worker log path (``build/logs/<id>-review.log`` or ``-test.log``).
        offset: Log byte size before this launch; a shorter log resets it to 0.
        reviewer: Reviewer or tester spec.

    Returns:
        The last session id recorded after the offset, or an empty string.
    """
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
    return session_from_log_file(path, offset, reviewer)


def log_offset(path: str) -> int:
    """Return a regular log file's byte size, or 0 when it is missing or not regular.

    Args:
        path: Log file path.

    Returns:
        Byte offset used to ignore earlier output for the same id.
    """
    try:
        metadata = os.stat(path)
    except OSError:
        return 0
    return metadata.st_size if stat.S_ISREG(metadata.st_mode) else 0


_QUOTA_CLAUDE_LOW = re.compile(
    r"^agent-agy: Claude pool low \(weekly=[^(),]+ five-hour=[^(),]+, min=[0-9]{1,3}%\): use real Claude$"
)
_QUOTA_PICK_LINE = re.compile(
    r"^[a-z0-9][a-z0-9-]*: (?:gemini|argon|claude) weekly (?:[0-9]{1,3}|\?)% five-hour (?:[0-9]{1,3}%|n/a)$"
)
_QUOTA_UNAVAILABLE = re.compile(r"^[a-z0-9][a-z0-9-]*: quota unavailable$")


def quota_refusal(exit_code: int, stderr_text: str) -> bool:
    """Tell whether an agent-agy launch refused before the model started for quota.

    Args:
        exit_code: Launcher process exit code; only 4 can be a quota refusal.
        stderr_text: Launcher stderr captured separately from stdout.

    Returns:
        True when an exact Claude-pool-low or account-pick refusal line is present.
    """
    if exit_code != 4:
        return False
    for raw_line in stderr_text.splitlines():
        line = raw_line.rstrip("\r")
        if _QUOTA_CLAUDE_LOW.match(line) or _QUOTA_PICK_LINE.match(line) or _QUOTA_UNAVAILABLE.match(line):
            return True
    return False


def nostart_run(
    exit_code: int,
    out_path: str,
    log_state: tuple[str, int],
    launch_output: tuple[str, str],
    reviewer: str,
) -> bool:
    """Tell whether a launched reviewer or tester never started.

    Args:
        exit_code: Launcher process exit code.
        out_path: Expected result file path.
        log_state: Worker log path and its byte offset recorded before the launch.
        launch_output: Captured launcher stdout and stderr for this launch.
        reviewer: Reviewer or tester spec used to parse session ids.

    Returns:
        True for a non-zero exit with no result file, no new session id, empty stdout
        and non-empty stderr.
    """
    if exit_code == 0 or os.path.lexists(out_path):
        return False
    if session_from_log_file(log_state[0], log_state[1], reviewer):
        return False
    stdout_text, stderr_text = launch_output
    return stdout_text == "" and stderr_text != ""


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


def _observation_query(command: str, args: list[str]) -> int | None:
    """Run one log-offset, quota or nostart query.

    Args:
        command: Query name (``log-offset``, ``quota`` or ``nostart``).
        args: Arguments following the query name.

    Returns:
        Process exit code, or None when the command is not one of these queries.
    """
    if command == "log-offset" and len(args) == 1:
        print(log_offset(args[0]))
        return 0
    if command == "quota" and len(args) == 2:
        try:
            exit_code = int(args[0])
        except ValueError:
            return 2
        return 0 if quota_refusal(exit_code, _read(args[1])) else 1
    if command == "nostart" and len(args) == 7:
        try:
            exit_code = int(args[0])
            offset = int(args[3])
        except ValueError:
            return 2
        started = nostart_run(
            exit_code,
            args[1],
            (args[2], offset),
            (_read(args[4]), _read(args[5])),
            args[6],
        )
        return 0 if started else 1
    return None


def _missing_query(args: list[str]) -> int:
    """Run the missing-verdict message query.

    Args:
        args: Optional sub-selector (``provider``, ``start`` or empty).

    Returns:
        Process exit code; 0 after printing, 2 for an unknown selector.
    """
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
    if command in ("log-offset", "quota", "nostart"):
        result = _observation_query(command, args)
        return 2 if result is None else result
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
        return _missing_query(args)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
