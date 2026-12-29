#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on flow, providers (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'chain routes precise findings once | chain fix minutes default for agy coder'; then
reset_case; makebrief '"$T/check" tracked'; REVIEW_VERDICT=FIX FIX_PATH=tracked; export REVIEW_VERDICT FIX_PATH; run_chain; name='chain routes precise findings once'; check test "$code" -eq 0; check count_is agent-notify 1; check count_is agent-route 1; printf '%s\n' 'a:1 — fix one' 'b:2 — fix two' > "$T/expected"; check cmp -s "$T/expected" "$T/routed"; check test "$(cat "$T/check-count")" -eq 2; check contains "$T/routed" "a:1 — fix one"; check contains "$T/routed" "b:2 — fix two"; check contains build/logs/task.chain.md "READY (1 fix round)"
name='chain fix minutes default for agy coder'; check grep -q $'^agent-route\ttask\t.*\t--minutes\t20$' "$T/calls"
fi
if case_wanted 'chain routes bulleted backticked findings'; then
reset_case; makebrief '"$T/check" tracked'; REVIEW_VERDICT=BULLETS FIX_PATH=tracked; export REVIEW_VERDICT FIX_PATH; run_chain; name='chain routes bulleted backticked findings'; check test "$code" -eq 0; check count_is agent-notify 1; check count_is agent-route 1; printf '%s\n' 'src/x.tsx:25 — fix it' 'src/y.ts:3 — fix too' > "$T/expected"; check cmp -s "$T/expected" "$T/routed"; check test "$(cat "$T/check-count")" -eq 2; check contains "$T/routed" "src/x.tsx:25 — fix it"; check contains "$T/routed" "src/y.ts:3 — fix too"; check contains build/logs/task.chain.md "READY (1 fix round)"
fi
if case_wanted 'chain fix minutes 60 for deepseek coder'; then
reset_case; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:gpt-x -- agent-deepseek task prompt >/dev/null 2>&1; code=$?; name='chain fix minutes 60 for deepseek coder'; check grep -q $'^agent-route\ttask\t.*\t--minutes\t60$' "$T/calls"
fi
if case_wanted 'chain design finding needs pm'; then
reset_case; REVIEW_VERDICT=DESIGN; export REVIEW_VERDICT; run_chain; name='chain design finding needs pm'; check test "$code" -eq 6; check count_is agent-route 0; check contains build/logs/task.chain.md 'NEEDS-PM: design finding'; check contains build/logs/task.chain.md 'DESIGN: decide'
fi
if case_wanted 'chain bulleted design finding needs pm'; then
reset_case; REVIEW_VERDICT=BULLET_DESIGN; export REVIEW_VERDICT; run_chain; name='chain bulleted design finding needs pm'; check test "$code" -eq 6; check count_is agent-route 0; check contains build/logs/task.chain.md 'NEEDS-PM: design finding'; check contains build/logs/task.chain.md '- DESIGN: decide'
fi
if case_wanted 'chain missing verdict needs pm'; then
reset_case; REVIEW_VERDICT=none; export REVIEW_VERDICT; run_chain; name='chain missing verdict needs pm'; check count_is agent-deepseek 2; check resume_ok agent-deepseek; check count_is agent-route 0; check test "$code" -eq 6
fi
if case_wanted 'chain reviewer resume yields verdict'; then
reset_case; REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain reviewer resume yields verdict'; check test "$code" -eq 0; check count_is agent-deepseek 2; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'chain stale review session not resumed'; then
# Issue #114: the review log still holds the previous chain run's session, and a start-failing
# reviewer must not resume it. The retry runs the reviewer fresh (no --resume), and its verdict wins.
reset_case; stale_review_log; REVIEW_START_FAIL=once; export REVIEW_START_FAIL; run_chain
name='chain stale review session not resumed'; check test "$code" -eq 0; check count_is agent-deepseek 2; check not_contains "$T/calls" '--resume'; check contains build/logs/task.chain.md 'Reviewer start failed; retrying fresh'; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'chain reviewer start fails twice needs pm'; then
reset_case; stale_review_log; REVIEW_START_FAIL=always; export REVIEW_START_FAIL; run_chain
name='chain reviewer start fails twice needs pm'; check test "$code" -eq 6; check count_is agent-deepseek 2; check not_contains "$T/calls" '--resume'; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (reviewer start failed)'
unset REVIEW_START_FAIL
fi
if case_wanted 'chain reviewer no session without marker not retried'; then
# A reviewer that ran without recording a session and without a start-failure marker produced no
# verdict; that is not a start failure, so it is not retried.
reset_case; stale_review_log; REVIEW_NO_SESSION=1; export REVIEW_NO_SESSION; run_chain
name='chain reviewer no session without marker not retried'; check test "$code" -eq 6; check count_is agent-deepseek 1; check not_contains build/logs/task.chain.md 'retrying fresh'; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict'
fi
if case_wanted 'chain-providers reviewer flags'; then
reset_case; provider_env
run_chain
name='chain-providers reviewer flags'; check contains build/logs/task.chain.md '--providers default\,gateway'
fi
if case_wanted 'chain-providers resume passes providers | chain-providers down after resume fresh retry PASS | chain-providers down after resume fresh retry none'; then
reset_case; provider_env; REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain
name='chain-providers resume passes providers'; check test "$code" -eq 0; check resume_ok agent-deepseek providers; check contains "$T/calls" '--providers'; check contains build/logs/task.chain.md 'State: READY'
for retry_verdict in PASS none; do
    reset_case; provider_env; rm -f "$AGENT_KIT_CACHE/provider-health.json"
    REVIEW_VERDICT=none RESUME_VERDICT=none DOWN_ON_RESUME=1 FRESH_RETRY_VERDICT=$retry_verdict
    export REVIEW_VERDICT RESUME_VERDICT DOWN_ON_RESUME FRESH_RETRY_VERDICT
    run_chain
    name="chain-providers down after resume fresh retry $retry_verdict"; check count_is agent-deepseek 3; check contains build/logs/task.chain.log 'Reviewer provider default down after resume; retrying fresh'
    if [[ $retry_verdict == PASS ]]; then check test "$code" -eq 0; check contains build/logs/task.chain.md 'State: READY'
    else check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (provider down)'; fi
done
unset DOWN_ON_RESUME FRESH_RETRY_VERDICT
rm -f "$AGENT_KIT_CACHE/provider-health.json"
fi
if case_wanted 'chain skips tester for Tester none header | chain runs tester when Stages names test despite Tester none'; then
reset_case; { printf '# t\nSize: M · Tester: none\n\n'; cat brief.md; } > brief.s; mv brief.s brief.md; run_chain
name='chain skips tester for Tester none header'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'test: skipped (Tester: none)'; check not_contains build/logs/task.chain.md 'Test verdict'; check not_contains "$T/calls" 'task-test'
reset_case; { printf '# t\nSize: M · Risk: high · Tester: none · Stages: code, test, review, check, pr\n\n'; cat brief.md; } > brief.s; mv brief.s brief.md; run_chain
name='chain runs tester when Stages names test despite Tester none'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'Test verdict: PASS'; check not_contains build/logs/task.chain.md 'test: skipped'
fi
if case_wanted 'held question ticks slowly with one python each'; then
reset_case; makebrief 'true'
real_python3=$(command -v python3)
cat > "$T/bin/python3" <<SH
#!/usr/bin/env bash
if [[ \${1:-} == */pipeline.py && \${2:-} == question-state ]]; then printf 'tick\n' >> "$T/qtick"; else printf 'other\n' >> "$T/qtick"; fi
exec "$real_python3" "\$@"
SH
chmod +x "$T/bin/python3"
cat > "$T/ask-hook" <<'HOOK'
#!/usr/bin/env bash
if [[ ! -e "$T/asked-once" ]]; then
    : > "$T/asked-once"
    "$SOURCE/bin/agent-ask" task --no-wait "Which storage backend?" >/dev/null
fi
HOOK
export CODER_HOOK="$T/ask-hook"
AGENT_KIT_PYTHON="$T/bin/python3" "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/held.out" 2>&1 &
hpid=$!
wait_for 60 chain_phase_is held
: > "$T/qtick"
sleep 5
ticks=$(grep -c '^tick$' "$T/qtick" || true)
starts=$(wc -l < "$T/qtick" | tr -d ' ')
"$SOURCE/bin/agent-answer" task "Use sqlite" >/dev/null 2>&1
wait "$hpid"; held_rc=$?
rm -f "$T/bin/python3"
unset CODER_HOOK
name='held question: ticks at most every 2s, one python start per tick'
check test "$held_rc" -eq 0; check test "$ticks" -ge 1; check test "$ticks" -le 4; check test "$starts" -eq "$ticks"; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'chain timings table records stage wall time | chain timings rerun appends rows'; then
reset_case; { printf '# t\nSize: M\n'; cat brief.md; } > brief.m; mv brief.m brief.md
run_chain
name='chain timings table records stage wall time'
python3 - "$AGENT_RUNS_DIR/chains/task.json" build/logs/task.chain.md "$T/timings-before.json" <<'PYTIMINGS' && timings_ok=1 || timings_ok=0
import datetime, json, re, sys
rec = json.load(open(sys.argv[1]))
md = open(sys.argv[2]).read()
assert isinstance(rec.get('timings'), list) and rec['timings'], rec
assert '## Timings' in md
section = md.split('## Timings', 1)[1]
table = []
for line in section.splitlines():
    if not line.startswith('| '):
        continue
    cols = [c.strip() for c in line.strip('|').split('|')]
    if cols[0] == 'stage' or set(cols[0]) <= set('-: '):
        continue
    assert len(cols) == 5, cols
    table.append((cols[0], datetime.datetime.fromisoformat(cols[1]), datetime.datetime.fromisoformat(cols[2]), float(cols[3]), cols[4]))
assert table
stages = {row[0] for row in table}
for wanted in ('code', 'verify', 'test', 'review', 'join', 'check', 'rebase', 'gate'):
    assert wanted in stages, (wanted, stages)
for _stage, start, end, secs, _note in table:
    assert start <= end and secs >= 0, (start, end, secs)
assert all(table[i][1] <= table[i + 1][1] for i in range(len(table) - 1)), table
match = re.search(r'Total wall time: ([0-9.]+)s \(([^ ]+) -> ([^)]+)\)', section)
assert match, section
total = float(match.group(1))
start = datetime.datetime.fromisoformat(match.group(2))
end = datetime.datetime.fromisoformat(match.group(3))
assert abs(total - (end - start).total_seconds()) <= 1, (total, start, end)
assert sorted(r['stage'] for r in rec['timings']) == sorted(row[0] for row in table)
json.dump(rec['timings'], open(sys.argv[3], 'w'))
PYTIMINGS
check test "${timings_ok:-0}" -eq 1
"$SOURCE/bin/agent-chain" --timings --json > "$T/timings.json" 2>&1; timings_cli_code=$?
name='chain timings summary lists the chain'
check test "$timings_cli_code" -eq 0; check contains "$T/timings.json" '"chain": "task"'; check contains "$T/timings.json" '"chain": "median"'
"$SOURCE/bin/agent-chain" --rerun task --from check >/dev/null 2>&1; rerun_code=$?
name='chain timings rerun appends rows'
check test "$rerun_code" -eq 0
python3 - "$AGENT_RUNS_DIR/chains/task.json" "$T/timings-before.json" build/logs/task.chain.md <<'PYTIMINGSRERUN' && rerun_timings_ok=1 || rerun_timings_ok=0
import json, sys
rec = json.load(open(sys.argv[1]))
before = json.load(open(sys.argv[2]))
assert len(rec['timings']) > len(before), (len(rec['timings']), len(before))
assert rec['timings'][:len(before)] == before
assert '## Timings' in open(sys.argv[3]).read()
PYTIMINGSRERUN
check test "${rerun_timings_ok:-0}" -eq 1
fi
if case_wanted 'chain timings gate rerun failure skips stale code row'; then
reset_case; rm -rf docs/reports
{ printf '# t\nSize: M\n\n## Output\n- Add line\n\n## Verify\n\n```sh\n"$T/check"\n```\n'; } > brief.md
mkdir -p docs/reports; printf '%s\n' '- Add line — `tracked:1`' > docs/reports/task.md
run_chain
name='chain timings gate rerun failure skips stale code row'
check test "$code" -eq 0
python3 - "$AGENT_RUNS_DIR/chains/task.json" "$T/gate-rerun-before.json" <<'PYBEFORE' && before_ok=1 || before_ok=0
import json, sys
rec = json.load(open(sys.argv[1]))
assert rec.get('timings'), rec
json.dump(rec['timings'], open(sys.argv[2], 'w'))
PYBEFORE
check test "${before_ok:-0}" -eq 1
printf '%s\n' '- nothing mapped' > docs/reports/task.md
"$SOURCE/bin/agent-chain" --rerun task --from gate >/dev/null 2>&1; gate_rerun_code=$?
check test "$gate_rerun_code" -eq 6
python3 - "$AGENT_RUNS_DIR/chains/task.json" "$T/gate-rerun-before.json" <<'PYAFTER' && after_ok=1 || after_ok=0
import json, sys
rec = json.load(open(sys.argv[1]))
before = json.load(open(sys.argv[2]))
after = rec['timings']
assert after[:len(before)] == before, (len(after), len(before))
added = after[len(before):]
assert added and all(row['stage'] not in ('code', 'fix') for row in added), added
PYAFTER
check test "${after_ok:-0}" -eq 1
fi
if case_wanted 'chain skips tester for S low brief | chain runs tester for S high brief | chain tester flag forces S low'; then
reset_case; { printf '# t\nSize: S · Risk: low\n\n'; cat brief.md; } > brief.s; mv brief.s brief.md; run_chain
name='chain skips tester for S low brief'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'tester: skipped (Size S, Risk low)'; check not_contains build/logs/task.chain.md 'Test verdict'
reset_case; { printf '# t\nSize: S · Risk: high\n\n'; cat brief.md; } > brief.s; mv brief.s brief.md; run_chain
name='chain runs tester for S high brief'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'Test verdict'; check not_contains build/logs/task.chain.md 'tester: skipped'
reset_case; { printf '# t\nSize: S · Risk: low\n\n'; cat brief.md; } > brief.s; mv brief.s brief.md; EXTRA=(--tester deepseek); run_chain
name='chain tester flag forces S low'; check contains build/logs/task.chain.md 'Test verdict'; check not_contains build/logs/task.chain.md 'tester: skipped'
fi
suite_done
