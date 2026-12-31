#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline prompt templates, auto-route and fix prompts
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 13. Prompt templates + brief-alone auto-route (--detach) -> READY; prompts saved
# ==============================================================================
cat > "$T/stub-route-pick.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/pick-calls.log"
role="" size="" risk="low" not_fam="" id="<ID>"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --role) role=$2; shift 2 ;;
        --size) size=$2; shift 2 ;;
        --risk) risk=$2; shift 2 ;;
        --not-family) not_fam=$2; shift 2 ;;
        --id) id=$2; shift 2 ;;
        --include-ask|--no-quota|--json) shift ;;
        *) shift ;;
    esac
done
python3 - "$role" "$size" "$risk" "$not_fam" "$id" "${FAKE_PICK_ASK_CODE:-0}" <<'PY'
import json, sys
role, size, risk, not_fam, ident, ask_code = sys.argv[1:7]
cands = []
if role == "coding":
    if ask_code == "1":
        cands = [{
            "rank": 1, "name": "codex-astra", "tool": "codex", "id": "gpt-6-astra",
            "family": "gpt", "cost_class": "scarce", "quota_pool": "codex",
            "quota": "90%", "effort": "medium", "minutes": 20, "ask": "yes",
            "account": "acc-ask",
            "launch": f"agent-codex {ident} --model gpt-6-astra --account acc-ask --minutes 20",
            "note": "Expensive tier requires approval.",
        }]
    elif risk == "high":
        cands = [
            {
                "rank": 1, "name": "codex-sol", "tool": "codex", "id": "gpt-6.1-sol",
                "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
                "quota": "85%", "effort": "medium", "minutes": 45, "ask": "no",
                "account": "acc-sol",
                "launch": f"agent-codex {ident} --model gpt-6.1-sol --account acc-sol --minutes 45",
                "note": "",
            },
            {
                "rank": 2, "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra",
                "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
                "quota": "85%", "effort": "medium", "minutes": 30, "ask": "no",
                "account": "acc-terra",
                "launch": f"agent-codex {ident} --model gpt-6.1-terra --account acc-terra --minutes 30",
                "note": "",
            },
        ]
    else:
        cands = [{
            "rank": 1, "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "85%", "effort": "medium", "minutes": 30, "ask": "no",
            "account": "acc-terra",
            "launch": f"agent-codex {ident} --model gpt-6.1-terra --account acc-terra --minutes 30",
            "note": "",
        }]
elif role == "qc":
    cands = [{
        "rank": 1, "name": "codex-qc", "tool": "codex", "id": "gpt-6.1-terra",
        "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
        "quota": "95%", "effort": "medium", "minutes": 20, "ask": "no",
        "account": "acc-qc",
        "launch": f"agent-codex {ident} --model gpt-6.1-terra --account acc-qc --minutes 20",
        "note": "",
    }]
elif role == "review":
    if not_fam == "gpt":
        cands = [{
            "rank": 1, "name": "deepseek-flash", "tool": "deepseek", "id": "deepseek-v4.1-flash",
            "family": "deepseek", "cost_class": "pay-per-use", "quota_pool": "deepseek",
            "quota": "n/a", "effort": "high", "minutes": 60, "ask": "no",
            "account": "acc-ds",
            "launch": f"agent-deepseek {ident} --effort high --account acc-ds --minutes 60",
            "note": "",
        }]
    else:
        cands = [{
            "rank": 1, "name": "codex-luna", "tool": "codex", "id": "gpt-6-luna",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "80%", "effort": "medium", "minutes": 20, "ask": "no",
            "account": "acc-rev",
            "launch": f"agent-codex {ident} --model gpt-6-luna --account acc-rev --minutes 20",
            "note": "",
        }]
print(json.dumps({"role": role, "size": size, "risk": risk, "candidates": cands, "skipped": []}))
PY
SH
chmod +x "$T/stub-route-pick.sh"

reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
"$SOURCE/bin/agent-chain" AUTO1 --detach --brief "$T/brief-m.md" >"$T/auto1.out" 2>"$T/auto1.err"
auto1_det_rc=$?
"$SOURCE/bin/agent-chain" --wait AUTO1 --minutes 1 >"$T/auto1.wait" 2>&1
auto1_wait_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/AUTO1.pipeline.json" "$T/brief-m.md" "$T/repo/build/logs" <<'PY' && auto1_ok=1 || auto1_ok=0
import json, os, re, sys
p = json.load(open(sys.argv[1]))
brief, logs = os.path.join(sys.argv[3], 'AUTO1.brief.md'), sys.argv[3]
outside_brief = sys.argv[2]
assert p['state'] == 'READY', p
s = {x['name']: x for x in p['stages']}
for name in ('code', 'verify', 'test', 'review', 'join', 'check'):
    assert s[name]['status'] == 'pass', (name, s[name])
assert s['code']['agent'] == 'codex' and s['code']['model'] == 'gpt-6.1-terra' and s['code']['account'] == 'acc-terra', s['code']
assert s['test']['agent'] == 'codex' and s['test']['model'] == 'gpt-6.1-terra' and s['test']['account'] == 'acc-qc', s['test']
assert s['review']['agent'] == 'codex' and s['review']['model'] == 'gpt-6-luna' and s['review']['account'] == 'acc-rev', s['review']
for stage in ('code', 'test', 'review'):
    path = os.path.join(logs, f'AUTO1.{stage}.prompt')
    assert os.path.isfile(path), path
    txt = open(path, encoding='utf-8').read()
    assert brief in txt, (stage, txt)
    assert outside_brief not in txt, (stage, txt)
    assert not re.search(r'\{\{[^}]+\}\}', txt), (stage, txt)
PY
ok "brief-alone --detach auto-route runs code/verify/test/review/check -> READY with saved prompts and recorded picks" "$([[ $auto1_det_rc -eq 0 && $auto1_wait_rc -eq 0 && $auto1_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 14. Repo override docs/prompts/review replaces shipped review template for that repo only
# ==============================================================================
reset_repo
mkdir -p docs/prompts
cat > docs/prompts/review <<'TPL'
REPO-CUSTOM-REVIEW-MARKER
Brief: {{brief}}
{{review_source}}
Base: {{base}}
TPL
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" OVR1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy OVR1 prompt >"$T/ovr1.out" 2>&1
ovr1_rc=$?
ovr1_has_custom=$(grep -c 'REPO-CUSTOM-REVIEW-MARKER' build/logs/OVR1.review.prompt || true)

# Second repo without docs/prompts/review must still use shipped review template
mkdir -p "$T/repo2"
(
    cd "$T/repo2" || exit 1
    git init -q
    git config user.email test@example.com
    git config user.name test
    printf 'v1\n' > app.txt
    git add app.txt && git commit -qm init
    git branch -M main
    git remote add origin "$T/repo2"
    git update-ref refs/remotes/origin/main HEAD
    "$SOURCE/bin/agent-chain" OVR2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy OVR2 prompt >"$T/ovr2.out" 2>&1
)
ovr2_rc=$?
ovr2_has_custom=$(grep -c 'REPO-CUSTOM-REVIEW-MARKER' "$T/repo2/build/logs/OVR2.review.prompt" || true)
ovr2_has_shipped=$(grep -c 'origin/main...HEAD' "$T/repo2/build/logs/OVR2.review.prompt" || true)
ok "docs/prompts/review overrides shipped review template for that repo only" "$([[ $ovr1_rc -eq 0 && $ovr1_has_custom -eq 1 && $ovr2_rc -eq 0 && $ovr2_has_custom -eq 0 && $ovr2_has_shipped -ge 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 15. Unknown placeholder in template fails stage start with <file>:<line>: unknown placeholder {{x}}
# ==============================================================================
reset_repo
mkdir -p docs/prompts
cat > docs/prompts/review <<'TPL'
Brief: {{brief}}
Line two ok
Bad placeholder here: {{x}}
TPL
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" BADTPL --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy BADTPL prompt >"$T/badtpl.out" 2>"$T/badtpl.err"
badtpl_rc=$?
badtpl_err=$(cat "$T/badtpl.err")
badtpl_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/BADTPL.pipeline.json")
ok "unknown placeholder {{x}} fails stage start with file:line diagnostic before launching reviewer" "$([[ $badtpl_rc -eq 6 && ! -f "$T/review-count.BADTPL" && "$badtpl_err" == *"docs/prompts/review:3: unknown placeholder {{x}}"* && "$badtpl_state" == *"docs/prompts/review:3: unknown placeholder {{x}}"* ]] && echo 1 || echo 0)"

# ==============================================================================
# 16. Fix prompt contains review findings file or tester result file, whichever triggered the round
# ==============================================================================
reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX1
export FAKE_REVIEW_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" FIXP1 --brief "$T/brief-s.md" >"$T/fixp1.out" 2>&1
fixp1_rc=$?
python3 - "$T/repo/build/logs/FIXP1.fix.prompt" <<'PY' && fixp1_ok=1 || fixp1_ok=0
import re, sys
txt = open(sys.argv[1], encoding='utf-8').read()
assert 'build/logs/FIXP1.chain-findings.txt' in txt, txt
assert 'build/logs/FIXP1-test.out' not in txt, txt
assert not re.search(r'\{\{[^}]+\}\}', txt), txt
PY

reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=PASS
export FAKE_REVIEW_VERDICT=PASS
export FAKE_FIX_TOUCH=app.txt
"$SOURCE/bin/agent-chain" FIXP2 --brief "$T/brief-m.md" >"$T/fixp2.out" 2>&1
fixp2_rc=$?
python3 - "$T/repo/build/logs/FIXP2.fix.prompt" <<'PY' && fixp2_ok=1 || fixp2_ok=0
import re, sys
txt = open(sys.argv[1], encoding='utf-8').read()
assert 'build/logs/FIXP2-test.out' in txt, txt
assert 'build/logs/FIXP2.chain-findings.txt' not in txt, txt
assert not re.search(r'\{\{[^}]+\}\}', txt), txt
PY
ok "fix prompt contains review findings file or tester result file, whichever triggered the round" "$([[ $fixp1_rc -eq 0 && $fixp1_ok -eq 1 && $fixp2_rc -eq 0 && $fixp2_ok -eq 1 ]] && echo 1 || echo 0)"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
