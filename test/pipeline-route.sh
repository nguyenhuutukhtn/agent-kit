#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline auto-route risk, ask-first and fix-round escalation
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 18. Auto route: Risk high enforces different reviewer family; Risk low may match
# ==============================================================================
reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
cat > "$T/brief-auto-high.md" <<'MD'
# RHIGH — High risk auto route
Size: S · Risk: high · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" RHIGH --brief "$T/brief-auto-high.md" >"$T/rhigh.out" 2>&1
rhigh_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/RHIGH.pipeline.json" "$T/pick-calls.log" <<'PY' && rhigh_ok=1 || rhigh_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
picks = open(sys.argv[2]).read()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['code']['agent'] == 'codex', s['code']
assert s['review']['agent'] == 'deepseek', s['review']
assert '--role review' in picks and '--not-family gpt' in picks, picks
PY

reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
cat > "$T/brief-auto-low.md" <<'MD'
# RLOW — Low risk auto route
Size: S · Risk: low · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" RLOW --brief "$T/brief-auto-low.md" >"$T/rlow.out" 2>&1
rlow_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/RLOW.pipeline.json" "$T/pick-calls.log" <<'PY' && rlow_ok=1 || rlow_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
picks = open(sys.argv[2]).read()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['code']['agent'] == 'codex' and s['review']['agent'] == 'codex', (s['code'], s['review'])
assert '--not-family' not in picks, picks
PY
ok "Auto route: Risk high excludes coder family for reviewer; Risk low may match" "$([[ $rhigh_rc -eq 0 && $rhigh_ok -eq 1 && $rlow_rc -eq 0 && $rlow_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 19. Auto route: ask=yes holds stage with pick & question; other chain unaffected; agent-answer launches
# ==============================================================================
reset_repo
git worktree add -q -b task/OTHER2 "$T/wt-other2" HEAD
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_PICK_ASK_CODE=1
cat > "$T/brief-ask-route.md" <<'MD'
# ASKR1 — Ask-first route
Size: S · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" ASKR1 --detach --brief "$T/brief-ask-route.md" >"$T/askr1.out" 2>"$T/askr1.err"
askr_det_rc=$?

wait_for 120 pipeline_stage_is ASKR1 code held codex-astra
askr_wait_out=$("$SOURCE/bin/agent-chain" --wait ASKR1 --minutes 1 2>&1)
askr_wait_rc=$?
askr_pre_launched=$([[ -f "$T/coder-count.ASKR1" ]] && echo 1 || echo 0)

# Run another chain concurrently in another worktree while ASKR1 is held
(cd "$T/wt-other2" && FAKE_PICK_ASK_CODE=0 "$SOURCE/bin/agent-chain" OTHER2 --brief "$T/brief-other.md" --reviewer deepseek -- agent-codex OTHER2 --model gpt-6.1-terra prompt >"$T/other2.out" 2>"$T/other2.err")
other2_rc=$?

# Approve via agent-answer -> stage launches and finishes READY
"$SOURCE/bin/agent-answer" ASKR1 "yes" >"$T/askr1-ans.out" 2>&1
askr_done_out=$("$SOURCE/bin/agent-chain" --wait ASKR1 --minutes 1 2>&1)
askr_done_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/ASKR1.pipeline.json" "$T/coder-meta.ASKR1.1" <<'PY' && askr_ok=1 || askr_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta = open(sys.argv[2]).read().strip()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['code']['status'] == 'pass' and s['code']['agent'] == 'codex' and s['code']['model'] == 'gpt-6-astra' and s['code']['account'] == 'acc-ask', s['code']
assert meta.startswith('agent-codex\tgpt-6-astra\t'), meta
PY
git worktree remove --force "$T/wt-other2" >/dev/null 2>&1 || true
ok "ask=yes pick holds stage with pick & question; other chain unaffected; agent-answer launches -> READY" "$([[ $askr_det_rc -eq 0 && $askr_wait_rc -eq 4 && "$askr_wait_out" == *"codex-astra"* && $askr_pre_launched -eq 0 && $other2_rc -eq 0 && $askr_done_rc -eq 0 && $askr_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 20. Auto route: Fix round 2 picks coder one tier above round 1 (chain.max_fix_rounds = 2)
# ==============================================================================
reset_repo
printf '[chain]\nmax_fix_rounds = 2\ndiverge_growth_pct = 1000\n' > .agent-kit.toml
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" AFIX2 --brief "$T/brief-s.md" >"$T/afix2.out" 2>"$T/afix2.err"
afix2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/AFIX2.pipeline.json" "$T/coder-meta.AFIX2.1" "$T/coder-meta.AFIX2.3" <<'PY' && afix2_ok=1 || afix2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta1 = open(sys.argv[2]).read().strip()
meta3 = open(sys.argv[3]).read().strip()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY (2 fix rounds)', p
assert p['fix_rounds'] == 2, p
assert meta1.startswith('agent-codex\tgpt-6.1-terra\t'), meta1
assert meta3.startswith('agent-codex\tgpt-6.1-sol\t'), meta3
assert s['code']['model'] == 'gpt-6.1-sol' and s['code']['account'] == 'acc-sol', s['code']
PY
ok "Auto route fix round 2 escalates coder one tier above round 1 (terra -> sol)" "$([[ $afix2_rc -eq 0 && $afix2_ok -eq 1 ]] && echo 1 || echo 0)"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
