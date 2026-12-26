#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# QC regression: consumers outside AK-pkg-uv Owns keep working (packaging import, lib/config.py via
# bin/agent-kit, the bash bin/agent-run, and the all.sh suite-map) without the dev venv or new deps.
export AGENT_KIT_JAIL=off
unset AGENT_RUN_TOKEN PYTHONPATH
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/qc-pkg-uv.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
export AGENT_NOTIFY=0
export XDG_CONFIG_HOME="$T/xdg"
export AGENT_RUNS_DIR="$T/runs"
export HOME="$T/home"
mkdir -p "$XDG_CONFIG_HOME" "$HOME" "$T/repo"

# 1. Packaging consumer outside Owns: import the package from another cwd without site dependencies.
(cd "$T" && PYTHONPATH="$HERE" python3 -c 'import agentkit; assert agentkit.__doc__') || {
    echo "FAIL package import consumer"
    exit 1
}

# 2. Config consumer outside Owns: lib/config.py defaults unchanged with only system PATH.
cd "$T/repo" || exit 1
git init -q
(cd "$T/repo" && PATH=/usr/bin:/bin "$HERE/bin/agent-kit" config repo.static) >"$T/static.out" 2>"$T/static.err" || {
    echo "FAIL config consumer: $(cat "$T/static.err")"
    exit 1
}
[ -z "$(tr -d '\n' <"$T/static.out")" ] || {
    echo "FAIL config repo.static default: $(cat "$T/static.out")"; exit 1
}
require=$(cd "$T/repo" && PATH=/usr/bin:/bin "$HERE/bin/agent-kit" config static.require 2>/dev/null)
[ "$require" = false ] || {
    echo "FAIL config static.require default: $require"; exit 1
}

# 3. bin/agent-run (outside Owns, stays the bash implementation): real run plus bad-ID usage, no dev tools.
cd "$T/repo" || exit 1
PATH="$HERE/bin:/usr/bin:/bin" agent-run QC-UV -- bash -c 'echo qc-ok' >"$T/run.out" 2>&1 || {
    echo "FAIL agent-run consumer: $(cat "$T/run.out")"
    exit 1
}
python3 - "$AGENT_RUNS_DIR/QC-UV.run.json" "$T/repo/build/logs/QC-UV.log" <<'PY' || {
import json, sys
rec = json.load(open(sys.argv[1]))
assert rec["status"] == "exit 0", rec
assert "qc-ok" in open(sys.argv[2]).read()
PY
    echo "FAIL agent-run record/log"
    exit 1
}
PATH="$HERE/bin:/usr/bin:/bin" agent-run ../x -- true >/dev/null 2>&1
rc=$?
[ "$rc" = 2 ] || {
    echo "FAIL agent-run bad ID exit: $rc"; exit 1
}

# 4. Suite-map consumer (all-selftest guard): the map and registered suites stay valid.
(cd "$HERE" && AGENT_TEST_CHECK_MAP=1 bash test/all.sh >"$T/map.out" 2>&1) || {
    echo "FAIL suite-map consumer: $(cat "$T/map.out")"
    exit 1
}

printf 'ok   consumers outside Owns (package, config, agent-run, suite-map) keep working\n'
