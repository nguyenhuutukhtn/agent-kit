#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline acceptance gate reports, tables and reruns
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 30. Acceptance gate: reworded report matched by order and by ID/number -> READY
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='## Output\n- Printed hello banner — app.txt:1\n- Verified suite succeeds — true exit 0\n\n## Files Changed\n- app.txt\n'
"$SOURCE/bin/agent-chain" REWORD1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy REWORD1 prompt >"$T/reword1.out" 2>"$T/reword1.err"
rw1_rc=$?
rw1_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/REWORD1.pipeline.json")

reset_repo
export FAKE_CODER_REPORT='2. Verified suite succeeds — true exit 0\n1. Printed hello banner — app.txt:1\n'
"$SOURCE/bin/agent-chain" REWORD2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy REWORD2 prompt >"$T/reword2.out" 2>"$T/reword2.err"
rw2_rc=$?
rw2_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/REWORD2.pipeline.json")
ok "acceptance gate accepts reworded report matched by order and by ID/number -> READY" "$([[ $rw1_rc -eq 0 && $rw1_state == READY && $rw2_rc -eq 0 && $rw2_state == READY ]] && echo 1 || echo 0)"

# ==============================================================================
# 31. Acceptance gate: missing Output item refused, naming missing item and one-line rule
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='## Output\n- Printed hello banner — app.txt:1\n\n## Files Changed\n- app.txt\n- extra.txt\n'
"$SOURCE/bin/agent-chain" MISS1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy MISS1 prompt >"$T/miss1.out" 2>"$T/miss1.err"
miss1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/MISS1.pipeline.json" "build/logs/MISS1.chain.log" <<'PY' && miss1_ok=1 || miss1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
log_text = open(sys.argv[2]).read()
state = p["state"]
stages = {s["name"]: s for s in p["stages"]}
assert state.startswith("NEEDS-PM: acceptance gate:"), state
assert stages["code"]["status"] == "fail" and stages["code"]["edge"] == "acceptance-gate", stages["code"]
assert "bullet 2" in state and "Pass verification check" in state, state
assert "bullet 1" not in state, state
assert "Rule:" in state and "by ID/number or in order" in state and "not done" in state, state
assert "\n" not in state, state
assert "bullet 2" in log_text and "by ID/number or in order" in log_text, log_text
PY
ok "acceptance gate refuses missing Output item, naming missing item and one-line mapping rule" "$([[ $miss1_rc -eq 6 && $miss1_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 32. Acceptance gate: item marked not done (text or unchecked box) refused naming item & rule
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Printed hello banner — app.txt:1\n- Verified suite succeeds — not done\n'
"$SOURCE/bin/agent-chain" ND1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy ND1 prompt >"$T/nd1.out" 2>"$T/nd1.err"
nd1_rc=$?
nd1_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/ND1.pipeline.json")

reset_repo
export FAKE_CODER_REPORT='- [x] Printed hello banner — app.txt:1\n- [ ] Verified suite succeeds — true exit 0\n'
"$SOURCE/bin/agent-chain" ND2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy ND2 prompt >"$T/nd2.out" 2>"$T/nd2.err"
nd2_rc=$?
nd2_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/ND2.pipeline.json")

python3 - "$nd1_state" "$nd2_state" <<'PY' && nd_ok=1 || nd_ok=0
import sys
for st in sys.argv[1:]:
    assert st.startswith("NEEDS-PM: acceptance gate:"), st
    assert "bullet 2" in st and "Pass verification check" in st, st
    assert "not done" in st and "by ID/number or in order" in st, st
PY
ok "acceptance gate refuses item marked not done or unchecked checkbox, naming item and rule" "$([[ $nd1_rc -eq 6 && $nd2_rc -eq 6 && $nd_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 35. Acceptance gate reads .out plus the report file; --from gate and --from verify recover
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n'
mkdir -p docs/reports
printf -- '- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n' > docs/reports/GATE1.md
"$SOURCE/bin/agent-chain" GATE1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy GATE1 prompt >"$T/gate1.out" 2>"$T/gate1.err"
gate1_rc=$?
gate1_ok=0
python3 - "$AGENT_RUNS_DIR/chains/GATE1.pipeline.json" "$T/coder-count.GATE1" "$T/review-count.GATE1" <<'PY' && gate1_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['verify']['status'] == 'pass' and s['review']['status'] == 'pass', s
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 1
PY
ok "acceptance gate reads the report file when .out has no mapping" "$([[ $gate1_rc -eq 0 && $gate1_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n' FAKE_CODER_NO_REPORT_FILE=1
"$SOURCE/bin/agent-chain" GATE2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy GATE2 prompt >"$T/gate2.out" 2>"$T/gate2.err"
gate2_rc=$?
gate2_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/GATE2.pipeline.json")
mkdir -p docs/reports
printf -- '- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n' > docs/reports/GATE2.md
"$SOURCE/bin/agent-chain" --rerun GATE2 --from gate >"$T/gate2b.out" 2>&1
gate2_rerun_rc=$?
gate2_ok=0
python3 - "$AGENT_RUNS_DIR/chains/GATE2.pipeline.json" "$T/coder-count.GATE2" "$T/review-count.GATE2" "$gate2_state" <<'PY' && gate2_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert sys.argv[4].startswith('NEEDS-PM: acceptance gate:'), sys.argv[4]
assert 'build/logs/GATE2.out' in sys.argv[4] and 'docs/reports/GATE2.md' in sys.argv[4], sys.argv[4]
assert s['code']['status'] == 'pass' and s['code']['edge'] == 'gate-rerun', s['code']
assert s['verify']['status'] == 'pass' and s['review']['status'] == 'pass', s
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 1
PY
ok "acceptance gate failure names files read; --from gate reruns gate, Verify and review without coder" "$([[ $gate2_rc -eq 6 && $gate2_rerun_rc -eq 0 && $gate2_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n'
"$SOURCE/bin/agent-chain" GATE3 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy GATE3 prompt >"$T/gate3.out" 2>"$T/gate3.err"
gate3_rc=$?
"$SOURCE/bin/agent-chain" --rerun GATE3 --from verify >"$T/gate3b.out" 2>&1
gate3_bad_rc=$?
gate3_bad_verify=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["verify"]["status"], s["verify"]["attempt"])' "$AGENT_RUNS_DIR/chains/GATE3.pipeline.json")
mkdir -p docs/reports
printf -- '- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n' > docs/reports/GATE3.md
"$SOURCE/bin/agent-chain" --rerun GATE3 --from verify >"$T/gate3c.out" 2>&1
gate3_rc2=$?
gate3_ok=0
python3 - "$AGENT_RUNS_DIR/chains/GATE3.pipeline.json" "$T/coder-count.GATE3" "$T/review-count.GATE3" "$gate3_bad_verify" <<'PY' && gate3_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert sys.argv[4] == 'pending 0', sys.argv[4]
assert s['verify']['status'] == 'pass' and s['review']['status'] == 'pass', s
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 1
PY
ok "--from verify after gate failure reruns the gate first" "$([[ $gate3_rc -eq 6 && $gate3_bad_rc -eq 6 && $gate3_rc2 -eq 0 && $gate3_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
export FAKE_CODER_REPORT='## Investigation (Output 1)\nLooked at `lib/quota.py` and `docs/config.md`.\n\n## Output to evidence\n| Output | Evidence |\n|---|---|\n| 1. Add greeting output | `app.txt:1` |\n| 2. Pass verification check | `app.txt:2` |\n'
"$SOURCE/bin/agent-chain" OUTHEAD --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy OUTHEAD prompt >"$T/outhead.out" 2>"$T/outhead.err"
outhead_rc=$?
outhead_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/OUTHEAD.pipeline.json")
ok "acceptance gate skips an earlier Output-named heading without a table and uses the later mapping table" "$([[ $outhead_rc -eq 0 && $outhead_state == READY ]] && echo 1 || echo 0)"

reset_repo
# ==============================================================================
# 35b. Acceptance gate: Output mapping markdown table, Output-section scoping, arrow prose, formats
# ==============================================================================
python3 - "$SOURCE/skill/pm-core/templates/report.md" <<'PY' && gate_template_ok=1 || gate_template_ok=0
import sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
matches = [ln for ln in lines if "N. <item>" in ln and "| Output | Evidence |" in ln]
assert len(matches) == 1, matches
assert "numbered list" in matches[0] and "2-column table" in matches[0], matches[0]
PY
ok "report template shows accepted Output mapping formats on one line" "$gate_template_ok"



# Report clobber: the gate needs docs/reports/<ID>.md; a report followed by a later turn still passes; two result events in one log are both kept.
reset_repo
mkdir -p build/logs docs/reports
printf -- '- Printed hello banner — app.txt:1\n- Verified suite succeeds — true exit 0\n' > docs/reports/CLOB1.md
printf 'done, tests pass\n' > build/logs/CLOB1.out
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-s.md" "$PWD" CLOB1 >"$T/clob1.out" 2>&1; clob1_rc=$?
ok "acceptance gate keeps the coder report after a short later turn" "$([[ $clob1_rc -eq 0 ]] && echo 1 || echo 0)"
printf -- '- Printed hello banner — app.txt:1\n- Verified suite succeeds — true exit 0\n' > build/logs/CLOB2.out
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-s.md" "$PWD" CLOB2 >"$T/clob2.out" 2>&1; clob2_rc=$?
ok "acceptance gate names the missing report path even when .out has a mapping" "$([[ $clob2_rc -ne 0 ]] && grep -q 'Report file missing: docs/reports/CLOB2.md\.' "$T/clob2.out" && echo 1 || echo 0)"
# Brief-named report path: the gate passes on it and the missing error names it.
mkdir -p docs/custom
{ cat "$T/brief-s.md"; printf '\nReport: docs/custom/CLOB3.md\n'; } > "$T/brief-named.md"
printf 'done\n' > build/logs/CLOB3.out
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-named.md" "$PWD" CLOB3 >"$T/clob3.out" 2>&1; clob3_rc=$?
ok "acceptance gate names the brief report path when missing" "$([[ $clob3_rc -ne 0 ]] && grep -q 'docs/custom/CLOB3.md' "$T/clob3.out" && echo 1 || echo 0)"
printf -- '- Printed hello banner — app.txt:1\n- Verified suite succeeds — true exit 0\n' > docs/custom/CLOB3.md
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-named.md" "$PWD" CLOB3 >"$T/clob3.out" 2>&1; clob3_rc=$?
ok "acceptance gate passes on a brief-named report path" "$([[ $clob3_rc -eq 0 ]] && echo 1 || echo 0)"

# A brief without Output items passes with no report file.
printf '# Task\n\n## Acceptance\n- works\n' > "$T/brief-noout.md"
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-noout.md" "$PWD" CLOB4 >"$T/clob4.out" 2>&1; clob4_rc=$?
ok "acceptance gate passes a brief without Output with no report file" "$([[ $clob4_rc -eq 0 ]] && echo 1 || echo 0)"

# Fresh coding runs start a fresh .out; the gate reads the latest run section, while a resume still appends.
reset_repo
mkdir -p build/logs docs/reports
cat > "$T/brief-fresh.md" <<'MD'
# FRESH — output freshness
Size: S · Owns: `app.txt`

## Output
- One
- Two
- Three
- Four
- Five

## Verify
```sh
true
```
MD
printf '%s\n' '- Incomplete report — app.txt:1' > docs/reports/FRESH.md
old3='1. One — app.txt:1\n2. Two — app.txt:2\n3. Three — app.txt:3\n'
new5='1. One — app.txt:1\n2. Two — app.txt:2\n3. Three — app.txt:3\n4. Four — app.txt:4\n5. Five — app.txt:5\n'
"$SOURCE/bin/agent-run" FRESH --role coding -- sh -c "printf '%b' '$old3' > build/logs/FRESH.out" >/dev/null
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-fresh.md" "$PWD" FRESH >"$T/fresh1.out" 2>&1; fresh1_rc=$?
ok "first coding run with a 3-item mapping fails a 5-item brief" "$([[ $fresh1_rc -ne 0 ]] && grep -q 'FRESH.out' "$T/fresh1.out" && echo 1 || echo 0)"
"$SOURCE/bin/agent-run" FRESH --role coding -- sh -c "printf '%b' '$new5' > build/logs/FRESH.out" >/dev/null
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-fresh.md" "$PWD" FRESH >"$T/fresh2.out" 2>&1; fresh2_rc=$?
ok "second coding run rotates the 3-item .out and gates as 5 items" "$([[ $fresh2_rc -eq 0 && $(cat build/logs/FRESH.out.1) == $'1. One — app.txt:1\n2. Two — app.txt:2\n3. Three — app.txt:3' ]] && echo 1 || echo 0)"
"$SOURCE/bin/agent-run" FRESH --append --role coding -- sh -c "printf '\n--- resumed turn ---\n- resumed note\n' >> build/logs/FRESH.out" >/dev/null
ok "resumed coding run still appends to .out and keeps .out.1" "$([[ $(grep -c -- '--- resumed turn ---' build/logs/FRESH.out) == 1 && $(grep -c '5. Five' build/logs/FRESH.out) == 1 && $(grep -c '3. Three' build/logs/FRESH.out.1) == 1 && ! -e build/logs/FRESH.out.2 ]] && echo 1 || echo 0)"
# Gate sees only the latest section of an accumulated .out (marker from either writer).
printf '%s\n' '- Incomplete report — app.txt:1' > docs/reports/ACCUM.md
printf '%b\n--- resumed turn ---\n%b' "$old3" "$new5" > build/logs/ACCUM.out
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-fresh.md" "$PWD" ACCUM >"$T/accum.out" 2>&1; accum_rc=$?
ok "gate reads only the latest section of an accumulated .out" "$([[ $accum_rc -eq 0 ]] && echo 1 || echo 0)"

printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
