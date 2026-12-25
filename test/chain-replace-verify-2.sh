#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on replace-verify (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'replacement after verify failed and hand fix reruns verify'; then
failed_verify_chain; touch "$T/verify-green"; printf changed >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after verify failed and hand fix reruns verify'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.log 'Replacement: rerunning Verify after PM fix (NEEDS-PM: verify failed:'; check contains build/logs/task.chain.md 'State: READY'; check count_is agent-deepseek 1; check entry_verified true
git checkout -- tracked
fi
if case_wanted 'entry without verify_passed counts as verified'; then
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-agy task prompt >/dev/null 2>&1
python3 - "$AGENT_RUNS_DIR/chains/task.entry" <<'PYLEGACY'
import json,sys
p=sys.argv[1]; entry=json.load(open(p)); del entry['verify_passed']; json.dump(entry,open(p,'w'))
PYLEGACY
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='entry without verify_passed counts as verified'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; check test "$(cat "$T/check-count")" -eq 1
fi
if case_wanted 'bare codex reviewer names the form | usage lists reviewer forms'; then
reset_case
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex -- agent-agy task prompt >"$T/swap" 2>&1; swap_code=$?
name='bare codex reviewer names the form'; check test "$swap_code" -eq 2; check contains "$T/swap" 'use codex:<model|key>'
"$SOURCE/bin/agent-chain" >"$T/swap" 2>&1; swap_code=$?
name='usage lists reviewer forms'; check test "$swap_code" -eq 2; check contains "$T/swap" 'codex:<model|key>'
fi
if case_wanted 'replacement after fix verifies and reviews post-fix tree'; then
# A chain that ran its fix round and then stopped keeps its pre-fix checkpoint with fix_ran true.
# Replacing its reviewer reruns Verify on the post-fix tree, refreshes the checkpoint and reviews it.
post_fix_chain
python3 - "$AGENT_RUNS_DIR/chains/task.json" <<'PYFAILED'
import json, sys
path = sys.argv[1]; record = json.load(open(path)); record.update(state='NEEDS-PM: fix failed', phase='done'); json.dump(record, open(path, 'w'))
PYFAILED
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='replacement after fix verifies and reviews post-fix tree'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check test "$(cat "$T/check-count")" -eq 1; check count_is agent-agy 0; check count_is agent-route 0; check entry_tree "$AGENT_RUNS_DIR/chains/task.entry" tracked; check contains build/logs/task.chain.log 'Replacement: tree differs from checkpoint after fix round; rerunning Verify'
fi
if case_wanted 'replacement after fix red verify needs pm'; then
post_fix_chain
CHECK_FAIL=always; export CHECK_FAIL
makebrief "\"$T/check\"
echo post-fix-only > \"$T/postfix-only\""
rm -f "$T/postfix-only"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset CHECK_FAIL
name='replacement after fix red verify needs pm'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed after fix'; check test "$(cat "$T/check-count")" -eq 2; check test ! -e "$T/postfix-only"; check not_contains "$T/calls" 'agent-codex'
fi
if case_wanted 'replacement after route failure with fix_ran'; then
# A route failure after the fix round is replaceable too; its tree still matches, so no second Verify.
reset_case; REVIEW_VERDICT=FIX ROUTE_FAIL=always; export REVIEW_VERDICT ROUTE_FAIL; run_chain; unset REVIEW_VERDICT ROUTE_FAIL
: > "$T/calls"; rm -f "$T/review-count" "$T/review-1.argv" "$T/review-2.argv"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='replacement after route failure with fix_ran'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check count_is agent-route 0; check count_is agent-agy 0
fi
if case_wanted 'changed tree + replace-reviewer reaches a review verdict'; then
# A hand fix on a READY chain (commit added on the task branch) verifies and reviews the new tree.
reset_case; run_chain; : > "$T/calls"; rm -f "$T/review-count" "$T/review-1.argv" "$T/review-2.argv"
hand_head=$(git rev-parse HEAD)
printf 'changed\n' >> tracked; git add tracked; git commit -qm 'hand fix'
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='changed tree + replace-reviewer reaches a review verdict'
check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'Replacement: rerunning Verify on changed tree'; check contains build/logs/task.chain.md 'State: READY'; check count_is agent-agy 0; check count_is agent-deepseek 1; check contains build/logs/task.chain.log 'Verify PASS'
check python3 - "$AGENT_RUNS_DIR/chains/task.pipeline.json" "$AGENT_RUNS_DIR/chains/task.json" <<'PY'
import json, sys
p = json.load(open(sys.argv[1])); r = json.load(open(sys.argv[2]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['verify']['status'] == 'pass' and s['verify']['attempt'] == 2, s['verify']
assert s['review']['status'] == 'pass' and s['review']['attempt'] == 2, s['review']
assert len(r.get('review_attempts', [])) == 2, r.get('review_attempts')
PY
git reset --hard -q "$hand_head"
fi
if case_wanted 'changed tree + failing Verify stops before review'; then
# A changed tree whose Verify fails stops with the Verify result and never launches review.
reset_case; run_chain; : > "$T/calls"; rm -f "$T/review-count" "$T/review-1.argv" "$T/review-2.argv"
printf 'changed\n' >> tracked; CHECK_FAIL=always; export CHECK_FAIL
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset CHECK_FAIL
name='changed tree + failing Verify stops before review'
check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check count_is agent-deepseek 0; check count_is agent-agy 0; check test ! -e "$T/review-count"
git checkout -- tracked
fi
if case_wanted 'fix round refreshes the checkpoint | replacement refuses unknown ID'; then
# A completed fix round saves the post-fix tree as the checkpoint.
reset_case; REVIEW_VERDICT=FIX FIX_PATH=tracked; export REVIEW_VERDICT FIX_PATH; run_chain; unset REVIEW_VERDICT FIX_PATH
name='fix round refreshes the checkpoint'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check entry_tree "$AGENT_RUNS_DIR/chains/task.entry" tracked
"$SOURCE/bin/agent-chain" --replace-reviewer no-such-chain --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement refuses unknown ID'; check test "$swap_code" -eq 2; check contains "$T/swap" 'unknown ID'
fi
suite_done
