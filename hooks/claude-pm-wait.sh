#!/usr/bin/env bash
# Stop hook: remind the PM of chains that nobody is waiting on. Prints a systemMessage only; never blocks, failures are silent.
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
LIB="$SCRIPT_DIR/../lib"
[[ -f "$LIB/chain_registry.py" ]] || LIB="${AGENT_KIT_LIB:-$HOME/.local/share/agent-kit/lib}"
{ AGENT_KIT_LIB_DIR="$LIB" python3 -c '
import json, os, select, subprocess, sys, time
sys.path[:0] = [os.environ["AGENT_KIT_LIB_DIR"], os.path.dirname(os.environ["AGENT_KIT_LIB_DIR"].rstrip("/"))]
from agentkit.shared.hook_stdin import read_stdin
try:
    p = json.loads(read_stdin() or "{}")
    if p.get("hook_event_name") != "Stop" or p.get("stop_hook_active") is True: sys.exit(0)
    cwd = p.get("cwd") or os.getcwd()
    try:
        cwd = subprocess.check_output(["git", "-C", cwd, "rev-parse", "--show-toplevel"], stderr=subprocess.DEVNULL, text=True).strip()
    except Exception: pass
    cwd = os.path.realpath(cwd)
    os.chdir(cwd)
    import chain_registry
    open_chains = [r for r in chain_registry.repo_chains() if r["state"] == "running" or r["state"].startswith(("NEEDS-PM", "HELD"))]
    if not open_chains: sys.exit(0)
    import claude_procs
    procs = claude_procs._processes()
    if procs is None: sys.exit(0)
    def common(path):
        try:
            return os.path.realpath(subprocess.check_output(["git", "-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir"], stderr=subprocess.DEVNULL, text=True).strip())
        except Exception: return None
    mine = common(cwd)
    for pid, proc in procs.items():
        argv = claude_procs._argv(proc["command"])
        if not any(os.path.basename(a) == "agent-chain" for a in argv[:3]) or "--wait" not in argv: continue
        wd = claude_procs._cwd(pid)
        if not wd: continue
        if wd == cwd or wd.startswith(cwd + os.sep) or cwd.startswith(wd + os.sep) or (mine and common(wd) == mine): sys.exit(0)
    names = ", ".join("%s (%s)" % (r["id"], r["state"]) for r in open_chains)
    print(json.dumps({"systemMessage": "agent-kit: no agent-chain --wait is alive but these chains need one: %s. Run agent-chain --wait --all --new in the background." % names}))
except SystemExit: raise
except Exception: pass
'; } 2>/dev/null
exit 0
