#!/usr/bin/env bash
# Warnings only; all failures are silent.
{ python3 -c '
import json, os, re, select, sys, tempfile, time

def read_stdin():
    chunks = []
    hard = time.monotonic() + 10
    idle = time.monotonic() + 2
    while True:
        remaining = min(hard, idle) - time.monotonic()
        if remaining <= 0 or not select.select([sys.stdin], [], [], remaining)[0]: raise TimeoutError()
        chunk = os.read(sys.stdin.fileno(), 65536)
        if not chunk: return b"".join(chunks).decode("utf-8")
        chunks.append(chunk)
        idle = time.monotonic() + 2

def setting(name, default):
    try:
        value = int(os.environ.get(name, default))
        return value if value >= 1 else default
    except ValueError: return default

try:
    p = json.loads(read_stdin())
    if os.environ.get("AGENT_KIT_PM_GUARD") == "0" or "agent_id" in p: sys.exit(0)
    cwd = os.path.realpath(p["cwd"])
    if not os.path.isdir(cwd): sys.exit(0)
    while not os.path.isfile(os.path.join(cwd, ".agent-kit.toml")):
        parent = os.path.dirname(cwd)
        if parent == cwd: sys.exit(0)
        cwd = parent
    sid = str(p.get("session_id") or "")[:8]
    if not re.match(r"^[A-Za-z0-9_-]{1,8}$", sid): sys.exit(0)
    directory = os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs")
    os.makedirs(directory, exist_ok=True)
    path = os.path.join(directory, "pm-%s.guard.json" % sid)
    try:
        with open(path) as f: state = json.load(f)
        if not isinstance(state, dict): state = {}
    except (OSError, ValueError): state = {}
    if "last_warned" in state:
        try: state["last_warned"] = int(state["last_warned"])
        except (TypeError, ValueError, OverflowError): state.pop("last_warned")
    warnings = []
    try:
        with open(p["transcript_path"], "rb") as f:
            f.seek(0, 2); length = f.tell(); f.seek(max(0, length - 512 * 1024))
            lines = f.read().splitlines()
        for line in reversed(lines):
            try: entry = json.loads(line)
            except (ValueError, UnicodeDecodeError): continue
            if entry.get("type") == "assistant" and isinstance(entry.get("message", {}).get("usage"), dict):
                usage = entry["message"]["usage"]
                size = sum(usage.get(k, 0) for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
                if size < state.get("last_warned", 0): state.pop("last_warned")
                if size >= setting("AGENT_KIT_CONTEXT_WARN", 150000) and ("last_warned" not in state or size >= state["last_warned"] + setting("AGENT_KIT_CONTEXT_STEP", 50000)):
                    warnings.append("agent-kit context guard: PM context is about %dk tokens. Finish the current step, then reset at the next quiet point (pm-core reset.md); do not start a new task in this session." % (size // 1000))
                    state["last_warned"] = size
                break
    except (OSError, KeyError, TypeError, ValueError, AttributeError): pass
    if p.get("tool_name") == "Bash":
        inp = p.get("tool_input") or {}; cmd = inp.get("command", "")
        wait = re.search(r"\bagent-chain\s+--wait\b", cmd)
        poll = re.search(r"\bagent-status\b|\bagent-chain\s+--(?:status|wait)\b|\bagent-asking\b|\b(?:tail|cat|grep|sed)\b[^\n]*build/logs/|^\s*sleep\s+", cmd)
        if wait and inp.get("run_in_background") is not True:
            warnings.append("agent-kit polling guard: run agent-chain --wait <ID>... --new with run_in_background; it wakes you on NEEDS-PM, a worker question or READY.")
        elif poll:
            now = time.time(); polls = [t for t in state.get("polls", []) if isinstance(t, (int, float)) and now - 600 <= t <= now]
            polls.append(now)
            if len(polls) >= 3:
                warnings.append("agent-kit polling guard: %d status polls in 10 min. A background agent-chain --wait wakes you; stop polling and end the turn or do other work." % len(polls)); polls = []
            state["polls"] = polls
    fd, tmp = tempfile.mkstemp(prefix=".pm-guard.", dir=directory)
    try:
        with os.fdopen(fd, "w") as f: json.dump(state, f)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
    if warnings: print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": " ".join(warnings)}}))
except Exception: pass
' ; } 2>/dev/null
exit 0
