"""CLI handler for the ``pipeline.py transition`` subcommand."""

from __future__ import annotations

import json
import sys
from typing import Any, cast

from agentkit.chain import state, transitions


def cmd_transition(argv: list[str]) -> int:
    """Evaluate one stage transition event JSON file and print the result JSON line.

    Args:
        argv: Command arguments ``["transition", "<event.json>"]``.

    Returns:
        0 on valid transition, 2 on missing or malformed event input.
    """
    if len(argv) != 2:
        return 2
    try:
        with open(argv[1], encoding="utf-8") as handle:
            raw_event: object = json.load(handle, strict=False)
    except (OSError, ValueError) as exc:
        print(f"agent-chain: invalid transition event: {exc}", file=sys.stderr)
        return 2
    if not isinstance(raw_event, dict):
        print("agent-chain: transition event must be a JSON object", file=sys.stderr)
        return 2
    event = cast(dict[str, Any], raw_event)
    record: Any = event.get("record")
    if "record" not in event:
        ident: Any = event.get("id")
        record = state.read_pipeline(ident) if isinstance(ident, str) and ident else None
    try:
        result = transitions.next_stage(record, event)
    except transitions.TransitionError as exc:
        print(f"agent-chain: {exc}", file=sys.stderr)
        return 2
    print(json.dumps(result, separators=(",", ":")))
    return 0
