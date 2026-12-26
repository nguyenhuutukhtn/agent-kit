#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# CLI contract snapshots (help text, exit codes, run.json / pipeline.json field names and types).
# Check: bash test/contract.sh   Regenerate: AGENT_CONTRACT_UPDATE=1 bash test/contract.sh
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/contract.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
bash "$HERE/test/contract-case.sh" "$T/artifacts" >"$T/case.log" 2>&1 || { cat "$T/case.log"; echo "FAIL contract: fake-worker run failed"; exit 1; }
python3 -I "$HERE/test/contract.py" "$HERE" "$T/artifacts"
