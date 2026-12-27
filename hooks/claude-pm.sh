#!/usr/bin/env bash
# Mirror-only Claude PM state hook. It never prints, blocks, or returns a decision.
RUNS="${AGENT_RUNS_DIR:-$HOME/.agent-runs}"
mkdir -p "$RUNS" 2>/dev/null
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
LIB="$SCRIPT_DIR/../lib"
[[ -f "$LIB/claude_procs.py" ]] || LIB="${AGENT_KIT_LIB:-$HOME/.local/share/agent-kit/lib}"
CLAUDE_PROCS="$LIB/claude_procs.py"
. "$LIB/python.sh"; { AGENT_KIT_LIB_DIR="$LIB" AGENT_KIT_CLAUDE_PROCS="$CLAUDE_PROCS" "$AGENT_KIT_PYTHON" -c '
import fcntl, json, os, re, select, subprocess, sys, time, tempfile
sys.path[:0] = [os.environ["AGENT_KIT_LIB_DIR"], os.path.dirname(os.environ["AGENT_KIT_LIB_DIR"].rstrip("/"))]
from agentkit.shared.hook_stdin import read_stdin
directory = sys.argv[1]
def write(path, value):
    fd, tmp = tempfile.mkstemp(prefix=".pm-state.", dir=directory)
    with os.fdopen(fd, "w") as f: json.dump(value, f); f.write("\n")
    os.replace(tmp, path)
try:
    p = json.loads(read_stdin())
    event = p.get("hook_event_name")
    if event not in ("UserPromptSubmit", "Stop", "SessionEnd"): sys.exit(0)
    if event == "Stop" and p.get("stop_hook_active") is True: sys.exit(0)
    sid = str(p.get("session_id") or "")[:8]
    if not re.match(r"^[A-Za-z0-9_-]{1,8}$", sid): sys.exit(0)
    if event == "SessionEnd":
        state_path = os.path.join(directory, "pm-%s.state.json" % sid)
        try: os.unlink(state_path)
        except FileNotFoundError: pass
        if os.environ.get("AGENT_KIT_SESSION_REAP", "1") != "0":
            try:
                helper = os.environ.get("AGENT_KIT_CLAUDE_PROCS")
                if helper:
                    out = subprocess.check_output([sys.executable, helper, "reap", "--pid", str(os.getppid())], stderr=subprocess.DEVNULL, text=True, timeout=5)
                    if out.strip():
                        stamp = time.strftime("%Y-%m-%dT%H:%M:%S%z")
                        with open(os.path.join(directory, "session-end.log"), "a") as log:
                            for line in out.splitlines(): log.write("%s %s %s\n" % (stamp, sid, line))
            except (Exception, subprocess.TimeoutExpired): pass
        sys.exit(0)
    cwd = p.get("cwd") or os.getcwd()
    try:
        cwd = subprocess.check_output(["git", "-C", cwd, "rev-parse", "--show-toplevel"], stderr=subprocess.DEVNULL, text=True).strip()
    except Exception: pass
    state = "working" if event == "UserPromptSubmit" else "waiting-user"
    write(os.path.join(directory, "pm-%s.state.json" % sid), {"session": p.get("session_id"), "cwd": cwd, "state": state, "updated": int(time.time() * 1000)})
    if event == "UserPromptSubmit":
        path = os.path.join(directory, "user-turn.json")
        lock = open(os.path.join(directory, "user-turn.lock"), "a+")
        try:
            deadline = time.time() + 2
            while True:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB); break
                except BlockingIOError:
                    if time.time() >= deadline: sys.exit(0)
                    time.sleep(.02)
            with open(path) as f: items = json.load(f)
            if isinstance(items, list):
                items = [x for x in items if not isinstance(x, dict) or x.get("cwd") != cwd]
                write(path, items)
        except Exception: pass
        finally: lock.close()
except Exception as e:
    try:
        with open(os.path.join(directory, "hook-errors.log"), "a") as f: f.write("claude-pm: %s: %s\n" % (type(e).__name__, e))
    except Exception: pass
 ' "$RUNS"
} >/dev/null 2>&1
exit 0
