"""pipeline.json pass-through for the phone stepper (read-only)."""

from __future__ import annotations

import importlib
import json
import os
import sys
from collections.abc import Callable
from typing import Any, cast

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "lib"))
redact = cast("Callable[..., str]", importlib.import_module("redact").redact)

KEYS = (
    "name",
    "status",
    "agent",
    "model",
    "account",
    "started",
    "ended",
    "attempt",
    "edge",
    "question",
    "reason",
    "url",
)

TEXT_KEYS = ("question", "reason")
LIMIT = 2000


def _clean(key: str, value: object) -> object:
    return redact(value, limit=LIMIT) if key in TEXT_KEYS and isinstance(value, str) else value


def chain_pipeline(runs: str, ident: str) -> dict[str, Any] | None:
    """Return {fix_rounds, reason, stages} from <runs>/chains/<ident>.pipeline.json, or None if absent/unreadable."""
    try:
        with open(os.path.join(runs, "chains", f"{ident}.pipeline.json"), encoding="utf-8") as f:
            raw: object = json.load(f)
    except (OSError, ValueError, TypeError):
        return None
    if not isinstance(raw, dict):
        return None
    data = cast("dict[str, Any]", raw)
    stages: object = data.get("stages")
    if not isinstance(stages, list):
        return None
    kept = [cast("dict[str, Any]", s) for s in cast("list[object]", stages) if isinstance(s, dict)]
    kept = [s for s in kept if isinstance(s.get("name"), str)]
    rounds: object = data.get("fix_rounds")
    return {
        "fix_rounds": rounds if isinstance(rounds, int) else 0,
        "reason": _clean("reason", data.get("reason")),
        "stages": [{k: _clean(k, s.get(k)) for k in KEYS} for s in kept],
    }
