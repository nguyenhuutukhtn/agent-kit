#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline escalation selection and fix-round-1 route pick
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 22. Escalation includes ask-first higher tiers even when non-ask candidates remain
# ==============================================================================
cat > "$T/stub-route-esc-ask.sh" <<'SH'
#!/usr/bin/env bash
role="" risk="low" include_ask=0 id="<ID>"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --role) role=$2; shift 2 ;;
        --risk) risk=$2; shift 2 ;;
        --id) id=$2; shift 2 ;;
        --include-ask) include_ask=1; shift ;;
        --size|--not-family) shift 2 ;;
        *) shift ;;
    esac
done
python3 - "$role" "$risk" "$include_ask" "$id" <<'PY'
import json, sys
role, risk, include_ask, ident = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4]
cands = []
if role == "coding":
    if risk == "high":
        if include_ask:
            cands.append({
                "rank": 1, "name": "codex-astra", "tool": "codex", "id": "gpt-6-astra",
                "family": "gpt", "cost_class": "scarce", "quota_pool": "codex",
                "quota": "90%", "effort": "medium", "minutes": 20, "ask": "yes",
                "account": "acc-astra",
                "launch": f"agent-codex {ident} --model gpt-6-astra --minutes 20",
                "note": "Scarce tier requires approval.",
            })
        cands.append({
            "rank": len(cands) + 1, "name": "codex-sol", "tool": "codex", "id": "gpt-6.1-sol",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "85%", "effort": "medium", "minutes": 45, "ask": "no",
            "account": "acc-sol",
            "launch": f"agent-codex {ident} --model gpt-6.1-sol --minutes 45",
            "note": "",
        })
    else:
        cands = [{
            "rank": 1, "name": "codex-sol", "tool": "codex", "id": "gpt-6.1-sol",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "85%", "effort": "medium", "minutes": 45, "ask": "no",
            "account": "acc-sol",
            "launch": f"agent-codex {ident} --model gpt-6.1-sol --minutes 45",
            "note": "",
        }]
elif role == "review":
    cands = [{
        "rank": 1, "name": "deepseek-flash", "tool": "deepseek", "id": "deepseek-v4.1-flash",
        "family": "deepseek", "cost_class": "pay-per-use", "quota_pool": "deepseek",
        "quota": "n/a", "effort": "high", "minutes": 60, "ask": "no",
        "account": "acc-ds",
        "launch": f"agent-deepseek {ident} --effort high --minutes 60",
        "note": "",
    }]
print(json.dumps({"role": role, "risk": risk, "candidates": cands, "skipped": []}))
PY
SH
chmod +x "$T/stub-route-esc-ask.sh"

reset_repo
printf '[chain]\nmax_fix_rounds = 2\ndiverge_growth_pct = 1000\n' > .agent-kit.toml
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-esc-ask.sh"
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" ESCASK --detach --brief "$T/brief-s.md" >"$T/escask.out" 2>"$T/escask.err"
escask_det_rc=$?
wait_for 120 pipeline_stage_is ESCASK code held codex-astra
escask_held_ok=0
if python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; sys.exit(0 if s["code"]["status"]=="held" and "codex-astra" in (s["code"].get("question") or "") else 1)' "$AGENT_RUNS_DIR/chains/ESCASK.pipeline.json" 2>/dev/null; then
    escask_held_ok=1
fi
"$SOURCE/bin/agent-answer" ESCASK "yes" >"$T/escask-ans.out" 2>&1
"$SOURCE/bin/agent-chain" --wait ESCASK --minutes 1 >"$T/escask-wait.out" 2>&1
escask_wait_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/ESCASK.pipeline.json" "$T/coder-meta.ESCASK.3" <<'PY' && escask_ok=1 || escask_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta3 = open(sys.argv[2]).read().strip()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY (2 fix rounds)', p
assert s['code']['model'] == 'gpt-6-astra', s['code']
assert meta3.startswith('agent-codex\tgpt-6-astra\t'), meta3
PY
ok "Escalation includes ask-first higher tier (codex-sol -> codex-astra), holds for approval, launches on answer" "$([[ $escask_det_rc -eq 0 && $escask_held_ok -eq 1 && $escask_wait_rc -eq 0 && $escask_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 23. Escalation when current coder is absent from high-risk candidates never downgrades
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && esc_abs_ok=1 || esc_abs_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

def cand(name, tool, model_id, cost_class, ask=False):
    return {
        "name": name, "tool": tool, "id": model_id, "family": "gpt",
        "cost_class": cost_class, "account": "", "provider": "",
        "quota_pool": "codex", "effort": "", "minutes": 30, "ask": ask,
        "spec": f"{tool}:{model_id}", "launch": f"agent-{tool} X --model {model_id}",
        "argv": [f"agent-{tool}", "X", "--model", model_id], "note": "",
    }

# Case 1: codex-terra absent from high-risk candidates [codex-sol, deepseek-flash, luna-relay] -> codex-sol (not luna-relay)
cands_no_terra = [
    cand("codex-sol", "codex", "gpt-6.1-sol", "subscription"),
    cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "pay-per-use"),
    cand("luna-relay", "codex", "gpt-6-luna", "free-temp"),
]
picked = pipeline._select_escalation_candidate(cands_no_terra, "coding", "codex", "gpt-6.1-terra", "codex-terra")
assert picked is not None and picked["name"] == "codex-sol", picked

# Case 2: codex-sol (already top of coding_high) absent -> None (never downgrade to codex-terra/luna-relay)
cands_no_sol = [
    cand("codex-terra", "codex", "gpt-6.1-terra", "subscription"),
    cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "pay-per-use"),
    cand("luna-relay", "codex", "gpt-6-luna", "free-temp"),
]
assert pipeline._select_escalation_candidate(cands_no_sol, "coding", "codex", "gpt-6.1-sol", "codex-sol") is None

# Case 3: agy-hydrogen-high (subscription, not in coding_high) -> codex-terra (not luna-relay/deepseek-flash)
cands_full = [
    cand("codex-sol", "codex", "gpt-6.1-sol", "subscription"),
    cand("codex-terra", "codex", "gpt-6.1-terra", "subscription"),
    cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "pay-per-use"),
    cand("luna-relay", "codex", "gpt-6-luna", "free-temp"),
]
picked_agy = pipeline._select_escalation_candidate(cands_full, "coding", "agy", "gemini-4-hydrogen-high", "agy-hydrogen-high")
assert picked_agy is not None and picked_agy["name"] == "codex-terra", picked_agy

# Case 4: codex-astra (scarce, ask_first, not in coding_high) -> None (never downgrade to codex-sol/luna-relay)
assert pipeline._select_escalation_candidate(cands_full, "coding", "codex", "gpt-6-astra", "codex-astra") is None
PY
ok "Escalation with current coder absent from high-risk list picks explicit higher tier and never downgrades" "$esc_abs_ok"

# ==============================================================================
# 24. Fix round 1 picks coding route fresh when round starts (changed availability + ask=yes)
# ==============================================================================
cat > "$T/stub-route-fix1-change.sh" <<'SH'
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
n=0
if [[ $role == coding ]]; then
    [[ -f "$T/fix1-pick-count" ]] && n=$(cat "$T/fix1-pick-count")
    n=$((n + 1))
    echo "$n" > "$T/fix1-pick-count"
fi
python3 - "$role" "$id" "$n" <<'PY'
import json, sys
role, ident, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
if role == "coding":
    if n == 1:
        cands = [{
            "rank": 1, "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "85%", "effort": "medium", "minutes": 30, "ask": "no",
            "account": "acc-terra",
            "launch": f"agent-codex {ident} --model gpt-6.1-terra --minutes 30",
            "note": "",
        }]
    else:
        cands = [{
            "rank": 1, "name": "codex-astra", "tool": "codex", "id": "gpt-6-astra",
            "family": "gpt", "cost_class": "scarce", "quota_pool": "codex",
            "quota": "90%", "effort": "medium", "minutes": 20, "ask": "yes",
            "account": "acc-fix1-ask",
            "launch": f"agent-codex {ident} --model gpt-6-astra --minutes 20",
            "note": "Availability shifted before fix round 1.",
        }]
elif role == "review":
    cands = [{
        "rank": 1, "name": "deepseek-flash", "tool": "deepseek", "id": "deepseek-v4.1-flash",
        "family": "deepseek", "cost_class": "pay-per-use", "quota_pool": "deepseek",
        "quota": "n/a", "effort": "high", "minutes": 60, "ask": "no",
        "account": "acc-ds",
        "launch": f"agent-deepseek {ident} --effort high --minutes 60",
        "note": "",
    }]
else:
    cands = []
print(json.dumps({"role": role, "candidates": cands, "skipped": []}))
PY
SH
chmod +x "$T/stub-route-fix1-change.sh"

reset_repo
rm -f "$T/fix1-pick-count"
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-fix1-change.sh"
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX1
export FAKE_REVIEW_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" FIX1PICK --detach --brief "$T/brief-s.md" >"$T/fix1pick.out" 2>"$T/fix1pick.err"
fix1pick_det_rc=$?
wait_for 120 pipeline_stage_is FIX1PICK code held codex-astra
fix1pick_held_ok=0
if python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; sys.exit(0 if s["code"]["status"]=="held" and "codex-astra" in (s["code"].get("question") or "") else 1)' "$AGENT_RUNS_DIR/chains/FIX1PICK.pipeline.json" 2>/dev/null; then
    fix1pick_held_ok=1
fi
"$SOURCE/bin/agent-answer" FIX1PICK "yes" >"$T/fix1pick-ans.out" 2>&1
"$SOURCE/bin/agent-chain" --wait FIX1PICK --minutes 1 >"$T/fix1pick-wait.out" 2>&1
fix1pick_wait_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/FIX1PICK.pipeline.json" "$T/coder-meta.FIX1PICK.1" "$T/coder-meta.FIX1PICK.2" <<'PY' && fix1pick_ok=1 || fix1pick_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta1 = open(sys.argv[2]).read().strip()
meta2 = open(sys.argv[3]).read().strip()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY (1 fix round)', p
assert meta1.startswith('agent-codex\tgpt-6.1-terra\t'), meta1
assert meta2.startswith('agent-codex\tgpt-6-astra\t'), meta2
assert s['code']['model'] == 'gpt-6-astra' and s['code']['account'] == 'acc-fix1-ask', s['code']
PY
ok "Fix round 1 re-picks coding route at round start (respects changed availability and ask=yes)" "$([[ $fix1pick_det_rc -eq 0 && $fix1pick_held_ok -eq 1 && $fix1pick_wait_rc -eq 0 && $fix1pick_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 29. Escalation selects higher tier even when route candidates are ordered cheaper-first
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && esc_order_ok=1 || esc_order_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

cands_cheaper_first = [
    {
        "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra", "family": "gpt",
        "cost_class": "medium", "account": "a1", "provider": "", "quota_pool": "codex",
        "effort": "medium", "minutes": 20, "ask": False, "spec": "codex:gpt-6.1-terra",
        "launch": "agent-codex X --model gpt-6.1-terra", "argv": ["agent-codex", "X", "--model", "gpt-6.1-terra"], "note": "",
    },
    {
        "name": "codex-sol", "tool": "codex", "id": "gpt-6.1-sol", "family": "gpt",
        "cost_class": "scarce", "account": "a2", "provider": "", "quota_pool": "codex",
        "effort": "high", "minutes": 20, "ask": False, "spec": "codex:gpt-6.1-sol",
        "launch": "agent-codex X --model gpt-6.1-sol", "argv": ["agent-codex", "X", "--model", "gpt-6.1-sol"], "note": "",
    },
]
picked = pipeline._select_escalation_candidate(cands_cheaper_first, "coding", "codex", "gpt-6.1-terra", "codex-terra")
assert picked is not None and picked["name"] == "codex-sol", picked
PY
ok "Escalation picks one tier higher (codex-terra -> codex-sol) even when stub returns cheaper-first order" "$esc_order_ok"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
