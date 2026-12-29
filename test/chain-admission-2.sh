#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on admission, owns, stop (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
ADMISSION_CASES=(
    'review target wakes once | replacement refuses verify | replacement refuses fix | replacement refuses invalid reviewer | live replacement marker respected | replace live review with stale marker | review config honored | review config target and cap are honored | replacement consumes one admission slot | review prompt source starts at the left margin'
    'live chain refuses manual run | live chain allows unrelated hyphenated run | codex launch and resume obey chain owner | chain owner refusal leaves outputs agent-claude | chain owner refusal leaves outputs agent-codex | chain owner respects owned run ids | chain owner permits its launches | replacement refuses coding | replacement refuses before Verify | stop chain in coding | finished chain does not own id'
    'stop chain in review | replace stopped chain with dead marker owner'
    'agent-chain refuses second live chain on same agy account'
    'resumed coder missing record uses tool default and starts'
    'resumed coder explicit model beats record and keeps recorded provider'
    'differing provider stops model carry'
    'review owns edit reports path'
    'review outside commit preserves owns'
    'empty HEAD change preserves owns'
    'missing review registry is infrastructure failure'
    'stop orphan review without live chain'
    'registry admission serialization | wait returns on first needs-pm | wait returns when all ready | wait unknown ID prints no such chain once and exits 7'
)
if [[ -z ${CHAIN_CASE:-} && -z ${ADMISSION_CASE_CHILD:-} ]]; then
    jobs=${ADMISSION_CASE_JOBS:-8}
    run_cases_parallel "$SOURCE/test/chain-admission-2.sh" ADMISSION_CASE_CHILD "$jobs" "${ADMISSION_CASES[@]}"
    suite_done
fi
if case_wanted 'resumed coder missing record uses tool default and starts'; then
# Missing run record falls back to tool default and chain starts.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last "x" >"$T/resume-missing.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder missing record uses tool default and starts'; check test "$resume_code" -eq 0; check test -z "$task_pool"
fi
if case_wanted 'resumed coder explicit model beats record and keeps recorded provider'; then
# Explicit --model on the coder line beats the record and keeps recorded provider.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"; mkdir -p "$AGENT_RUNS_DIR"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'gpt-6-luna', 'provider': 'vercel', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last --model minimax/minimax-m3.1-flash "x" >"$T/resume-explicit.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool"))' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder explicit model beats record and keeps recorded provider'; check test "$resume_code" -eq 0; check test "$task_pool" = "vercel"
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"
fi
if case_wanted 'differing provider stops model carry'; then
# Differing --provider on coder line stops recorded model carry.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"; mkdir -p "$AGENT_RUNS_DIR"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'minimax/minimax-m3.1-flash', 'provider': 'vercel', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last --provider other "x" >"$T/resume-differing.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='differing provider stops model carry'; check test "$resume_code" -eq 0; check test -z "$task_pool"
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"
fi
if case_wanted 'registry admission serialization | wait returns on first needs-pm | wait returns when all ready | wait unknown ID prints no such chain once and exits 7'; then
# Smoke for hostlock admission serialization and agent-chain --wait CLI; policy matrix lives in test_chain_registry.py.
python3 - "$SOURCE" "$T" <<'PYTEST' || failed=$((failed+1))
import json, os, shutil, subprocess, sys
source, tmp = sys.argv[1:]
lib = os.path.join(source, 'lib')
runs = os.path.join(tmp, 'parallel-runs')
env = dict(os.environ, AGENT_RUNS_DIR=runs, AGENT_CHAIN_WAIT_REGISTER_SECONDS='0')
registry = os.path.join(lib, 'chain_registry.py')
lock = os.path.join(lib, 'hostlock.py')
os.makedirs(runs, exist_ok=True)
brief = os.path.join(tmp, 'pc.md')
open(brief, 'w').write('# Brief\nOwns: `other/file`\n\n## Goal\n')
failures = []
def check(name, condition):
    print(('ok   ' if condition else 'FAIL ') + name, flush=True)
    if not condition: failures.append(name)
processes = [
    subprocess.Popen([sys.executable, lock, 'run', 'chains', '--', sys.executable, registry, 'admit', ident, '/repo', '/' + ident, str(os.getpid()), ident, brief, '1'], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    for ident in ('A', 'B')
]
check('registry admission serialization', sorted(p.wait() for p in processes) == [0, 2])
shutil.rmtree(os.path.join(runs, 'chains'), ignore_errors=True)
os.makedirs(os.path.join(runs, 'chains'), exist_ok=True)
lstart = subprocess.check_output(['ps', '-o', 'lstart=', '-p', str(os.getpid())], text=True, env=dict(os.environ, LC_ALL='C')).strip()
def state(ident, value):
    json.dump(dict(id=ident, root=tmp, state=value, pid=os.getpid(), pid_start=lstart), open(os.path.join(runs, 'chains', ident + '.json'), 'w'))
state('A', 'NEEDS-PM: failed'); state('B', 'running')
check('wait returns on first needs-pm', subprocess.run([sys.executable, registry, 'wait', 'A', 'B', '--minutes', '1'], env=env, capture_output=True, timeout=5).returncode == 6)
state('A', 'READY'); state('B', 'READY (1 fix round)')
check('wait returns when all ready', subprocess.run([sys.executable, registry, 'wait', 'A', 'B', '--minutes', '1'], env=env, capture_output=True, timeout=5).returncode == 0)
r = subprocess.run([os.path.join(source, 'bin', 'agent-chain'), '--wait', 'NOPE'], env=env, capture_output=True, timeout=5)
check('wait unknown ID prints no such chain once and exits 7', r.returncode == 7 and r.stderr.decode().splitlines() == ['no such chain NOPE'])
sys.exit(bool(failures))
PYTEST
fi
if case_wanted 'agent-chain refuses second live chain on same agy account'; then
# ---- AK-parallel-chains: agent-chain extracts --account and enforces per-account admission ----
reset_case
cat > "$T/agy-acc.toml" <<'EOF'
[model.agy-hydrogen-high]
accounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]
EOF
printf 'Owns: `a.txt`\nLane: quick\n\n## Verify\n- true\n' > "$T/brief-acc1.md"
printf 'Owns: `b.txt`\nLane: quick\n\n## Verify\n- true\n' > "$T/brief-acc2.md"
mkdir -p "$T/wt-acc2"
git worktree add -q -b task/acc2 "$T/wt-acc2" HEAD
rm -f "$T/acc-gate"; CODER_GATE="$T/acc-gate" AGENT_KIT_MODELS="$T/agy-acc.toml" "$SOURCE/bin/agent-chain" acc-task1 --brief "$T/brief-acc1.md" --no-review -- agent-agy acc-task1 --model gemini-4-hydrogen-high --account acc2 prompt >"$T/acc1.out" 2>"$T/acc1.err" & acc1_pid=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/chains/acc-task1.json"
(cd "$T/wt-acc2" && AGENT_KIT_MODELS="$T/agy-acc.toml" "$SOURCE/bin/agent-chain" acc-task2 --brief "$T/brief-acc2.md" --no-review -- agent-agy acc-task2 --model gemini-4-hydrogen-high --account acc2 prompt >"$T/acc2.out" 2>"$T/acc2.err"); acc2_rc=$?
name='agent-chain refuses second live chain on same agy account'; check test "$acc2_rc" -eq 2; check contains "$T/acc2.err" 'acc2'; check contains "$T/acc2.err" 'acc-task1'
"$SOURCE/bin/agent-stop" acc-task1 >/dev/null 2>&1 || true
wait "$acc1_pid" 2>/dev/null || true
git worktree remove --force "$T/wt-acc2" >/dev/null 2>&1 || true
fi
if case_wanted 'review owns edit reports path'; then
# Owns snapshots compare actual content, including across commits.
reset_case; rm -f build/tasks/task.json; printf 'Owns: `tracked`\n\n## Verify\n- true\n' > brief.md
CHANGE_TREE=1; export CHANGE_TREE; run_chain
name='review owns edit reports path'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'Changed during review: tracked'
fi
if case_wanted 'review outside commit preserves owns'; then
reset_case; printf 'Owns: `tracked`\n\n## Verify\n- true\n' > brief.md
OUTSIDE_CHANGE=1; export OUTSIDE_CHANGE; run_chain; unset OUTSIDE_CHANGE
name='review outside commit preserves owns'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'Tree outside Owns changed during review: outside-review'
rm -f outside-review
fi
if case_wanted 'empty HEAD change preserves owns'; then
reset_case; printf 'Owns: `tracked`\n\n## Verify\n- true\n' > brief.md
EMPTY_COMMIT=1; export EMPTY_COMMIT; run_chain; unset EMPTY_COMMIT
name='empty HEAD change preserves owns'; check test "$code" -eq 0; check not_contains build/logs/task.chain.md 'Tree outside Owns changed during review:'
git reset -q --hard HEAD~1
fi
if case_wanted 'missing review registry is infrastructure failure'; then
reset_case; REMOVE_CHAIN_RECORD=1; export REMOVE_CHAIN_RECORD; run_chain; unset REMOVE_CHAIN_RECORD
name='missing review registry is infrastructure failure'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot read tree'
fi
if case_wanted 'live chain refuses manual run | live chain allows unrelated hyphenated run | codex launch and resume obey chain owner | chain owner refusal leaves outputs agent-claude | chain owner refusal leaves outputs agent-codex | chain owner respects owned run ids | chain owner permits its launches | replacement refuses coding | replacement refuses before Verify | stop chain in coding | finished chain does not own id'; then
# A real chain record guards manual run IDs, and stopping prevents the next stage.
reset_case; CODER_GATE="$T/coder-gate"; export CODER_GATE; rm -f "$CODER_GATE"
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stop-chain.out" 2>&1 & chain_pid=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/chains/task.json"; wait_for 60 test -s "$T/calls"
for run_id in task task-review; do
 "$SOURCE/bin/agent-run" "$run_id" -- true >"$T/owner.out" 2>&1; owner_code=$?
 name='live chain refuses manual run'; check test "$owner_code" -eq 75; check contains "$T/owner.out" 'agent-chain task is running'; check test ! -e "$AGENT_RUNS_DIR/$run_id.run.json"
done
"$SOURCE/bin/agent-run" task-e2e -- true >"$T/owner-e2e.out" 2>&1; e2e_code=$?
name='live chain allows unrelated hyphenated run'; check test "$e2e_code" -eq 0; check test -e "$AGENT_RUNS_DIR/task-e2e.run.json"
rm -f "$AGENT_RUNS_DIR/task-e2e.run.json"
for mode in fresh resume; do
 args=(); [[ $mode == resume ]] && args=(--resume session123)
 "$SOURCE/bin/agent-codex" task-review "${args[@]+"${args[@]}"}" prompt >"$T/owner-wrapper.out" 2>&1; owner_code=$?
 name='codex launch and resume obey chain owner'; check test "$owner_code" -eq 75; check contains "$T/owner-wrapper.out" 'agent-chain task is running'; check test ! -e "$AGENT_RUNS_DIR/task-review.run.json"
done
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/claude"; chmod +x "$T/bin/claude"
printf 'keep output\n' > build/logs/task-review.out
printf 'keep log\n' > build/logs/task-review.log
cp build/logs/task-review.out "$T/owner-expected.out"; cp build/logs/task-review.log "$T/owner-expected.log"
for wrapper in agent-claude agent-codex; do
 "$SOURCE/bin/$wrapper" task-review prompt >"$T/owner-wrapper.out" 2>&1; owner_code=$?
 name="chain owner refusal leaves outputs $wrapper"; check test "$owner_code" -eq 75; check contains "$T/owner-wrapper.out" 'is running (phase'; check cmp -s "$T/owner-expected.out" build/logs/task-review.out; check cmp -s "$T/owner-expected.log" build/logs/task-review.log
done
for run_id in task2 taskX-review task-e2e; do
 python3 "$SOURCE/lib/chain_registry.py" owner "$run_id"; owner_code=$?
 name='chain owner respects owned run ids'; check test "$owner_code" -eq 0
done
AGENT_CHAIN_OWNER=task python3 "$SOURCE/lib/chain_registry.py" owner task-review; owner_code=$?
name='chain owner permits its launches'; check test "$owner_code" -eq 0
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement refuses coding'; check test "$swap_code" -eq 2; check contains "$T/swap" 'phase coding'
"$SOURCE/bin/agent-stop" task >"$T/stop.out" 2>&1; stop_code=$?; wait "$chain_pid" 2>/dev/null || true; unset CODER_GATE
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement refuses before Verify'; check test "$swap_code" -eq 2; check contains "$T/swap" 'never passed Verify'
name='stop chain in coding'; check test "$stop_code" -eq 0; check contains "$T/stop.out" 'stopped chain task'; check contains build/logs/task.chain.md 'State: NEEDS-PM: stopped by agent-stop'; check count_is agent-deepseek 0
python3 "$SOURCE/lib/chain_registry.py" owner task; owner_code=$?
name='finished chain does not own id'; check test "$owner_code" -eq 0
"$SOURCE/bin/agent-chain" --wait task >"$T/stopped-wait" 2>&1; wait_code=$?; check test "$wait_code" -eq 6; check contains "$T/stopped-wait" 'task NEEDS-PM: stopped by agent-stop'
fi
if case_wanted 'stop chain in review | replace stopped chain with dead marker owner'; then
reset_case; REVIEW_GATE="$T/review-hold"; export REVIEW_GATE; rm -f "$REVIEW_GATE"
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stop-review.out" 2>&1 & chain_pid=$!
wait_for 60 test -f "$T/review-count"
AGENT_CHAIN_OWNER=task "$SOURCE/bin/agent-run" task-review --minutes 1 -- bash -c 'sleep 30' >"$T/review-run.out" 2>&1 & review_runner=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/task-review.run.json"
review_pid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$AGENT_RUNS_DIR/task-review.run.json")
"$SOURCE/bin/agent-stop" task >"$T/stop.out" 2>&1; stop_code=$?; wait "$chain_pid" 2>/dev/null || true; unset REVIEW_GATE
wait "$review_runner" 2>/dev/null || true
name='stop chain in review'; check test "$stop_code" -eq 0; check contains "$T/stop.out" 'stopped task-review (pid '; check not_running "$review_pid"; check contains build/logs/task.chain.md 'State: NEEDS-PM: stopped by agent-stop'; sleep 0.2 # negative settle: no second review may start after the stop (load can only hide a bug, not fake one)
check test "$(cat "$T/review-count")" -eq 1; check count_is agent-route 0
# Replace the just-stopped chain and preserve its actual stop time.
STOP_END=$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["review_attempts"][-1]["end_reason"] == "stopped"; print(r["review_attempts"][-1]["end"])' "$AGENT_RUNS_DIR/chains/task.json") || failed=$((failed+1))
mkdir "$AGENT_RUNS_DIR/chains/task.replacing"
printf '[99999999,"old process"]\n' > "$AGENT_RUNS_DIR/chains/task.replacing/owner"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='replace stopped chain with dead marker owner'; check test "$STOP_END" = "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["review_attempts"][0]["end"])' "$AGENT_RUNS_DIR/chains/task.json")"; check test "$swap_code" -eq 0; check count_is agent-agy 1; check contains build/logs/task.chain.md 'State: READY'; check contains build/logs/task.chain.md 'stopped'; check test ! -e "$AGENT_RUNS_DIR/chains/task.replacing"
fi
if case_wanted 'stop orphan review without live chain'; then
# An orphaned review run is still stopped when its chain is gone.
"$SOURCE/bin/agent-run" orphan-review --minutes 1 -- bash -c 'sleep 30' >"$T/orphan.out" 2>&1 & orphan_runner=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/orphan-review.run.json"
orphan_pid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$AGENT_RUNS_DIR/orphan-review.run.json")
"$SOURCE/bin/agent-stop" orphan >"$T/orphan-stop.out" 2>&1; orphan_code=$?; wait "$orphan_runner" 2>/dev/null || true
name='stop orphan review without live chain'; check contains "$T/orphan-stop.out" 'no run file for orphan'; check contains "$T/orphan-stop.out" 'stopped orphan-review (pid '; check not_running "$orphan_pid"
fi
if case_wanted 'review target wakes once | replacement refuses verify | replacement refuses fix | replacement refuses invalid reviewer | live replacement marker respected | replace live review with stale marker | review config honored | review config target and cap are honored | replacement consumes one admission slot | review prompt source starts at the left margin'; then
# Share the live replacement scenarios; the reviewer gate avoids fixed sleeps.
export AGENT_CHAIN_WAIT_POLL_SECONDS=0.2
printf '[review]\ntarget_minutes = 3\ncap_minutes = 8\n' > .agent-kit.toml
START_TARGET_WAIT=1 AGENT_CHAIN_REVIEW_TARGET_SECONDS=0.5 AGENT_TEST_REAL_CONFIG=1
export START_TARGET_WAIT AGENT_CHAIN_REVIEW_TARGET_SECONDS AGENT_TEST_REAL_CONFIG
start_slow_review
unset START_TARGET_WAIT AGENT_CHAIN_REVIEW_TARGET_SECONDS
wait "$target_wait_pid"; target_wait_code=$?
name='review target wakes once'; check test "$target_wait_code" -eq 5; check contains "$T/target-wait" 'review over target: task reviewer deepseek'; check contains "$T/target-wait" 'agent-chain --replace-reviewer task --reviewer deepseek'; check test "$(grep -c '^agent-notify' "$T/calls")" -eq 1
python3 - "$AGENT_RUNS_DIR/chains/task.json" <<'PYTARGET' || failed=$((failed+1))
import json,sys
r=json.load(open(sys.argv[1])); assert r['review_over_target'] and 'over target' in r['phase_detail'] and r['review_target']==3 and r['review_cap']==8
print('ok   review config target and cap are honored')
PYTARGET
"$SOURCE/bin/agent-chain" --wait task >"$T/swap-wait" 2>&1 & wait_pid=$!
# Negative check: the waiter must still be waiting while the reviewer is held (a settle, not a condition, so load can only hide a bug, never fake one).
sleep 0.2
check kill -0 "$wait_pid"
# Refusals must not stop the live reviewer or alter its record.
for phase in verify fix; do
 python3 "$SOURCE/lib/chain_registry.py" phase task "$phase"
 "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
 name="replacement refuses $phase"; check test "$swap_code" -eq 2; check contains "$T/swap" "phase $phase"
done
python3 "$SOURCE/lib/chain_registry.py" phase task review
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer codex:deepseek-flash >"$T/swap" 2>&1; swap_code=$?
name='replacement refuses invalid reviewer'; check test "$swap_code" -eq 2; check contains "$T/swap" 'agent-chain: --reviewer'
# A live marker is respected; a dead or recycled owner can be reclaimed.
mkdir "$AGENT_RUNS_DIR/chains/task.replacing"
python3 - "$SOURCE/lib" "$$" "$AGENT_RUNS_DIR/chains/task.replacing/owner" <<'PYOWNER'
import json,sys
sys.path.insert(0,sys.argv[1]); import chain_registry
pid=int(sys.argv[2]); json.dump([pid,chain_registry.process_start(pid)],open(sys.argv[3],'w'))
PYOWNER
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='live replacement marker respected'; check test "$swap_code" -eq 2; check contains "$T/swap" 'replacement already in progress'; check kill -0 "$chain_pid"
printf '[%s,"old process"]\n' "$$" > "$AGENT_RUNS_DIR/chains/task.replacing/owner"
python3 - <<'PYLOG'
with open('build/logs/task-review.log','w') as f:
 for n in range(250): f.write('line %03d\n' % n)
PYLOG
AGENT_CHAIN_REVIEW_TARGET_SECONDS=30 REVIEW_GATE="$T/review-release" "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer codex:gpt-x >"$T/swap" 2>&1 & swap_pid=$!
wait_for 60 test -s "$T/review-2.argv"
python3 - "$SOURCE/lib" "$AGENT_RUNS_DIR/chains/task.json" "$$" "$T" <<'PYREPLACEDADMISSION' || failed=$((failed+1))
import json,os,subprocess,sys
lib,path,pid,tmp=sys.argv[1:]; record=json.load(open(path))
assert record['state']=='running' and record['phase']=='review' and record['reviewer'].startswith('codex:')
result=subprocess.run([sys.executable,os.path.join(lib,'chain_registry.py'),'admit','other',record['repo'],os.path.join(tmp,'other'),pid,'other',record['brief'],'1',record['logs_root']],capture_output=True,text=True)
assert result.returncode==2 and 'pm.max_workers=1' in result.stderr, result.stderr
print('ok   replacement consumes one admission slot')
PYREPLACEDADMISSION
touch "$T/review-release"
wait "$swap_pid"; swap_code=$?
wait "$chain_pid" 2>/dev/null || true; wait "$wait_pid"; wait_code=$?
name='replace live review with stale marker'; check test "$swap_code" -eq 0; check test "$wait_code" -eq 0; check count_is agent-agy 1; check count_is agent-codex 1; check count_is agent-notify 2; check contains build/logs/task.chain.md 'Verify PASS'; check contains build/logs/task.chain.md 'Review attempts:'; check contains build/logs/task.chain.md 'replaced'; check contains build/logs/task-review.attempt-1.out 'in progress'; check contains build/logs/task-review.attempt-1.log 'line 050'; check not_contains build/logs/task-review.attempt-1.log 'line 049'; check contains build/logs/task.chain.md 'State: READY'; check test ! -e "$AGENT_RUNS_DIR/chains/task.replacing"
python3 - "$T/review-1.argv" <<'PYPROMPT' || failed=$((failed+1))
import sys
args=open(sys.argv[1],'rb').read().decode().split('\0')
assert '\nreview git diff ' in args[-2] and '\n review git diff ' not in args[-2]
print('ok   review prompt source starts at the left margin')
PYPROMPT
name='review config honored'; check contains "$T/calls" 'finish within 3 minutes'; check argv_ok 1 agent-deepseek task-review --role review --effort low --minutes 8
unset AGENT_TEST_REAL_CONFIG
rm -f .agent-kit.toml
fi
suite_done
