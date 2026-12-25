#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline Stages and --no-tester test policy
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 17. Stages header: M task with Stages: code, review skips test (not-in-stages); S with test runs test
# ==============================================================================
reset_repo
cat > "$T/brief-stages-m.md" <<'MD'
# STGM — M task skipping test
Size: M · Stages: code, review · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" STGM --brief "$T/brief-stages-m.md" --reviewer deepseek -- agent-agy STGM prompt >"$T/stgm.out" 2>&1
stgm_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/STGM.pipeline.json" <<'PY' && stgm_ok=1 || stgm_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['status'] == 'skipped' and s['test']['edge'] == 'not-in-stages', s['test']
assert s['review']['status'] == 'pass', s['review']
assert s['check']['status'] == 'skipped' and s['check']['edge'] == 'not-in-stages', s['check']
PY
ok "Stages: code, review on M task skips test (status=skipped, edge=not-in-stages)" "$([[ $stgm_rc -eq 0 && $stgm_ok -eq 1 && ! -f "$T/test-count.STGM" ]] && echo 1 || echo 0)"

reset_repo
cat > "$T/brief-stages-s.md" <<'MD'
# STGS — S task explicitly running test
Size: S · Stages: code, test, review, check, pr · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" STGS --brief "$T/brief-stages-s.md" --reviewer deepseek -- agent-agy STGS prompt >"$T/stgs.out" 2>&1
stgs_rc=$?
stgs_test=$(python3 -c 'import json,sys; s={x["name"]:x["status"] for x in json.load(open(sys.argv[1]))["stages"]}; print(s["test"])' "$AGENT_RUNS_DIR/chains/STGS.pipeline.json")
ok "Stages: code, test, review, check, pr on S task honors test" "$([[ $stgs_rc -eq 0 && $stgs_test == pass && -f "$T/test-count.STGS" ]] && echo 1 || echo 0)"

# ==============================================================================
# 17b. --no-tester flag and Stages header: skip test on M/risky, summary shows skipped;
#      header + flag match; defaults still run test for M/L/Risk high and skip for S
# ==============================================================================
reset_repo
cat > "$T/brief-nt-m.md" <<'MD'
# NTM — M task with --no-tester
Size: M · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" NTM --no-tester --brief "$T/brief-nt-m.md" --reviewer deepseek -- agent-agy NTM prompt >"$T/ntm.out" 2>"$T/ntm.err"
ntm_rc=$?
ntm_ok=0
python3 - "$AGENT_RUNS_DIR/chains/NTM.pipeline.json" <<'PY' && ntm_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x["name"]: x for x in p["stages"]}
assert p["state"] == "READY", p
assert s["test"]["status"] == "skipped" and s["test"]["edge"] == "no-tester", s["test"]
assert s["review"]["status"] == "pass" and s["join"]["status"] == "pass", s
PY
ntm_sum=$(cat build/logs/NTM.chain.md 2>/dev/null || true)
ok "--no-tester on M skips test (status=skipped, summary shows skipped not failed)" "$([[ $ntm_rc -eq 0 && $ntm_ok -eq 1 && ! -f "$T/test-count.NTM" && "$ntm_sum" == *"test: skipped (no-tester)"* && "$ntm_sum" != *"Test verdict: FAIL"* ]] && echo 1 || echo 0)"

reset_repo
cat > "$T/brief-nt-rh.md" <<'MD'
# NTRH — high-risk task with --no-tester
Size: S · Risk: high · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" NTRH --no-tester --brief "$T/brief-nt-rh.md" --reviewer deepseek -- agent-agy NTRH prompt >"$T/ntrh.out" 2>"$T/ntrh.err"
ntrh_rc=$?
ntrh_test=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["test"]["status"], s["test"]["edge"])' "$AGENT_RUNS_DIR/chains/NTRH.pipeline.json" 2>/dev/null || true)
ntrh_sum=$(cat build/logs/NTRH.chain.md 2>/dev/null || true)
ok "--no-tester on Risk: high skips test (status=skipped, summary shows skipped)" "$([[ $ntrh_rc -eq 0 && "$ntrh_test" == "skipped no-tester" && ! -f "$T/test-count.NTRH" && "$ntrh_sum" == *"test: skipped (no-tester)"* ]] && echo 1 || echo 0)"

reset_repo
cat > "$T/brief-nt-hdr.md" <<'MD'
# NTH — M task with Stages lacking test
Size: M · Stages: code, review · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" NTH --brief "$T/brief-nt-hdr.md" --reviewer deepseek -- agent-agy NTH prompt >"$T/nth.out" 2>"$T/nth.err"
nth_rc=$?
nth_test=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; print(s["test"]["status"], s["test"]["edge"])' "$AGENT_RUNS_DIR/chains/NTH.pipeline.json" 2>/dev/null || true)
nth_sum=$(cat build/logs/NTH.chain.md 2>/dev/null || true)
ok "Stages header lacking test on M skips test (status=skipped, summary shows skipped)" "$([[ $nth_rc -eq 0 && "$nth_test" == "skipped not-in-stages" && ! -f "$T/test-count.NTH" && "$nth_sum" == *"test: skipped (not-in-stages)"* ]] && echo 1 || echo 0)"

reset_repo
"$SOURCE/bin/agent-chain" NTB --no-tester --brief "$T/brief-nt-hdr.md" --reviewer deepseek -- agent-agy NTB prompt >"$T/ntb.out" 2>"$T/ntb.err"
ntb_rc=$?
ntb_test=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["test"]["status"], s["test"]["edge"])' "$AGENT_RUNS_DIR/chains/NTB.pipeline.json" 2>/dev/null || true)
ntb_sum=$(cat build/logs/NTB.chain.md 2>/dev/null || true)
ok "--no-tester with Stages header lacking test matches header-only result" "$([[ $ntb_rc -eq 0 && "$ntb_test" == "$nth_test" && "$ntb_sum" == *"test: skipped (not-in-stages)"* && ! -f "$T/test-count.NTB" ]] && echo 1 || echo 0)"

python3 - "$SOURCE/lib" <<'PY' && default_plan_ok=1 || default_plan_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
m = "Size: M · Owns: `app.txt`\n"
l = "Size: L · Owns: `app.txt`\n"
s = "Size: S · Owns: `app.txt`\n"
rh = "Size: S · Risk: high · Owns: `app.txt`\n"
assert pipeline.stage_plan(m)["run_test"] is True
assert pipeline.stage_plan(l)["run_test"] is True
assert pipeline.stage_plan(rh)["run_test"] is True
assert pipeline.stage_plan(s)["run_test"] is False
assert pipeline.stage_plan(s)["test_skip_edge"] == "size-S"
assert pipeline.stage_plan(m, no_tester=True)["run_test"] is False
assert pipeline.stage_plan(m, no_tester=True)["test_skip_edge"] == "no-tester"
assert pipeline.stage_plan(rh, no_tester=True)["run_test"] is False
assert pipeline.stage_plan("Size: M · Stages: code, review · Owns: `app.txt`\n")["run_test"] is False
PY
ok "default test policy unchanged; --no-tester and Stages override M/L/Risk high" "$default_plan_ok"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
