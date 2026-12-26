#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on ready, claude, effort (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'review diff path is absolute | missing review input does not route'; then
reset_case; REVIEWER=agy:gemini-4-hydrogen-high; export REVIEWER; run_chain; unset REVIEWER
name='review diff path is absolute'; check contains "$T/calls" "$T/repo/build/logs/task-review.diff"
for extra in 'MISSING: review diff' 'wt/r@b/build/logs/task-review.diff:1 — Missing diff file'; do
 reset_case; REVIEW_VERDICT=FIX REVIEW_OUT_EXTRA="$extra"; export REVIEW_VERDICT REVIEW_OUT_EXTRA
 run_chain; unset REVIEW_VERDICT REVIEW_OUT_EXTRA
 name='missing review input does not route'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: review input missing'; check count_is agent-route 0
 "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; check test "$swap_code" -eq 0; check grep -qx 'State: READY' build/logs/task.chain.md
done
fi
if case_wanted 'replace READY after fix'; then
reset_case; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; run_chain; unset REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replace READY after fix'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check count_is agent-agy 1; check count_is agent-route 1
fi
if case_wanted 'replace plain READY can fix'; then
reset_case; run_chain; REVIEW_VERDICT=FIX; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='replace plain READY can fix'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check count_is agent-route 1; check count_is agent-agy 1
fi
if case_wanted 'claude coder reaches review | claude coder rejects claude:sonnet | claude coder rejects agy:agy-sonnet-55'; then
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-claude task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='claude coder reaches review'; check test "$code" -eq 0; check count_is agent-claude 1; check count_is agent-deepseek 1; check contains build/logs/task.chain.md 'State: READY'
for reviewer in claude:sonnet agy:agy-sonnet-55; do
    reset_case; AGENT_KIT_NOW=2026-11-17T00:00:00+00:00 "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$reviewer" -- agent-claude task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
    name="claude coder rejects $reviewer"; check test "$code" -eq 2; check test ! -s "$T/calls"; check contains "$T/stderr" 'non-Claude-family reviewer'
done
fi
if case_wanted 'claude coder requires coding role'; then
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-claude task 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='claude coder requires coding role'; check test "$code" -eq 2; check test ! -s "$T/calls"; check contains "$T/stderr" 'requires --role coding'
fi
if case_wanted 'claude coder replacement rejects Claude'; then
reset_case; REVIEW_NO_SESSION=1 "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-claude task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
: >"$T/calls"; "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer claude:sonnet >"$T/swap" 2>&1; swap_code=$?
name='claude coder replacement rejects Claude'; check test "$code" -eq 6; check test "$swap_code" -eq 2; check test ! -s "$T/calls"; check contains "$T/swap" 'non-Claude-family reviewer'
fi
if case_wanted 'chain accepts codex high review effort | replacement accepts codex high review effort from READY | chain refuses minimax review effort | chain refuses agy:sonnet-55 review effort | chain refuses claude:sonnet review effort'; then
reset_case; REVIEWER=codex:gpt-x; EXTRA=(--review-effort high); run_chain; name='chain accepts codex high review effort'; check test "$code" -eq 0; check argv_ok 1 agent-codex task-review --model gpt-x --sandbox read-only --role review --minutes 15 --effort high; EXTRA=()
: >"$T/calls"; "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer codex:terra --review-effort high >"$T/swap" 2>&1; swap_code=$?
name='replacement accepts codex high review effort from READY'; check test "$swap_code" -eq 0; check argv_ok 2 agent-codex task-review --model gpt-6.1-terra --sandbox read-only --role review --minutes 15 --effort high
for reviewer in minimax agy:sonnet-55 claude:sonnet; do
    reset_case; "$SOURCE/bin/agent-chain" effort-refused --brief brief.md --reviewer "$reviewer" --review-effort low -- agent-agy effort-refused prompt >"$T/stdout" 2>"$T/stderr"; code=$?
    name="chain refuses $reviewer review effort"; check test "$code" -eq 2; check contains "$T/stderr" 'agent-chain: --review-effort applies only to --reviewer deepseek|codex:<model|key>'; check test ! -s "$T/calls"; check test ! -e "$AGENT_RUNS_DIR/chains/effort-refused.json"
done
fi
if case_wanted 'chain accepts deepseek high review effort'; then
reset_case; REVIEWER=deepseek; EXTRA=(--review-effort high); run_chain; name='chain accepts deepseek high review effort'; check test "$code" -eq 0; check argv_ok 1 agent-deepseek task-review --role review --effort high --minutes 60; EXTRA=()
fi
if case_wanted 'chain deepseek explicit review minutes'; then
reset_case; REVIEWER=deepseek; EXTRA=(--review-minutes 15); run_chain; name='chain deepseek explicit review minutes'; check argv_ok 1 agent-deepseek task-review --role review --effort low --minutes 15; EXTRA=()
fi
suite_done
