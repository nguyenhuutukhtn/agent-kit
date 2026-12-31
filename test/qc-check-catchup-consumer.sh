#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# QC regression: agentkit/gate/core.py (outside the brief's Owns) stays a compatible second writer/reader of
# the check record: a pass record it writes is reused by agent-task check, and a pass check writes one it can read.
export AGENT_KIT_JAIL=off
export AGENT_NOTIFY=0
set -uo pipefail
# shellcheck disable=SC2034 # read by the sourced check-reuse.sh
CHECK_REUSE_LIB_ONLY=1
. "$(dirname "${BASH_SOURCE[0]}")/check-reuse.sh"
unset CHECK_REUSE_LIB_ONLY

patterns='["docs/STATUS.md", "docs/tasks/*", "docs/reports/*"]'
check_cmd="echo run >> $T/gatest.count; echo CHECK-OK"
setup_check_repo gatest "$check_cmd" "check_ignore_paths = $patterns"
base_sha=$(git -C "$REPO" merge-base HEAD origin/main)
common=$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)
key=$(PYTHONPATH="$HERE" python3 - "$REPO" "$base_sha" "$T" <<'PY'
import sys
from agentkit.gate import core

repo, base, tmp = sys.argv[1], sys.argv[2], sys.argv[3]
cmd = f"echo run >> {tmp}/gatest.count; echo CHECK-OK"
print(core.check_content_key(repo, cmd, ["docs/STATUS.md", "docs/tasks/*", "docs/reports/*"], base))
PY
)
fail=0
PYTHONPATH="$HERE" python3 - "$common" "$key" <<'PY' || fail=1
import sys
from agentkit.gate import core

common, key = sys.argv[1], sys.argv[2]
core.write_reuse(common, key)
assert core.has_reuse(common, key)
PY
if [[ $fail -eq 0 ]]; then
    (cd "$REPO" && agent-task check R1 >"$T/gate.written" 2>&1)
    rc=$?
    runs=$([[ -e "$T/gatest.count" ]] && wc -l <"$T/gatest.count" | tr -d ' ' || echo 0)
    if [[ $rc -ne 0 || $runs -ne 0 ]] || ! grep -q '^check reused (' "$T/gate.written"; then
        echo "FAIL gate-written check record is reused by agent-task check"
        fail=1
    fi
fi
if [[ $fail -eq 0 ]]; then
    rec="$common/agent-kit-check/$key"
    rm -f "$rec"
    (cd "$REPO" && agent-task check R1 >"$T/gate.check" 2>&1)
    rc=$?
    runs=$(wc -l <"$T/gatest.count" | tr -d ' ')
    if [[ $rc -ne 0 || $runs -ne 1 ]]; then
        echo "FAIL agent-task check runs the suite and records a pass"
        fail=1
    fi
fi
if [[ $fail -eq 0 ]]; then
    PYTHONPATH="$HERE" python3 - "$common" "$key" <<'PY' || fail=1
import sys
from agentkit.gate import core

assert core.has_reuse(sys.argv[1], sys.argv[2])
PY
    if [[ $fail -ne 0 ]]; then echo "FAIL agent-task check record is readable by gate.core"; fi
fi
if [[ $fail -eq 0 ]]; then
    echo "ok   consumer agentkit/gate/core.py check record stays compatible with agent-task check"
else
    exit 1
fi
