#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on effort, reviewers, opencode (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'chain reviewer argv'; then
reset_case; REVIEWER=minimax; run_chain; name='chain reviewer argv'; check argv_ok 1 agent-codex task-review --provider vercel --sandbox read-only --role review --minutes 15
reset_case; REVIEWER=codex:gpt-6-luna; run_chain; check argv_ok 1 agent-codex task-review --model gpt-6-luna --sandbox read-only --role review --minutes 15
fi
if case_wanted 'chain codex reviewer resume'; then
reset_case; REVIEWER=codex:gpt-6-luna REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain codex reviewer resume'; check test "$code" -eq 0; check count_is agent-codex 2; check resume_ok agent-codex
fi
if case_wanted 'chain codex terra alias resolves'; then
reset_case; REVIEWER=codex:terra; run_chain; name='chain codex terra alias resolves'; check test "$code" -eq 0; check argv_ok 1 agent-codex task-review --model gpt-6.1-terra --sandbox read-only --role review --minutes 15
fi
if case_wanted 'chain agy sonnet-55 alias resolves with allow-claude'; then
reset_case; REVIEWER=agy:sonnet-55; AGENT_KIT_NOW=2026-11-17T00:00:00+00:00; export AGENT_KIT_NOW; run_chain; export AGENT_KIT_NOW=2026-11-26T11:00:00Z; name='chain agy sonnet-55 alias resolves with allow-claude'; check test "$code" -eq 0; check argv_ok 1 agent-agy task-review --model claude-sonnet-5-5-medium --role review --minutes 15 --allow-claude
fi
if case_wanted 'chain wrong tool reviewer refused'; then
reset_case; rm -f build/logs/task.chain.md; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:deepseek-flash -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; name='chain wrong tool reviewer refused'; check test "$code" -eq 2; check contains "$T/stderr" 'agent-chain: --reviewer codex:deepseek-flash: models: deepseek-flash is a deepseek model, not codex'; check test ! -s "$T/calls"; check test ! -e build/logs/task.chain.md

fi
if case_wanted 'chain claude reviewer argv'; then
reset_case; REVIEWER=claude:opus; run_chain; name='chain claude reviewer argv'; check test "$code" -eq 0; check argv_ok 1 agent-claude task-review --model opus --role review --minutes 15
fi
if case_wanted 'chain claude reviewer resume'; then
reset_case; REVIEWER=claude:opus REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain claude reviewer resume'; check test "$code" -eq 0; check count_is agent-claude 2; check resume_ok agent-claude
fi
if case_wanted 'chain agy reviewer argv'; then
reset_case; REVIEWER=agy:gemini-4-argon-medium; run_chain; name='chain agy reviewer argv'; check argv_ok 1 agent-agy task-review --model gemini-4-argon-medium --role review --minutes 15
fi
if case_wanted 'chain agy reviewer claude flag'; then
reset_case; REVIEWER=agy:claude-sonnet-4-5; run_chain; name='chain agy reviewer claude flag'; check argv_ok 1 agent-agy task-review --model claude-sonnet-4-5 --role review --minutes 15 --allow-claude
fi
if case_wanted 'chain agy reviewer diff file'; then
reset_case; echo modified >> tracked; echo untracked > extra-file; REVIEWER=agy:gemini-4-argon-medium; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-qwen task prompt >/dev/null 2>&1; code=$?; name='chain agy reviewer diff file'; check test "$code" -eq 0; check count_is agent-agy 1; check test -f build/logs/task-review.diff; check contains build/logs/task-review.diff 'initialmodified'; check contains build/logs/task-review.diff 'extra-file'; check contains "$T/review-1.argv" 'build/logs/task-review.diff'; rm -f extra-file
fi
if case_wanted 'chain opencode reviewer diff file'; then
reset_case; oc_models; echo modified >> tracked; echo untracked > extra-file; REVIEWER=opencode; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-qwen task prompt >/dev/null 2>&1; code=$?; name='chain opencode reviewer diff file'; check test "$code" -eq 0; check count_is agent-opencode 1; check contains build/logs/task-review.diff 'initialmodified'; check contains build/logs/task-review.diff 'extra-file'; check contains "$T/review-1.argv" 'build/logs/task-review.diff'; check contains "$T/review-1.argv" 'do not run git'; check not_contains "$T/review-1.argv" 'review git diff'; rm -f extra-file; rm -f "$AGENT_KIT_MODELS"
fi
if case_wanted 'chain agy reviewer diff write failure'; then
reset_case; rm -f build/logs/task-review.diff; ln -s "$T/refused-diff" build/logs/task-review.diff; REVIEWER=agy:gemini-4-argon-medium; run_chain; name='chain agy reviewer diff write failure'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot write review diff'; check test -s build/logs/task.chain.log; rm -f build/logs/task-review.diff
fi
if case_wanted 'chain agy reviewer changed the tree'; then
reset_case; REVIEWER=agy:gemini-4-argon-medium CHANGE_TREE=1; export CHANGE_TREE; run_chain; name='chain agy reviewer changed the tree'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: reviewer changed the tree'
fi
if case_wanted 'chain agy reviewer resume'; then
reset_case; REVIEWER=agy:gemini-4-argon-medium REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain agy reviewer resume'; check test "$code" -eq 0; check resume_ok agent-agy
fi
if case_wanted 'chain agy coder passthrough'; then
reset_case; REVIEWER=deepseek; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-agy task --model gemini-4-argon-medium --preset worktree 'coder prompt' >/dev/null 2>&1; code=$?; name='chain agy coder passthrough'; check test "$code" -eq 0; check contains "$T/calls" "$(printf 'agent-agy\ttask\t--model\tgemini-4-argon-medium\t--preset\tworktree\tcoder prompt')"
fi
if case_wanted 'chain agy reviewer bad model | chain trap leaves /dev/null alone'; then
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer agy: -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='chain agy reviewer bad model'; check test "$code" -eq 2
# The EXIT trap must not remove /dev/null when FIX_STAT/FIX_INDEX were never set: a brief without
# a Verify block fails after the trap is installed and still leaves /dev/null alone.
printf 'no verify block\n' > brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>"$T/trap.err"; code=$?
name='chain trap leaves /dev/null alone'; check trap_clean
fi
if case_wanted 'chain opencode pass'; then
# Enable the shipped paused row only inside this isolated registry override.
reset_case; oc_models; REVIEWER=opencode; run_chain; name='chain opencode pass'; check test "$code" -eq 0; check argv_ok 1 agent-opencode task-review --role review --minutes 75; check contains build/logs/task.chain.md 'opencode'; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'chain opencode explicit review minutes'; then
reset_case; oc_models; REVIEWER=opencode; EXTRA=(--review-minutes 15); run_chain; name='chain opencode explicit review minutes'; check argv_ok 1 agent-opencode task-review --role review --minutes 15; EXTRA=()
fi
if case_wanted 'chain tester files reach reviewer without tree-changed'; then
reset_case; { printf 'Size: M\n'; cat brief.md; } > brief.m && mv brief.m brief.md; TEST_WRITE=tester-test.txt; export TEST_WRITE; REVIEWER=agy:gemini-4-argon-medium; EXTRA=(--tester codex:gpt-6-luna); run_chain; name='chain tester files reach reviewer without tree-changed'; check test "$code" -eq 0; check count_is agent-codex 1; check contains build/logs/task-review.diff 'tester-test.txt'; check not_contains build/logs/task.chain.md 'reviewer changed the tree'; rm -f tester-test.txt; unset TEST_WRITE
fi
if case_wanted 'chain reviewer edit after tester still caught'; then
reset_case; { printf 'Size: M\n'; cat brief.md; } > brief.m && mv brief.m brief.md; TEST_WRITE=tester-test.txt; export TEST_WRITE; CHANGE_TREE=1; export CHANGE_TREE; REVIEWER=agy:gemini-4-argon-medium; EXTRA=(--tester codex:gpt-6-luna); run_chain; name='chain reviewer edit after tester still caught'; check test "$code" -ne 0; check contains build/logs/task.chain.md 'reviewer changed the tree'; rm -f tester-test.txt; unset TEST_WRITE CHANGE_TREE; git checkout -- tracked
fi
if case_wanted 'chain agy tester refused'; then
reset_case; { printf 'Size: M\n'; cat brief.md; } > brief.m && mv brief.m brief.md; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer agy:gemini-4-argon-medium --tester agy:agy-sonnet-55 -- agent-agy task prompt >"$T/agy-tester.err" 2>&1; code=$?; name='chain agy tester refused'; check test "$code" -eq 2; check contains "$T/agy-tester.err" 'tester agy cannot run a headless shell; pick another --tester'; check not_contains "$T/calls" 'task-test'
fi
suite_done
