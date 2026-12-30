"""Pure fix-round routing, failure-marker and cap-continue policy helpers."""

from __future__ import annotations

import sys
from typing import NamedTuple

_FAILED_PREFIX = "FAILED: "
_MAX_REASON_CHARS = 160  # keep chain state lines compact in logs and notifications
_ROUTE_RETRY_PREFIXES = ("deepcode start failed", "deepcode resume failed")


class LogSlice(NamedTuple):
    """Capped prefix bytes of one log file with its pre-attempt offset and real size."""

    data: bytes
    offset: int
    file_size: int | None = None


def _extract_failed_marker(data: bytes, offset: int, total_size: int | None = None) -> str:
    """Scan one byte buffer from an offset for the last ``FAILED: `` line."""
    actual_size = len(data) if total_size is None else total_size
    # A shorter real file means this attempt replaced the file, so all bytes belong to it.
    effective_offset = 0 if offset < 0 or actual_size < offset else offset
    position = 0
    found = ""
    for raw_line in data.splitlines(keepends=True):
        start = position
        end = position + len(raw_line)
        position = end
        # .out is rewritten rather than appended, so an offset inside a fresh line still belongs to it.
        if not (start >= effective_offset or start < effective_offset < end):
            continue
        line = raw_line.decode("utf-8", "replace")
        if line.startswith(_FAILED_PREFIX):
            found = " ".join(line[len(_FAILED_PREFIX) :].split())
    return found


def failed_marker_from_bytes(out_slice: LogSlice, log_slice: LogSlice) -> str:
    """Extract the route failure reason from ``.out`` and ``.log`` buffers recorded after offsets.

    Args:
        out_slice: Prefix bytes, pre-attempt byte offset and real file size of ``<id>.out``.
        log_slice: Prefix bytes, pre-attempt byte offset and real file size of ``<id>.log``.

    Returns:
        Normalized failure reason truncated to 160 characters, or an empty string.
    """
    for entry in (out_slice, log_slice):
        found = _extract_failed_marker(entry.data, entry.offset, entry.file_size)
        if found:
            return found[:_MAX_REASON_CHARS]
    return ""


def route_last_line_from_text(text: str) -> str:
    """Return the last non-blank line of route command output, normalized and capped.

    Args:
        text: Combined stdout/stderr captured from ``agent-route``.

    Returns:
        Whitespace-collapsed last non-empty line capped at 160 characters, or ``no output``.
    """
    lines = [" ".join(line.split()) for line in text.splitlines() if line.strip()]
    return (lines[-1] if lines else "no output")[:_MAX_REASON_CHARS]


def should_retry_route_reason(reason: str) -> bool:
    """Tell whether a failed route attempt warrants one fresh retry.

    Args:
        reason: Failure reason extracted from the marker or route output.

    Returns:
        True only for deepcode start or resume failures before a session was created.
    """
    return reason.startswith(_ROUTE_RETRY_PREFIXES)


def is_fix_cap_exit(status_exit: int, status_output: str, ident: str) -> bool:
    """Tell whether an async fix-round wait ended because the worker hit its wall-clock cap.

    Args:
        status_exit: Exit code returned by ``agent-status <ident> --wait``.
        status_output: Combined output printed by ``agent-status <ident> --wait``.
        ident: Task identifier used in the status line prefix.

    Returns:
        True when the status exit is 124, or exit 1 with first line ``<ident> exit 124...``.
    """
    if status_exit == 124:
        return True
    if status_exit != 1:
        return False
    first_line = status_output.splitlines()[0] if status_output.splitlines() else ""
    return first_line.startswith(f"{ident} exit 124")


def coder_failure_state(exit_code: int) -> str:
    """Format the NEEDS-PM chain state for a non-zero coder exit code.

    Args:
        exit_code: Process exit status from the coder command.

    Returns:
        The interrupted-resume message for exit 7, else ``NEEDS-PM: coder exit <code>``.
    """
    if exit_code == 7:
        return "NEEDS-PM: coder interrupted (resume)"
    return f"NEEDS-PM: coder exit {exit_code}"


def main(argv: list[str]) -> int:
    """Run one fix-policy query for the shell chain modules.

    Args:
        argv: Subcommand and its arguments.

    Returns:
        Process exit code; 0 means true or printed output, 1 false, 2 usage error.
    """
    if not argv:
        return 2
    command, args = argv[0], argv[1:]
    if command == "failed-marker" and len(args) == 6:
        try:
            out_length, out_offset, out_size, log_length, log_offset, log_size = (int(value) for value in args)
        except ValueError:
            return 2
        payload = sys.stdin.buffer.read()
        out_slice = LogSlice(payload[:out_length], out_offset, out_size)
        log_slice = LogSlice(payload[out_length : out_length + log_length], log_offset, log_size)
        print(failed_marker_from_bytes(out_slice, log_slice))
        return 0
    if command == "route-last-line" and not args:
        print(route_last_line_from_text(sys.stdin.buffer.read().decode("utf-8", errors="replace")))
        return 0
    if command == "should-retry-route" and len(args) == 1:
        return 0 if should_retry_route_reason(args[0]) else 1
    if command == "is-cap-exit" and len(args) == 2:
        try:
            status_exit = int(args[0])
        except ValueError:
            return 2
        status_text = sys.stdin.buffer.read().decode("utf-8", errors="replace")
        return 0 if is_fix_cap_exit(status_exit, status_text, args[1]) else 1
    if command == "coder-failure-state" and len(args) == 1:
        try:
            exit_code = int(args[0])
        except ValueError:
            return 2
        print(coder_failure_state(exit_code))
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
