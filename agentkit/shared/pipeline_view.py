"""pipeline.json pass-through for the phone stepper (read-only)."""
from __future__ import annotations

import importlib
import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', '..', 'lib'))
redact = importlib.import_module('redact').redact

KEYS = ('name', 'status', 'agent', 'model', 'account', 'started', 'ended', 'attempt', 'edge', 'question', 'reason',
        'url')

TEXT_KEYS = ('question', 'reason')
LIMIT = 2000


def _clean(key, value):
    return redact(value, limit=LIMIT) if key in TEXT_KEYS and isinstance(value, str) else value


def chain_pipeline(runs, ident):
    """Return {fix_rounds, reason, stages} from <runs>/chains/<ident>.pipeline.json, or None if absent/unreadable."""
    try:
        with open(os.path.join(runs, 'chains', f'{ident}.pipeline.json'), encoding='utf-8') as f:
            data = json.load(f)
    except (OSError, ValueError, TypeError):
        return None
    stages = data.get('stages') if isinstance(data, dict) else None
    if not isinstance(stages, list):
        return None
    rounds = data.get('fix_rounds')
    kept = [s for s in stages if isinstance(s, dict) and isinstance(s.get('name'), str)]
    return dict(fix_rounds=rounds if isinstance(rounds, int) else 0, reason=_clean('reason', data.get('reason')),
                stages=[{k: _clean(k, s.get(k)) for k in KEYS} for s in kept])
