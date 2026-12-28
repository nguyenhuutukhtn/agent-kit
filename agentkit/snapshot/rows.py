"""Run and chain row presentation and status classification for snapshot JSON."""

from __future__ import annotations

import datetime
import json
import os
import re
from typing import Any, cast

import agentkit.snapshot.detail as detail
import agentkit.snapshot.io as snapshot_io
from agentkit.shared import pipeline_view
from agentkit.snapshot.compat import redact, runstatus

PHASES = {"coding": "Code", "verify": "Verify", "verify-fix": "Verify", "review": "Review", "fix": "Fix"}
STEPS = {"coding": 1, "verify": 2, "review": 3, "fix": 4, "verify-fix": 4, "done": 4}
PM_DETAIL = (
    ("design finding", "design"),
    ("verify failed", "verify failed"),
    ("verify timeout", "verify timeout"),
    ("verify env", "verify env"),
    ("FIX without precise findings", "unclear findings"),
)


def classify(text: object, phase: str | None = None, is_waiting: bool = False) -> tuple[str, str, str | None]:
    """Map a run status or chain state into ``(kind, label, detail)`` presentation fields.

    Args:
        text: status or state string.
        phase: active chain phase when ``text == "running"``.
        is_waiting: True when a running worker has an unanswered ``.ask`` file.

    Returns:
        Tuple of ``(kind, label, detail)``.
    """
    value = text if isinstance(text, str) else ""
    if is_waiting:
        return "needs-answer", "Needs your answer", None
    if value == "running":
        return "running", "Running", PHASES.get(phase or "")
    if value == "READY":
        return "ready", "Ready", None
    if value.startswith("READY (") and value.endswith(")"):
        return "ready", "Ready", value[7:-1]
    if value.startswith("NEEDS-PM:"):
        return _classify_needs_pm(value[len("NEEDS-PM:") :].strip())
    if value in ("exit 0", "done"):
        return "ready", "Done", None
    return "failed", "Failed", value or None


def _classify_needs_pm(reason: str) -> tuple[str, str, str | None]:
    for prefix, label in PM_DETAIL:
        if reason.startswith(prefix):
            return "needs-pm", "Needs PM decision", label
    short = re.split(r"[(:]", reason, maxsplit=1)[0].strip()
    return "failed", "Failed", short or reason


def waiting(record: dict[str, Any], status: str) -> tuple[bool, str | None]:
    """Return ``(is_waiting, redacted_question)`` for a live run with an unanswered ``.ask``.

    Args:
        record: run record dictionary.
        status: derived run status string.

    Returns:
        Tuple of ``(waiting_flag, question_text_or_None)``.
    """
    if status != "running" or not isinstance(record.get("cwd"), str):
        return False, None
    root, ident = str(record["cwd"]), str(record["id"])
    ask = snapshot_io.mtime(root, ident + ".ask")
    if ask is None:
        # An unsafe ask must stay visible, even when its contents cannot be read.
        if os.path.lexists(os.path.join(root, "build", "logs", ident + ".ask")):
            return True, "(question unreadable)"
        return False, None
    answer = snapshot_io.mtime(root, ident + ".answer")
    if answer is not None and answer >= ask:
        return False, None
    try:
        with os.fdopen(snapshot_io.safe_file(root, ident + ".ask"), "rb") as handle:
            question = handle.read().decode("utf-8", "replace")
    except (OSError, ValueError, TypeError, SystemExit):
        return True, "(question unreadable)"
    return True, redact.redact(" ".join(question.splitlines()), limit=None)[:500]


def run_agent(ident: object) -> str | None:
    """Return the ``agent`` field from ``<RUNS>/<ident>.run.json``, or ``None``.

    Args:
        ident: run identifier.

    Returns:
        Agent name string, or ``None`` if absent/invalid.
    """
    if not isinstance(ident, str) or not snapshot_io.ID.fullmatch(ident):
        return None
    try:
        with open(os.path.join(snapshot_io.RUNS, ident + ".run.json"), encoding="utf-8") as handle:
            raw: object = json.load(handle)
        agent = cast("dict[str, object]", raw).get("agent") if isinstance(raw, dict) else None
    except (OSError, ValueError, AttributeError):
        return None
    return agent if isinstance(agent, str) else None


def state_step(state: object) -> int:
    """Infer pipeline step (1-4) from a stopped chain state when no phase was recorded.

    Args:
        state: chain state string.

    Returns:
        Integer step number between 1 and 4.
    """
    text = state if isinstance(state, str) else ""
    if text.startswith("READY"):
        return 4
    reason = text[len("NEEDS-PM:") :].strip() if text.startswith("NEEDS-PM:") else ""
    if reason.startswith(
        ("design finding", "no reviewer verdict", "FIX without precise findings", "review input missing")
    ):
        return 3
    if reason.startswith(("verify failed", "verify timeout", "verify env")):
        return 2
    return 1


def run_row(record: dict[str, Any]) -> dict[str, Any]:
    """Build the presentation row dictionary for one worker run record.

    Args:
        record: run record dictionary.

    Returns:
        Snapshot run row dictionary matching the Paseo schema.
    """
    status = runstatus.derive(record)
    pending, question = waiting(record, status)
    row: dict[str, Any] = {k: record.get(k) for k in ("id", "agent", "model", "account", "started", "ended", "cwd")}
    kind, label, detail_text = classify(status, None, pending)
    asked_ns = (
        snapshot_io.mtime(str(record["cwd"]), str(record["id"]) + ".ask")
        if pending and isinstance(record.get("cwd"), str)
        else None
    )
    asked = datetime.datetime.fromtimestamp(asked_ns / 1e9, datetime.UTC).isoformat() if asked_ns else None
    row.update(
        subagent=snapshot_io.is_subagent(record),
        asked=asked,
        status=status,
        waiting=pending,
        question=question,
        repo=snapshot_io.repo_name(record.get("cwd")),
        kind=kind,
        label=label,
        detail=detail_text,
    )
    return row


def chain_row(record: dict[str, Any]) -> dict[str, Any]:
    """Build the presentation row dictionary for one chain record.

    Args:
        record: chain record dictionary.

    Returns:
        Snapshot chain row dictionary matching the Paseo schema.
    """
    keys = (
        "id",
        "state",
        "phase",
        "phase_detail",
        "started",
        "phase_started",
        "root",
        "review_target",
        "review_cap",
        "review_started",
        "review_over_target",
    )
    row: dict[str, Any] = {k: record.get(k) for k in keys}
    ended = snapshot_io.chain_end(record)
    if ended:
        row["phase_started"] = ended
    attempts: object = record.get("review_attempts")
    row["review_attempts"] = len(cast("list[object]", attempts)) if isinstance(attempts, list) else 0
    state = record.get("state")
    phase = record.get("phase")
    kind, label, detail_text = classify(state, phase if isinstance(phase, str) else None)
    step = 4 if isinstance(state, str) and state.startswith("READY") else STEPS.get(str(phase)) or state_step(state)
    ident = record.get("id")
    row.update(
        repo=snapshot_io.repo_name(record.get("root")),
        kind=kind,
        label=label,
        detail=detail_text,
        step=step,
        pipeline=pipeline_view.chain_pipeline(snapshot_io.RUNS, str(ident)) if isinstance(ident, str) else None,
        title=detail.chain_title(record),
        coder=run_agent(ident),
        reviewer=run_agent(f"{ident}-review"),
    )
    return row
