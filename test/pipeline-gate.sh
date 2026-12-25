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
# 33. Acceptance gate contract: IDs, skipped numbers, subsections, tables, and docs/chain.md rule
# ==============================================================================
python3 - "$SOURCE/lib" "$SOURCE/docs/chain.md" <<'PY' && acc_contract_ok=1 || acc_contract_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

# Real merged-task Output shape (AK-opencode-go-auth) with reworded bullets
brief_real = """# AK-opencode-go-auth
## Output
- Any role with `opencode-go/<id>`: scratch `data/opencode/auth.json` (mode 600) contains only the `opencode-go` entry.
- Missing `~/.local/share/opencode/auth.json` or no `opencode-go` entry: exits 2 with login hint.
- Free `opencode/*` and `deploy` runs: no auth file is created in scratch.
- The scratch dir is deleted on exit; the key never appears in logs, argv, prompt or report.
- `docs/config.md` states that `opencode-go` runs receive the plan key in scratch, for every role.
"""
report_reworded = """## Output
- Paid plan models copy just the single provider secret into temp auth with 0600 perms — bin/agent-opencode:42
- Absent credential file aborts with status 2 and login hint — bin/agent-opencode:55
- Unpaid and deploy invocations skip writing any credential file — test/opencode.sh:70
- Temp folder cleanup wipes secrets on exit and keeps them out of logs — test/opencode.sh:85
- Config guide documents scratch credential forwarding across roles — docs/config.md:19

## Verify
- bash test/opencode.sh: PASS
"""
passed, missing = pipeline.check_acceptance_gate(brief_real, report_reworded)
assert passed and not missing, (passed, missing)

# Missing 5th item refused even with auxiliary Files Changed bullets
report_missing_5 = "\n".join(report_reworded.splitlines()[:5]) + "\n\n## Files Changed\n- bin/agent-opencode\n- docs/config.md\n"
passed, missing = pipeline.check_acceptance_gate(brief_real, report_missing_5)
assert not passed and len(missing) == 1 and "bullet 5" in missing[0] and "docs/config.md" in missing[0], (passed, missing)
refusal = pipeline.format_acceptance_refusal(missing)
assert "\n" not in refusal and "Rule:" in refusal and "by ID/number or in order" in refusal, refusal

# Explicit brief IDs matched out of order; missing explicit ID refused
brief_ids = "# T\n## Output\n- [AC-1] First deliverable\n- [AC-2] Second deliverable\n"
passed, missing = pipeline.check_acceptance_gate(brief_ids, "- [AC-2] Reworded two — b.py:2\n- [AC-1] Reworded one — a.py:1\n")
assert passed and not missing, (passed, missing)
passed, missing = pipeline.check_acceptance_gate(brief_ids, "- [AC-1] Reworded one — a.py:1\n- [AC-99] Wrong ID — b.py:2\n")
assert not passed and any("bullet 2" in m and "AC-2" in m for m in missing), (passed, missing)

# Skipped number (1., 3.) refused naming bullet 2
brief_3 = "# T\n## Output\n- First item\n- Second item\n- Third item\n"
passed, missing = pipeline.check_acceptance_gate(brief_3, "1. Alpha — a.py:1\n3. Gamma — c.py:3\n")
assert not passed and len(missing) == 1 and "bullet 2" in missing[0], (passed, missing)

# Restarted subsection numbering matches by order; missing last item refused
brief_sub = "# T\n## Output\n### Part A\n- A1\n- A2\n### Part B\n- B1\n- B2\n"
report_sub = "## Output\n### Part A\n1. Reworded a1 — a.py:1\n2. Reworded a2 — a.py:2\n### Part B\n1. Reworded b1 — b.py:1\n2. Reworded b2 — b.py:2\n"
passed, missing = pipeline.check_acceptance_gate(brief_sub, report_sub)
assert passed and not missing, (passed, missing)
passed, missing = pipeline.check_acceptance_gate(brief_sub, report_sub.replace("2. Reworded b2 — b.py:2\n", ""))
assert not passed and len(missing) == 1 and "bullet 4" in missing[0], (passed, missing)

# Markdown table with Status column: Done passes, Not done refused
tbl_ok = "| # | Summary | Status | Evidence |\n|---|---|---|---|\n| 1 | Alpha | Done | a.py:1 |\n| 2 | Beta | Done | b.py:2 |\n"
tbl_nd = tbl_ok.replace("| 2 | Beta | Done |", "| 2 | Beta | Not done |")
brief_2 = "# T\n## Output\n- First\n- Second\n"
assert pipeline.check_acceptance_gate(brief_2, tbl_ok) == (True, [])
passed, missing = pipeline.check_acceptance_gate(brief_2, tbl_nd)
assert not passed and any("bullet 2" in m and "not done" in m for m in missing), (passed, missing)

# Description mentioning "not done" or backtick-quoted examples with concrete evidence passes (no false positive)
brief_desc = "# T\n## Output\n- Refuse item marked not done\n"
assert pipeline.check_acceptance_gate(brief_desc, "- Missing or marked not done item is refused (`Status: not done`, `bullet N (not done)`) — lib/pipeline.py:10\n") == (True, [])
# Backtick-wrapped not-done evidence alone is still refused
passed, missing = pipeline.check_acceptance_gate(brief_desc, "- Refuse item marked not done — `not done`\n")
assert not passed and any("bullet 1" in m and "not done" in m for m in missing), (passed, missing)

# Explicit status markers (status:, leading/trailing tag, standalone status) are refused
for bad_line in (
    "- Second — not implemented yet\n",
    "- Second — partially implemented\n",
    "- Second — b.py:2 (not done)\n",
    "- [WIP] Second — b.py:2\n",
    "- TODO: add test in test/pipeline.sh\n",
):
    passed, missing = pipeline.check_acceptance_gate(brief_2, "- First — a.py:1\n" + bad_line)
    assert not passed and any("bullet 2" in m and "not done" in m for m in missing), (bad_line, passed, missing)

# Bare words like verified/tested/passed do not count as evidence; file path, line ref, or code span required
for bare_line in (
    "- Second — verified\n",
    "- Second — tested\n",
    "- Second — passed\n",
    "- Second verified\n",
    "- Second tested\n",
    "- Second passed\n",
    "- Second (verified)\n",
    "- Second — `verified`\n",
):
    passed, missing = pipeline.check_acceptance_gate(brief_2, "- First — a.py:1\n" + bare_line)
    assert not passed and any("bullet 2" in m and "missing evidence" in m for m in missing), (bare_line, passed, missing)

for good_line in (
    "- Second — docs/chain.md\n",
    "- Second — line 42\n",
    "- Second — `check_acceptance_gate`\n",
):
    assert pipeline.check_acceptance_gate(brief_2, "- First — a.py:1\n" + good_line) == (True, []), good_line

# Output -> Evidence heading, plural line range, and trailing period after parenthetical pass
rep_variants = "## Output -> Evidence (2/2)\n- Alpha documented in docs/a.md lines 10-14\n- Beta covered (`b.py:2`).\n\n## Summary\n- Extra note\n"
assert pipeline.check_acceptance_gate(brief_2, rep_variants) == (True, [])

# docs/chain.md states the one-line mapping rule (including concrete evidence requirement)
doc_lines = open(sys.argv[2], encoding="utf-8").read().splitlines()
rule_lines = [ln for ln in doc_lines if "by ID/number or in order" in ln and "not done" in ln]
assert len(rule_lines) == 1, rule_lines
assert "file path" in rule_lines[0] and "line reference" in rule_lines[0] and "code span" in rule_lines[0], rule_lines[0]
PY
ok "acceptance gate contract: merged brief rewording, IDs, skipped numbers, subsections, tables, docs/chain.md rule" "$acc_contract_ok"

# ==============================================================================
# 34. Acceptance gate: ordinary prose with todo/wip/tbd passes; unchecked box or explicit status: not done refused
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && prose_not_done_ok=1 || prose_not_done_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n- First\n- Second\n"
for good_line in (
    "- Removed the todo list in lib/x.py:3\n",
    "- Todo list removed in lib/x.py:3\n",
    "- Cleaned up wip branch helper in lib/x.py:3\n",
    "- Second — todo list removed in lib/x.py:3\n",
    "- Second — wip branch merged in lib/x.py:3\n",
    "- Handled tbd and wip markers in lib/x.py:3, todo.\n",
    "- Documented [wip] and (todo) tags in lib/x.py:3\n",
):
    assert pipeline.check_acceptance_gate(brief, "- First — a.py:1\n" + good_line) == (True, []), good_line

tbl_prose = "| # | Summary | Evidence |\n|---|---|---|\n| 1 | Alpha | a.py:1 |\n| 2 | Todo list removed | lib/x.py:3 |\n"
assert pipeline.check_acceptance_gate(brief, tbl_prose) == (True, [])

for bad_line in (
    "- [ ] Removed the todo list in lib/x.py:3\n",
    "- Second — lib/x.py:3 (status: not done)\n",
    "- Second — lib/x.py:3; status: not done\n",
    "- Second — lib/x.py:3\n  Status: not done\n",
    "- Second — lib/x.py:3 (**Status:** not done)\n",
    "- Second — lib/x.py:3\n  - [ ] follow-up\n",
):
    passed, missing = pipeline.check_acceptance_gate(brief, "- First — a.py:1\n" + bad_line)
    assert not passed and any("bullet 2" in m and "not done" in m for m in missing), (bad_line, passed, missing)
PY
ok "acceptance gate allows todo/wip in ordinary prose while refusing unchecked box or explicit status: not done" "$prose_not_done_ok"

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
python3 - "$SOURCE/lib" <<'PY' && gate_path_ok=1 || gate_path_ok=0
import os, sys
sys.path.insert(0, sys.argv[1])
import pipeline
root = os.getcwd()
brief = "## Output\n- Deliverable one\n\nReport: `docs/custom/REP.md`\n"
os.makedirs('docs/custom', exist_ok=True)
open('docs/custom/REP.md', 'w').write('- Deliverable one — app.txt:1\n')
files = pipeline.acceptance_report_files(brief, root, 'REP')
labels = [x[0] for x in files]
assert 'build/logs/REP.out' in labels and 'docs/custom/REP.md' in labels, labels
PY
ok "acceptance gate report path named by the brief is read" "$gate_path_ok"

# ==============================================================================
# 35b. Acceptance gate: Output mapping markdown table, Output-section scoping, arrow prose, formats
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && gate_table_ok=1 || gate_table_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n" + "".join(f"- Deliverable {i}\n" for i in range(1, 9))
table = "## Output mapping\n| Output | Evidence |\n|---|---|\n" + "".join(
    f"| Reworded item {i} | test/gate.sh:{i} |\n" for i in range(1, 9)
)
assert pipeline.check_acceptance_gate(brief, table) == (True, []), pipeline.check_acceptance_gate(brief, table)
# A stray bullet after the table is not a mapping row.
assert pipeline.check_acceptance_gate(brief, table + "\n- Note outside rows\n") == (True, [])

bad_table = table.replace("test/gate.sh:5", "named test without path")
passed, missing = pipeline.check_acceptance_gate(brief, bad_table)
assert not passed and len(missing) == 1 and "bullet 5" in missing[0] and "row 5" in missing[0], missing
assert "missing evidence" in missing[0], missing
refusal = pipeline.format_acceptance_refusal(missing)
assert "numbered list" in refusal and "N. <item>" in refusal and "2-column table" in refusal, refusal
assert "| Output | Evidence |" in refusal and "\n" not in refusal, refusal
PY
ok "acceptance gate table: 8-row Output table passes; missing-path row fails naming item and formats" "$gate_table_ok"

python3 - "$SOURCE/lib" <<'PY' && gate_scope_ok=1 || gate_scope_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n" + "".join(f"- Output {i}\n" for i in range(1, 9))
mapping = "".join(f"{i}. Reworded {i} — test/a.sh:{i}\n" for i in range(1, 9))
later = "".join(f"{i}. Acceptance {i} — test/b.sh:{i}\n" for i in range(1, 4))
report = "## Output mapping\n" + mapping + "\n## Acceptance mapping\n" + later
assert pipeline.check_acceptance_gate(brief, report) == (True, []), pipeline.check_acceptance_gate(brief, report)
# A different-headed later section still stops the Output mapping scope.
report_nested = "# Output mapping\n" + mapping + "\n### Acceptance mapping\n" + later
assert pipeline.check_acceptance_gate(brief, report_nested) == (True, []), pipeline.check_acceptance_gate(brief, report_nested)
# Real gap still fails and names accepted formats.
passed, missing = pipeline.check_acceptance_gate(brief, report.replace("8. Reworded 8 — test/a.sh:8\n", ""))
assert not passed and any("bullet 8" in m for m in missing), missing
refusal = pipeline.format_acceptance_refusal(missing)
assert "N. <item>" in refusal and "| Output | Evidence |" in refusal, refusal
PY
ok "acceptance gate sections: later numbered Acceptance mapping ignored; gaps name formats" "$gate_scope_ok"

python3 - "$SOURCE/lib" <<'PY' && gate_arrow_ok=1 || gate_arrow_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n- First\n- Second\n"
for line in (
    "- First — test/a.sh:1\n- Second — test/b.sh:1 -> checked\n",
    "- First — test/a.sh:1\n- Second: test/b.sh:1 -> checked\n",
    "- First — test/a.sh:1\n- Second -> test/b.sh:1 -> checked\n",
    "- First — test/a.sh:1\n- Second — test/b.sh:1 — checked\n",
    "1. First — test/a.sh:1\n2. Second — `check_acceptance_gate`\n",
):
    assert pipeline.check_acceptance_gate(brief, line) == (True, []), line
PY
ok "acceptance gate separators: arrow or dash inside evidence prose does not change parsing" "$gate_arrow_ok"

python3 - "$SOURCE/lib" <<'PY' && gate_formats_ok=1 || gate_formats_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n- First\n- Second\n"
cases = (
    ("- First — test/a.sh:1\n", "Second"),
    ("- First — test/a.sh:1\n- Second — not done\n", "not done"),
    ("- First — test/a.sh:1\n- Second — named test only\n", "missing evidence"),
)
for report, needle in cases:
    passed, missing = pipeline.check_acceptance_gate(brief, report)
    assert not passed and missing and needle in " ".join(missing), (report, missing)
    refusal = pipeline.format_acceptance_refusal(missing)
    assert "Rule:" in refusal and "N. <item>" in refusal and "| Output | Evidence |" in refusal, refusal
PY
ok "acceptance gate failures name numbered-list and 2-column table formats" "$gate_formats_ok"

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

printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
