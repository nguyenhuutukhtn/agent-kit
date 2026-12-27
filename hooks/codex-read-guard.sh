#!/usr/bin/env bash
# Fail open if the payload or filesystem cannot be inspected.
{ . "$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)/lib/python.sh"; "$AGENT_KIT_PYTHON" -c '
import glob, json, os, select, shlex, stat, sys, time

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
    if os.environ.get("AGENT_KIT_READ_GUARD") == "0" or p.get("hook_event_name") != "PreToolUse" or p.get("tool_name") != "Bash": sys.exit(0)
    inp = p.get("tool_input")
    if not isinstance(inp, dict) or not isinstance(inp.get("command"), str) or not isinstance(p.get("cwd"), str): sys.exit(0)
    command = inp["command"]
    # Refuse to interpret shell control syntax, including inside quotes.
    if any(c in command for c in ("|", ";", "&", "<", ">", "\n", "$(", "`")): sys.exit(0)
    args = shlex.split(command)
    if not args or os.path.basename(args[0]) not in ("cat", "bat", "less", "more", "nl", "tac"): sys.exit(0)
    cwd = os.path.realpath(p["cwd"])
    if not os.path.isdir(cwd): sys.exit(0)
    repo = cwd
    while not os.path.isfile(os.path.join(repo, ".agent-kit.toml")):
        parent = os.path.dirname(repo)
        if parent == repo: sys.exit(0)
        repo = parent
    try:
        with open(p.get("transcript_path", ""), encoding="utf-8") as transcript:
            meta = json.loads(transcript.readline())
        if meta.get("payload", {}).get("source") == "exec": sys.exit(0)
    except Exception:
        pass
    try:
        threshold = int(os.environ.get("AGENT_KIT_READ_GUARD_BYTES", "16384"))
        if threshold < 1: threshold = 16384
    except ValueError: threshold = 16384
    reason = None
    for arg in args[1:]:
        if arg.startswith("-"): continue
        for match in glob.glob(os.path.join(cwd, os.path.expanduser(arg))):
            path = os.path.realpath(match)
            try: info = os.stat(path)
            except OSError: continue
            name = os.path.basename(path)
            parts = path.split(os.sep)
            if len(parts) >= 3 and parts[-3:-1] == ["build", "logs"] and name.endswith(".log") and stat.S_ISREG(info.st_mode):
                reason = "agent-kit read guard: %s is a raw worker log. Use agent-status <ID>, grep -n PATTERN <path>, or tail -n 40 <path>; CI and check logs: agent-task ci <ID> / agent-task check <ID>." % name
            elif os.path.splitext(name)[1].lower().lstrip(".") not in ("png", "jpg", "jpeg", "gif", "webp", "pdf", "ipynb") and stat.S_ISREG(info.st_mode) and info.st_size > threshold:
                reason = "agent-kit read guard: %s is %d KB; read only what you need: sed -n %sA,Bp%s <path>, grep -n PATTERN <path>, or a short python3/jq filter. Logs: agent-task ci <ID> / agent-task check <ID>." % (name, info.st_size // 1024, chr(39), chr(39))
            if reason: break
        if reason: break
    if reason:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": reason}}))
except Exception:
    pass
' ; } 2>/dev/null
exit 0
