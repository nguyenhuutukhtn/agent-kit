#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on stop, replace-pm (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'replace after reviewer-only stop with one fix | replacement respects fix budget (default 1)'; then
# Stopping the review run alone leaves the chain live. Its replacement may fix once.
start_slow_review
rm -f "$AGENT_RUNS_DIR/task-review.run.json"
AGENT_CHAIN_OWNER=task AGENT_RUN_WATCHDOG_INTERVAL=0.1 "$SOURCE/bin/agent-run" task-review --minutes 1 -- bash -c 'sleep 30' >"$T/swap-run" 2>&1 & review_runner=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/task-review.run.json"
"$SOURCE/bin/agent-stop" task-review >"$T/swap-stop" 2>&1 || true
wait "$review_runner" 2>/dev/null || true
REVIEW_VERDICT=FIX; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
wait "$chain_pid" 2>/dev/null || true
name='replace after reviewer-only stop with one fix'; check test "$swap_code" -eq 0; check count_is agent-agy 1; check count_is agent-route 1; check not_contains "$T/swap" 'stop it first'; check contains build/logs/task.chain.md 'READY (1 fix round)'
python3 - "$AGENT_RUNS_DIR/chains/task.json" <<'PYFIXSTATE'
import json,sys
p=sys.argv[1]; r=json.load(open(p)); r.update(state='NEEDS-PM: stopped by agent-stop',phase='done'); json.dump(r,open(p,'w'))
PYFIXSTATE
REVIEW_VERDICT=FIX REVIEW_VERDICT_AFTER_FIX=FIX; export REVIEW_VERDICT REVIEW_VERDICT_AFTER_FIX
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT REVIEW_VERDICT_AFTER_FIX
name='replacement respects fix budget (default 1)'; check test "$swap_code" -eq 6; check count_is agent-route 1; check contains build/logs/task.chain.md 'BLOCK after 1 fix rounds'
fi
if case_wanted 'invalid review target'; then
for target in 0 nope 15; do
 "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek --review-minutes 15 --review-target "$target" -- agent-agy task prompt >"$T/swap" 2>&1; swap_code=$?
 name='invalid review target'; check test "$swap_code" -eq 2
done
unset AGENT_CHAIN_WAIT_POLL_SECONDS
fi
if case_wanted 'finished reviews do not wake waiters and missing review metadata is safe'; then
# A completed review does not wake a waiter with 5, and incomplete old records do not crash.
python3 - "$SOURCE/lib" <<'PYWAITREVIEW' || failed=$((failed+1))
import contextlib, io, sys
from unittest import mock
sys.path.insert(0,sys.argv[1]); import chain_registry as c
base=dict(id='x',state='running',phase='review',root='.',review_over_target=False,review_started='2020-01-01T00:00:00+00:00')
ready=dict(base,state='READY',phase='done',review_over_target=True)
missing=dict(id='x',state='running',phase='review',root='.',review_over_target=True)
for record, expected in [(ready,0),(missing,5)]:
 out=io.StringIO()
 with mock.patch.object(c,'read',return_value=base), mock.patch.object(c,'_read_wait',return_value=(record,record.get(c.chain_state.STATE_FIELD)==c.chain_state.LIFECYCLE_RUNNING)), mock.patch.object(c.runstatus,'read_record',return_value=None), contextlib.redirect_stdout(out):
  result=c.wait(['x'])
 assert result==expected, (result,out.getvalue())
 if expected==5: assert 'reviewer unknown' in out.getvalue() and 'cap unknown' in out.getvalue()
print('ok   finished reviews do not wake waiters and missing review metadata is safe')
PYWAITREVIEW
fi
if case_wanted 'review config validates target against cap'; then
# Validate both key orderings, default target, optional cap, and the config-file diagnostic.
python3 - "$SOURCE/lib" "$T" <<'PYREVIEWCONFIG' || failed=$((failed+1))
import os,sys,tempfile
sys.path.insert(0,sys.argv[1]); import config
with tempfile.TemporaryDirectory(dir=sys.argv[2]) as root:
 path=os.path.join(root,'.agent-kit.toml')
 for content in ('[review]\ntarget_minutes = 10\ncap_minutes = 10\n','[review]\ncap_minutes = 9\ntarget_minutes = 10\n','[review]\ncap_minutes = 8\n'):
  open(path,'w').write(content)
  try: config.load(root,'repo')
  except config.ConfigError as exc: assert path in str(exc) and 'review.target_minutes' in str(exc) and 'review.cap_minutes' in str(exc)
  else: raise AssertionError(content)
 for content in ('[review]\ntarget_minutes = 9\ncap_minutes = 10\n','[review]\ntarget_minutes = 10\ncap_minutes = 0\n'):
  open(path,'w').write(content); config.load(root,'repo')
print('ok   review config validates target against cap')
PYREVIEWCONFIG
fi
if case_wanted 'review activity reads Monitor session'; then
# Activity uses the same Deepcode session selection as the Monitor, including a session with no inbox footer.
python3 - "$SOURCE/lib" "$T" <<'PYACTIVITY' || failed=$((failed+1))
import datetime, hashlib, json, os, sys, time
from unittest import mock
sys.path.insert(0,sys.argv[1]); import chain_registry as c
from agentkit.chain.registry_activity import chain_activity
root=sys.argv[2]; cwd=os.path.join(root,'repo'); project=os.path.join(root,'.deepcode','projects')
name=os.path.basename(cwd)+'-'+hashlib.sha256(cwd.encode()).hexdigest()[:16]
os.makedirs(os.path.join(project,name),exist_ok=True)
p=os.path.join(project,name,'session.jsonl')
with open(p,'w') as f: f.write(json.dumps({'createTime':datetime.datetime.now(datetime.timezone.utc).isoformat()})+'\n')
run=dict(agent='deepcode',cwd=cwd,started=(datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(seconds=10)).isoformat())
record=dict(id='other',root=cwd,logs_root=cwd,review_started=run['started'])
with mock.patch.object(c.runstatus,'read_record',return_value=run), mock.patch.object(c.os.path,'expanduser',return_value=root):
 assert chain_activity(record,c.runstatus).endswith('s ago')
print('ok   review activity reads Monitor session')
PYACTIVITY
fi
if case_wanted 'default budget 1 stops on second review FIX'; then
reset_case; REVIEW_VERDICT=FIX REVIEW_VERDICT_AFTER_FIX=FIX; export REVIEW_VERDICT REVIEW_VERDICT_AFTER_FIX; run_chain; unset REVIEW_VERDICT REVIEW_VERDICT_AFTER_FIX
name='default budget 1 stops on second review FIX'; check test "$code" -eq 6; check count_is agent-route 1; check contains build/logs/task.chain.md 'BLOCK after 1 fix rounds'
fi
if case_wanted 'PM design fix verifies and reviews'; then
# Review verdicts needing PM work can be verified and reviewed again, with the fix round spent.
pm_review_chain DESIGN; printf changed >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek --review-effort high >"$T/swap" 2>&1; swap_code=$?
name='PM design fix verifies and reviews'; check test "$code" -eq 6; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY (1 fix round)'; check contains build/logs/task.chain.md 'Verify PASS'; check contains build/logs/task.chain.md 'Replacement: rerunning Verify after PM fix (NEEDS-PM: design finding)'; check count_is agent-route 0; check test "$(cat "$T/check-count")" -eq 2; check contains build/logs/task-review.attempt-1.out 'DESIGN: decide'; check python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["reviewer"] == "deepseek" and r["review_effort"] == "high"' "$AGENT_RUNS_DIR/chains/task.json"
fi
if case_wanted 'PM design second opinion reruns verify'; then
pm_review_chain DESIGN
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='PM design second opinion reruns verify'; check test "$swap_code" -eq 0; check test "$(cat "$T/check-count")" -eq 2; check contains build/logs/task.chain.md 'State: READY (1 fix round)'
fi
if case_wanted 'PM imprecise fix cannot route again | second PM fix verifies and reviews'; then
pm_review_chain IMPRECISE; printf changed >> tracked; REVIEW_VERDICT=FIX; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='PM imprecise fix cannot route again'; check test "$code" -eq 6; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: BLOCK after 1 fix rounds'; check count_is agent-route 0
printf more >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='second PM fix verifies and reviews'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY (1 fix round)'; check contains build/logs/task.chain.md 'Replacement: rerunning Verify after PM fix (NEEDS-PM: BLOCK after 1 fix rounds)'; check count_is agent-route 0
fi
if case_wanted 'PM fix verify failure stops review | PM fix verify failure preserves fix round'; then
pm_review_chain DESIGN; printf changed >> tracked; CHECK_FAIL=always; export CHECK_FAIL
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset CHECK_FAIL
name='PM fix verify failure stops review'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check count_is agent-route 0; check count_is agent-deepseek 0
printf more >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='PM fix verify failure preserves fix round'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY (1 fix round)'; check test "$(cat "$T/check-count")" -eq 4
fi
if case_wanted 'PM replacement preserves design finding'; then
pm_review_chain DESIGN; REVIEW_VERDICT=DESIGN; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='PM replacement preserves design finding'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: design finding'
fi
if case_wanted 'replacement after coder exit verifies and reviews'; then
# Coder exits leave a checkpoint that permits a hand-resumed tree to be verified.
coder_failed_chain; printf changed >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after coder exit verifies and reviews'; check test "$code" -eq 6; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; check contains build/logs/task.chain.md 'Coder exit: 3'; check contains build/logs/task.chain.md 'Replacement: running Verify after coder exit 3'; check count_is agent-deepseek 1; check count_is agent-agy 1; check entry_coder_failed false; check python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["verify_passed"] is True' "$AGENT_RUNS_DIR/chains/task.entry"
fi
suite_done
