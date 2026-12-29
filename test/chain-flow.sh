#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on flow, providers (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
# Each case runs in its own child with a fresh temp repo, so the suite runs them in parallel.
FLOW_CASES=(
    'chain routes precise findings once | chain fix minutes default for agy coder'
    'chain routes bulleted backticked findings | chain fix minutes 60 for deepseek coder'
    'chain design finding needs pm'
    'chain bulleted design finding needs pm'
    'held question ticks slowly with one python each'
)
if [[ -z ${CHAIN_CASE:-} && -z ${FLOW_CASE_CHILD:-} ]]; then
    jobs=${FLOW_CASE_JOBS:-${#FLOW_CASES[@]}}
    run_cases_parallel "$SOURCE/test/chain-flow.sh" FLOW_CASE_CHILD "$jobs" "${FLOW_CASES[@]}"
    suite_done
fi
if case_wanted 'chain routes precise findings once | chain fix minutes default for agy coder'; then
reset_case; makebrief '"$T/check" tracked'; REVIEW_VERDICT=FIX FIX_PATH=tracked; export REVIEW_VERDICT FIX_PATH; run_chain; name='chain routes precise findings once'; check test "$code" -eq 0; check count_is agent-notify 1; check count_is agent-route 1; printf '%s\n' 'a:1 — fix one' 'b:2 — fix two' > "$T/expected"; check cmp -s "$T/expected" "$T/routed"; check test "$(cat "$T/check-count")" -eq 2; check contains "$T/routed" "a:1 — fix one"; check contains "$T/routed" "b:2 — fix two"; check contains build/logs/task.chain.md "READY (1 fix round)"
python3 - "$AGENT_RUNS_DIR/chains/task.json" build/logs/task.chain.md <<'PYTIMINGS' && timings_ok=1 || timings_ok=0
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
PYTIMINGS
name='chain flow smoke records stage timings'
check test "${timings_ok:-0}" -eq 1
name='chain fix minutes default for agy coder'; check grep -q $'^agent-route\ttask\t.*\t--minutes\t20$' "$T/calls"
fi
if case_wanted 'chain routes bulleted backticked findings | chain fix minutes 60 for deepseek coder'; then
reset_case; makebrief '"$T/check" tracked'; REVIEW_VERDICT=BULLETS FIX_PATH=tracked; export REVIEW_VERDICT FIX_PATH
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:gpt-x -- agent-deepseek task prompt >/dev/null 2>&1; code=$?
name='chain routes bulleted backticked findings'; check test "$code" -eq 0; check count_is agent-notify 1; check count_is agent-route 1; printf '%s\n' 'src/x.tsx:25 — fix it' 'src/y.ts:3 — fix too' > "$T/expected"; check cmp -s "$T/expected" "$T/routed"; check test "$(cat "$T/check-count")" -eq 2; check contains "$T/routed" "src/x.tsx:25 — fix it"; check contains "$T/routed" "src/y.ts:3 — fix too"; check contains build/logs/task.chain.md "READY (1 fix round)"
name='chain fix minutes 60 for deepseek coder'; check grep -q $'^agent-route\ttask\t.*\t--minutes\t60$' "$T/calls"
fi
if case_wanted 'chain design finding needs pm'; then
reset_case; REVIEW_VERDICT=DESIGN; export REVIEW_VERDICT; run_chain; name='chain design finding needs pm'; check test "$code" -eq 6; check count_is agent-route 0; check contains build/logs/task.chain.md 'NEEDS-PM: design finding'; check contains build/logs/task.chain.md 'DESIGN: decide'
fi
if case_wanted 'chain bulleted design finding needs pm'; then
reset_case; REVIEW_VERDICT=BULLET_DESIGN; export REVIEW_VERDICT; run_chain; name='chain bulleted design finding needs pm'; check test "$code" -eq 6; check count_is agent-route 0; check contains build/logs/task.chain.md 'NEEDS-PM: design finding'; check contains build/logs/task.chain.md '- DESIGN: decide'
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
suite_done
