"""Compatibility accessor for chain state.

The pipeline record is the single source of chain state. Legacy registry records
written before the pipeline record existed fall back to their own ``state`` field.
"""

from __future__ import annotations

import json
import os
from typing import Any, cast

JSON_SUFFIX = ".json"
PIPELINE_SUFFIX = ".pipeline.json"
CHECK_SUFFIX = ".check.json"
TEXT_ENCODING = "utf-8"
RUNS_DIR_ENV = "AGENT_RUNS_DIR"
STATE_FIELD = "state"
PHASE_FIELD = "phase"
STAGES_FIELD = "stages"
NAME_FIELD = "name"
STATUS_FIELD = "status"
VERDICT_FIELD = "verdict"
TEST_VERDICT_FIELD = "test_verdict"
FLAKY_FILE = "flaky"
CODER_EXIT_FIELD = "coder_exit"
NONE_VALUE = "none"
SKIPPED = "skipped"
READY = "READY"
RUNNING = "running"
HELD = "held"
DONE = "done"
CODE_STAGE = "code"
CHAIN_DIED = "NEEDS-PM: chain died"
LIFECYCLE_RUNNING = RUNNING
LIFECYCLE_DONE = DONE
LIVE_PIPELINE_STATES = frozenset({RUNNING, HELD})
TERMINAL_STATES = frozenset(
    {"merged", "closed", "abandoned", DONE, "failed", "cancelled", "canceled", "error", "stopped"}
)
TERMINAL_PREFIXES = (READY, "NEEDS-PM", "FAILED")


def pipeline_path(ident: str, directory: str) -> str:
    """Return the pipeline record path for one chain ID.

    Args:
        ident: Chain identifier.
        directory: Directory holding chain records.
    """
    return os.path.join(directory, ident + PIPELINE_SUFFIX)


def read_pipeline(ident: str, directory: str) -> dict[str, Any] | None:
    """Read a pipeline record, or None when it is missing or not an object.

    Args:
        ident: Chain identifier.
        directory: Directory holding chain records.

    Returns:
        Parsed record mapping, or None when unreadable or malformed.
    """
    try:
        with open(pipeline_path(ident, directory), encoding=TEXT_ENCODING) as handle:
            data: object = json.load(handle)
    except (OSError, ValueError, TypeError):
        return None
    return cast(dict[str, Any], data) if isinstance(data, dict) else None


def pipeline_state(ident: str, directory: str) -> str | None:
    """Return the pipeline record's state string when present.

    Args:
        ident: Chain identifier.
        directory: Directory holding chain records.

    Returns:
        Non-empty state string, or None when the record is missing, malformed
        or partial (no valid state field).
    """
    record = read_pipeline(ident, directory)
    state = record.get(STATE_FIELD) if record is not None else None
    return state if isinstance(state, str) and state else None


def effective_state(ident: str, directory: str, legacy: object) -> str | None:
    """Return the chain state from the pipeline record, else the legacy registry field.

    Args:
        ident: Chain identifier.
        directory: Directory holding chain records.
        legacy: Legacy registry ``state`` value to use when the pipeline record has no state.

    Returns:
        Effective state string, or None when neither source carries a string state.
    """
    state = pipeline_state(ident, directory)
    if state is not None:
        return state
    return legacy if isinstance(legacy, str) else None


def project_record(record: dict[str, Any], directory: str) -> dict[str, Any]:
    """Overlay a registry record's state with the pipeline record's state.

    Args:
        record: Parsed registry record.
        directory: Directory holding chain records.

    Returns:
        A copy whose ``state`` is the effective state; the original is untouched.
        A live pipeline state (``held``, ``running``) projects to the lifecycle
        state ``running``.
    """
    ident = record.get("id")
    if not isinstance(ident, str) or not ident:
        return record
    pipeline = pipeline_state(ident, directory)
    if pipeline is None:
        return record
    projected = dict(record)
    projected[STATE_FIELD] = LIFECYCLE_RUNNING if pipeline in LIVE_PIPELINE_STATES else pipeline
    return projected


def terminal_state(state: object) -> bool:
    """Return True for a terminal chain state string.

    Args:
        state: Chain state to classify.
    """
    if not isinstance(state, str) or not state:
        return False
    return state in TERMINAL_STATES or state.startswith(TERMINAL_PREFIXES)


def live_state(state: object) -> bool:
    """Return True when a non-empty state represents a live chain.

    Args:
        state: Chain state to classify.
    """
    return isinstance(state, str) and bool(state) and not terminal_state(state)


def lifecycle_state(state: object) -> str:
    """Project a chain state onto the registry lifecycle value.

    Args:
        state: Chain state to project.

    Returns:
        ``running`` for a live state and ``done`` for a terminal state.
    """
    return LIFECYCLE_DONE if terminal_state(state) else LIFECYCLE_RUNNING
