"""Open-question wait decisions for the coder stage."""

from __future__ import annotations

import os
from typing import Any

DEFAULT_OPEN_QUESTION_SECONDS = 1800


def question_wait_cap(raw: str | None = None) -> int:
    """Return the open-question wait cap in seconds.

    Args:
        raw: Optional environment override text.

    Returns:
        Non-negative integer seconds; invalid input falls back to 30 minutes.
    """
    if isinstance(raw, str):
        text = raw.strip()
        if text.isdigit():
            return int(text)
    return DEFAULT_OPEN_QUESTION_SECONDS


def open_question_expired(started: float, now: float, cap_seconds: int) -> bool:
    """Tell whether an open-question wait reached its cap.

    Args:
        started: Monotonic/epoch seconds when the wait began.
        now: Current seconds on the same clock.
        cap_seconds: Maximum wait in seconds.

    Returns:
        True when ``now - started`` is at least ``cap_seconds``.
    """
    return now - started >= cap_seconds


def answer_ready(state: dict[str, Any], wait_inbox: int, wait_ask_mtime: float) -> bool:
    """Tell whether a pending question now has an answer or reply.

    Args:
        state: Parsed question state from ``question_state``.
        wait_inbox: Inbox line count when the wait began.
        wait_ask_mtime: Ask modification time when the wait began.

    Returns:
        True when the question is no longer pending or an inbox/answer update
        arrived since the wait started.
    """
    data = state
    if not data.get("unanswered"):
        return True
    if int(data.get("inbox_lines") or 0) > int(wait_inbox):
        return True
    answer_mtime = float(data.get("answer_mtime") or 0)
    return answer_mtime >= float(wait_ask_mtime) and answer_mtime > 0


def cmd_question_wait_cap(_argv: list[str]) -> int:
    """Print the configured open-question wait cap in seconds.

    Args:
        _argv: Pipeline CLI arguments (unused).
    """
    print(question_wait_cap(os.environ.get("AGENT_CHAIN_OPEN_QUESTION_SECONDS")))
    return 0


__all__ = [
    "DEFAULT_OPEN_QUESTION_SECONDS",
    "answer_ready",
    "cmd_question_wait_cap",
    "open_question_expired",
    "question_wait_cap",
]
