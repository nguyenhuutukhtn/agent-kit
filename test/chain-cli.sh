#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on cli, flow (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
CLI_CASES=(
    'rerun accepts detach and prints pid and log | replace-reviewer accepts detach and prints pid and log'
    'chain route start failure retries once'
    'detached chain survives caller process group'
    'chain verify cap kills a hung line'
    'repo config chain.catch_up off skips catch-up'
    'chain ready on pass | chain reviewer argv | chain prompt carries decisions | single chain unchanged'
    'chain stops on red verify | verify fails twice needs-pm'
    'quick chain skips review'
    'coder go flag validation'
    'chain stops on coder failure'
    'wait --all prints every chain | wait --all includes a chain launched after the wait started | wait --all wakes on a fast-READY later launch'
    'chain case selector'
    'no review excludes review options | no review excludes --review-effort | no review excludes --review-minutes | no review excludes --review-target | no review requires quick | none is not a reviewer | coder command without prompt refused | chain rejects bad coder command'
    'unknown detached reviewer refuses before spawning | detached launch without brief refuses before spawning | wait rejects detach | wait rejects unknown flag | wait rejects missing minutes | wait rejects non-numeric minutes | detached coder command without prompt refuses before spawning'
)
if [[ -z ${CHAIN_CASE:-} && -z ${CLI_CASE_CHILD:-} ]]; then
    jobs=${CLI_CASE_JOBS:-8}
    run_cases_parallel "$SOURCE/test/chain-cli.sh" CLI_CASE_CHILD "$jobs" "${CLI_CASES[@]}"
    suite_done
fi
if case_wanted 'chain case selector'; then
reset_case; sel_out=$(CHAIN_CASE='no review excludes --review-effort' bash "$SOURCE/test/chain-cli.sh" 2>&1); sel_code=$?
name='chain case selector runs a parameterized name'; check test "$sel_code" -eq 0; check test "$(grep -c 'ok .*no review excludes --review-effort' <<<"$sel_out")" -ge 1
sel_out=$(CHAIN_CASE='no such case anywhere' bash "$SOURCE/test/chain-cli.sh" 2>&1); sel_code=$?
name='chain case selector fails on no match'; check test "$sel_code" -eq 3; check test "$(grep -c 'matches no unit' <<<"$sel_out")" -eq 1
fi
if case_wanted 'quick chain skips review'; then
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-agy task prompt >/dev/null 2>&1; code=$?
name='quick chain skips review'; check test "$code" -eq 0; check count_is agent-deepseek 0; check contains build/logs/task.chain.md 'State: READY (no review)'; check contains build/logs/task.chain.md 'review: skipped (Lane: quick)'; check test "$(head -n 1 build/logs/task.chain.md)" = '# Chain task'; check grep -q '"reviewer": "none"' "$AGENT_RUNS_DIR/chains/task.json"
"$SOURCE/bin/agent-chain" --wait task >/dev/null 2>&1; check test "$?" -eq 0
fi
if case_wanted 'coder go flag validation'; then
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-agy task --go prompt >/dev/null 2>&1; agy_code=$?
name='agent-chain accepts agent-agy --go'; check test "$agy_code" -eq 0; check contains "$T/calls" $'agent-agy\ttask\t--go\tprompt'
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-codex task --go prompt >/dev/null 2>&1; codex_code=$?
name='agent-chain accepts agent-codex --go'; check test "$codex_code" -eq 0; check contains "$T/calls" $'agent-codex\ttask\t--go\tprompt'
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-agy task --go >"$T/go-no-prompt" 2>&1; no_prompt_code=$?
name='agent-chain agy --go still requires a prompt'; check test "$no_prompt_code" -eq 2; check contains "$T/go-no-prompt" 'coder command has no prompt'; check count_is agent-agy 0
fi
if case_wanted 'no review excludes review options | no review excludes --review-effort | no review excludes --review-minutes | no review excludes --review-target | no review requires quick | none is not a reviewer | coder command without prompt refused | chain rejects bad coder command'; then
reset_case
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='no review requires quick'; check test "$code" -eq 2; check count_is agent-agy 0
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer none -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='none is not a reviewer'; check test "$code" -eq 2; check count_is agent-agy 0
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task >"$T/no-prompt" 2>&1; code=$?
name='coder command without prompt refused'; check test "$code" -eq 2; check test "$(wc -l < "$T/no-prompt" | tr -d ' ')" -eq 1; check contains "$T/no-prompt" '--brief'; check contains "$T/no-prompt" 'prompt'; check count_is agent-agy 0
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- rm -rf x >/dev/null 2>&1; code=$?; name='chain rejects bad coder command'; check test "$code" -eq 2; check test ! -s "$T/calls"; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-codex OTHER-ID >/dev/null 2>&1; code=$?; check test "$code" -eq 2; check test ! -s "$T/calls"
{ printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review --reviewer deepseek -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='no review excludes review options'; check test "$code" -eq 2; check count_is agent-agy 0
for option in --review-effort --review-minutes --review-target; do
    value=5; [[ $option != --review-effort ]] || value=low
    "$SOURCE/bin/agent-chain" task --brief brief.md --no-review "$option" "$value" -- agent-agy task prompt >/dev/null 2>&1; code=$?
    name="no review excludes $option"; check test "$code" -eq 2; check count_is agent-agy 0
done
fi
if case_wanted 'detached chain survives caller process group'; then
reset_case; rm -f "$AGENT_RUNS_DIR/chains/task.json"
CODER_GATE="$T/coder-gate"; export CODER_GATE; rm -f "$CODER_GATE"
python3 - "$SOURCE/bin/agent-chain" "$T" <<'PYDETACHTEST' || failed=$((failed+1))
import os, signal, subprocess, sys, time
chain, tmp = sys.argv[1:]
out = os.path.join(tmp, 'detach.out')
wrapper = subprocess.Popen(['bash', '-c', '"$1" task --detach --brief brief.md --reviewer deepseek -- agent-agy task prompt > "$2" 2>&1; echo $? > "$3"; sleep 30', 'wrapper', chain, out, os.path.join(tmp, 'detach.code')], start_new_session=True)
try:
    deadline = time.monotonic() + 60
    while not os.path.exists(os.path.join(tmp, 'detach.code')) and time.monotonic() < deadline: time.sleep(.05)
    assert open(os.path.join(tmp, 'detach.code')).read().strip() == '0'
    lines = open(out).read().splitlines()
    assert len(lines) == 1 and lines[0].startswith('agent-chain: task detached pid ') and lines[0].endswith('/build/logs/task.detach.log'), lines
    os.killpg(wrapper.pid, signal.SIGTERM)
    wrapper.wait()
    open(os.environ['CODER_GATE'], 'w').close()
    result = subprocess.run([chain, '--wait', 'task', '--new'], capture_output=True, text=True, timeout=120)
    assert result.returncode == 0 and 'READY' in result.stdout, (result.returncode, result.stdout, result.stderr)
    print('ok   detached chain survives caller process group')
finally:
    if wrapper.poll() is None:
        os.killpg(wrapper.pid, signal.SIGTERM); wrapper.wait()
PYDETACHTEST
unset CODER_GATE
fi
if case_wanted 'unknown detached reviewer refuses before spawning | detached launch without brief refuses before spawning | wait rejects detach | wait rejects unknown flag | wait rejects missing minutes | wait rejects non-numeric minutes | detached coder command without prompt refuses before spawning'; then
reset_case; rm -f "$AGENT_RUNS_DIR/chains/task.json"
"$SOURCE/bin/agent-chain" task --detach --brief brief.md --reviewer unknown -- agent-agy task prompt >"$T/detach-invalid" 2>&1; code=$?
name='unknown detached reviewer refuses before spawning'; check test "$code" -eq 2; check test ! -e "$AGENT_RUNS_DIR/chains/task.json"; check count_is agent-agy 0; check no_detached_chain
"$SOURCE/bin/agent-chain" task --detach --reviewer deepseek -- agent-agy task prompt >"$T/detach-invalid" 2>&1; code=$?
name='detached launch without brief refuses before spawning'; check test "$code" -eq 2; check test ! -e "$AGENT_RUNS_DIR/chains/task.json"; check count_is agent-agy 0; check no_detached_chain
"$SOURCE/bin/agent-chain" --wait task --detach >"$T/detach-invalid" 2>&1; code=$?
name='wait rejects detach'; check test "$code" -eq 2
for spec in 'unknown flag|--wait task --bogus' 'missing minutes|--wait --all --minutes' 'non-numeric minutes|--wait task --minutes abc'; do
    name=${spec%%|*}; args=${spec#*|}
    "$SOURCE/bin/agent-chain" $args >"$T/wait-bad" 2>&1; code=$?
    name="wait rejects $name"; check test "$code" -eq 2; check contains "$T/wait-bad" 'usage:'
done
"$SOURCE/bin/agent-chain" task --detach --brief brief.md --reviewer deepseek -- agent-agy task >"$T/detach-no-prompt" 2>&1; code=$?
name='detached coder command without prompt refuses before spawning'; check test "$code" -eq 2; check test "$(wc -l < "$T/detach-no-prompt" | tr -d ' ')" -eq 1; check contains "$T/detach-no-prompt" '--brief'; check contains "$T/detach-no-prompt" 'prompt'; check test ! -e "$AGENT_RUNS_DIR/chains/task.json"; check count_is agent-agy 0; check no_detached_chain
fi
if case_wanted 'rerun accepts detach and prints pid and log | replace-reviewer accepts detach and prints pid and log'; then
# --rerun and --replace-reviewer share one initial READY chain and accept --detach.
reset_case; run_chain
rm -f "$T/coder-gate"; CODER_GATE="$T/coder-gate" "$SOURCE/bin/agent-chain" --rerun task --detach --from code >"$T/rerun-detach.out" 2>&1; rerun_detach_code=$?
name='rerun accepts detach and prints pid and log'; check test "$rerun_detach_code" -eq 0; check test "$(wc -l < "$T/rerun-detach.out" | tr -d ' ')" -eq 1; check contains "$T/rerun-detach.out" 'agent-chain: task detached pid '; check contains "$T/rerun-detach.out" 'build/logs/task.detach.log'; check test "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state"))' "$AGENT_RUNS_DIR/chains/task.json")" = running
touch "$T/coder-gate"; "$SOURCE/bin/agent-chain" --wait task --new >/dev/null 2>&1; check test "$?" -eq 0
: > "$T/calls"
rm -f "$T/review-gate"; REVIEW_GATE="$T/review-gate" "$SOURCE/bin/agent-chain" --replace-reviewer task --detach --reviewer deepseek >"$T/replace-detach.out" 2>&1; replace_detach_code=$?
name='replace-reviewer accepts detach and prints pid and log'; check test "$replace_detach_code" -eq 0; check test "$(wc -l < "$T/replace-detach.out" | tr -d ' ')" -eq 1; check contains "$T/replace-detach.out" 'agent-chain: task detached pid '; check contains "$T/replace-detach.out" 'build/logs/task.detach.log'; check test "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state"))' "$AGENT_RUNS_DIR/chains/task.json")" = running
touch "$T/review-gate"; "$SOURCE/bin/agent-chain" --wait task --new >/dev/null 2>&1; check test "$?" -eq 0
fi
if case_wanted 'chain route start failure retries once'; then
# Issue #115: a route whose deepcode resume fails at start is retried once.
reset_case; REVIEW_VERDICT=FIX ROUTE_FAIL=once; export REVIEW_VERDICT ROUTE_FAIL; run_chain
name='chain route start failure retries once'; check test "$code" -eq 0; check count_is agent-route 2; check contains build/logs/task.chain.md 'Fix start failed; retrying route'; check contains build/logs/task.chain.md 'READY (1 fix round)'
unset ROUTE_FAIL
fi
if case_wanted 'chain verify cap kills a hung line'; then
reset_case; makebrief 'sleep 600'; AGENT_CHAIN_VERIFY_SECONDS=1; export AGENT_CHAIN_VERIFY_SECONDS; start=$(date +%s); run_chain; elapsed=$(( $(date +%s) - start )); name='chain verify cap kills a hung line'; check test "$code" -eq 6; check test "$elapsed" -lt 120; check no_sleep; check contains build/logs/task.chain.md 'verify timeout: sleep 600'
fi
if case_wanted 'chain ready on pass | chain reviewer argv | chain prompt carries decisions | single chain unchanged'; then
reset_case; run_chain; name='chain ready on pass'; check test "$code" -eq 0; check count_is agent-notify 1; check count_is agent-route 0; check contains build/logs/task.chain.md 'State: READY'; check order_ok
name='chain reviewer argv'; check argv_ok 1 agent-deepseek task-review --role review --effort low --minutes 60
name='chain prompt carries decisions'; check contains "$T/calls" 'do not propose against these'; check contains "$T/calls" 'Signed choice'
name='single chain unchanged'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'chain stops on coder failure'; then
reset_case; CODER_FAIL=3; export CODER_FAIL; run_chain; name='chain stops on coder failure'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: coder exit 3'; check count_is agent-deepseek 0; check count_is agent-notify 1
fi
if case_wanted 'chain stops on red verify | verify fails twice needs-pm'; then
reset_case; CHECK_FAIL=always; export CHECK_FAIL; run_chain; name='chain stops on red verify'; check test "$code" -eq 6; check contains build/logs/task.chain.md '"$T/check"'; check count_is agent-notify 1; check count_is agent-deepseek 0
name='verify fails twice needs-pm'; check test "$code" -eq 6; check test "$(cat "$T/check-count")" -eq 2
fi
if case_wanted 'repo config chain.catch_up off skips catch-up'; then
reset_case
git init -q --bare "$T/bare-catchup.git"
git remote set-url origin "$T/bare-catchup.git"
git push -q --force "$T/bare-catchup.git" main:main
git checkout -qb task-catchup
printf 'task\n' > tracked; git commit -qam 'task work'
git checkout -q main
printf 'base\n' >> tracked; git commit -qam 'main moves'
git update-ref refs/remotes/origin/main main
git push -q --force "$T/bare-catchup.git" main:main
git checkout -q task-catchup
printf '[chain]\ncatch_up = "off"\n' > .agent-kit.toml
export AGENT_TEST_REAL_CONFIG=1
before=$(git rev-parse HEAD); makebrief 'true'; run_chain
name='repo .agent-kit.toml chain.catch_up=off skips catch-up'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'catch-up off (chain.catch_up)'; check test "$(git rev-parse HEAD)" = "$before"; check not_contains build/logs/task.chain.md 'Rebase:'
unset AGENT_TEST_REAL_CONFIG; rm -f .agent-kit.toml; git checkout -q main; git branch -qD task-catchup
fi
if case_wanted 'wait --all prints every chain | wait --all includes a chain launched after the wait started | wait --all wakes on a fast-READY later launch'; then
reset_case; mkdir -p "$AGENT_RUNS_DIR/chains"
python3 - "$SOURCE/bin/agent-chain" "$SOURCE/lib" "$AGENT_RUNS_DIR/chains" "$PWD" <<'PYWAITALL'
import json, os, subprocess, sys, time
chain, lib, chains, cwd = sys.argv[1:]
sys.path.insert(0, lib)
import chain_registry
import datetime
def put(ident, state, started=None):
    rec = dict(id=ident, state=state, root=cwd, started=started or datetime.datetime.now(datetime.timezone.utc).isoformat(), pid=os.getpid(), pid_start=chain_registry.process_start(os.getpid()))
    json.dump(rec, open(os.path.join(chains, ident + '.json'), 'w'))
env = dict(os.environ, AGENT_CHAIN_WAIT_POLL_SECONDS='0.05')
for i in 'AB': put(i, 'running')
put('D', 'NEEDS-PM: old', '2020-01-01T00:00:00+00:00')
w = subprocess.Popen([chain, '--wait', '--all', '--new', '--minutes', '1'], env=env, cwd=cwd, stdout=subprocess.PIPE, text=True)
# No timing dependence: a record started after the wait began is watched whenever the waiter first sees it.
put('C', 'running')
put('B', 'NEEDS-PM: test')
out, _ = w.communicate(timeout=30)
assert w.returncode == 6, (w.returncode, out)
assert 'D' not in out.split() and 'A running' in out and 'B NEEDS-PM: test' in out and 'C running' in out, out
PYWAITALL
name='wait --all prints every chain and includes a later launch'; check test "$?" -eq 0
python3 - "$SOURCE/bin/agent-chain" "$SOURCE/lib" "$AGENT_RUNS_DIR/chains" "$PWD" <<'PYWAITREADY'
import json, os, subprocess, sys, datetime
chain, lib, chains, cwd = sys.argv[1:]
sys.path.insert(0, lib)
import chain_registry
for f in os.listdir(chains): os.remove(os.path.join(chains, f))
def put(ident, state, started=None):
    rec = dict(id=ident, state=state, root=cwd, started=started or datetime.datetime.now(datetime.timezone.utc).isoformat(), pid=os.getpid(), pid_start=chain_registry.process_start(os.getpid()))
    json.dump(rec, open(os.path.join(chains, ident + '.json'), 'w'))
env = dict(os.environ, AGENT_CHAIN_WAIT_POLL_SECONDS='0.05')
put('OLD', 'READY', '2020-01-01T00:00:00+00:00')
w = subprocess.Popen([chain, '--wait', '--all', '--minutes', '1'], env=env, cwd=cwd, stdout=subprocess.PIPE, text=True)
put('FAST', 'READY')  # launched after the wait began, already READY before the first poll
out, _ = w.communicate(timeout=30)
assert w.returncode == 0 and 'FAST READY' in out and 'OLD' not in out.split(), (w.returncode, out)
PYWAITREADY
name='wait --all wakes on a fast-READY later launch'; check test "$?" -eq 0
fi
suite_done
