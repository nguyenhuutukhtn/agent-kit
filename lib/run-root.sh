#!/usr/bin/env bash
# Resolve per-run callback files to the root recorded by agent-run.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
agent_run_root() { # ID
    local id=$1 runs root
    runs=${AGENT_RUNS_DIR:-$HOME/.agent-runs}
    if [[ -f "$runs/$id.run.json" ]] && root=$("$AGENT_KIT_PYTHON" - "$runs/$id.run.json" <<'PY'
import json, os, sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        cwd = json.load(handle).get("cwd")
except (OSError, ValueError, AttributeError):
    raise SystemExit(1)
if not isinstance(cwd, str) or not os.path.isdir(cwd):
    raise SystemExit(1)
print(os.path.realpath(cwd))
PY
    ); then
        printf '%s\n' "$root"
    elif root=$(agent-kit root 2>/dev/null); then
        printf '%s\n' "$root"
    else
        pwd -P
    fi
}
