#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline fix rounds for tester FAIL and replace-reviewer
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# 10f. max_fix_rounds = 2: tester-only FAIL in round 1 + tester FAIL after round 1 -> runs round 2 escalated coder without findings-count comparison
reset_repo
printf '[chain]\nmax_fix_rounds = 2\ndiverge_growth_pct = 1000\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_REVIEW_VERDICT=PASS
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=FAIL
export FAKE_TEST_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" B2TF --brief "$T/brief-m.md" --reviewer deepseek -- agent-codex B2TF --model gpt-6.1-terra prompt >"$T/b2tf.out" 2>"$T/b2tf.err"
b2tf_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/B2TF.pipeline.json" "$T/coder-meta.B2TF.3" "$T/coder-prompt.B2TF.3" "$T/test-count.B2TF" <<'PY' && b2tf_ok=1 || b2tf_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta3 = open(sys.argv[2]).read().strip()
prompt3 = open(sys.argv[3]).read()
tcnt = int(open(sys.argv[4]).read().strip())
assert p['state'] == 'READY (2 fix rounds)', p
assert p['fix_rounds'] == 2, p
s = {x['name']: x for x in p['stages']}
assert s['code']['model'] == 'gpt-6.1-sol', s['code']
assert meta3.startswith('agent-codex\tgpt-6.1-sol\t'), meta3
assert 'build/logs/B2TF-test.out' in prompt3, prompt3
assert tcnt == 3, tcnt
PY
ok "max_fix_rounds=2: tester FAIL runs round 2 with escalated coder -> READY (2 fix rounds)" "$([[ $b2tf_rc -eq 0 && $b2tf_ok -eq 1 ]] && echo 1 || echo 0)"

# 10g. max_fix_rounds = 2: tester FAIL persists through round 2 -> NEEDS-PM: tester FAIL after 2 fix rounds
reset_repo
printf '[chain]\nmax_fix_rounds = 2\ndiverge_growth_pct = 1000\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_REVIEW_VERDICT=PASS
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=FAIL
export FAKE_TEST_VERDICT_3=FAIL
"$SOURCE/bin/agent-chain" B2TF2 --brief "$T/brief-m.md" --reviewer deepseek -- agent-codex B2TF2 --model gpt-6.1-terra prompt >"$T/b2tf2.out" 2>"$T/b2tf2.err"
b2tf2_rc=$?
b2tf2_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"], p["fix_rounds"])' "$AGENT_RUNS_DIR/chains/B2TF2.pipeline.json")
ok "max_fix_rounds=2: tester FAIL after round 2 -> NEEDS-PM: tester FAIL after 2 fix rounds" "$([[ $b2tf2_rc -eq 6 && "$b2tf2_state" == "NEEDS-PM: tester FAIL after 2 fix rounds 2" ]] && echo 1 || echo 0)"

# 10h. max_fix_rounds = 2: round 1 tester-only FAIL (PREV_FINDINGS_COUNT=0), post-round-1 review FIX -> runs round 2 instead of 'did not decrease'
reset_repo
printf '[chain]\nmax_fix_rounds = 2\ndiverge_growth_pct = 1000\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=PASS
export FAKE_TEST_VERDICT_3=PASS
export FAKE_REVIEW_VERDICT=PASS
export FAKE_REVIEW_VERDICT_2=FIX1
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" B2TR --brief "$T/brief-m.md" --reviewer deepseek -- agent-codex B2TR --model gpt-6.1-terra prompt >"$T/b2tr.out" 2>"$T/b2tr.err"
b2tr_rc=$?
b2tr_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"], p["fix_rounds"])' "$AGENT_RUNS_DIR/chains/B2TR.pipeline.json")
ok "max_fix_rounds=2: tester-only round 1 then review FIX runs round 2 -> READY (2 fix rounds)" "$([[ $b2tr_rc -eq 0 && "$b2tr_state" == "READY (2 fix rounds) 2" ]] && echo 1 || echo 0)"

# 11. Pool queue wait contract check
python3 - "$SOURCE/lib" <<'PY' && pw_ok=1 || pw_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
pipeline.init_pipeline('PW1')
p = pipeline.set_pool_wait('PW1', 'code', agent='codex', model='gpt-6.1-terra')
s = {x['name']: x for x in p['stages']}
assert s['code']['status'] == 'pending' and s['code']['edge'] == 'pool-wait', s['code']
PY
ok "pool queue wait records status=pending edge=pool-wait" "$pw_ok"

# 12. --replace-reviewer accepts prefix-matched findings-did-not-decrease and tester terminal states
python3 - "$SOURCE/lib" <<'PY' && reg_ok=1 || reg_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import chain_registry as cr
for s in (
    'NEEDS-PM: FIX findings did not decrease (2 vs 2)',
    'NEEDS-PM: tester FAIL after one fix round',
    'NEEDS-PM: tester FAIL after 2 fix rounds',
):
    assert cr.review_verdict_state(s), s
    assert cr.replaceable(s), s
assert cr.replaceable('NEEDS-PM: no tester verdict')
assert not cr.review_verdict_state('NEEDS-PM: check failed (exit 1)')
assert not cr.replaceable('NEEDS-PM: check failed (exit 1)')
PY
ok "chain_registry review_verdict_state/replaceable accept findings-did-not-decrease and tester states" "$reg_ok"

# 12a. End-to-end --replace-reviewer from 'NEEDS-PM: no tester verdict'
reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_REVIEW_VERDICT=PASS
export FAKE_TEST_VERDICT=NONE
"$SOURCE/bin/agent-chain" REP3 --brief "$T/brief-m.md" --reviewer deepseek -- agent-agy REP3 prompt >"$T/rep3.out" 2>&1
rep3_rc=$?
rep3_before=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/REP3.pipeline.json")
export FAKE_TEST_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" --replace-reviewer REP3 --reviewer deepseek >"$T/rep3-swap.out" 2>&1
rep3_swap_rc=$?
rep3_after=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/REP3.pipeline.json")
ok "--replace-reviewer succeeds from 'NEEDS-PM: no tester verdict'" "$([[ $rep3_rc -eq 6 && "$rep3_before" == "NEEDS-PM: no tester verdict" && $rep3_swap_rc -eq 0 && "$rep3_after" == "READY" ]] && echo 1 || echo 0)"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
