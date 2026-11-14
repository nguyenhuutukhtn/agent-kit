#!/usr/bin/env bash
# Fail open if the payload or filesystem cannot be inspected.
{ python3 -c '
import json, os, select, stat, sys, time

def read_stdin():
    chunks = []
    hard_deadline = time.monotonic() + 10
    idle_deadline = time.monotonic() + 2
    while True:
        remaining = min(hard_deadline, idle_deadline) - time.monotonic()
        if remaining <= 0: raise TimeoutError("stdin read timed out")
        ready, _, _ = select.select([sys.stdin], [], [], remaining)
        if not ready: raise TimeoutError("stdin read timed out")
        chunk = os.read(sys.stdin.fileno(), 65536)
        if not chunk: return b"".join(chunks).decode("utf-8")
        chunks.append(chunk)
        idle_deadline = time.monotonic() + 2

try:
    p = json.loads(read_stdin())
    if os.environ.get("AGENT_KIT_READ_GUARD") == "0" or p.get("hook_event_name") != "PreToolUse" or p.get("tool_name") != "Read": sys.exit(0)
    inp = p.get("tool_input")
    if not isinstance(inp, dict) or not isinstance(inp.get("file_path"), str) or not isinstance(p.get("cwd"), str): sys.exit(0)
    cwd = os.path.realpath(p["cwd"])
    if not os.path.isdir(cwd): sys.exit(0)
    while not os.path.isfile(os.path.join(cwd, ".agent-kit.toml")):
        parent = os.path.dirname(cwd)
        if parent == cwd: sys.exit(0)
        cwd = parent
    path = os.path.realpath(inp["file_path"])
    info = os.stat(path)
    name = os.path.basename(path)
    parts = path.split(os.sep)
    reason = None
    if len(parts) >= 3 and parts[-3:-1] == ["build", "logs"] and name.endswith(".log"):
        reason = "agent-kit read guard: %s is a raw worker log. Use agent-status <ID>, grep -n PATTERN <path>, or tail -n 40 <path>; CI and check logs: agent-task ci <ID> / agent-task check <ID>." % name
    else:
        try:
            threshold = int(os.environ.get("AGENT_KIT_READ_GUARD_BYTES", "16384"))
            if threshold < 1: threshold = 16384
        except ValueError: threshold = 16384
        ext = os.path.splitext(name)[1].lower().lstrip(".")
        if all(inp.get(key) is None for key in ("offset", "limit", "pages")) and ext not in ("png", "jpg", "jpeg", "gif", "webp", "pdf", "ipynb") and stat.S_ISREG(info.st_mode) and info.st_size > threshold:
            reason = "agent-kit read guard: %s is %d KB; read only what you need: Read with offset/limit, grep -n PATTERN <path>, or a short python3/jq filter that prints the answer. Logs: agent-task ci <ID> / agent-task check <ID>." % (name, info.st_size // 1024)
    if reason:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": reason}}))
except Exception:
    pass
' ; } 2>/dev/null
exit 0
