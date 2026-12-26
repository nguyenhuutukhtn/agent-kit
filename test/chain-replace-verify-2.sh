#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on replace-verify (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
# The capped coder's own edits are already in the recorded entry: the entry carries coder_changed_tree and the tree has not moved since.
flag_coder_changed() { python3 -c 'import json,sys; p=sys.argv[1]; e=json.load(open(p)); e["coder_changed_tree"]=True; json.dump(e,open(p,"w"))' "$AGENT_RUNS_DIR/chains/task.entry"; }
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
if case_wanted 'rerun re-reads edited verify'; then
reset_case; makebrief 'echo old-verify'; run_chain
makebrief 'echo new-verify'
"$SOURCE/bin/agent-chain" --rerun task --from verify >"$T/rr" 2>&1; rr_code=$?
name='rerun --from verify runs the edited Verify command'; check test "$rr_code" -eq 0; check contains build/logs/task.chain.md 'Verify PASS: echo new-verify'
reset_case; makebrief 'echo old-verify'; run_chain; rm -f brief.md
"$SOURCE/bin/agent-chain" --rerun task --from verify >"$T/rr" 2>&1; rr_code=$?
name='rerun --from verify with unreadable brief keeps stored pairs, one warning'; check test "$rr_code" -eq 0; check contains build/logs/task.chain.md 'Verify PASS: echo old-verify'; check test "$(grep -c 'warning: cannot re-read brief' "$T/rr")" -eq 1
fi
if case_wanted 'rerun unreadable brief no-review'; then
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-agy task prompt >/dev/null 2>&1; rm -f brief.md
"$SOURCE/bin/agent-chain" --rerun task --from verify >"$T/rr" 2>&1; rr_code=$?
name='no-review rerun --from verify with unreadable brief keeps stored pairs, one warning'; check test "$rr_code" -eq 0; check not_contains "$T/rr" Traceback; check test "$(grep -c 'warning: cannot re-read brief' "$T/rr")" -eq 1
fi
if case_wanted 'rerun switch reviewer drops effort'; then
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:gpt-x --review-effort high -- agent-agy task prompt >/dev/null 2>&1
AGENT_KIT_MODELS="$T/opencode-go.toml" "$SOURCE/bin/agent-chain" --rerun task --from gate --reviewer opencode:opencode-go >"$T/rr" 2>&1; rr_code=$?
name='rerun switching codex+effort to opencode succeeds'; check test "$rr_code" -eq 0; check not_contains "$T/rr" 'applies only to'
fi
if case_wanted 'rerun keeps reviewer and effort'; then
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:gpt-x --review-effort high -- agent-agy task prompt >/dev/null 2>&1
"$SOURCE/bin/agent-chain" --rerun task --from gate >"$T/rr" 2>&1; rr_code=$?
name='rerun without flags keeps reviewer and effort'; check test "$rr_code" -eq 0; python3 -c 'import json,sys; e=json.load(open(sys.argv[1])); assert e["reviewer"]=="codex:gpt-x" and e["effort"]=="high" and e["effort_given"] is True' "$AGENT_RUNS_DIR/chains/task.entry"; check test $? -eq 0
fi
if case_wanted 'cap-continue on retry and async paths'; then
for path in retry async; do
reset_case; export VERIFY_RETRY_MIN=0 REVIEW_VERDICT=FIX FIX_PATH=tracked
if [[ $path == retry ]]; then export ROUTE_EXIT=124 ROUTE_FAIL=deepcode; else export STATUS_EXIT=1 STATUS_LINE='task exit 124'; fi
makebrief 'cat tracked >/dev/null'; run_chain; unset REVIEW_VERDICT FIX_PATH ROUTE_EXIT STATUS_EXIT STATUS_LINE ROUTE_FAIL
name="fix cap on $path path goes to Verify"; check not_contains build/logs/task.chain.md 'State: NEEDS-PM: fix failed'; check not_contains build/logs/task.chain.md 'route failed'; check test "$(grep -c '^Verify PASS' build/logs/task.chain.md)" -ge 2
done
fi
if case_wanted 'async fix worker plain failure'; then
reset_case; export VERIFY_RETRY_MIN=0 REVIEW_VERDICT=FIX FIX_PATH=tracked STATUS_EXIT=1 STATUS_LINE='task exit 1'
makebrief 'cat tracked >/dev/null'; run_chain; unset REVIEW_VERDICT FIX_PATH STATUS_EXIT STATUS_LINE
name='async fix worker exit 1 with a changed tree is fix failed'; check contains build/logs/task.chain.md 'State: NEEDS-PM: fix failed'; check test "$(grep -c '^Verify PASS' build/logs/task.chain.md)" -eq 1
fi
if case_wanted 'rerun after capped coder'; then
coder_failed_chain 124
"$SOURCE/bin/agent-chain" --rerun task --from verify >"$T/rr" 2>&1; rr_code=$?
name='rerun --from verify with unchanged tree after cap still refuses'; check test "$rr_code" -ne 0
coder_failed_chain 124; printf changed >> tracked
"$SOURCE/bin/agent-chain" --rerun task --from verify >"$T/rr" 2>&1; rr_code=$?
name='rerun --from verify after capped coder with changed tree proceeds'; check test "$rr_code" -eq 0; check not_contains "$T/rr" 'has not passed'
coder_failed_chain 124; flag_coder_changed
"$SOURCE/bin/agent-chain" --rerun task --from verify >"$T/rr" 2>&1; rr_code=$?
name='rerun --from verify after cap where the coder itself edited proceeds'; check test "$rr_code" -eq 0; check not_contains "$T/rr" 'has not passed'; check contains build/logs/task.chain.md 'Verify PASS'
fi
if case_wanted 'replace after capped coder'; then
coder_failed_chain 124
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replace after cap with unchanged tree refuses'; check test "$swap_code" -eq 2; check count_is agent-deepseek 0
printf changed >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replace after cap with changed tree proceeds to Verify'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'
git checkout -- tracked
coder_failed_chain 124; flag_coder_changed
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replace after cap where the coder itself edited proceeds to Verify'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; check not_contains "$T/swap" 'left the tree unchanged'
fi
suite_done
