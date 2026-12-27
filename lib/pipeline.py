#!/usr/bin/env python3
"""Compatibility shim for the agentkit pipeline modules (AK-refactor-r3)."""
import os
import sys
from types import SimpleNamespace

_HERE = os.path.dirname(os.path.abspath(__file__))
for _dir in (os.environ.get("AGENT_KIT_SHARE", ""), os.path.dirname(_HERE), _HERE):
    if _dir and _dir not in sys.path:
        sys.path.insert(0, _dir)

import brief_lint as _brief
import config as kit_config
import models
import safefile
from agentkit.shared import deps

_BRIEF_NAMES = (
    "header_segment", "header_text", "owns_covers_path", "owns_paths",
    "parse_stages", "section_text", "unfenced", "unwrap_backticks",
)
globals().update({_k: getattr(_brief, _k) for _k in _BRIEF_NAMES})
deps.configure(
    brief=SimpleNamespace(**{_k: getattr(_brief, _k) for _k in _BRIEF_NAMES}),
    config=kit_config, models=models, safefile=safefile,
)
ALLOWED_STAGES = _brief.ALLOWED_STAGES
from agentkit.chain import acceptance as _acceptance, command_parser as _command_parser
from agentkit.chain import resume as _resume, stage_plan as _stage_plan, state as _state
from agentkit.chain import tester_smoke as _tester_smoke
from agentkit.routing import select as _routing
from agentkit.cli.pipeline import main

for _m in (_state, _stage_plan, _command_parser, _acceptance, _tester_smoke, _resume, _routing):
    for _n in _m.__all__:
        globals()[_n] = getattr(_m, _n)

if __name__ == "__main__":
    _argv = sys.argv[1:]
    if len(_argv) >= 4 and _argv[0] == "question-state" and _argv[3] in ("--shell", "--sh"):
        print(_state.question_state_shell(_state.question_state(_argv[1], _argv[2])), end="")
        raise SystemExit(0)
    raise SystemExit(main(_argv))
