#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline quality levels, opt-in, second repo and tester prompt
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# Q6. Levels: BLOCK triggers a fix round; SHOULD/NOTE alone never count as FIX and land per level
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=BLOCK
export FAKE_QUALITY_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" Q6 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q6 prompt >"$T/q6.out" 2>"$T/q6.err"
q6_rc=$?
q6_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q6.pipeline.json" "$T" <<'PYQ6' && q6_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
assert p['state'] == 'READY (1 fix round)', p
assert p['fix_rounds'] == 1, p
assert int(open(sys.argv[2] + '/route-count.Q6').read()) == 1
assert int(open(sys.argv[2] + '/quality-count.Q6').read()) == 2
PYQ6
ok "quality BLOCK triggers a fix round (coder and quality rerun)" "$([[ $q6_rc -eq 0 && $q6_ok -eq 1 ]] && echo 1 || echo 0)"

# Q6b. Findings from round 1 are not shown after a clean fix round
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=BLOCK
export FAKE_QUALITY_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" Q6B --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q6B prompt >"$T/q6b.out" 2>"$T/q6b.err"
q6b_rc=$?
q6b_sum=$(cat build/logs/Q6B.chain.md 2>/dev/null || true)
ok "QUALITY_FINDINGS is emptied each review cycle (no stale findings after a fix round)" "$([[ $q6b_rc -eq 0 && "$q6b_sum" == *"READY"* && "$q6b_sum" != *"Quality findings:"* ]] && echo 1 || echo 0)"
unset FAKE_QUALITY_VERDICT FAKE_QUALITY_VERDICT_2

q_low_threshold_repo
export FAKE_QUALITY_VERDICT=SHOULD
"$SOURCE/bin/agent-chain" Q7 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q7 prompt >"$T/q7.out" 2>"$T/q7.err"
q7_rc=$?
q7_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q7.pipeline.json" "$T" <<'PYQ7' && q7_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert p['fix_rounds'] == 0, p
assert int(open(sys.argv[2] + '/coder-count.Q7').read()) == 1
assert s['quality']['status'] == 'pass', s['quality']
PYQ7
q7_sum=$(cat build/logs/Q7.chain.md 2>/dev/null || true)
pr_body=$(bash -c 'lib=$1; shift; source "$lib/task-common.sh"; pr_short_body "$@"' _ "$SOURCE/lib" "$T/brief-s.md" docs/tasks/Q7.md Q7 "$T/repo" main repo "$T/repo/build/logs/Q7.out" "$T/repo/build/logs/Q7.chain.md" none)
ok "SHOULD/NOTE alone pass (no FIX), SHOULD lands in PR body, NOTE only in report" "$([[ $q7_rc -eq 0 && $q7_ok -eq 1 && "$q7_sum" == *"app.txt:1 — SHOULD: dedupe helper"* && "$q7_sum" == *"app.txt:2 — NOTE: report note only"* && "$pr_body" == *"**Quality (SHOULD):**"* && "$pr_body" == *"app.txt:1 — SHOULD: dedupe helper"* && "$pr_body" != *"report note only"* ]] && echo 1 || echo 0)"
unset FAKE_QUALITY_VERDICT FAKE_QUALITY_VERDICT_2

# Q8. Opt-in disabled repo runs neither tier and keeps the original stage list/output
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
printf 'v1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\n' > app.txt
cat > huge.txt <<'TXT'
same
same
same
same
same
same
same
same
same
TXT
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" Q8 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q8 prompt >"$T/q8.out" 2>"$T/q8.err"
q8_rc=$?
q8_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q8.pipeline.json" <<'PYQ8' && q8_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
assert p['state'] == 'READY', p
assert [x['name'] for x in p['stages']] == ['code', 'verify', 'test', 'review', 'join', 'check', 'pr'], p['stages']
assert 'quality_enabled' not in p and 'diff_lines' not in p, p
PYQ8
q8_sum=$(cat build/logs/Q8.chain.md 2>/dev/null || true)
ok "repo without quality.enabled runs neither tier and keeps unchanged chain output" "$([[ $q8_rc -eq 0 && $q8_ok -eq 1 && "$q8_sum" != *"Quality findings"* && "$q8_sum" != *"quality:"* && ! -f "$T/quality-count.Q8" ]] && echo 1 || echo 0)"

# Q9. Second repo (different language) uses its own thresholds, excluded paths and checklist
OTHER="$T/other-repo"
mkdir -p "$OTHER/src" "$OTHER/excluded" "$OTHER/docs"
(
    cd "$OTHER" || exit 1
    git init -q
    git config user.email test@example.com
    git config user.name test
    cat > .agent-kit.toml <<'TOML'
[repo]
base_branch = "main"

[quality]
enabled = true
diff_lines = 1
max_file_lines = 4
max_function_lines = 100
duplicate_lines = 10
literal_count = 1
exclude_paths = ["excluded/*", "build/*", "docs/reports/*", ".agent-kit.toml"]
checklist = "docs/custom-checklist.md"
TOML
    cat > docs/custom-checklist.md <<'MD'
# Custom python checklist
PYTHON-REPO-CHECKLIST-MARKER: no eval.
MD
    printf 'base = 1\n' > app.py
    git add -A && git commit -qm base
    git branch -M main
    git remote add origin "$OTHER"
    git update-ref refs/remotes/origin/main HEAD
    mkdir -p build/logs
)
cat > "$T/qother-brief.md" <<'MD'
# QOTHER — python repo
Size: S · Owns: `app.py`, `excluded/huge.py`
## Output
- Add greeting output
## Verify
```sh
true
```
MD
(
    cd "$OTHER" || exit 1
    printf 'base = "py-literal-repeat"\nother = "py-literal-repeat"\nvalue = 1\n' > app.py
    printf 'a = 1\na = 1\na = 1\na = 1\na = 1\na = 1\na = 1\na = 1\na = 1\na = 1\n' > excluded/huge.py
    export FAKE_CODER_REPORT='- Add greeting output — app.py:1\n'
    export FAKE_QUALITY_VERDICT=PASS
    "$SOURCE/bin/agent-chain" QOTHER --brief "$T/qother-brief.md" --reviewer deepseek -- agent-agy QOTHER prompt >"$T/qother.out" 2>"$T/qother.err"
)
q9_rc=$?
q9_ok=0
python3 - "$AGENT_RUNS_DIR/chains/QOTHER.pipeline.json" "$OTHER" "$T" <<'PYQ9' && q9_ok=1 || true
import json, os, sys
p = json.load(open(sys.argv[1]))
other = sys.argv[2]
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['quality']['status'] == 'pass' and s['quality']['diff_lines'] == 4, (s['quality'], p)
assert int(open(os.path.join(sys.argv[3], 'quality-count.QOTHER')).read()) == 1
prompt = open(os.path.join(other, 'build/logs/QOTHER.quality.prompt'), encoding='utf-8').read()
assert 'PYTHON-REPO-CHECKLIST-MARKER' in prompt and 'Code quality checklist' not in prompt, prompt[:300]
report = open(os.path.join(other, 'build/logs/QOTHER.chain.md'), encoding='utf-8').read()
assert 'app.py:1 — SHOULD: literal' in report, report
assert 'excluded/huge.py' not in report, report
PYQ9
ok "second repo of another language uses its own thresholds, excluded paths and checklist" "$([[ $q9_rc -eq 0 && $q9_ok -eq 1 ]] && echo 1 || echo 0)"

# Q10. Tester prompt asks for a regression test for a consumer outside Owns on M/L/risky
reset_repo
export FAKE_TEST_VERDICT=PASS
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" Q10 --brief "$T/brief-nt-m.md" --reviewer deepseek -- agent-agy Q10 prompt >"$T/q10.out" 2>"$T/q10.err"
q10_rc=$?
q10_prompt=$(cat "$T/test-prompt.Q10.1" 2>/dev/null || true)
ok "tester prompt asks for a consumer regression test outside Owns on M/L/risky tasks" "$([[ $q10_rc -eq 0 && "$q10_prompt" == *"regression test"* && "$q10_prompt" == *"outside the brief's Owns"* ]] && echo 1 || echo 0)"
unset FAKE_TEST_VERDICT


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
