#!/usr/bin/env bash
# Stop hook: remind the PM of chains that nobody is waiting on. Prints a systemMessage only; never blocks, failures are silent.
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
LIB="$SCRIPT_DIR/../lib"
[[ -f "$LIB/chain_registry.py" ]] || LIB="${AGENT_KIT_LIB:-$HOME/.local/share/agent-kit/lib}"
. "$LIB/python.sh"; { AGENT_KIT_LIB_DIR="$LIB" "$AGENT_KIT_PYTHON" -c '
import json, os, sys
sys.path[:0] = [os.environ["AGENT_KIT_LIB_DIR"], os.path.dirname(os.environ["AGENT_KIT_LIB_DIR"].rstrip("/"))]
from agentkit.shared.hook_stdin import read_stdin
from agentkit.shared.unwatched import unwatched_message
try:
    p = json.loads(read_stdin() or "{}")
    if p.get("hook_event_name") != "Stop" or p.get("stop_hook_active") is True: sys.exit(0)
    msg = unwatched_message(p.get("cwd") or os.getcwd())
    if msg: print(json.dumps({"systemMessage": msg}))
except SystemExit: raise
except Exception: pass
'; } 2>/dev/null
exit 0
