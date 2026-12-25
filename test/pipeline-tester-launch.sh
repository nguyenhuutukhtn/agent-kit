#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline tester launch roles and opencode-go routes
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 26. Tester launch valid for every launcher route can pick (opencode & claude included)
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && qc_roles_ok=1 || qc_roles_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

expected = {
    "opencode": ("review", "agent-opencode T1-test --role coding --model opencode/deepseek-v4.1-flash-free --minutes 20"),
    "claude": ("review", "agent-claude T1-test --model sonnet --role coding --minutes 20"),
    "codex": ("qc", "agent-codex T1-test --model gpt-6.1-terra --minutes 20"),
    "deepseek": ("qc", "agent-deepseek T1-test --effort high --minutes 60"),
    "agy": ("qc", "agent-agy T1-test --model gemini-4-hydrogen-high --minutes 20"),
    "glm": ("qc", "agent-glm T1-test --minutes 60"),
    "qwen": ("qc", "agent-qwen T1-test --minutes 20"),
}
for tool, (want_role, launch) in expected.items():
    cands = pipeline.parse_pick_output(
        '[{"name":"m-' + tool + '","tool":"' + tool + '","id":"m","family":"f","launch":"' + launch + '","ask":"no"}]',
        role="qc",
        run_id="T1-test",
    )
    assert len(cands) == 1, (tool, cands)
    argv = cands[0]["argv"]
    assert "--role" in argv, (tool, argv)
    got_role = argv[argv.index("--role") + 1]
    assert got_role == want_role, (tool, got_role, want_role, argv)
PY
ok "Tester launch normalizes --role validly for every route launcher (opencode/claude -> review, others -> qc)" "$qc_roles_ok"

# End-to-end: auto-route picking opencode for qc + explicit --tester opencode & --tester claude:sonnet
cat > "$T/stub-route-qc-opencode.sh" <<'SH'
#!/usr/bin/env bash
role="" id="<ID>"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --role) role=$2; shift 2 ;;
        --id) id=$2; shift 2 ;;
        --size|--risk|--not-family) shift 2 ;;
        *) shift ;;
    esac
done
python3 - "$role" "$id" <<'PY'
import json, sys
role, ident = sys.argv[1], sys.argv[2]
if role == "coding":
    cands = [{
        "rank": 1, "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra",
        "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
        "quota": "85%", "effort": "medium", "minutes": 30, "ask": "no",
        "account": "acc-terra",
        "launch": f"agent-codex {ident} --model gpt-6.1-terra --minutes 30",
        "note": "",
    }]
elif role == "qc":
    cands = [{
        "rank": 1, "name": "opencode-free", "tool": "opencode", "id": "opencode/deepseek-v4.1-flash-free",
        "family": "deepseek", "cost_class": "free-temp", "quota_pool": "opencode-free",
        "quota": "n/a", "effort": "", "minutes": 45, "ask": "no",
        "account": "",
        "launch": f"agent-opencode {ident} --role coding --model opencode/deepseek-v4.1-flash-free --minutes 45",
        "note": "",
    }]
else:
    cands = [{
        "rank": 1, "name": "deepseek-flash", "tool": "deepseek", "id": "deepseek-v4.1-flash",
        "family": "deepseek", "cost_class": "pay-per-use", "quota_pool": "deepseek",
        "quota": "n/a", "effort": "high", "minutes": 60, "ask": "no",
        "account": "",
        "launch": f"agent-deepseek {ident} --effort high --minutes 60",
        "note": "",
    }]
print(json.dumps({"role": role, "candidates": cands, "skipped": []}))
PY
SH
chmod +x "$T/stub-route-qc-opencode.sh"

reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-qc-opencode.sh"
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
"$SOURCE/bin/agent-chain" QCOC1 --brief "$T/brief-m.md" >"$T/qcoc1.out" 2>"$T/qcoc1.err"
qcoc1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/QCOC1.pipeline.json" "$T/calls" <<'PY' && qcoc1_ok=1 || qcoc1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
calls = open(sys.argv[2]).read()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['status'] == 'pass' and s['test']['agent'] == 'opencode', s['test']
assert 'agent-opencode\tQCOC1-test\t--role\treview\t' in calls, calls
PY

# Explicit --tester opencode and --tester claude:sonnet (both reject --role qc)
reset_repo
cat > "$T/models-oc.toml" <<'TOML'
[routing]
coding_high = ["codex-sol", "codex-terra", "deepseek-flash", "luna-relay"]
[model.opencode-deploy]
status = "active"
TOML
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
AGENT_KIT_MODELS="$T/models-oc.toml" "$SOURCE/bin/agent-chain" QCOC2 --brief "$T/brief-m.md" --reviewer deepseek --tester opencode -- agent-agy QCOC2 prompt >"$T/qcoc2.out" 2>"$T/qcoc2.err"
qcoc2_rc=$?
qcoc2_ok=$(grep -c $'^agent-opencode\tQCOC2-test\t--role\treview\t' "$T/calls" || true)

reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
"$SOURCE/bin/agent-chain" QCCL1 --brief "$T/brief-m.md" --reviewer deepseek --tester claude:sonnet -- agent-agy QCCL1 prompt >"$T/qccl1.out" 2>"$T/qccl1.err"
qccl1_rc=$?
qccl1_ok=$(grep -c $'^agent-claude\tQCCL1-test\t--model\tsonnet\t--role\treview\t' "$T/calls" || true)
ok "End-to-end tester launch succeeds for opencode (auto + explicit) and claude with valid --role review" "$([[ $qcoc1_rc -eq 0 && $qcoc1_ok -eq 1 && $qcoc2_rc -eq 0 && $qcoc2_ok -eq 1 && $qccl1_rc -eq 0 && $qccl1_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 26b. AK-chain-opencode-reviewer: opencode-go first auto route for review/qc and explicit tester
# ==============================================================================
cat > "$T/models-opencode-go.toml" <<'TOML'
[routing]
coding = ["opencode-go"]
review = ["opencode-go"]
review_high = ["opencode-go"]
qc = ["opencode-go"]
[model.opencode-go]
like = "opencode-free"
id = "opencode-go/deepseek-v4.1-flash"
roles = ["coding", "research", "review", "qc"]
launch = "agent-opencode {ID} --role coding --minutes {minutes}"
status = "active"
TOML
reset_repo
cat > .agent-kit.toml <<'EOF'
[agents]
allowed = ["opencode", "codex", "deepseek", "qwen", "claude", "agy"]
EOF
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
AGENT_KIT_MODELS="$T/models-opencode-go.toml" "$SOURCE/bin/agent-chain" OCGO1 --detach --brief "$T/brief-m.md" >"$T/ocgo1.out" 2>"$T/ocgo1.err"
ocgo1_det_rc=$?
AGENT_KIT_MODELS="$T/models-opencode-go.toml" "$SOURCE/bin/agent-chain" --wait OCGO1 --minutes 1 >"$T/ocgo1.wait" 2>&1
ocgo1_wait_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/OCGO1.pipeline.json" "$T/calls" <<'PY' && ocgo1_ok=1 || ocgo1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
calls = open(sys.argv[2]).read()
assert p['state'] == 'READY', p
s = {x['name']: x for x in p['stages']}
for name in ('code', 'test', 'review'):
    assert s[name]['agent'] == 'opencode' and s[name]['model'] == 'opencode-go/deepseek-v4.1-flash', s[name]
lines = calls.splitlines()
for ident, role in (('OCGO1-test', 'review'), ('OCGO1-review', 'review')):
    assert any(line.startswith(f'agent-opencode\t{ident}\t') and f'\t--role\t{role}\t' in line
               and '\t--model\topencode-go/deepseek-v4.1-flash\t' in line for line in lines), (ident, lines)
assert 'deepseek-ai/deepseek-v4.1-flash-1017' not in calls, calls
PY
ok "Auto route with opencode-go first launches that model for code/review/qc and records it per stage" "$([[ $ocgo1_det_rc -eq 0 && $ocgo1_wait_rc -eq 0 && $ocgo1_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
AGENT_KIT_MODELS="$T/models-opencode-go.toml" "$SOURCE/bin/agent-chain" OCE2 --brief "$T/brief-m.md" --reviewer deepseek --tester opencode:opencode-go -- agent-agy OCE2 prompt >"$T/oce2.out" 2>"$T/oce2.err"
oce2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/OCE2.pipeline.json" "$T/calls" <<'PY' && oce2_ok=1 || oce2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
calls = open(sys.argv[2]).read()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['agent'] == 'opencode' and s['test']['model'] == 'opencode-go/deepseek-v4.1-flash', s['test']
assert 'agent-opencode\tOCE2-test\t--model\topencode-go/deepseek-v4.1-flash\t--role\treview\t' in calls, calls
PY
ok "Explicit --tester opencode:opencode-go launches the resolved model in the review role" "$([[ $oce2_rc -eq 0 && $oce2_ok -eq 1 ]] && echo 1 || echo 0)"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
