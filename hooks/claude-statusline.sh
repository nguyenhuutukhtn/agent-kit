#!/usr/bin/env bash
# Claude statusline: cache rate limits without interrupting the session.
{ python3 -c '
import json, math, os, sys, tempfile, time
try:
    data = json.load(sys.stdin)
    model = data.get("model") or {}
    name = model.get("display_name")
    parts = [str(name)] if name else []
    limits = data.get("rate_limits")
    snapshot = {"updated": int(time.time())}
    if isinstance(limits, dict):
        for key, label in (("five_hour", "5h"), ("seven_day", "wk")):
            window = limits.get(key)
            if not isinstance(window, dict): continue
            used, reset = window.get("used_percentage"), window.get("resets_at")
            if isinstance(used, bool) or isinstance(reset, bool) or not isinstance(used, (int, float)) or not isinstance(reset, (int, float)) or not math.isfinite(used) or not math.isfinite(reset): continue
            snapshot[key] = {"used_percentage": used, "resets_at": reset}
            parts.append("%s %d%%" % (label, max(0, min(100, 100 - math.ceil(used)))))
    if len(snapshot) > 1:
        try:
            root = os.environ.get("AGENT_KIT_CACHE") or os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache"), "agent-kit")
            os.makedirs(root, exist_ok=True)
            fd, path = tempfile.mkstemp(prefix=".claude-rate-", dir=root)
            try:
                with os.fdopen(fd, "w") as f: json.dump(snapshot, f)
                os.replace(path, os.path.join(root, "claude-rate.json"))
            finally:
                if os.path.exists(path): os.unlink(path)
        except Exception: pass
    print(" · ".join(parts))
except Exception: pass
' ; } 2>/dev/null
exit 0
