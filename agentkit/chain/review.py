"""Pure review-log session, start-failure and retry policy helpers."""

from __future__ import annotations

import json
import re
import sys
from collections.abc import Sequence
from typing import Any, NamedTuple, cast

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


def review_session(data: bytes, offset: int, reviewer: str, cap: int = 1024 * 1024) -> str:
    """Find a session recorded after a byte offset in review log bytes.

    Args:
        data: Raw review log bytes (or a slice already starting at the current run offset).
        offset: Log byte size before this review run; a shorter buffer resets it to 0.
        reviewer: Reviewer spec (deepseek, opencode or opencode:<model>, ...).
        cap: Maximum bytes inspected from the start offset.

    Returns:
        Session id or an empty string.
    """
    # When the log shrank, this run replaced it, so all bytes belong to the current run.
    start = 0 if offset < 0 or len(data) < offset else offset
    # Cap inspection at 1 MiB so oversized logs only inspect their prefix.
    chunk = data[start : start + cap]
    return session_from_text(chunk.decode("utf-8", "replace"), reviewer)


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
    out_exists: bool,
    log_state: tuple[bytes, int],
    launch_output: tuple[str, str],
    reviewer: str,
) -> bool:
    """Tell whether a launched reviewer or tester never started.

    Args:
        exit_code: Launcher process exit code.
        out_exists: True when the expected result file path exists.
        log_state: Worker log bytes and byte offset recorded before the launch.
        launch_output: Captured launcher stdout and stderr for this launch.
        reviewer: Reviewer or tester spec used to parse session ids.

    Returns:
        True for a non-zero exit with no result file, no new session id, empty stdout
        and non-empty stderr.
    """
    if exit_code == 0 or out_exists:
        return False
    if review_session(log_state[0], log_state[1], reviewer):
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


class ReviewCommand(NamedTuple):
    """Inputs for building a reviewer wrapper command line."""

    reviewer: str
    ident: str
    effort: str
    effort_given: bool
    review_minutes: int
    provider_flags: Sequence[str]
    prompt: str


def review_cmd_args(command: ReviewCommand) -> list[str]:
    """Build the argv for launching a reviewer wrapper.

    Args:
        command: Reviewer command parameters (reviewer spec, task id, effort, minutes, flags, prompt).

    Returns:
        Argv list starting with the wrapper binary name and ending with ``command.prompt``.
    """
    reviewer = command.reviewer
    review_id = f"{command.ident}-review"
    minutes = str(command.review_minutes)
    prompt = command.prompt
    if reviewer == "deepseek":
        argv = ["agent-deepseek", review_id, "--role", "review", "--effort", command.effort, "--minutes", minutes]
        argv.extend(command.provider_flags)
        argv.append(prompt)
        return argv
    if reviewer == "opencode":
        return ["agent-opencode", review_id, "--role", "review", "--minutes", minutes, prompt]
    if reviewer.startswith("opencode:"):
        model = reviewer[len("opencode:") :]
        return ["agent-opencode", review_id, "--model", model, "--role", "review", "--minutes", minutes, prompt]
    if reviewer == "minimax":
        return [
            "agent-codex",
            review_id,
            "--provider",
            "vercel",
            "--sandbox",
            "read-only",
            "--role",
            "review",
            "--minutes",
            minutes,
            prompt,
        ]
    if reviewer.startswith("agy:"):
        model = reviewer[len("agy:") :]
        argv = ["agent-agy", review_id, "--model", model, "--role", "review", "--minutes", minutes]
        if model.startswith("claude-"):
            argv.append("--allow-claude")
        argv.append(prompt)
        return argv
    if reviewer.startswith("claude:"):
        model = reviewer[len("claude:") :]
        return ["agent-claude", review_id, "--model", model, "--role", "review", "--minutes", minutes, prompt]
    if reviewer.startswith("codex:"):
        model = reviewer[len("codex:") :]
        argv = [
            "agent-codex",
            review_id,
            "--model",
            model,
            "--sandbox",
            "read-only",
            "--role",
            "review",
            "--minutes",
            minutes,
        ]
        if command.effort_given:
            argv.extend(["--effort", command.effort])
        argv.extend(command.provider_flags)
        argv.append(prompt)
        return argv
    raise ValueError(f"unsupported reviewer: {reviewer}")


def review_resume_args(
    reviewer: str,
    ident: str,
    resume_id: str,
    provider_flags: Sequence[str],
    prompt: str,
) -> list[str]:
    """Build the argv for resuming a reviewer that finished without a verdict.

    Args:
        reviewer: Normalized reviewer spec.
        ident: Task identifier (without the ``-review`` suffix).
        resume_id: Session identifier for deepseek, or ``last`` for other wrappers.
        provider_flags: Provider CLI flags split into tokens (empty when none).
        prompt: Verdict-request resume prompt.

    Returns:
        Argv list starting with the wrapper binary name and ending with ``prompt``.
    """
    review_id = f"{ident}-review"
    if reviewer == "deepseek":
        argv = ["agent-deepseek", review_id, "--resume", resume_id, "--minutes", "6"]
        argv.extend(provider_flags)
        argv.append(prompt)
        return argv
    if reviewer == "opencode" or reviewer.startswith("opencode:"):
        return ["agent-opencode", review_id, "--resume", "last", "--minutes", "6", prompt]
    if reviewer.startswith("claude:"):
        return ["agent-claude", review_id, "--resume", "last", "--minutes", "6", prompt]
    if reviewer.startswith("agy:"):
        argv = ["agent-agy", review_id, "--resume", "last", "--minutes", "6"]
        if reviewer[len("agy:") :].startswith("claude-"):
            argv.append("--allow-claude")
        argv.append(prompt)
        return argv
    if reviewer.startswith("codex:"):
        argv = ["agent-codex", review_id, "--resume", "last", "--minutes", "6"]
        argv.extend(provider_flags)
        argv.append(prompt)
        return argv
    return ["agent-codex", review_id, "--resume", "last", "--minutes", "6", prompt]


def _stdin_text() -> str:
    return sys.stdin.buffer.read().decode("utf-8", "replace")


def _cmd_session(args: list[str]) -> int:
    if len(args) != 2:
        return 2
    try:
        offset = int(args[0])
    except ValueError:
        return 2
    print(review_session(sys.stdin.buffer.read(), offset, args[1]))
    return 0


def _cmd_quota(args: list[str]) -> int:
    """Read launcher stderr from stdin and query quota refusal.

    Args:
        args: Exit code argument from the launcher.

    Returns:
        Process exit code; 2 for bad usage.
    """
    if len(args) != 1:
        return 2
    try:
        exit_code = int(args[0])
    except ValueError:
        return 2
    return 0 if quota_refusal(exit_code, _stdin_text()) else 1


def _cmd_nostart(args: list[str]) -> int:
    """Read worker log bytes from stdin and query nostart detection.

    Args:
        args: Exit code, result exists flag, reviewer spec, stdout non-empty flag,
            stderr non-empty flag.

    Returns:
        Process exit code; 2 for bad usage.
    """
    if len(args) != 5:
        return 2
    try:
        exit_code = int(args[0])
    except ValueError:
        return 2
    stdout_text = "x" if args[3] == "1" else ""
    stderr_text = "x" if args[4] == "1" else ""
    started = nostart_run(
        exit_code,
        args[1] == "1",
        (sys.stdin.buffer.read(), 0),
        (stdout_text, stderr_text),
        args[2],
    )
    return 0 if started else 1


def _cmd_missing_error(args: list[str]) -> int:
    """Handle the ``missing-error`` CLI subcommand."""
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


def _cmd_review_args(args: list[str]) -> int:
    """Handle the ``cmd-args`` CLI subcommand."""
    if len(args) < 5:
        return 2
    try:
        review_minutes = int(args[4])
    except ValueError:
        return 2
    launch = ReviewCommand(args[0], args[1], args[2], args[3] == "1", review_minutes, args[5:], sys.stdin.read())
    try:
        built = review_cmd_args(launch)
    except ValueError:
        return 2
    sys.stdout.buffer.write(b"\0".join(item.encode("utf-8") for item in built) + b"\0")
    return 0


def _cmd_resume_args(args: list[str]) -> int:
    if len(args) < 3:
        return 2
    built = review_resume_args(args[0], args[1], args[2], args[3:], sys.stdin.read())
    sys.stdout.buffer.write(b"\0".join(item.encode("utf-8") for item in built) + b"\0")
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
    if command == "session":
        return _cmd_session(args)
    if command == "quota":
        return _cmd_quota(args)
    if command == "nostart":
        return _cmd_nostart(args)
    if command == "start-failed" and not args:
        return 0 if has_start_failure(_stdin_text()) else 1
    if command == "should-retry" and len(args) == 3:
        return 0 if should_retry_start_failed(args[0], args[1], args[2] == "1") else 1
    if command == "missing-error":
        return _cmd_missing_error(args)
    if command == "cmd-args":
        return _cmd_review_args(args)
    if command == "resume-args":
        return _cmd_resume_args(args)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
