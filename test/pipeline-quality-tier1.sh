#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline quality tier 1 findings, thresholds and levels
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# Quality gate: tier 1, tier 2 threshold and stage, levels, opt-in, second repo
# ==============================================================================
quality_cfg() { # $1 = extra quality lines
    {
        printf '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nexclude_paths = [".agent-kit.toml", "build/*", "docs/reports/*", "excluded/*"]\n'
        printf '%s\n' "$1"
    } > .agent-kit.toml
}

# Q1. Tier 1 BLOCK: changed file over max_file_lines -> path:line finding, check fails
reset_repo
quality_cfg 'diff_lines = 100
max_file_lines = 5
max_function_lines = 100
duplicate_lines = 100
literal_count = 100'
mkdir -p src
printf 'one\ntwo\nthree\nfour\nfive\nsix\n' > src/long.ts
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" Q1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q1 prompt >"$T/q1.out" 2>"$T/q1.err"
q1_rc=$?
q1_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q1.pipeline.json" <<'PYQ1' && q1_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert [x['name'] for x in p['stages']] == ['code', 'verify', 'test', 'review', 'quality', 'join', 'check', 'pr'], p['stages']
assert p['state'] == 'NEEDS-PM: FIX after one fix round', p
assert p['fix_rounds'] == 1 and s['code']['edge'] == 'fix-round-1', p
assert s['join']['status'] == 'fail' and s['join']['edge'] == 'quality-block', s['join']
assert s['check']['status'] == 'pending', s['check']
assert s['quality']['status'] == 'skipped' and s['quality']['edge'] == 'diff-below-threshold', s['quality']
assert isinstance(p.get('diff_lines'), int) and s['quality'].get('diff_lines') == p['diff_lines'], p
PYQ1
q1_sum=$(cat build/logs/Q1.chain.md 2>/dev/null || true)
ok "tier 1 BLOCK finding has path:line and level and takes the same fix round as tier 2" "$([[ $q1_rc -eq 6 && $q1_ok -eq 1 && "$q1_sum" == *"src/long.ts:6 — BLOCK:"* ]] && echo 1 || echo 0)"

# Q2. Tier 1 SHOULD: repeated new literal reported without failing check
reset_repo
quality_cfg 'diff_lines = 100
max_file_lines = 100
max_function_lines = 100
duplicate_lines = 100
literal_count = 2'
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
printf 'v1\nx = "repeat-me"\ny = "repeat-me"\nz = "repeat-me"\n' > app.txt
"$SOURCE/bin/agent-chain" Q2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q2 prompt >"$T/q2.out" 2>"$T/q2.err"
q2_rc=$?
q2_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q2.pipeline.json" <<'PYQ2' && q2_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['check']['status'] == 'pass', s['check']
PYQ2
q2_sum=$(cat build/logs/Q2.chain.md 2>/dev/null || true)
ok "tier 1 SHOULD literal finding reported by level without failing check" "$([[ $q2_rc -eq 0 && $q2_ok -eq 1 && "$q2_sum" == *"app.txt:"*" — SHOULD: literal"* && "$q2_sum" != *" — BLOCK: literal"* ]] && echo 1 || echo 0)"

# Q3. Diff below threshold: quality stage skipped with edge and changed-line count recorded
reset_repo
quality_cfg 'diff_lines = 1000
max_file_lines = 1000
max_function_lines = 1000
duplicate_lines = 1000
literal_count = 1000'
printf 'v1\nline2\nline3\n' > app.txt
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
exp_lines=$(python3 "$SOURCE/lib/quality.py" diff-lines "$T/repo" "$T/repo")
"$SOURCE/bin/agent-chain" Q3 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q3 prompt >"$T/q3.out" 2>"$T/q3.err"
q3_rc=$?
q3_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q3.pipeline.json" "$exp_lines" "$T" <<'PYQ3' && q3_ok=1 || true
import json, os, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['quality']['status'] == 'skipped' and s['quality']['edge'] == 'diff-below-threshold', s['quality']
assert s['quality'].get('diff_lines') == int(sys.argv[2]) and p.get('diff_lines') == int(sys.argv[2]), (s['quality'], p)
assert not os.path.exists(os.path.join(sys.argv[3], 'quality-count.Q3')), 'quality reviewer must not run'
PYQ3
q3_sum=$(cat build/logs/Q3.chain.md 2>/dev/null || true)
ok "diff below threshold skips quality with edge diff-below-threshold and records changed lines" "$([[ $q3_rc -eq 0 && $q3_ok -eq 1 && "$q3_sum" == *"quality: skipped (diff-below-threshold, $exp_lines changed lines)"* ]] && echo 1 || echo 0)"

# Q4. Diff above threshold runs quality: fresh review route, different family, checklist and Impact prompt
q_low_threshold_repo() { # fresh repo, quality gate on at 1 changed line, coder report and a 3-line app.txt
reset_repo
quality_cfg 'diff_lines = 1
max_file_lines = 1000
max_function_lines = 1000
duplicate_lines = 1000
literal_count = 1000'
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
printf 'v1\nline2\nline3\n' > app.txt
}
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=PASS
"$SOURCE/bin/agent-chain" Q4 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q4 prompt >"$T/q4.out" 2>"$T/q4.err"
q4_rc=$?
q4_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q4.pipeline.json" "$T" <<'PYQ4' && q4_ok=1 || true
import json, os, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['quality']['status'] == 'pass' and s['quality']['edge'] == 'verdict-pass', s['quality']
assert s['quality'].get('diff_lines') == p.get('diff_lines') and p['diff_lines'] > 1, p
assert int(open(os.path.join(sys.argv[2], 'quality-count.Q4')).read()) == 1
assert s['quality']['agent'] == 'deepseek' and s['quality']['agent'] != s['code']['agent'], (s['quality'], s['code'])
calls = open(os.path.join(sys.argv[2], 'calls')).read().splitlines()
pick_lines = [line for line in calls if line.startswith('agent-route\tpick') and '--role\treview' in line]
assert any('--not-family\tgemini' in line for line in pick_lines), pick_lines
prompt = open('build/logs/Q4.quality.prompt', encoding='utf-8').read()
assert 'Duplicated code or logic' in prompt and 'Impact:' in prompt, prompt[:400]
assert 'AGENTS.md' in prompt
PYQ4
q4_sum=$(cat build/logs/Q4.chain.md 2>/dev/null || true)
ok "diff above threshold runs quality after review with different-family route and checklist/Impact prompt" "$([[ $q4_rc -eq 0 && $q4_ok -eq 1 ]] && echo 1 || echo 0)"

# Q5. Stages: quality forces the stage on even below threshold
reset_repo
quality_cfg 'diff_lines = 1000
max_file_lines = 1000
max_function_lines = 1000
duplicate_lines = 1000
literal_count = 1000'
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
printf 'v1\nline2\n' > app.txt
cat > "$T/brief-qstage.md" <<'MD'
# QSTAGE — forced quality stage
Size: S · Stages: code, review, quality · Owns: `app.txt`
## Output
- Add greeting output
## Verify
```sh
true
```
MD
export FAKE_QUALITY_VERDICT=PASS
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n'
"$SOURCE/bin/agent-chain" Q5 --brief "$T/brief-qstage.md" --reviewer deepseek -- agent-agy Q5 prompt >"$T/q5.out" 2>"$T/q5.err"
q5_rc=$?
q5_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q5.pipeline.json" <<'PYQ5' && q5_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['quality']['status'] == 'pass', s['quality']
PYQ5
ok "Stages: quality forces quality on below threshold" "$([[ $q5_rc -eq 0 && $q5_ok -eq 1 && -f "$T/quality-count.Q5" ]] && echo 1 || echo 0)"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
