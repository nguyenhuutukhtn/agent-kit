#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on effort, reviewers, opencode (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
REVIEWER_CASES=(
    'chain codex reviewer resume'
    'chain tester files reach reviewer without tree-changed'
    'chain reviewer edit after tester still caught'
    'chain opencode reviewer diff file'
    'chain agy reviewer diff write failure'
    'chain agy coder passthrough'
    'chain wrong tool reviewer refused | chain agy reviewer bad model | chain trap leaves /dev/null alone'
)
if [[ -z ${CHAIN_CASE:-} && -z ${REVIEWER_CASE_CHILD:-} ]]; then
    jobs=${REVIEWER_CASE_JOBS:-${#REVIEWER_CASES[@]}}
    run_cases_parallel "$SOURCE/test/chain-reviewers.sh" REVIEWER_CASE_CHILD "$jobs" "${REVIEWER_CASES[@]}"
    suite_done
fi
if case_wanted 'chain codex reviewer resume'; then
reset_case; REVIEWER=codex:gpt-6-luna REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain codex reviewer resume'; check test "$code" -eq 0; check count_is agent-codex 2; check resume_ok agent-codex
fi
if case_wanted 'chain wrong tool reviewer refused | chain agy reviewer bad model | chain trap leaves /dev/null alone'; then
reset_case; rm -f build/logs/task.chain.md; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:deepseek-flash -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; name='chain wrong tool reviewer refused'; check test "$code" -eq 2; check contains "$T/stderr" 'agent-chain: --reviewer codex:deepseek-flash: models: deepseek-flash is a deepseek model, not codex'; check test ! -s "$T/calls"; check test ! -e build/logs/task.chain.md
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer agy: -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='chain agy reviewer bad model'; check test "$code" -eq 2
# The EXIT trap must not remove /dev/null when FIX_STAT/FIX_INDEX were never set: a brief without
# a Verify block fails after the trap is installed and still leaves /dev/null alone.
printf 'no verify block\n' > brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>"$T/trap.err"; code=$?
name='chain trap leaves /dev/null alone'; check trap_clean
fi
if case_wanted 'chain opencode reviewer diff file'; then
reset_case; oc_models; echo modified >> tracked; echo untracked > extra-file; REVIEWER=opencode; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-qwen task prompt >/dev/null 2>&1; code=$?; name='chain opencode reviewer diff file'; check test "$code" -eq 0; check count_is agent-opencode 1; check argv_ok 1 agent-opencode task-review --role review --minutes 75; check contains build/logs/task.chain.md 'opencode'; check contains build/logs/task.chain.md 'State: READY'; check contains build/logs/task-review.diff 'initialmodified'; check contains build/logs/task-review.diff 'extra-file'; check contains "$T/review-1.argv" 'build/logs/task-review.diff'; check contains "$T/review-1.argv" 'do not run git'; check not_contains "$T/review-1.argv" 'review git diff'; rm -f extra-file; rm -f "$AGENT_KIT_MODELS"
fi
if case_wanted 'chain agy reviewer diff write failure'; then
reset_case; mkdir -p build/logs; rm -f build/logs/task-review.diff; ln -s "$T/refused-diff" build/logs/task-review.diff; REVIEWER=agy:gemini-4-argon-medium; run_chain; name='chain agy reviewer diff write failure'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot write review diff'; check test -s build/logs/task.chain.log; rm -f build/logs/task-review.diff
fi
if case_wanted 'chain agy coder passthrough'; then
reset_case; REVIEWER=deepseek; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-agy task --model gemini-4-argon-medium --preset worktree 'coder prompt' >/dev/null 2>&1; code=$?; name='chain agy coder passthrough'; check test "$code" -eq 0; check contains "$T/calls" "$(printf 'agent-agy\ttask\t--model\tgemini-4-argon-medium\t--preset\tworktree\tcoder prompt')"
fi
if case_wanted 'chain tester files reach reviewer without tree-changed'; then
reset_case; { printf 'Size: M\n'; cat brief.md; } > brief.m && mv brief.m brief.md; TEST_WRITE=tester-test.txt; export TEST_WRITE; REVIEWER=agy:gemini-4-argon-medium; EXTRA=(--tester codex:gpt-6-luna); run_chain; name='chain tester files reach reviewer without tree-changed'; check test "$code" -eq 0; check count_is agent-codex 1; check contains build/logs/task-review.diff 'tester-test.txt'; check not_contains build/logs/task.chain.md 'reviewer changed the tree'; rm -f tester-test.txt; unset TEST_WRITE
fi
if case_wanted 'chain reviewer edit after tester still caught'; then
reset_case; { printf 'Size: M\n'; cat brief.md; } > brief.m && mv brief.m brief.md; TEST_WRITE=tester-test.txt; export TEST_WRITE; CHANGE_TREE=1; export CHANGE_TREE; REVIEWER=agy:gemini-4-argon-medium; EXTRA=(--tester codex:gpt-6-luna); run_chain; name='chain reviewer edit after tester still caught'; check test "$code" -ne 0; check contains build/logs/task.chain.md 'reviewer changed the tree'; rm -f tester-test.txt; unset TEST_WRITE CHANGE_TREE; git checkout -- tracked
fi
suite_done
