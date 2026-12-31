#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# QC regression: consumers outside the refactor's Owns (lib/chain_registry.py, installed copy) keep working.
export AGENT_KIT_JAIL=off
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/qc-r3.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT

# 1. lib/chain_registry.py reads a dead running chain through the lib/pipeline.py shim.
export AGENT_RUNS_DIR="$T/runs"
mkdir -p "$AGENT_RUNS_DIR/chains" "$T/repo" "$T/logs"
printf '{"id":"QC1","state":"running","pid":999999,"pid_start":"x","root":"%s","logs_root":"%s"}\n' "$T/repo" "$T/logs" >"$AGENT_RUNS_DIR/chains/QC1.json"
python3 - "$ROOT" <<'PY'
import json, os, sys
sys.path.insert(0, os.path.join(sys.argv[1], "lib"))
import chain_registry, pipeline
pipeline.init_pipeline("QC1")
pipeline.update_stage("QC1", "code", status="running")
path = os.path.join(chain_registry.DIRECTORY, "QC1.json")
rec = chain_registry.read(path, persist_dead=True)
expected = "NEEDS-PM: chain died in code"
assert rec and rec[chain_registry.chain_state.STATE_FIELD] == expected, rec
chain = json.load(open(path))
assert chain[chain_registry.chain_state.STATE_FIELD] == chain_registry.chain_state.LIFECYCLE_DONE, chain
assert chain_registry.read(path, check_live=False)[chain_registry.chain_state.STATE_FIELD] == expected
pipe = json.load(open(os.path.join(chain_registry.DIRECTORY, "QC1.pipeline.json")))
assert pipe[chain_registry.chain_state.STATE_FIELD] == expected, pipe
stage = {s["name"]: s for s in pipe["stages"]}["code"]
assert stage["status"] == "fail" and stage["edge"] == "chain-died", stage
PY
rc=$?
[ "$rc" -eq 0 ] || { echo "FAIL chain_registry dead-chain consumer"; exit 1; }

# 2. Installed copy from install.sh: pipeline CLI and chain_registry imports work.
mkdir -p "$T/home"
HOME="$T/home" bash "$ROOT/install.sh" >/dev/null 2>&1 || { echo "FAIL install.sh"; exit 1; }
INST="$T/home/.local/share/agent-kit"
export AGENT_RUNS_DIR="$T/inst-runs"
mkdir -p "$AGENT_RUNS_DIR/chains"
python3 "$INST/lib/pipeline.py" init INS || { echo "FAIL installed pipeline init"; exit 1; }
python3 "$INST/lib/pipeline.py" stage INS code running --started now || { echo "FAIL installed pipeline stage"; exit 1; }
PYTHONPATH="$INST/lib:$INST" python3 - <<'PY' || { echo "FAIL installed chain_registry/pipeline consumer"; exit 1; }
import json, os
import chain_registry, pipeline
rec = pipeline.read_pipeline("INS")
assert rec and rec["stages"][0]["name"] == "code" and rec["stages"][0]["status"] == "running", rec
assert chain_registry.replaceable("NEEDS-PM: no tester verdict") is True
assert chain_registry.review_verdict_state("NEEDS-PM: design finding: x") is True
PY
printf 'ok   consumers outside Owns (chain_registry, installed copy) keep working\n'
