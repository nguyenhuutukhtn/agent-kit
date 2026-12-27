#!/usr/bin/env bash
# Claude statusline: cache rate limits without interrupting the session.
{
root=$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)
. "$root/lib/python.sh"; "$AGENT_KIT_PYTHON" -c '
import hashlib, json, math, os, sys, tempfile, time
try:
    try:
        sys.path.insert(0, sys.argv[1])
        from quota import claude_cache_tag
    except Exception:
        def resolve_claude_account(cfg_dir):
            if not cfg_dir: return "-", "default", True
            norm = os.path.realpath(os.path.expanduser(cfg_dir))
            default_dir = os.path.realpath(os.path.expanduser("~/.claude"))
            if norm == default_dir: return "-", "default", True
            raw_base = os.path.basename(os.path.normpath(cfg_dir))
            stripped = raw_base.lstrip(".") if len(raw_base) > 1 and raw_base.startswith(".") else raw_base
            return stripped or norm, norm, False
        def claude_cache_tag(cfg_dir):
            account, key, is_default = resolve_claude_account(cfg_dir)
            tag = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
            return account, tag, is_default
    data = json.load(sys.stdin)
    model = data.get("model") or {}
    name = model.get("display_name")
    parts = [str(name)] if name else []
    limits = data.get("rate_limits")
    cfg_dir = os.environ.get("CLAUDE_CONFIG_DIR") or ""
    account, tag, is_default = claude_cache_tag(cfg_dir)
    snapshot = {"updated": int(time.time()), "account": account, "config_dir": cfg_dir}
    windows_found = False
    if isinstance(limits, dict):
        for key_label in (("five_hour", "5h"), ("seven_day", "wk")):
            window = limits.get(key_label[0])
            if not isinstance(window, dict): continue
            used, reset = window.get("used_percentage"), window.get("resets_at")
            if isinstance(used, bool) or isinstance(reset, bool) or not isinstance(used, (int, float)) or not isinstance(reset, (int, float)) or not math.isfinite(used) or not math.isfinite(reset): continue
            snapshot[key_label[0]] = {"used_percentage": used, "resets_at": reset}
            parts.append("%s %d%%" % (key_label[1], max(0, min(100, 100 - math.ceil(used)))))
            windows_found = True
    if windows_found:
        try:
            root = os.environ.get("AGENT_KIT_CACHE") or os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache"), "agent-kit")
            os.makedirs(root, exist_ok=True)
            target_name = "claude-rate.%s.json" % tag
            fd, path = tempfile.mkstemp(prefix=".claude-rate-", dir=root)
            try:
                with os.fdopen(fd, "w") as f: json.dump(snapshot, f)
                os.replace(path, os.path.join(root, target_name))
            finally:
                if os.path.exists(path):
                    try: os.unlink(path)
                    except OSError: pass
            if is_default:
                fd, path = tempfile.mkstemp(prefix=".claude-rate-", dir=root)
                try:
                    with os.fdopen(fd, "w") as f: json.dump(snapshot, f)
                    os.replace(path, os.path.join(root, "claude-rate.json"))
                finally:
                    if os.path.exists(path):
                        try: os.unlink(path)
                        except OSError: pass
        except Exception: pass
    print(" · ".join(parts))
except Exception: pass
' "${AGENT_KIT_LIB:-$root/lib}" ; } 2>/dev/null
exit 0
