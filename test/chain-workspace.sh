#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on verify, workspace (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'chain CRLF verify'; then
reset_case; printf '## Verify\r\n\r\n```sh\r\ntrue\r\n```\r\n' > brief.md; run_chain; name='chain CRLF verify'; check test "$code" -eq 0
fi
if case_wanted 'chain unclosed fence'; then
reset_case; printf '## Verify\n```sh\nVerify cwd: ../..\n- true\n' > brief.md; run_err; name='chain unclosed fence'; check test "$code" -eq 2; check contains "$T/stderr" '## Verify has no sh block or bullet commands'
fi
if case_wanted 'chain bullet continuation rejected'; then
reset_case; printf '## Verify\n- echo one \\\n  two\n' > brief.md; run_err; name='chain bullet continuation rejected'; check test "$code" -eq 2; check contains "$T/stderr" 'Verify bullet command cannot end with a continuation backslash'
fi
if case_wanted 'chain state repo key required'; then
reset_case; python3 - "$T/worktree" <<'PYSTATE'
import json,sys
json.dump({'base':'dev','repos':[{'worktree':sys.argv[1]}]},open('build/tasks/task.json','w'))
PYSTATE
run_err; name='chain state repo key required'; check test "$code" -eq 2; check contains "$T/stderr" 'invalid workspace task state'
reset_case; python3 - "$T/worktree" <<'PYSTATE'
import json,sys
json.dump({'base':'dev','repos':[{'repo':'app','worktree':sys.argv[1]},{'repo':'app','worktree':sys.argv[1]}]},open('build/tasks/task.json','w'))
PYSTATE
run_err; check test "$code" -eq 2; check contains "$T/stderr" 'invalid workspace task state'
fi
if case_wanted 'chain invalid workspace state'; then
reset_case; printf 'null\n' > build/tasks/task.json; run_err; name='chain invalid workspace state'; check test "$code" -eq 2; check contains "$T/stderr" 'cannot read workspace task state:'; rm -f build/tasks/task.json; mkdir build/tasks/task.json; run_err; check test "$code" -eq 2; check contains "$T/stderr" 'cannot read workspace task state:'; rmdir build/tasks/task.json
fi
if case_wanted 'chain missing verify cwd'; then
reset_case; workspace_state 1; REMOVE_CODER_DIR="$T/worktree"; export REMOVE_CODER_DIR; makebrief 'echo verify-command'; run_chain; name='chain missing verify cwd'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'verify failed: echo verify-command'; unset REMOVE_CODER_DIR; mv "$T/worktree.gone" "$T/worktree"
fi
if case_wanted 'chain missing review tree'; then
reset_case; workspace_state 1; REMOVE_REVIEW_DIR="$T/worktree"; export REMOVE_REVIEW_DIR; run_chain; name='chain missing review tree'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot read tree'; unset REMOVE_REVIEW_DIR; mv "$T/worktree.gone" "$T/worktree"; rm -f build/tasks/task.json
fi
if case_wanted 'verify flaky rerun passes'; then
# Verify retries an individual failed command exactly once.
reset_case; CHECK_FAIL=1; export CHECK_FAIL; run_chain; name='verify flaky rerun passes'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'Flaky:'
fi
if case_wanted 'verify waits for heavy lock'; then
# A held lock prevents Verify from starting until the holder exits.
reset_case; makebrief 'touch "$T/verify-started"'; rm -f "$T/verify-started" "$T/locked"
rm -f "$T/lock-release"
python3 "$SOURCE/lib/hostlock.py" run heavy -- bash -c 'touch "$T/locked"; while [[ ! -e $T/lock-release ]]; do sleep 0.1; done' & holder=$!
wait_for 60 test -e "$T/locked"
if [[ ! -e $T/locked ]]; then kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; echo 'FAIL verify waits for heavy lock (holder did not start)'; exit 1; fi
run_chain & chain=$!; wait_for 60 chain_phase_is verify
name='verify waits for heavy lock'; check test ! -e "$T/verify-started"
touch "$T/lock-release"; wait "$holder"; wait "$chain"; check test -e "$T/verify-started"
fi
if case_wanted 'chain workspace verify cwd'; then
reset_case; workspace_state 1; makebrief 'pwd -P > "$T/workspace-cwd"'; run_chain; name='chain workspace verify cwd'; check test "$code" -eq 0; check test "$(cat "$T/workspace-cwd")" = "$(cd "$T/worktree" && pwd -P)"
fi
if case_wanted 'chain workspace diff base'; then
reset_case; workspace_state 1; REVIEWER=agy:gemini-4-argon-medium; run_chain; name='chain workspace diff base'; check test "$code" -eq 0; check contains build/logs/task-review.diff 'workspace change'; check contains "$T/review-1.argv" "in $T/worktree,"; check not_contains build/logs/task-review.diff 'workspace base'
fi
if case_wanted 'chain claude workspace diff'; then
reset_case; workspace_state 1; REVIEWER=claude:opus; run_chain; name='chain claude workspace diff'; check test "$code" -eq 0; check contains build/logs/task-review.diff 'workspace change'; check contains "$T/review-1.argv" 'build/logs/task-review.diff'; check not_contains build/logs/task-review.diff 'workspace base'
fi
if case_wanted 'chain workspace tree guard'; then
reset_case; workspace_state 1; REVIEWER=deepseek CHANGE_TREE=1 CHANGE_PATH="$T/worktree/tracked"; export CHANGE_TREE CHANGE_PATH; run_chain; name='chain workspace tree guard'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'reviewer changed the tree'; unset CHANGE_PATH
fi
if case_wanted 'chain multi repo verify groups'; then
reset_case; setup_multi; printf '## Verify\nVerify cwd: a/sub\n- pwd -P > "$T/pwd-a"\nVerify cwd: b\n- pwd -P > "$T/pwd-b"\n' > brief.md; run_chain; name='chain multi repo verify groups'; check test "$code" -eq 0; check test "$(cat "$T/pwd-a")" = "$(cd "$T/wt-a/sub" && pwd -P)"; check test "$(cat "$T/pwd-b")" = "$(cd "$T/wt-b" && pwd -P)"
fi
if case_wanted 'chain multi repo cwd outside link'; then
reset_case; setup_multi; ln -s "$T" "$T/wt-a/outside-link"; printf '## Verify\nVerify cwd: a/outside-link\n- true\n' > brief.md; run_err; name='chain multi repo cwd outside link'; check test "$code" -eq 2; check contains "$T/stderr" 'Verify cwd must be a relative existing directory: a/outside-link'
fi
if case_wanted 'chain multi repo needs group cwd'; then
reset_case; setup_multi; printf '## Verify\n- true\n' > brief.md; run_err; name='chain multi repo needs group cwd'; check test "$code" -eq 2; check contains "$T/stderr" 'multi-repo Verify needs Verify cwd: <Repo> before each group'
fi
if case_wanted 'chain multi repo unknown repo cwd'; then
reset_case; setup_multi; printf '## Verify\nVerify cwd: missing\n- true\n' > brief.md; run_err; name='chain multi repo unknown repo cwd'; check test "$code" -eq 2; check contains "$T/stderr" 'unknown Verify cwd repo: missing'
fi
if case_wanted 'chain multi repo diff base | chain multi repo agy prompt paths'; then
reset_case; setup_multi; REVIEWER=agy:gemini-4-argon-medium; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo diff base'; check test "$code" -eq 0; check contains build/logs/task-review.diff '## a ('; check contains build/logs/task-review.diff '## b ('; check contains build/logs/task-review.diff 'a change'; check contains build/logs/task-review.diff 'b change'; check not_contains build/logs/task-review.diff 'base-a'; check not_contains build/logs/task-review.diff 'base-b'
name='chain multi repo agy prompt paths'; check test "$code" -eq 0; check contains "$T/calls" 'review worktree'; check contains "$T/calls" "$T/wt-a"; check contains "$T/calls" "$T/wt-b"; check contains "$T/calls" 'workspace root'; check contains "$T/calls" 'path:line'; check contains "$T/calls" 'task-review.diff'
fi
if case_wanted 'chain multi repo review base required'; then
reset_case; setup_multi; git -C "$T/wt-b" update-ref -d refs/remotes/origin/dev; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo review base required'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot determine review base'
fi
if case_wanted 'chain multi repo tree guard'; then
reset_case; setup_multi; CHANGE_TREE=1 CHANGE_PATH="$T/wt-b/tracked"; export CHANGE_TREE CHANGE_PATH; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo tree guard'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'reviewer changed the tree'; unset CHANGE_PATH
fi
if case_wanted 'chain multi repo fix snapshot'; then
reset_case; setup_multi; REVIEW_VERDICT=FIX FIX_PATH="$T/wt-b/tracked"; export REVIEW_VERDICT FIX_PATH; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo fix snapshot'; check test "$code" -eq 0; check contains build/logs/task.chain.md '## b ('; check contains build/logs/task.chain.md 'tracked |'; unset FIX_PATH
fi
if case_wanted 'chain multi repo non-sh fence inert'; then
reset_case; setup_multi; printf '## Verify\nVerify cwd: a\n\n```text\necho fence-example > "$T/fence-ran"\n```\n\n- true\n' > brief.md; run_chain; name='chain multi repo non-sh fence inert'; check test "$code" -eq 0; check test ! -e "$T/fence-ran"
fi
if case_wanted 'chain multi repo prompt paths'; then
reset_case; setup_multi; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo prompt paths'; check test "$code" -eq 0; check contains "$T/calls" 'workspace root'; check contains "$T/calls" 'path:line'; check contains "$T/calls" 'review worktree'
fi
suite_done
