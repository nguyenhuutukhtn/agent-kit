"""Pure helpers for `agent-chain --wait --all`: repo matching and which records to watch."""
import datetime
import os


def parse_time(value):
    """ISO timestamp -> aware datetime, or None when missing/invalid."""
    try:
        moment = datetime.datetime.fromisoformat(value)
    except (ValueError, TypeError):
        return None
    return moment if moment.tzinfo else moment.replace(tzinfo=datetime.timezone.utc)


def in_repo(rec, here, common):
    """True when the record belongs to the repo (common git dir) or workspace `here`."""
    if not isinstance(rec, dict) or not isinstance(rec.get('state'), str) or not isinstance(rec.get('id'), str):
        return False
    if common and isinstance(rec.get('repo'), str) and os.path.realpath(rec['repo']) == common:
        return True
    for path in [rec.get('root'), rec.get('logs_root')] + list(rec.get('roots') or []):
        if isinstance(path, str):
            real = os.path.realpath(path)
            if real == here or real.startswith(here + os.sep) or here.startswith(real + os.sep):
                return True
    return False


def should_watch(rec, cutoff):
    """Skip READY and NEEDS-PM records started before the wait began (`cutoff`); watch the rest."""
    state = rec['state']
    if state.startswith('READY') or state.startswith('NEEDS-PM'):
        moment = parse_time(rec.get('started'))
        return moment is not None and moment >= cutoff
    return True


def env_seconds(raw, default, positive=False):
    """Parse a seconds setting; fall back to `default` on junk, inf/nan, or non-positive when required."""
    try:
        value = float(raw)
    except (TypeError, ValueError):
        return default
    if value != value or value in (float('inf'), float('-inf')) or (positive and value <= 0):
        return default
    return value
