#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline M-size overlap, tester FAIL and reviewer disagreement
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 7. M-size passing chain: test and review overlap in time, join, check, READY;
#    concurrent reader loop sees valid JSON on every read; tester gets Acceptance only (never diff)
# ==============================================================================
reset_repo
cat > "$T/brief-m.md" <<'MD'
# M1 — Medium feature
Size: M · Owns: `app.txt`

## Acceptance
- Endpoint returns 200 with JSON payload

## Output
- Implement JSON endpoint in app.txt

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_SLEEP=0.8
export FAKE_REVIEW_SLEEP=0.8

# Start concurrent JSON reader loop while chain executes.
python3 - "$AGENT_RUNS_DIR/chains/M1.pipeline.json" "$T/reader.stop" "$T/reader.res" <<'PYREAD' &
import json, os, sys, time
path, stop_file, res_file = sys.argv[1:4]
reads = 0
errors = []
deadline = time.monotonic() + 180
while not os.path.exists(stop_file) and time.monotonic() < deadline:
    try:
        with open(path, encoding='utf-8') as f:
            data = json.load(f)
        if not isinstance(data, dict) or 'stages' not in data:
            errors.append('bad schema')
        reads += 1
    except FileNotFoundError:
        pass
    except Exception as exc:
        errors.append(str(exc))
    time.sleep(0.002)
with open(res_file, 'w') as f:
    json.dump({'reads': reads, 'errors': errors}, f)
PYREAD
rpid=$!

"$SOURCE/bin/agent-chain" M1 --brief "$T/brief-m.md" --reviewer deepseek --tester codex:terra -- agent-agy M1 prompt >"$T/m1.out" 2>"$T/m1.err"
m1_rc=$?
touch "$T/reader.stop"
wait_pid "$rpid" 180

python3 - "$AGENT_RUNS_DIR/chains/M1.pipeline.json" "$T/test-prompt.M1.1" "$T/test-runner.M1.1" "$T/reader.res" <<'PY' && m1_ok=1 || m1_ok=0
import datetime, json, sys
p = json.load(open(sys.argv[1]))
tprompt = open(sys.argv[2]).read()
trunner = open(sys.argv[3]).read().strip()
reader = json.load(open(sys.argv[4]))
assert p['state'] == 'READY', p
s = {x['name']: x for x in p['stages']}
for name in ('code', 'verify', 'test', 'review', 'join', 'check'):
    assert s[name]['status'] == 'pass', (name, s[name])
ts = lambda v: datetime.datetime.fromisoformat(v)
# test and review overlap in time: both started before either ended!
assert ts(s['test']['started']) < ts(s['review']['ended']), (s['test'], s['review'])
assert ts(s['review']['started']) < ts(s['test']['ended']), (s['test'], s['review'])
assert ts(s['join']['started']) >= ts(s['test']['ended']), (s['join'], s['test'])
assert ts(s['join']['started']) >= ts(s['review']['ended']), (s['join'], s['review'])
# Tester got Acceptance, never diff, and used --tester codex:terra
assert 'Endpoint returns 200 with JSON payload' in tprompt, tprompt
assert 'review.diff' not in tprompt and 'git diff' not in tprompt.lower().replace('never inspect git diff', ''), tprompt
assert trunner == 'agent-codex\tgpt-6.1-terra', trunner
assert reader['reads'] >= 20 and not reader['errors'], reader
PY
ok "M-size chain: test||review overlap, Acceptance-only tester, join->check->READY, concurrent reader valid JSON" "$([[ $m1_rc -eq 0 && $m1_ok -eq 1 ]] && echo 1 || echo 0)"

# Risk: high on S-size brief also runs test
reset_repo
cat > "$T/brief-rh.md" <<'MD'
# RH1 — High risk S task
Size: S · Risk: high · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" RH1 --brief "$T/brief-rh.md" --reviewer deepseek -- agent-agy RH1 prompt >"$T/rh1.out" 2>&1
rh_rc=$?
rh_test=$(python3 -c 'import json,sys; s={x["name"]:x["status"] for x in json.load(open(sys.argv[1]))["stages"]}; print(s["test"])' "$AGENT_RUNS_DIR/chains/RH1.pipeline.json")
ok "Risk: high brief runs test stage even on Size: S" "$([[ $rh_rc -eq 0 && $rh_test == pass ]] && echo 1 || echo 0)"

# ==============================================================================
# 8. Tester FAIL -> coder receives result file -> fixed -> test and review rerun -> READY; fix_rounds = 1
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=PASS
export FAKE_CODER_TOUCH_ON_RESUME=app.txt
"$SOURCE/bin/agent-chain" TF1 --brief "$T/brief-m.md" --reviewer deepseek -- agent-agy TF1 prompt >"$T/tf1.out" 2>"$T/tf1.err"
tf_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/TF1.pipeline.json" "$T/coder-prompt.TF1.2" "$T/test-count.TF1" "$T/review-count.TF1" <<'PY' && tf_ok=1 || tf_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
prompt2 = open(sys.argv[2]).read()
tcnt = int(open(sys.argv[3]).read().strip())
rcnt = int(open(sys.argv[4]).read().strip())
assert p['state'] == 'READY (1 fix round)', p
assert p['fix_rounds'] == 1, p
assert 'build/logs/TF1-test.out' in prompt2, prompt2
assert tcnt == 2 and rcnt == 2, (tcnt, rcnt)
s = {x['name']: x['status'] for x in p['stages']}
assert all(s[k] == 'pass' for k in ('code', 'verify', 'test', 'review', 'join', 'check')), s
PY
ok "Tester FAIL -> coder gets result file -> fixed -> test & review rerun -> READY (fix_rounds=1)" "$([[ $tf_rc -eq 0 && $tf_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 9. Tester and reviewer disagree -> FAIL wins, join waits for both before deciding
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
# Subcase A: reviewer finishes fast with PASS; tester takes 0.8s and FAILS (with second tester FAIL -> NEEDS-PM so join decision is visible).
export FAKE_REVIEW_SLEEP=0.05
export FAKE_TEST_SLEEP=0.7
export FAKE_REVIEW_VERDICT=PASS
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=FAIL
"$SOURCE/bin/agent-chain" DIS1 --brief "$T/brief-m.md" --reviewer deepseek -- agent-agy DIS1 prompt >"$T/dis1.out" 2>&1
dis1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/DIS1.pipeline.json" <<'PY' && dis1_ok=1 || dis1_ok=0
import datetime, json, sys
p = json.load(open(sys.argv[1]))
assert p['state'] == 'NEEDS-PM: tester FAIL after one fix round', p
assert p['fix_rounds'] == 1, p
s = {x['name']: x for x in p['stages']}
ts = lambda v: datetime.datetime.fromisoformat(v)
assert s['review']['status'] == 'pass' and s['test']['status'] == 'fail', s
assert s['join']['status'] == 'fail', s['join']
assert ts(s['join']['started']) >= ts(s['test']['ended']), (s['join'], s['test'])
assert ts(s['join']['started']) >= ts(s['review']['ended']), (s['join'], s['review'])
PY
ok "Tester FAIL vs Reviewer PASS: FAIL wins and join waits for both" "$([[ $dis1_rc -eq 6 && $dis1_ok -eq 1 ]] && echo 1 || echo 0)"
# --replace-reviewer from 'NEEDS-PM: tester FAIL after one fix round'
unset FAKE_TEST_SLEEP FAKE_REVIEW_SLEEP
export FAKE_TEST_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" --replace-reviewer DIS1 --reviewer deepseek >"$T/dis1-swap.out" 2>&1
dis1_swap_rc=$?
dis1_swap_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/DIS1.pipeline.json")
ok "--replace-reviewer succeeds from 'NEEDS-PM: tester FAIL after one fix round'" "$([[ $dis1_swap_rc -eq 0 && "$dis1_swap_state" == "READY (1 fix round)" ]] && echo 1 || echo 0)"

# Subcase B: tester finishes fast with PASS; reviewer takes 0.7s and returns DESIGN (FAIL).
reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_SLEEP=0.05
export FAKE_REVIEW_SLEEP=0.7
export FAKE_TEST_VERDICT=PASS
export FAKE_REVIEW_VERDICT=DESIGN
"$SOURCE/bin/agent-chain" DIS2 --brief "$T/brief-m.md" --reviewer deepseek -- agent-agy DIS2 prompt >"$T/dis2.out" 2>&1
dis2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/DIS2.pipeline.json" <<'PY' && dis2_ok=1 || dis2_ok=0
import datetime, json, sys
p = json.load(open(sys.argv[1]))
assert p['state'] == 'NEEDS-PM: design finding', p
s = {x['name']: x for x in p['stages']}
ts = lambda v: datetime.datetime.fromisoformat(v)
assert s['test']['status'] == 'pass' and s['review']['status'] == 'fail', s
assert ts(s['join']['started']) >= ts(s['test']['ended']), (s['join'], s['test'])
assert ts(s['join']['started']) >= ts(s['review']['ended']), (s['join'], s['review'])
PY
ok "Tester PASS vs Reviewer DESIGN: FAIL wins and join waits for both" "$([[ $dis2_rc -eq 6 && $dis2_ok -eq 1 ]] && echo 1 || echo 0)"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
