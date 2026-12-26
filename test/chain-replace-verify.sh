#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on replace-pm, replace-verify (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'replacement after coder exit red verify needs pm'; then
coder_failed_chain; CHECK_FAIL=always; export CHECK_FAIL
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset CHECK_FAIL
name='replacement after coder exit red verify needs pm'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check count_is agent-deepseek 0; check entry_coder_failed true
printf changed >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'replacement after coder interrupted reviews'; then
coder_failed_chain 7
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after coder interrupted reviews'; check test "$code" -eq 6; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; check contains build/logs/task.chain.md 'Coder exit: 7'
fi
if case_wanted 'replacement after coder exit FIX routes one round'; then
coder_failed_chain; REVIEW_VERDICT=FIX; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='replacement after coder exit FIX routes one round'; check test "$swap_code" -eq 0; check count_is agent-route 1; check contains build/logs/task.chain.md 'READY (1 fix round)'
fi
if case_wanted 'coder exit entry without coder_failed is refused'; then
coder_failed_chain
python3 - "$AGENT_RUNS_DIR/chains/task.entry" <<'PYLEGACYCODER'
import json,sys
p=sys.argv[1]; entry=json.load(open(p)); del entry['coder_failed']; json.dump(entry,open(p,'w'))
PYLEGACYCODER
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='coder exit entry without coder_failed is refused'; check test "$swap_code" -eq 2; check count_is agent-deepseek 0
fi
if case_wanted 'replacement after verify failed reruns verify and reviews'; then
# Failed initial Verify retains a checkpoint for replacement on the unchanged tree.
failed_verify_chain
name='replacement after verify failed reruns verify and reviews'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check entry_verified false
touch "$T/verify-green"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
check test "$swap_code" -eq 0; check contains build/logs/task.chain.log 'Replacement: rerunning Verify after verify failed'; check contains build/logs/task.chain.md 'State: READY'; check count_is agent-deepseek 1; check count_is agent-agy 1; check entry_verified true
fi
if case_wanted 'replacement after verify failed reverify writes owned file'; then
reset_case; rm -f "$T/verify-green"
printf 'Owns: `tracked`\n\n## Verify\n- test -f "$T/verify-green" && echo reverified >> tracked\n' > brief.md
run_chain; touch "$T/verify-green"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after verify failed reverify writes owned file'; check test "$code" -eq 6; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; check not_contains build/logs/task.chain.md 'reviewer changed the tree'
check python3 -c 'import hashlib,json,sys; p=sys.argv[2]; digest=hashlib.sha256(b"file:0:"); digest.update(open(p,"rb").read()); assert json.load(open(sys.argv[1]))["tree"]["files"][p] == digest.hexdigest()' "$AGENT_RUNS_DIR/chains/task.entry" tracked
fi
if case_wanted 'replacement after verify failed red verify needs pm'; then
failed_verify_chain
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after verify failed red verify needs pm'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check count_is agent-deepseek 0; check entry_verified false
touch "$T/verify-green"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
check test "$swap_code" -eq 0; check entry_verified true
fi
if case_wanted 'replacement after verify failed keeps one fix round'; then
failed_verify_chain; touch "$T/verify-green"
REVIEW_VERDICT=FIX; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='replacement after verify failed keeps one fix round'; check test "$swap_code" -eq 0; check count_is agent-route 1; check contains build/logs/task.chain.md 'READY (1 fix round)'
fi
suite_done
