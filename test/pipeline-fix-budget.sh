#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline fix budget and round-2 escalation validation
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 10. Fix budget: default 1 stops on 2nd review FIX; max_fix_rounds=2 escalates on fewer findings,
#     rejects equal/more findings, rejects when no higher coder exists, rejects invalid config 3 / x.
# ==============================================================================
# 10a. Default budget 1: second review FIX -> NEEDS-PM
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
"$SOURCE/bin/agent-chain" B1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-codex B1 --model gpt-6.1-terra prompt >"$T/b1.out" 2>&1
b1_rc=$?
b1_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"], p["fix_rounds"])' "$AGENT_RUNS_DIR/chains/B1.pipeline.json")
ok "default budget 1: second review FIX -> NEEDS-PM" "$([[ $b1_rc -eq 6 && "$b1_state" == "NEEDS-PM: BLOCK after 1 fix rounds 1" ]] && echo 1 || echo 0)"

# 10b. max_fix_rounds = 2: 2 findings -> 1 finding -> escalates codex-terra -> codex-sol -> READY (2 fix rounds)
reset_repo
printf '[chain]\nmax_fix_rounds = 2\ndiverge_growth_pct = 1000\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" B2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-codex B2 --model gpt-6.1-terra prompt >"$T/b2.out" 2>"$T/b2.err"
b2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/B2.pipeline.json" "$T/coder-meta.B2.2" <<'PY' && b2_ok=1 || b2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta2 = open(sys.argv[2]).read().strip()
assert p['state'] == 'READY (2 fix rounds)', p
assert p['fix_rounds'] == 2, p
s = {x['name']: x for x in p['stages']}
assert s['code']['model'] == 'gpt-6.1-sol', s['code']
assert meta2.startswith('agent-codex\tgpt-6.1-sol\t'), meta2
PY
ok "max_fix_rounds=2: fewer findings runs round 2 with escalated coder (codex-sol) -> READY" "$([[ $b2_rc -eq 0 && $b2_ok -eq 1 ]] && echo 1 || echo 0)"

# 10c. max_fix_rounds = 2: equal findings (2 -> 2) -> NEEDS-PM (no round 2)
reset_repo
printf '[chain]\nmax_fix_rounds = 2\ndiverge_growth_pct = 1000\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX2
"$SOURCE/bin/agent-chain" B2EQ --brief "$T/brief-s.md" --reviewer deepseek -- agent-codex B2EQ --model gpt-6.1-terra prompt >"$T/b2eq.out" 2>&1
b2eq_rc=$?
b2eq_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"], p["fix_rounds"])' "$AGENT_RUNS_DIR/chains/B2EQ.pipeline.json")
ok "max_fix_rounds=2: equal findings (2 -> 2) -> NEEDS-PM without round 2" "$([[ $b2eq_rc -eq 6 && "$b2eq_state" == *"fix rounds diverging"* && "$b2eq_state" == *" 1" ]] && echo 1 || echo 0)"
# --replace-reviewer from 'NEEDS-PM: FIX findings did not decrease (2 vs 2)'
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" --replace-reviewer B2EQ --reviewer deepseek >"$T/b2eq-swap.out" 2>&1
b2eq_swap_rc=$?
b2eq_swap_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/B2EQ.pipeline.json")
ok "--replace-reviewer succeeds from 'NEEDS-PM: FIX findings did not decrease (N vs M)'" "$([[ $b2eq_swap_rc -eq 0 && "$b2eq_swap_state" == "READY (1 fix round)" ]] && echo 1 || echo 0)"

# 10d. max_fix_rounds = 2: already at highest coding_high model (codex-sol) -> NEEDS-PM
reset_repo
printf '[chain]\nmax_fix_rounds = 2\ndiverge_growth_pct = 1000\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
"$SOURCE/bin/agent-chain" B2TOP --brief "$T/brief-s.md" --reviewer deepseek -- agent-codex B2TOP --model gpt-6.1-sol prompt >"$T/b2top.out" 2>&1
b2top_rc=$?
b2top_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/B2TOP.pipeline.json")
ok "max_fix_rounds=2: no higher coder above codex-sol -> NEEDS-PM" "$([[ $b2top_rc -eq 6 && "$b2top_state" == "NEEDS-PM: no higher coder available for round 2" ]] && echo 1 || echo 0)"

# 10e. Invalid chain.max_fix_rounds (4 and x) rejected with exact diagnostic
reset_repo
REPO_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$T/repo")
for bad in '4' '"x"' 'x'; do
    printf '[chain]\nmax_fix_rounds = %s\n' "$bad" > .agent-kit.toml
    "$SOURCE/bin/agent-chain" BADCFG --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy BADCFG prompt >"$T/bad.out" 2>"$T/bad.err"
    brc=$?
    berr=$(cat "$T/bad.err")
    ok "chain.max_fix_rounds = $bad rejected with file:line diagnostic" "$([[ $brc -eq 2 && "$berr" == *"$REPO_REAL/.agent-kit.toml:2: chain.max_fix_rounds: expected 1..3"* ]] && echo 1 || echo 0)"
done


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
