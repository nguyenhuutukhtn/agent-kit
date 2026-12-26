#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline core: passing chain, acceptance gate, check reuse, --rerun
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 1. Passing fake-agent chain: pipeline.json shows code, verify, review, check pass; READY; S-size skips test
# ==============================================================================
reset_repo
cat > "$T/brief-s.md" <<'MD'
# S1 — Small task
Size: S · Owns: `app.txt`

## Output
- Add greeting output
- Pass verification check

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Add greeting output — implemented in app.txt:1\n- Pass verification check — verified by true exit 0\n'
"$SOURCE/bin/agent-chain" S1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy S1 --model gemini-4-hydrogen-high prompt >"$T/s1.out" 2>"$T/s1.err"
rc=$?
python3 - "$AGENT_RUNS_DIR/chains/S1.pipeline.json" <<'PY' && p1_ok=1 || p1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
assert p['id'] == 'S1', p
assert p['state'] == 'READY', p
assert p['fix_rounds'] == 0, p
assert isinstance(p['tree'], str) and len(p['tree']) == 64, p
stages = {s['name']: s for s in p['stages']}
assert [s['name'] for s in p['stages']] == ['code', 'verify', 'test', 'review', 'join', 'check', 'pr']
for name in ('code', 'verify', 'review', 'join', 'check'):
    assert stages[name]['status'] == 'pass', (name, stages[name])
    assert stages[name]['started'] and stages[name]['ended'], (name, stages[name])
    assert stages[name]['attempt'] >= 1, (name, stages[name])
assert stages['test']['status'] == 'skipped', stages['test']
assert stages['code']['agent'] == 'agy' and stages['code']['model'] == 'gemini-4-hydrogen-high', stages['code']
assert stages['review']['agent'] == 'deepseek', stages['review']
for s in p['stages']:
    for key in ('name', 'status', 'agent', 'model', 'account', 'started', 'ended', 'attempt', 'edge', 'question'):
        assert key in s, (s, key)
PY
ok "S-size passing chain: code, verify, review, check pass; test skipped; READY" "$([[ $rc -eq 0 && $p1_ok -eq 1 && ! -f "$T/test-count.S1" ]] && echo 1 || echo 0)"

# ==============================================================================
# 2. Acceptance gate: missing mapping for an Output bullet -> NEEDS-PM
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — implemented in app.txt:1\n'
"$SOURCE/bin/agent-chain" S2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy S2 prompt >"$T/s2.out" 2>"$T/s2.err"
rc=$?
p2_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"])' "$AGENT_RUNS_DIR/chains/S2.pipeline.json")
p2_code=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; print(s["code"]["status"], s["code"]["edge"])' "$AGENT_RUNS_DIR/chains/S2.pipeline.json")
ok "acceptance gate rejects missing Output bullet mapping -> NEEDS-PM" "$([[ $rc -eq 6 && $p2_state == NEEDS-PM:* && $p2_code == "fail acceptance-gate" ]] && echo 1 || echo 0)"

reset_repo
export FAKE_CODER_REPORT='- Add greeting output\n- Pass verification check — TODO\n'
"$SOURCE/bin/agent-chain" S2b --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy S2b prompt >"$T/s2b.out" 2>"$T/s2b.err"
rc=$?
ok "acceptance gate rejects placeholder / missing evidence -> NEEDS-PM" "$([[ $rc -eq 6 ]] && echo 1 || echo 0)"

# ==============================================================================
# 3. Check stage reuse on unchanged tree; reruns on changed tree
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" CHK1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy CHK1 prompt >"$T/chk1.out" 2>&1
rc1=$?
c1=$(cat "$T/task-check-count.CHK1")
e1=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["check"]["edge"])' "$AGENT_RUNS_DIR/chains/CHK1.pipeline.json")

"$SOURCE/bin/agent-chain" CHK1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy CHK1 prompt >"$T/chk2.out" 2>&1
rc2=$?
c2=$(cat "$T/task-check-count.CHK1")
e2=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["check"]["edge"])' "$AGENT_RUNS_DIR/chains/CHK1.pipeline.json")

printf 'changed\n' >> app.txt
"$SOURCE/bin/agent-chain" CHK1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy CHK1 prompt >"$T/chk3.out" 2>&1
rc3=$?
c3=$(cat "$T/task-check-count.CHK1")
e3=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["check"]["edge"])' "$AGENT_RUNS_DIR/chains/CHK1.pipeline.json")
ok "check runs once on unchanged tree (check-reuse) and reruns on changed tree" "$([[ $rc1 -eq 0 && $rc2 -eq 0 && $rc3 -eq 0 && $c1 -eq 1 && $c2 -eq 1 && $e2 == check-reuse && $c3 -eq 2 && $e3 == pass ]] && echo 1 || echo 0)"

# ==============================================================================
# 4. --rerun --from review: matching tree skips Verify; changed tree reruns Verify then review
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" RR1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy RR1 prompt >"$T/rr1.out" 2>&1
"$SOURCE/bin/agent-chain" --rerun RR1 --from review >"$T/rr2.out" 2>"$T/rr2.err"
rc_same=$?
rr_coder_cnt=$(cat "$T/coder-count.RR1")
rr_rev_cnt=$(cat "$T/review-count.RR1")
rr_verify_attempt=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["verify"]["attempt"])' "$AGENT_RUNS_DIR/chains/RR1.pipeline.json")
ok "--rerun --from review with matching tree skips code/verify and succeeds" "$([[ $rc_same -eq 0 && $rr_coder_cnt -eq 1 && $rr_rev_cnt -eq 2 && $rr_verify_attempt -eq 1 ]] && echo 1 || echo 0)"

printf 'diverged\n' >> app.txt
"$SOURCE/bin/agent-chain" --rerun RR1 --from review >"$T/rr3.out" 2>"$T/rr3.err"
rc_diff=$?
rr3_ok=0
python3 - "$AGENT_RUNS_DIR/chains/RR1.pipeline.json" "$T/coder-count.RR1" "$T/review-count.RR1" <<'PY' && rr3_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['verify']['status'] == 'pass' and s['verify']['attempt'] == 2, s['verify']
assert s['review']['status'] == 'pass' and s['review']['attempt'] == 3, s['review']
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 3
PY
ok "--rerun --from review with changed tree reruns Verify then review without coder" "$([[ $rc_diff -eq 0 && $rr3_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
cat > "$T/brief-verify-fail.md" <<'MD'
# RVF — Verify fails after hand fix
Size: S · Owns: `app.txt`

## Output
- Add greeting output

## Verify
```sh
test -f okfile
```
MD
touch okfile
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\nOutside Owns: okfile\n'
"$SOURCE/bin/agent-chain" RVF --brief "$T/brief-verify-fail.md" --reviewer deepseek -- agent-agy RVF prompt >"$T/rvf1.out" 2>&1
rvf_rc=$?
rm -f okfile
printf 'hand-fix\n' >> app.txt
"$SOURCE/bin/agent-chain" --rerun RVF --from review >"$T/rvf2.out" 2>&1
rvf_rerun_rc=$?
rvf_ok=0
python3 - "$AGENT_RUNS_DIR/chains/RVF.pipeline.json" "$T/coder-count.RVF" "$T/review-count.RVF" <<'PY' && rvf_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'].startswith('NEEDS-PM: verify failed:'), p['state']
assert s['verify']['status'] == 'fail' and s['verify']['attempt'] == 2, s['verify']
assert s['review']['status'] == 'pending', s['review']
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 1
PY
rm -f okfile
ok "changed tree + failing Verify stops before review" "$([[ $rvf_rc -eq 0 && $rvf_rerun_rc -eq 6 && $rvf_ok -eq 1 ]] && echo 1 || echo 0)"


# Prompt scope: rendered code and fix prompts carry the scope rule and the resolved report path
ps_ok=1
printf '{"id":"PS1","brief":"b","base":"main"}' > "$T/ps-ctx.json"
for f in code fix; do
  python3 "$SOURCE/lib/pipeline.py" render-prompt "$f" "$SOURCE" "$T/ps-$f.prompt" "$T/ps-ctx.json" || ps_ok=0
  grep -q 'docs/reports/PS1.md' "$T/ps-$f.prompt" || ps_ok=0
done
grep -q 'Do the Output items only' "$T/ps-code.prompt" || ps_ok=0
grep -q 'Gaps' "$T/ps-code.prompt" || ps_ok=0
grep -q 'Change only what a finding names' "$T/ps-fix.prompt" || ps_ok=0
ok "code and fix prompts contain scope rule and report path" "$ps_ok"

printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
