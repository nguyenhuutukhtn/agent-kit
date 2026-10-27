#!/usr/bin/env bash
# Mirror-only hook: registers Claude subagents in the run registry so the editor extension can show them.
#   PostToolUse (Agent|Task) -> ~/.agent-runs/claude-<short id>.run.json (status running)
#   SubagentStop             -> same file, status done + ended (created here if PostToolUse had no agentId: sync subagent)
# Never prints, never blocks, never returns a decision, always exits 0. Errors -> hook-errors.log.
RUNS="${AGENT_RUNS_DIR:-$HOME/.agent-runs}"
mkdir -p "$RUNS" 2>/dev/null
{ python3 -c '
import json, os, sys, time, datetime
runs = sys.argv[1]
def now(): return datetime.datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")
def write(path, obj):
    tmp = path + ".tmp.%d" % os.getpid()
    with open(tmp, "w") as f: json.dump(obj, f); f.write("\n")
    os.replace(tmp, path)
try:
    p = json.load(sys.stdin)
    ev = p.get("hook_event_name")
    cwd = p.get("cwd") or os.getcwd()
    if ev == "PostToolUse":
        if p.get("tool_name") not in ("Agent", "Task"): sys.exit(0)
        r = p.get("tool_response") or {}
        aid, out = r.get("agentId"), r.get("outputFile")
        if not (aid and out): sys.exit(0)  # sync call: SubagentStop creates the (finished) run
        write(os.path.join(runs, "claude-%s.run.json" % aid[:8]),
              {"id": "claude-" + aid[:8], "agent": "claude", "readonly": True, "pid": 0, "cwd": cwd,
               "started": now(), "log": out, "status": "running", "agentId": aid})
    elif ev == "SubagentStop":
        aid = p.get("agent_id") or ""
        tp = p.get("agent_transcript_path")
        path = os.path.join(runs, "claude-%s.run.json" % aid[:8])
        if not aid: sys.exit(0)
        if os.path.exists(path): run = json.load(open(path))
        elif tp: run = {"id": "claude-" + aid[:8], "agent": "claude", "readonly": True, "pid": 0, "cwd": cwd, "started": now(), "agentId": aid}
        else: sys.exit(0)
        if tp: run["log"] = tp
        run.update(status="done", ended=now())
        write(path, run)
except SystemExit: raise
except Exception as e:
    with open(os.path.join(runs, "hook-errors.log"), "a") as f:
        f.write("%s claude-subagent: %s: %s\n" % (now(), type(e).__name__, e))
' "$RUNS" 2>/dev/null; } >/dev/null 2>&1
exit 0
