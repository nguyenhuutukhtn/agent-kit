#!/usr/bin/env bash
export AGENT_KIT_JAIL=off
set -uo pipefail
SOURCE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/chain-test.XXXXXX")
export AGENT_AGY_ACCOUNTS_DIR="$T/no-agy-accounts"  # never see the host's real extra agy accounts
export AGENT_KIT_NO_ADDENDUM=1  # launchers skip the registry prompt addendum (tested in test/addendum.sh)
export AGENT_AGY_NO_MODEL_CHECK=1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/repo"
export T SOURCE
export AGENT_RUNS_DIR="$T/runs"
export AGENT_KIT_CACHE="$T/cache"  # never read the host provider-health cache
export AGENT_KIT_MODELS="$T/no-model-override.toml"
export AGENT_KIT_NOW=2026-11-26T11:00:00Z
cd "$T/repo" || exit 1
git init -q
git config user.email test@example.com
git config user.name test
printf initial > tracked
git add tracked
git commit -qm initial
git branch -M main
git remote add origin "$T/repo"
git update-ref refs/remotes/origin/main HEAD
cat > "$T/bin/agent-kit" <<'SH'
#!/usr/bin/env bash
if [[ ${AGENT_TEST_REAL_CONFIG:-} == 1 && $1 == config && ( $2 == review.* || $2 == --review-settings || $2 == chain.* ) ]]; then exec python3 "$SOURCE/lib/config.py" "$2"; fi
case $1 in root) pwd; [[ ${2:-} != --both ]] || echo repo;; config) if [[ $2 == pm.max_workers ]]; then echo "${MAX_WORKERS:-0}"; elif [[ $2 == chain.max_fix_rounds ]]; then echo "${MAX_FIX_ROUNDS:-1}"; elif [[ $2 == review.shell ]]; then echo "${REVIEW_SHELL:-false}"; elif [[ $2 == repo.check ]]; then echo ""; elif [[ $2 == agents.allowed ]]; then printf "codex\nclaude\n"; else echo main; fi;; esac
SH
cat > "$T/bin/fake" <<'SH'
#!/usr/bin/env bash
name=${0##*/}
if [[ ( $name == agent-deepseek || $name == agent-codex || $name == agent-claude || $name == agent-agy || $name == agent-opencode ) && $1 == task-review ]]; then
  count=0; [[ -f "$T/review-count" ]] && count=$(cat "$T/review-count")
  count=$((count + 1)); echo "$count" > "$T/review-count"
  printf '%s\0' "$name" "$@" > "$T/review-$count.argv"
fi
printf '%s' "$name" >> "$T/calls"
for arg in "$@"; do printf '\t%s' "$arg" >> "$T/calls"; done
printf '\n' >> "$T/calls"
case $name in
 agent-agy|agent-deepseek|agent-codex|agent-claude|agent-opencode)
  if [[ ( $name == agent-agy || $name == agent-claude || $name == agent-opencode ) && $1 != task-review ]]; then
    if [[ ${CAPTURE_PHASE:-0} == 1 ]]; then cat "$AGENT_RUNS_DIR/chains/$1.json" > "$T/coder-phase.json"; fi
    [[ -z ${CODER_SLEEP:-} ]] || sleep "$CODER_SLEEP"
    if [[ -n ${REMOVE_CODER_DIR:-} ]]; then mv "$REMOVE_CODER_DIR" "$REMOVE_CODER_DIR.gone"; fi
    exit "${CODER_FAIL:-0}"
  fi
  if [[ -n ${REMOVE_REVIEW_DIR:-} ]]; then mv "$REMOVE_REVIEW_DIR" "$REMOVE_REVIEW_DIR.gone"; fi
  if [[ ${REMOVE_CHAIN_RECORD:-0} == 1 ]]; then rm -f "$AGENT_RUNS_DIR/chains/task.json"; fi
  if [[ ${CHANGE_TREE:-0} == 1 ]]; then echo changed >> "${CHANGE_PATH:-tracked}"; fi
  if [[ ${OUTSIDE_CHANGE:-0} == 1 ]]; then echo outside > outside-review; fi
  if [[ ${EMPTY_COMMIT:-0} == 1 ]]; then git commit --allow-empty -qm outside; fi
  if [[ -n ${REVIEW_SLEEP:-} ]]; then printf "in progress\n" > "build/logs/$1.out"; printf "review in progress\n" >> "build/logs/$1.log"; sleep "$REVIEW_SLEEP"; fi
  if [[ -n ${REVIEW_GATE:-} ]]; then
    printf "in progress\n" > "build/logs/$1.out"; printf "review in progress\n" >> "build/logs/$1.log"
    while [[ ! -e $REVIEW_GATE ]]; do sleep 0.2; done
  fi
  # A start-failing reviewer writes the provider error and a FAILED marker to the log and stops:
  # no session line, no verdict. REVIEW_START_FAIL=always fails the fresh retry too.
  if [[ -n ${REVIEW_START_FAIL:-} ]]; then
    fresh=0; [[ -f "$T/review-started" ]] || fresh=1; : >"$T/review-started"
    if [[ $fresh == 1 || $REVIEW_START_FAIL == always ]]; then
      printf 'Execution failed before a session was created.\n' >>"build/logs/$1.log"
      printf 'Execution failed before a session was created.\nFAILED: deepcode start failed (no session created)\n' >"build/logs/$1.out"
      exit 1
    fi
  fi
  # A reviewer that ran but recorded no session and no FAILED marker: no verdict, nothing to resume,
  # and no start failure to retry.
  if [[ -n ${REVIEW_NO_SESSION:-} ]]; then
    printf 'I did not get to a verdict.\n' >"build/logs/$1.out"
    exit 0
  fi
  if [[ " $* " == *' --resume '* ]]; then
    verdict=${RESUME_VERDICT:-none}
    if [[ ${DOWN_ON_RESUME:-0} == 1 ]]; then python3 "$SOURCE/lib/provider.py" mark-down --name default --reason timeout; fi
  elif [[ ${DOWN_ON_RESUME:-0} == 1 && $count -ge 3 ]]; then verdict=${FRESH_RETRY_VERDICT:-none}
  elif [[ -f "$T/routed" && ( ${REVIEW_VERDICT:-PASS} == FIX || ${REVIEW_VERDICT:-PASS} == BULLETS ) ]]; then verdict=${REVIEW_VERDICT_AFTER_FIX:-PASS}
  else verdict=${REVIEW_VERDICT:-PASS}; fi
  # The wrapper records the session in the run log; .out is this run's answer and is rewritten.
  { echo 'session: abc'; [[ -z ${REVIEW_OUT_EXTRA:-} ]] || printf '%s\n' "$REVIEW_OUT_EXTRA"; case $verdict in PASS) echo 'VERDICT: PASS';; FIX) printf '%s\n' 'a:1 — fix one' 'b:2 — fix two' 'VERDICT: FIX';; BULLETS) printf '%s\n' '- `src/x.tsx:25` — fix it' '* `src/y.ts:3` — fix too' 'VERDICT: FIX';; DESIGN) printf '%s\n' 'DESIGN: decide' 'VERDICT: FIX';; IMPRECISE) echo 'VERDICT: FIX';; BULLET_DESIGN) printf '%s\n' '- DESIGN: decide' 'VERDICT: FIX';; esac; } > "build/logs/$1.out"
  if [[ $name == agent-opencode ]]; then echo '{"type":"text","sessionID":"abc","part":{"text":"review"}}' >> "build/logs/$1.log"; else echo 'session: abc' >> "build/logs/$1.log"; fi ;;
 agent-task)
  exit "${TASK_CHECK_FAIL:-0}" ;;
 agent-route)
  attempt=0; [[ -f "$T/route-attempts" ]] && attempt=$(cat "$T/route-attempts"); attempt=$((attempt + 1)); echo "$attempt" >"$T/route-attempts"
  if [[ -n ${ROUTE_FAIL:-} ]]; then
    if [[ $ROUTE_FAIL == plain ]]; then printf 'boom\n' >&2; exit 3; fi
    if [[ $ROUTE_FAIL == always || $attempt == 1 ]]; then
      # agent-deepseek (via agent-route) logs the provider error and appends the marker to .out.
      printf 'Execution failed before a session was created.\n' >>"build/logs/task.log"
      cp "build/logs/task.log" "build/logs/task.out"
      printf 'FAILED: deepcode resume failed (no session created)\n' >>"build/logs/task.out"
      printf 'Execution failed before a session was created.\n' >&2
      exit 1
    fi
  fi
  cp "$2" "$T/routed"; if [[ -n ${FIX_PATH:-} ]]; then echo fix >> "$FIX_PATH"; fi ;;
esac
SH
chmod +x "$T/bin/agent-kit" "$T/bin/fake"
for x in agent-agy agent-qwen agent-deepseek agent-codex agent-claude agent-opencode agent-route agent-status agent-notify agent-task; do ln -s fake "$T/bin/$x"; done
export PATH="$T/bin:$SOURCE/bin:$PATH"
cat > "$T/check" <<'SH'
#!/usr/bin/env bash
n=0; [[ -f "$T/check-count" ]] && n=$(cat "$T/check-count")
n=$((n+1)); echo "$n" > "$T/check-count"
[[ ${CHECK_FAIL:-0} != "$n" && ${CHECK_FAIL:-0} != always && ( ${CHECK_FAIL:-0} != after_first || $n -eq 1 ) ]]
SH
chmod +x "$T/check"
makebrief() { printf '## Decisions\nSigned choice\n\n## Verify\n\n```sh\n%s\n```\n' "$1" > brief.md; }
reset_case() { : > "$T/calls"; rm -f "$T/check-count" "$T/routed" "$T/review-count" "$T/review-1.argv" "$T/review-2.argv" "$T/review-started" "$T/route-attempts" "$AGENT_RUNS_DIR/chains/task.check.json" build/logs/task-review.log; git checkout -- tracked; unset DOWN_ON_RESUME FRESH_RETRY_VERDICT CODER_FAIL CHECK_FAIL CHANGE_TREE REVIEW_VERDICT REVIEW_VERDICT_AFTER_FIX RESUME_VERDICT AGENT_CHAIN_VERIFY_SECONDS REVIEW_START_FAIL REVIEW_NO_SESSION ROUTE_FAIL REVIEW_OUT_EXTRA MAX_FIX_ROUNDS TASK_CHECK_FAIL; makebrief '"$T/check"'; }
run_chain() { "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "${REVIEWER:-deepseek}" "${EXTRA[@]+"${EXTRA[@]}"}" -- agent-agy task prompt >/dev/null 2>&1; code=$?; }
check() { if "$@"; then printf 'ok   %s\n' "$name"; else printf 'FAIL %s\n' "$name"; failed=$((failed+1)); fi; }
contains() { grep -Fq -- "$2" "$1"; }
not_contains() { ! contains "$@"; }
count_is() { [[ $(grep -c "^$1" "$T/calls" || true) -eq $2 ]]; }
not_running() { ! kill -0 "$1" 2>/dev/null; }
no_sleep() { ! pgrep -f '^[s]leep 600$' >/dev/null; }
no_detached_chain() { python3 - "$SOURCE/bin/agent-chain" <<'PYPROCS'
import subprocess, sys
for line in subprocess.check_output(['ps', '-ax', '-o', 'stat=', '-o', 'args='], text=True).splitlines():
    fields = line.strip().split()
    if fields and not fields[0].startswith('Z') and sys.argv[1] in fields[1:] and 'task' in fields[1:]:
        sys.exit(1)
PYPROCS
}
order_ok() { [[ $(sed -n '1s/	.*//p' "$T/calls") == agent-agy && $(sed -n '2s/	.*//p' "$T/calls") == agent-deepseek ]]; }
argv_ok() { python3 - "$T/review-$1.argv" "${@:2}" <<'PYTEST'
import sys
args=open(sys.argv[1],'rb').read().decode().split('\0')[:-1]
expected=sys.argv[2:]
assert args[:-1] == expected, (args, expected)
assert 'One finding per line' in args[-1]
PYTEST
}
resume_ok() { python3 - "$T/review-2.argv" "$1" "${2:-}" <<'PYTEST'
import sys
args=open(sys.argv[1],'rb').read().decode().split('\0')[:-1]
prompt='Time is up. Stop exploring; do not read more files. Write your findings from what you already read in the required format, last line exactly `VERDICT: PASS` or `VERDICT: FIX`.'
expected = [sys.argv[2], 'task-review', '--resume', 'abc' if sys.argv[2]=='agent-deepseek' else 'last', '--minutes', '6']
if sys.argv[3] == 'providers': expected += ['--providers', 'default,gateway']
assert args == expected + [prompt], args
PYTEST
}
failed=0; EXTRA=()
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-agy task prompt >/dev/null 2>&1; code=$?
name='quick chain skips review'; check test "$code" -eq 0; check count_is agent-deepseek 0; check contains build/logs/task.chain.md 'State: READY (no review)'; check contains build/logs/task.chain.md 'review: skipped (Lane: quick)'; check test "$(head -n 1 build/logs/task.chain.md)" = '# Chain task'; check grep -q '"reviewer": "none"' "$AGENT_RUNS_DIR/chains/task.json"
"$SOURCE/bin/agent-chain" --wait task >/dev/null 2>&1; check test "$?" -eq 0
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='no review requires quick'; check test "$code" -eq 2; check count_is agent-agy 0
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md; "$SOURCE/bin/agent-chain" task --brief brief.md --no-review --reviewer deepseek -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='no review excludes review options'; check test "$code" -eq 2; check count_is agent-agy 0
for option in --review-effort --review-minutes --review-target; do
    reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
    value=5; [[ $option != --review-effort ]] || value=low
    "$SOURCE/bin/agent-chain" task --brief brief.md --no-review "$option" "$value" -- agent-agy task prompt >/dev/null 2>&1; code=$?
    name="no review excludes $option"; check test "$code" -eq 2; check count_is agent-agy 0
done
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer none -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='none is not a reviewer'; check test "$code" -eq 2; check count_is agent-agy 0
reset_case; rm -f "$AGENT_RUNS_DIR/chains/task.json"
CODER_SLEEP=3; export CODER_SLEEP
python3 - "$SOURCE/bin/agent-chain" "$T" <<'PYDETACHTEST' || failed=$((failed+1))
import os, signal, subprocess, sys, time
chain, tmp = sys.argv[1:]
out = os.path.join(tmp, 'detach.out')
wrapper = subprocess.Popen(['bash', '-c', '"$1" task --detach --brief brief.md --reviewer deepseek -- agent-agy task prompt > "$2" 2>&1; echo $? > "$3"; sleep 30', 'wrapper', chain, out, os.path.join(tmp, 'detach.code')], start_new_session=True)
try:
    deadline = time.monotonic() + 5
    while not os.path.exists(os.path.join(tmp, 'detach.code')) and time.monotonic() < deadline: time.sleep(.05)
    assert open(os.path.join(tmp, 'detach.code')).read().strip() == '0'
    lines = open(out).read().splitlines()
    assert len(lines) == 1 and lines[0].startswith('agent-chain: task detached pid ') and lines[0].endswith('/build/logs/task.detach.log'), lines
    os.killpg(wrapper.pid, signal.SIGTERM)
    wrapper.wait()
    result = subprocess.run([chain, '--wait', 'task', '--new'], capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and 'READY' in result.stdout, (result.returncode, result.stdout, result.stderr)
    print('ok   detached chain survives caller process group')
finally:
    if wrapper.poll() is None:
        os.killpg(wrapper.pid, signal.SIGTERM); wrapper.wait()
PYDETACHTEST
unset CODER_SLEEP
reset_case; rm -f "$AGENT_RUNS_DIR/chains/task.json"
"$SOURCE/bin/agent-chain" task --detach --brief brief.md --reviewer unknown -- agent-agy task prompt >"$T/detach-invalid" 2>&1; code=$?
name='unknown detached reviewer refuses before spawning'; check test "$code" -eq 2; check test ! -e "$AGENT_RUNS_DIR/chains/task.json"; check count_is agent-agy 0; check no_detached_chain
"$SOURCE/bin/agent-chain" task --detach --reviewer deepseek -- agent-agy task prompt >"$T/detach-invalid" 2>&1; code=$?
name='detached launch without brief refuses before spawning'; check test "$code" -eq 2; check test ! -e "$AGENT_RUNS_DIR/chains/task.json"; check count_is agent-agy 0; check no_detached_chain
"$SOURCE/bin/agent-chain" --wait task --detach >"$T/detach-invalid" 2>&1; code=$?
name='wait rejects detach'; check test "$code" -eq 2
reset_case; rm -f "$AGENT_RUNS_DIR/chains/task.json"
"$SOURCE/bin/agent-chain" task --detach --brief brief.md --reviewer deepseek -- agent-agy task >"$T/detach-no-prompt" 2>&1; code=$?
name='detached coder command without prompt refuses before spawning'; check test "$code" -eq 2; check test "$(wc -l < "$T/detach-no-prompt" | tr -d ' ')" -eq 1; check contains "$T/detach-no-prompt" '--brief'; check contains "$T/detach-no-prompt" 'prompt'; check test ! -e "$AGENT_RUNS_DIR/chains/task.json"; check count_is agent-agy 0; check no_detached_chain
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task >"$T/no-prompt" 2>&1; code=$?
name='coder command without prompt refused'; check test "$code" -eq 2; check test "$(wc -l < "$T/no-prompt" | tr -d ' ')" -eq 1; check contains "$T/no-prompt" '--brief'; check contains "$T/no-prompt" 'prompt'; check count_is agent-agy 0
# --rerun and --replace-reviewer accept --detach and return after printing pid/log.
reset_case; run_chain
CODER_SLEEP=3 "$SOURCE/bin/agent-chain" --rerun task --detach --from code >"$T/rerun-detach.out" 2>&1; rerun_detach_code=$?
name='rerun accepts detach and prints pid and log'; check test "$rerun_detach_code" -eq 0; check test "$(wc -l < "$T/rerun-detach.out" | tr -d ' ')" -eq 1; check contains "$T/rerun-detach.out" 'agent-chain: task detached pid '; check contains "$T/rerun-detach.out" 'build/logs/task.detach.log'; check test "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state"))' "$AGENT_RUNS_DIR/chains/task.json")" = running
"$SOURCE/bin/agent-chain" --wait task --new >/dev/null 2>&1; check test "$?" -eq 0
reset_case; run_chain; : > "$T/calls"
REVIEW_SLEEP=3 "$SOURCE/bin/agent-chain" --replace-reviewer task --detach --reviewer deepseek >"$T/replace-detach.out" 2>&1; replace_detach_code=$?
name='replace-reviewer accepts detach and prints pid and log'; check test "$replace_detach_code" -eq 0; check test "$(wc -l < "$T/replace-detach.out" | tr -d ' ')" -eq 1; check contains "$T/replace-detach.out" 'agent-chain: task detached pid '; check contains "$T/replace-detach.out" 'build/logs/task.detach.log'; check test "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state"))' "$AGENT_RUNS_DIR/chains/task.json")" = running
"$SOURCE/bin/agent-chain" --wait task --new >/dev/null 2>&1; check test "$?" -eq 0
reset_case; run_chain; name='chain ready on pass'; check test "$code" -eq 0; check count_is agent-notify 1; check count_is agent-route 0; check contains build/logs/task.chain.md 'State: READY'; check order_ok
reset_case; CODER_FAIL=3; export CODER_FAIL; run_chain; name='chain stops on coder failure'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: coder exit 3'; check count_is agent-deepseek 0; check count_is agent-notify 1
reset_case; CODER_FAIL=7; export CODER_FAIL; run_chain; name='chain stops on coder interrupted'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: coder interrupted (resume)'; check count_is agent-deepseek 0; check count_is agent-notify 1
reset_case; CHECK_FAIL=always; export CHECK_FAIL; run_chain; name='chain stops on red verify'; check test "$code" -eq 6; check contains build/logs/task.chain.md '"$T/check"'; check count_is agent-notify 1; check count_is agent-deepseek 0
reset_case; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; run_chain; name='chain routes precise findings once'; check test "$code" -eq 0; check count_is agent-notify 1; check count_is agent-route 1; printf '%s\n' 'a:1 — fix one' 'b:2 — fix two' > "$T/expected"; check cmp -s "$T/expected" "$T/routed"; check test "$(cat "$T/check-count")" -eq 2; check contains "$T/routed" "a:1 — fix one"; check contains "$T/routed" "b:2 — fix two"; check contains build/logs/task.chain.md "READY (1 fix round)"
reset_case; REVIEW_VERDICT=BULLETS; export REVIEW_VERDICT; run_chain; name='chain routes bulleted backticked findings'; check test "$code" -eq 0; check count_is agent-notify 1; check count_is agent-route 1; printf '%s\n' 'src/x.tsx:25 — fix it' 'src/y.ts:3 — fix too' > "$T/expected"; check cmp -s "$T/expected" "$T/routed"; check test "$(cat "$T/check-count")" -eq 2; check contains "$T/routed" "src/x.tsx:25 — fix it"; check contains "$T/routed" "src/y.ts:3 — fix too"; check contains build/logs/task.chain.md "READY (1 fix round)"
reset_case; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; run_chain; name='chain fix minutes default for agy coder'; check grep -q $'^agent-route\ttask\t.*\t--minutes\t20$' "$T/calls"
reset_case; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:gpt-x -- agent-deepseek task prompt >/dev/null 2>&1; code=$?; name='chain fix minutes 60 for deepseek coder'; check grep -q $'^agent-route\ttask\t.*\t--minutes\t60$' "$T/calls"
reset_case; REVIEW_VERDICT=DESIGN; export REVIEW_VERDICT; run_chain; name='chain design finding needs pm'; check test "$code" -eq 6; check count_is agent-route 0; check contains build/logs/task.chain.md 'NEEDS-PM: design finding'; check contains build/logs/task.chain.md 'DESIGN: decide'
reset_case; REVIEW_VERDICT=BULLET_DESIGN; export REVIEW_VERDICT; run_chain; name='chain bulleted design finding needs pm'; check test "$code" -eq 6; check count_is agent-route 0; check contains build/logs/task.chain.md 'NEEDS-PM: design finding'; check contains build/logs/task.chain.md '- DESIGN: decide'
reset_case; REVIEW_VERDICT=none; export REVIEW_VERDICT; run_chain; name='chain missing verdict needs pm'; check count_is agent-deepseek 2; check resume_ok agent-deepseek; check count_is agent-route 0; check test "$code" -eq 6
reset_case; REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain reviewer resume yields verdict'; check test "$code" -eq 0; check count_is agent-deepseek 2; check contains build/logs/task.chain.md 'State: READY'
# Issue #114: the review log still holds the previous chain run's session, and a start-failing
# reviewer must not resume it. The retry runs the reviewer fresh (no --resume), and its verdict wins.
stale_review_log() { mkdir -p build/logs; printf 'session: old\n' > build/logs/task-review.log; }
reset_case; stale_review_log; REVIEW_START_FAIL=once; export REVIEW_START_FAIL; run_chain
name='chain stale review session not resumed'; check test "$code" -eq 0; check count_is agent-deepseek 2; check not_contains "$T/calls" '--resume'; check contains build/logs/task.chain.md 'Reviewer start failed; retrying fresh'; check contains build/logs/task.chain.md 'State: READY'
reset_case; stale_review_log; REVIEW_START_FAIL=always; export REVIEW_START_FAIL; run_chain
name='chain reviewer start fails twice needs pm'; check test "$code" -eq 6; check count_is agent-deepseek 2; check not_contains "$T/calls" '--resume'; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (reviewer start failed)'
unset REVIEW_START_FAIL
# A reviewer that ran without recording a session and without a start-failure marker produced no
# verdict; that is not a start failure, so it is not retried.
reset_case; stale_review_log; REVIEW_NO_SESSION=1; export REVIEW_NO_SESSION; run_chain
name='chain reviewer no session without marker not retried'; check test "$code" -eq 6; check count_is agent-deepseek 1; check not_contains build/logs/task.chain.md 'retrying fresh'; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict'
reset_case
export AGENT_KIT_CACHE="$T/chain-provider-cache"
printf '[model.deepseek-flash]\nproviders = ["default", "gateway"]\n' > "$T/chain-providers.toml"
export AGENT_KIT_MODELS="$T/chain-providers.toml"
run_chain
name='chain-providers reviewer flags'; check contains build/logs/task.chain.md '--providers default\,gateway'
reset_case; REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain
name='chain-providers resume passes providers'; check test "$code" -eq 0; check resume_ok agent-deepseek providers; check contains "$T/calls" '--providers'; check contains build/logs/task.chain.md 'State: READY'
for retry_verdict in PASS none; do
    reset_case; rm -f "$AGENT_KIT_CACHE/provider-health.json"
    REVIEW_VERDICT=none RESUME_VERDICT=none DOWN_ON_RESUME=1 FRESH_RETRY_VERDICT=$retry_verdict
    export REVIEW_VERDICT RESUME_VERDICT DOWN_ON_RESUME FRESH_RETRY_VERDICT
    run_chain
    name="chain-providers down after resume fresh retry $retry_verdict"; check count_is agent-deepseek 3; check contains build/logs/task.chain.log 'Reviewer provider default down after resume; retrying fresh'
    if [[ $retry_verdict == PASS ]]; then check test "$code" -eq 0; check contains build/logs/task.chain.md 'State: READY'
    else check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (provider down)'; fi
done
unset DOWN_ON_RESUME FRESH_RETRY_VERDICT
rm -f "$AGENT_KIT_CACHE/provider-health.json"
reset_case
python3 "$SOURCE/lib/provider.py" mark-down --name default --reason 'http 5xx repeated'
export REVIEW_VERDICT=none
run_chain
name='chain-providers down fresh retry'; check test "$code" -eq 6; check count_is agent-deepseek 2; check not_contains "$T/calls" '--resume'; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (provider down)'
printf '[model.codex-terra]\nproviders = ["default", "gateway"]\n' > "$T/chain-providers.toml"
REVIEWER=codex:terra; export REVIEWER
reset_case; rm -f "$AGENT_KIT_CACHE/provider-health.json"; REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain
name='chain-providers codex resume passes providers'; check test "$code" -eq 0; check resume_ok agent-codex providers; check contains build/logs/task.chain.md 'State: READY'
for retry_verdict in PASS none; do
    reset_case; rm -f "$AGENT_KIT_CACHE/provider-health.json"
    REVIEW_VERDICT=none RESUME_VERDICT=none DOWN_ON_RESUME=1 FRESH_RETRY_VERDICT=$retry_verdict
    export REVIEW_VERDICT RESUME_VERDICT DOWN_ON_RESUME FRESH_RETRY_VERDICT; run_chain
    name="chain-providers codex down after resume fresh retry $retry_verdict"; check count_is agent-codex 3; check contains build/logs/task.chain.log 'Reviewer provider default down after resume; retrying fresh'
    if [[ $retry_verdict == PASS ]]; then check test "$code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; else check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (provider down)'; fi
done
reset_case; rm -f "$AGENT_KIT_CACHE/provider-health.json"; python3 "$SOURCE/lib/provider.py" mark-down --name default --reason timeout
REVIEW_VERDICT=none; export REVIEW_VERDICT; run_chain
name='chain-providers codex down fresh retry'; check test "$code" -eq 6; check count_is agent-codex 2; check not_contains "$T/calls" '--resume'; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (provider down)'
unset REVIEWER
export AGENT_KIT_CACHE="$T/cache"
export AGENT_KIT_MODELS="$T/no-model-override.toml"
unset REVIEW_NO_SESSION
# Issue #115: a route whose deepcode resume fails at start is retried once; a second failure names
# the exit status and the reason from the FAILED marker in the chain state.
reset_case; REVIEW_VERDICT=FIX ROUTE_FAIL=once; export REVIEW_VERDICT ROUTE_FAIL; run_chain
name='chain route start failure retries once'; check test "$code" -eq 0; check count_is agent-route 2; check contains build/logs/task.chain.md 'Fix start failed; retrying route'; check contains build/logs/task.chain.md 'READY (1 fix round)'
reset_case; REVIEW_VERDICT=FIX ROUTE_FAIL=always; export REVIEW_VERDICT ROUTE_FAIL; run_chain
name='chain route start failure names exit and reason'; check test "$code" -eq 6; check count_is agent-route 2; check contains build/logs/task.chain.md 'NEEDS-PM: route failed (exit 1: deepcode resume failed (no session created))'
# A FAILED marker an earlier run or chain left in .out must not become this attempt's reason, or the
# chain would retry a route failure that has nothing to do with a start failure.
reset_case; REVIEW_VERDICT=FIX ROUTE_FAIL=plain; export REVIEW_VERDICT ROUTE_FAIL
mkdir -p build/logs; printf 'FAILED: deepcode start failed (no session created)\n' > build/logs/task.out; run_chain
name='chain old out marker not read as route reason'; check test "$code" -eq 6; check count_is agent-route 1; check not_contains build/logs/task.chain.md 'retrying route'; check contains build/logs/task.chain.md 'NEEDS-PM: route failed (exit 3: boom)'
unset ROUTE_FAIL
reset_case; CHANGE_TREE=1; export CHANGE_TREE; run_chain; name='chain reviewer changed the tree needs pm'; check test "$code" -eq 6; check count_is agent-route 0; check contains build/logs/task.chain.md 'reviewer changed the tree'
reset_case; REVIEW_VERDICT=FIX CHECK_FAIL=after_first; export REVIEW_VERDICT CHECK_FAIL; run_chain; name='chain red verify after fix needs pm'; check test "$code" -eq 6; check count_is agent-route 1; check contains build/logs/task.chain.md 'verify failed after fix'
reset_case; makebrief 'sleep 600'; AGENT_CHAIN_VERIFY_SECONDS=1; export AGENT_CHAIN_VERIFY_SECONDS; start=$(date +%s); run_chain; elapsed=$(( $(date +%s) - start )); name='chain verify cap kills a hung line'; check test "$code" -eq 6; check test "$elapsed" -lt 10; check no_sleep; check contains build/logs/task.chain.md 'verify failed: sleep 600'
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- rm -rf x >/dev/null 2>&1; code=$?; name='chain rejects bad coder command'; check test "$code" -eq 2; check test ! -s "$T/calls"; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-codex OTHER-ID >/dev/null 2>&1; code=$?; check test "$code" -eq 2; check test ! -s "$T/calls"
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-claude task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='claude coder reaches review'; check test "$code" -eq 0; check count_is agent-claude 1; check count_is agent-deepseek 1; check contains build/logs/task.chain.md 'State: READY'
for reviewer in claude:sonnet agy:agy-sonnet-55; do
    reset_case; AGENT_KIT_NOW=2026-11-17T00:00:00+00:00 "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$reviewer" -- agent-claude task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
    name="claude coder rejects $reviewer"; check test "$code" -eq 2; check test ! -s "$T/calls"; check contains "$T/stderr" 'non-Claude-family reviewer'
done
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-claude task 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='claude coder requires coding role'; check test "$code" -eq 2; check test ! -s "$T/calls"; check contains "$T/stderr" 'requires --role coding'
reset_case; REVIEW_NO_SESSION=1 "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-claude task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
: >"$T/calls"; "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer claude:sonnet >"$T/swap" 2>&1; swap_code=$?
name='claude coder replacement rejects Claude'; check test "$code" -eq 6; check test "$swap_code" -eq 2; check test ! -s "$T/calls"; check contains "$T/swap" 'non-Claude-family reviewer'
reset_case; run_chain; name='chain reviewer argv'; check argv_ok 1 agent-deepseek task-review --role review --effort low --minutes 60
reset_case; REVIEWER=codex:gpt-x; EXTRA=(--review-effort high); run_chain; name='chain accepts codex high review effort'; check test "$code" -eq 0; check argv_ok 1 agent-codex task-review --model gpt-x --sandbox read-only --role review --minutes 15 --effort high; EXTRA=()
: >"$T/calls"; "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer codex:terra --review-effort high >"$T/swap" 2>&1; swap_code=$?
name='replacement accepts codex high review effort from READY'; check test "$swap_code" -eq 0; check argv_ok 2 agent-codex task-review --model gpt-6.1-terra --sandbox read-only --role review --minutes 15 --effort high
for reviewer in minimax agy:sonnet-55 claude:sonnet; do
    reset_case; "$SOURCE/bin/agent-chain" effort-refused --brief brief.md --reviewer "$reviewer" --review-effort low -- agent-agy effort-refused prompt >"$T/stdout" 2>"$T/stderr"; code=$?
    name="chain refuses $reviewer review effort"; check test "$code" -eq 2; check contains "$T/stderr" 'agent-chain: --review-effort applies only to --reviewer deepseek|codex:<model|key>'; check test ! -s "$T/calls"; check test ! -e "$AGENT_RUNS_DIR/chains/effort-refused.json"
done
reset_case; REVIEWER=deepseek; EXTRA=(--review-effort high); run_chain; name='chain accepts deepseek high review effort'; check test "$code" -eq 0; check argv_ok 1 agent-deepseek task-review --role review --effort high --minutes 60; EXTRA=()
reset_case; REVIEWER=deepseek; EXTRA=(--review-minutes 15); run_chain; name='chain deepseek explicit review minutes'; check argv_ok 1 agent-deepseek task-review --role review --effort low --minutes 15; EXTRA=()
# Enable the shipped paused row only inside this isolated registry override.
printf '[model.opencode-deploy]\nstatus = "active"\n' > "$AGENT_KIT_MODELS"
reset_case; REVIEWER=opencode; run_chain; name='chain opencode pass'; check test "$code" -eq 0; check argv_ok 1 agent-opencode task-review --role review --minutes 75; check contains build/logs/task.chain.md 'opencode'; check contains build/logs/task.chain.md 'State: READY'
reset_case; REVIEWER=opencode; EXTRA=(--review-minutes 15); run_chain; name='chain opencode explicit review minutes'; check argv_ok 1 agent-opencode task-review --role review --minutes 15; EXTRA=()
reset_case; REVIEWER=opencode REVIEW_VERDICT=FIX; export REVIEW_VERDICT; run_chain; name='chain opencode fix'; check test "$code" -eq 0; check contains "$T/routed" 'a:1 — fix one'; check contains build/logs/task.chain.md 'READY (1 fix round)'
reset_case; REVIEWER=opencode REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain opencode resume'; check test "$code" -eq 0; check resume_ok agent-opencode
reset_case; REVIEWER=opencode REVIEW_NO_SESSION=1; export REVIEW_NO_SESSION; run_chain; name='chain opencode no session'; check test "$code" -eq 6; check count_is agent-opencode 1; check contains build/logs/task.chain.md 'no reviewer verdict'
reset_case; REVIEWER=opencode; EXTRA=(--review-effort high); run_chain; name='chain opencode effort refused'; check test "$code" -eq 2; check test ! -s "$T/calls"; EXTRA=()
reset_case; REVIEWER=opencode:x; run_chain; name='chain opencode model refused'; check test "$code" -eq 2; check test ! -s "$T/calls"
rm -f "$AGENT_KIT_MODELS"
cat >"$T/opencode-go.toml" <<'TOML'
[model.opencode-go]
like = "opencode-free"
id = "opencode-go/deepseek-v4.1-flash"
roles = ["coding", "research", "review", "qc"]
launch = "agent-opencode {ID} --role coding --minutes {minutes}"
status = "active"
TOML
reset_case; AGENT_KIT_MODELS="$T/opencode-go.toml" REVIEWER=opencode:opencode-go run_chain
name='chain opencode named reviewer launches picked model'; check test "$code" -eq 0; check argv_ok 1 agent-opencode task-review --model opencode-go/deepseek-v4.1-flash --role review --minutes 75; check contains build/logs/task.chain.md 'State: READY'
reset_case; echo modified >> tracked; AGENT_KIT_MODELS="$T/opencode-go.toml" "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode:opencode-go -- agent-qwen task prompt >/dev/null 2>&1; code=$?
name='chain opencode named reviewer diff file'; check test "$code" -eq 0; check count_is agent-opencode 1; check contains build/logs/task-review.diff 'initialmodified'; check contains "$T/review-1.argv" 'do not run git'
reset_case; echo modified >> tracked; REVIEW_SHELL=true AGENT_KIT_MODELS="$T/opencode-go.toml" "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode:opencode-go -- agent-qwen task prompt >/dev/null 2>&1; code=$?
name='chain opencode reviewer prompt honours review.shell true'; check test "$code" -eq 0; check contains "$T/review-1.argv" 'may run git read commands'; check not_contains "$T/review-1.argv" 'do not run git'
reset_case; AGENT_KIT_MODELS="$T/opencode-go.toml" "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode:no-such-key -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='chain opencode unknown key lists valid keys'; check test "$code" -eq 2; check contains "$T/stderr" 'opencode:no-such-key'; check contains "$T/stderr" "no-such-key"; check contains "$T/stderr" 'valid keys'; check contains "$T/stderr" 'opencode-go'; check test ! -s "$T/calls"
reset_case; REVIEWER=opencode; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; name='chain opencode paused refused'; check test "$code" -eq 2; check contains "$T/stderr" 'opencode-deploy is not active'; check test ! -s "$T/calls"
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder reaches review'; check test "$code" -eq 0; check count_is agent-opencode 1; check count_is agent-deepseek 1; check contains build/logs/task.chain.md 'State: READY'
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder requires coding role'; check test "$code" -eq 2; check test ! -s "$T/calls"; check contains "$T/stderr" 'agent-opencode coder requires --role coding'
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role review 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder rejects review role'; check test "$code" -eq 2; check test ! -s "$T/calls"; check contains "$T/stderr" 'agent-opencode coder requires --role coding'
printf '[model.opencode-deploy]\nstatus = "active"\n' > "$AGENT_KIT_MODELS"
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode -- agent-opencode task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder accepts opencode reviewer'; check test "$code" -eq 0; check count_is agent-opencode 2; check contains build/logs/task.chain.md 'State: READY'
reset_case; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode -- agent-opencode task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder fix minutes 60'; check test "$code" -eq 0; check grep -q $'^agent-route\ttask\t.*\t--minutes\t60$' "$T/calls"; check contains build/logs/task.chain.md 'READY (1 fix round)'
rm -f "$AGENT_KIT_MODELS"
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role coding --model opencode/deepseek-v4.1-flash-free 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
opencode_free_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/task.json")
name='opencode-free coder resolves opencode-free pool'; check test "$code" -eq 0; check test "$opencode_free_pool" = "opencode-free"; check grep -q $'^agent-opencode\ttask\t--role\tcoding\t--model\topencode/deepseek-v4.1-flash-free\tprompt$' "$T/calls"; check contains build/logs/task.chain.md 'State: READY'
reset_case; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role coding --model opencode/deepseek-v4.1-flash-free 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
opencode_free_fix_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/task.json")
name='opencode-free coder fix round routes with 60m cap'; check test "$code" -eq 0; check test "$opencode_free_fix_pool" = "opencode-free"; check grep -q $'^agent-route\ttask\t.*\t--minutes\t60$' "$T/calls"; check contains build/logs/task.chain.md 'READY (1 fix round)'
reset_case; mkdir -p "$AGENT_RUNS_DIR"; printf '{"cwd":"%s","model":"opencode/deepseek-v4.1-flash-free","provider":"opencode"}\n' "$T/repo" > "$AGENT_RUNS_DIR/task.run.json"
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role coding --resume last 'continue' >"$T/stdout" 2>"$T/stderr"; code=$?
opencode_free_resume_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/task.json")
name='opencode-free resumed coder resolves opencode-free pool'; check test "$code" -eq 0; check test "$opencode_free_resume_pool" = "opencode-free"
rm -f "$AGENT_RUNS_DIR/task.run.json"
# Installed layout with a registry predating the opencode row.
mkdir -p "$T/old-install/bin" "$T/old-install/lib" "$T/old-install/share"
cp "$SOURCE/bin/agent-chain" "$T/old-install/bin/agent-chain"
cp "$SOURCE/lib/models.py" "$SOURCE/lib/config.py" "$T/old-install/lib/"
python3 - "$SOURCE/share/models.toml" "$T/old-install/share/models.toml" <<'PYOLD'
import re, sys
text = open(sys.argv[1]).read()
text = re.sub(r'(?ms)^\[model\.opencode-deploy\]\n.*?(?=^\[|\Z)', '', text)
open(sys.argv[2], 'w').write(text)
PYOLD
reset_case; AGENT_KIT_LIB="$T/old-install/lib" "$T/old-install/bin/agent-chain" task --brief brief.md --reviewer opencode -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; name='chain opencode missing row refused'; check test "$code" -eq 2; check contains "$T/stderr" 'opencode-deploy is missing'; check test ! -s "$T/calls"
reset_case; REVIEWER=minimax; run_chain; name='chain reviewer argv'; check argv_ok 1 agent-codex task-review --provider vercel --sandbox read-only --role review --minutes 15
reset_case; REVIEWER=codex:gpt-6-luna; run_chain; check argv_ok 1 agent-codex task-review --model gpt-6-luna --sandbox read-only --role review --minutes 15
reset_case; REVIEWER=deepseek; run_chain; name='chain prompt carries decisions'; check contains "$T/calls" 'do not propose against these'; check contains "$T/calls" 'Signed choice'
reset_case; REVIEWER=codex:gpt-6-luna REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain codex reviewer resume'; check test "$code" -eq 0; check count_is agent-codex 2; check resume_ok agent-codex
reset_case; REVIEWER=codex:terra; run_chain; name='chain codex terra alias resolves'; check test "$code" -eq 0; check argv_ok 1 agent-codex task-review --model gpt-6.1-terra --sandbox read-only --role review --minutes 15
reset_case; REVIEWER=agy:sonnet-55; AGENT_KIT_NOW=2026-11-17T00:00:00+00:00; export AGENT_KIT_NOW; run_chain; export AGENT_KIT_NOW=2026-11-26T11:00:00Z; name='chain agy sonnet-55 alias resolves with allow-claude'; check test "$code" -eq 0; check argv_ok 1 agent-agy task-review --model claude-sonnet-5-5-medium --role review --minutes 15 --allow-claude
reset_case; rm -f build/logs/task.chain.md; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:deepseek-flash -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; name='chain wrong tool reviewer refused'; check test "$code" -eq 2; check contains "$T/stderr" 'agent-chain: --reviewer codex:deepseek-flash: models: deepseek-flash is a deepseek model, not codex'; check test ! -s "$T/calls"; check test ! -e build/logs/task.chain.md

reset_case; REVIEWER=claude:opus; run_chain; name='chain claude reviewer argv'; check test "$code" -eq 0; check argv_ok 1 agent-claude task-review --model opus --role review --minutes 15
reset_case; REVIEWER=claude:opus REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain claude reviewer resume'; check test "$code" -eq 0; check count_is agent-claude 2; check resume_ok agent-claude
reset_case; REVIEWER=agy:gemini-4-argon-medium; run_chain; name='chain agy reviewer argv'; check argv_ok 1 agent-agy task-review --model gemini-4-argon-medium --role review --minutes 15
reset_case; REVIEWER=agy:gemini-4-argon-medium; run_chain; name='chain agy reviewer claude flag negative'; check argv_ok 1 agent-agy task-review --model gemini-4-argon-medium --role review --minutes 15
reset_case; REVIEWER=agy:claude-sonnet-4-5; run_chain; name='chain agy reviewer claude flag'; check argv_ok 1 agent-agy task-review --model claude-sonnet-4-5 --role review --minutes 15 --allow-claude
reset_case; echo modified >> tracked; echo untracked > extra-file; REVIEWER=agy:gemini-4-argon-medium; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-qwen task prompt >/dev/null 2>&1; code=$?; name='chain agy reviewer diff file'; check test "$code" -eq 0; check count_is agent-agy 1; check test -f build/logs/task-review.diff; check contains build/logs/task-review.diff 'initialmodified'; check contains build/logs/task-review.diff 'extra-file'; check contains "$T/review-1.argv" 'build/logs/task-review.diff'; rm -f extra-file
printf '[model.opencode-deploy]\nstatus = "active"\n' > "$AGENT_KIT_MODELS"
reset_case; echo modified >> tracked; echo untracked > extra-file; REVIEWER=opencode; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-qwen task prompt >/dev/null 2>&1; code=$?; name='chain opencode reviewer diff file'; check test "$code" -eq 0; check count_is agent-opencode 1; check contains build/logs/task-review.diff 'initialmodified'; check contains build/logs/task-review.diff 'extra-file'; check contains "$T/review-1.argv" 'build/logs/task-review.diff'; check contains "$T/review-1.argv" 'do not run git'; check not_contains "$T/review-1.argv" 'review git diff'; rm -f extra-file; rm -f "$AGENT_KIT_MODELS"
reset_case; rm -f build/logs/task-review.diff; ln -s "$T/refused-diff" build/logs/task-review.diff; REVIEWER=agy:gemini-4-argon-medium; run_chain; name='chain agy reviewer diff write failure'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot write review diff'; check test -s build/logs/task.chain.log; rm -f build/logs/task-review.diff
reset_case; REVIEWER=agy:gemini-4-argon-medium CHANGE_TREE=1; export CHANGE_TREE; run_chain; name='chain agy reviewer changed the tree'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: reviewer changed the tree'
reset_case; REVIEWER=agy:gemini-4-argon-medium REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain agy reviewer resume'; check test "$code" -eq 0; check resume_ok agent-agy
reset_case; REVIEWER=deepseek; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-agy task --model gemini-4-argon-medium --preset worktree 'coder prompt' >/dev/null 2>&1; code=$?; name='chain agy coder passthrough'; check test "$code" -eq 0; check contains "$T/calls" "$(printf 'agent-agy\ttask\t--model\tgemini-4-argon-medium\t--preset\tworktree\tcoder prompt')"
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer agy: -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='chain agy reviewer bad model'; check test "$code" -eq 2
# The EXIT trap must not remove /dev/null when FIX_STAT/FIX_INDEX were never set: a brief without
# a Verify block fails after the trap is installed and still leaves /dev/null alone.
trap_clean() { [[ $code -eq 2 && -c /dev/null ]] && ! grep -Fq 'cannot remove' "$T/trap.err"; }
printf 'no verify block\n' > brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>"$T/trap.err"; code=$?
name='chain trap leaves /dev/null alone'; check trap_clean
# Workspace task state points at a separate repository and a base unlike config's main.
mkdir -p "$T/worktree" build/tasks
( cd "$T/worktree" && git init -q && git config user.email test@example.com && git config user.name test && printf 'workspace base\n' > base-only && printf 'original\n' > tracked && git add tracked base-only && git commit -qm base && git update-ref refs/remotes/origin/dev HEAD && printf 'workspace change\n' >> tracked && git commit -qam change )
workspace_state() { python3 - "$T/worktree" "$1" <<'PYTEST'
import json, sys
repos = [{'repo': 'app', 'worktree': sys.argv[1]}] * int(sys.argv[2])
with open('build/tasks/task.json', 'w') as f: json.dump({'base': 'dev', 'repos': repos}, f)
PYTEST
}
run_err() { "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "${REVIEWER:-deepseek}" -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; }
reset_case; REVIEWER=deepseek; printf '## Verify\n- `echo one > "$T/bullet-one"`\n- echo two > "$T/bullet-two"\n' > brief.md; run_chain
name='chain bullet verify'; check test "$code" -eq 0; check test -f "$T/bullet-one"; check test -f "$T/bullet-two"
printf '## Verify\n- false\n' > brief.md; run_chain; check test "$code" -eq 6; check contains build/logs/task.chain.md 'verify failed: false'
reset_case; printf 'no section\n' > brief.md; run_err; name='chain verify error names check'; check test "$code" -eq 2; check contains "$T/stderr" 'brief has no ## Verify section'
printf '## Verify\ntext\n' > brief.md; run_err; check test "$code" -eq 2; check contains "$T/stderr" '## Verify has no sh block or bullet commands'
reset_case; mkdir -p subdir; printf '## Verify\n  Verify cwd: subdir\n- pwd -P > "$T/cwd"\n' > brief.md; run_chain; name='chain verify cwd'; check test "$code" -eq 0; check test "$(cat "$T/cwd")" = "$(cd "$T/repo/subdir" && pwd -P)"
ln -s "$T" outside-link
for invalid in ../bad subdir/../.. /tmp missing outside-link; do printf '## Verify\nVerify cwd: %s\n- true\n' "$invalid" > brief.md; run_err; check test "$code" -eq 2; check contains "$T/stderr" "Verify cwd must be a relative existing directory: $invalid"; done
reset_case; workspace_state 1; makebrief 'pwd -P > "$T/workspace-cwd"'; run_chain; name='chain workspace verify cwd'; check test "$code" -eq 0; check test "$(cat "$T/workspace-cwd")" = "$(cd "$T/worktree" && pwd -P)"
reset_case; workspace_state 1; REVIEWER=agy:gemini-4-argon-medium; run_chain; name='chain workspace diff base'; check test "$code" -eq 0; check contains build/logs/task-review.diff 'workspace change'; check contains "$T/review-1.argv" "in $T/worktree,"; check not_contains build/logs/task-review.diff 'workspace base'
reset_case; workspace_state 1; REVIEWER=claude:opus; run_chain; name='chain claude workspace diff'; check test "$code" -eq 0; check contains build/logs/task-review.diff 'workspace change'; check contains "$T/review-1.argv" 'build/logs/task-review.diff'; check not_contains build/logs/task-review.diff 'workspace base'
reset_case; workspace_state 1; REVIEWER=deepseek CHANGE_TREE=1 CHANGE_PATH="$T/worktree/tracked"; export CHANGE_TREE CHANGE_PATH; run_chain; name='chain workspace tree guard'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'reviewer changed the tree'; unset CHANGE_PATH
setup_multi() {
 mkdir -p "$T/wt-a/sub" "$T/wt-b" build/tasks
 for repo in a b; do
  wt="$T/wt-$repo"
  ( cd "$wt" && git init -q && git config user.email test@example.com && git config user.name test && printf '%s base\n' "$repo" > "base-$repo" && printf 'original\n' > tracked && git add . && git commit -qm base && git update-ref refs/remotes/origin/dev HEAD && printf '%s change\n' "$repo" >> tracked && git commit -qam change )
 done
 python3 - "$T/wt-a" "$T/wt-b" <<'PYTEST'
import json,sys
json.dump({'base':'dev','repos':[{'repo':'a','worktree':sys.argv[1]},{'repo':'b','worktree':sys.argv[2]}]},open('build/tasks/task.json','w'))
PYTEST
}
reset_case; setup_multi; printf '## Verify\nVerify cwd: a/sub\n- pwd -P > "$T/pwd-a"\nVerify cwd: b\n- pwd -P > "$T/pwd-b"\n' > brief.md; run_chain; name='chain multi repo verify groups'; check test "$code" -eq 0; check test "$(cat "$T/pwd-a")" = "$(cd "$T/wt-a/sub" && pwd -P)"; check test "$(cat "$T/pwd-b")" = "$(cd "$T/wt-b" && pwd -P)"
reset_case; setup_multi; ln -s "$T" "$T/wt-a/outside-link"; printf '## Verify\nVerify cwd: a/outside-link\n- true\n' > brief.md; run_err; name='chain multi repo cwd outside link'; check test "$code" -eq 2; check contains "$T/stderr" 'Verify cwd must be a relative existing directory: a/outside-link'
reset_case; setup_multi; printf '## Verify\n- true\n' > brief.md; run_err; name='chain multi repo needs group cwd'; check test "$code" -eq 2; check contains "$T/stderr" 'multi-repo Verify needs Verify cwd: <Repo> before each group'
reset_case; setup_multi; printf '## Verify\nVerify cwd: missing\n- true\n' > brief.md; run_err; name='chain multi repo unknown repo cwd'; check test "$code" -eq 2; check contains "$T/stderr" 'unknown Verify cwd repo: missing'
reset_case; setup_multi; REVIEWER=agy:gemini-4-argon-medium; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo diff base'; check test "$code" -eq 0; check contains build/logs/task-review.diff '## a ('; check contains build/logs/task-review.diff '## b ('; check contains build/logs/task-review.diff 'a change'; check contains build/logs/task-review.diff 'b change'; check not_contains build/logs/task-review.diff 'base-a'; check not_contains build/logs/task-review.diff 'base-b'
reset_case; setup_multi; git -C "$T/wt-b" update-ref -d refs/remotes/origin/dev; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo review base required'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot determine review base'
reset_case; setup_multi; CHANGE_TREE=1 CHANGE_PATH="$T/wt-b/tracked"; export CHANGE_TREE CHANGE_PATH; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo tree guard'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'reviewer changed the tree'; unset CHANGE_PATH
reset_case; setup_multi; REVIEW_VERDICT=FIX FIX_PATH="$T/wt-b/tracked"; export REVIEW_VERDICT FIX_PATH; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo fix snapshot'; check test "$code" -eq 0; check contains build/logs/task.chain.md '## b ('; check contains build/logs/task.chain.md 'tracked |'; unset FIX_PATH
reset_case; setup_multi; printf '## Verify\nVerify cwd: a\n\n```text\necho fence-example > "$T/fence-ran"\n```\n\n- true\n' > brief.md; run_chain; name='chain multi repo non-sh fence inert'; check test "$code" -eq 0; check test ! -e "$T/fence-ran"
reset_case; setup_multi; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo prompt paths'; check test "$code" -eq 0; check contains "$T/calls" 'workspace root'; check contains "$T/calls" 'path:line'; check contains "$T/calls" 'review worktree'
reset_case; setup_multi; REVIEWER=agy:gemini-4-argon-medium; printf '## Verify\nVerify cwd: a\n- true\n' > brief.md; run_chain; name='chain multi repo agy prompt paths'; check test "$code" -eq 0; check contains "$T/calls" 'review worktree'; check contains "$T/calls" "$T/wt-a"; check contains "$T/calls" "$T/wt-b"; check contains "$T/calls" 'workspace root'; check contains "$T/calls" 'path:line'; check contains "$T/calls" 'task-review.diff'
reset_case; workspace_state 1; REVIEWER=deepseek REVIEW_VERDICT=FIX FIX_PATH="$T/worktree/tracked"; export REVIEW_VERDICT FIX_PATH; run_chain; name='chain workspace fix snapshot'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'tracked |'; unset FIX_PATH
reset_case; rm -f build/tasks/task.json; REVIEWER=deepseek; makebrief 'pwd -P > "$T/nonws-cwd"'; run_chain; name='chain nonworkspace unchanged'; check test "$code" -eq 0; check test "$(cat "$T/nonws-cwd")" = "$(pwd -P)"; check not_contains "$T/review-1.argv" "in $T/worktree,"
reset_case; rm -f build/tasks/task.json; mkdir -p docs/tasks subdir; printf '## Verify\nVerify cwd: subdir\n- pwd -P > "$T/docs-task-cwd"\n' > docs/tasks/brief.md; "$SOURCE/bin/agent-chain" task --brief docs/tasks/brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='chain docs brief verify cwd'; check test "$code" -eq 0; check test "$(cat "$T/docs-task-cwd")" = "$(cd "$T/repo/subdir" && pwd -P)"; rm -f docs/tasks/brief.md
# Installed layout: bin/agent-chain is copied to a prefix with no lib/, so the shared parser and
# safefile must come from AGENT_KIT_LIB (install.sh copies lib/*.py to ~/.local/share/agent-kit/lib).
reset_case; rm -f build/tasks/task.json; mkdir -p "$T/inst/bin" "$T/inst-lib"; cp "$SOURCE/bin/agent-chain" "$T/inst/bin/agent-chain"; cp "$SOURCE/lib/brief.py" "$SOURCE/lib/brief_lint.py" "$SOURCE/lib/safefile.py" "$SOURCE/lib/hostlock.py" "$SOURCE/lib/chain_registry.py" "$SOURCE/lib/pipeline.py" "$SOURCE/lib/runstatus.py" "$SOURCE/lib/models.py" "$SOURCE/lib/config.py" "$SOURCE/lib/provider.py" "$T/inst-lib/"; AGENT_KIT_SHARE="$SOURCE" AGENT_KIT_LIB="$T/inst-lib" "$T/inst/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='chain installed layout finds lib'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'State: READY'
reset_case; rm -f build/tasks/task.json
INST_HOME="$T/installed-home"; rm -rf "$INST_HOME"; mkdir -p "$INST_HOME"
env HOME="$INST_HOME" CODEX_HOME="$INST_HOME/.codex" bash "$SOURCE/install.sh" >/dev/null 2>&1
HOME="$INST_HOME" "$INST_HOME/.local/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>&1; code=$?
name='installed layout agent-chain renders code prompt'; check test "$code" -eq 0; check test -f "$INST_HOME/.local/share/agent-kit/share/prompts/code"; check count_is agent-agy 1; check contains build/logs/task.chain.md 'State: READY'
reset_case; printf '## Verify\r\n\r\n```sh\r\ntrue\r\n```\r\n' > brief.md; run_chain; name='chain CRLF verify'; check test "$code" -eq 0
reset_case; printf '## Verify\n```sh\nVerify cwd: ../..\n- true\n' > brief.md; run_err; name='chain unclosed fence'; check test "$code" -eq 2; check contains "$T/stderr" '## Verify has no sh block or bullet commands'
reset_case; printf '## Verify\n- echo one \\\n  two\n' > brief.md; run_err; name='chain bullet continuation rejected'; check test "$code" -eq 2; check contains "$T/stderr" 'Verify bullet command cannot end with a continuation backslash'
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
reset_case; printf 'null\n' > build/tasks/task.json; run_err; name='chain invalid workspace state'; check test "$code" -eq 2; check contains "$T/stderr" 'cannot read workspace task state:'; rm -f build/tasks/task.json; mkdir build/tasks/task.json; run_err; check test "$code" -eq 2; check contains "$T/stderr" 'cannot read workspace task state:'; rmdir build/tasks/task.json
reset_case; workspace_state 1; REMOVE_CODER_DIR="$T/worktree"; export REMOVE_CODER_DIR; makebrief 'echo verify-command'; run_chain; name='chain missing verify cwd'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'verify failed: echo verify-command'; unset REMOVE_CODER_DIR; mv "$T/worktree.gone" "$T/worktree"
reset_case; workspace_state 1; REMOVE_REVIEW_DIR="$T/worktree"; export REMOVE_REVIEW_DIR; run_chain; name='chain missing review tree'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot read tree'; unset REMOVE_REVIEW_DIR; mv "$T/worktree.gone" "$T/worktree"; rm -f build/tasks/task.json
# Verify retries an individual failed command exactly once.
reset_case; CHECK_FAIL=1; export CHECK_FAIL; run_chain; name='verify flaky rerun passes'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'Flaky:'
reset_case; CHECK_FAIL=always; export CHECK_FAIL; run_chain; name='verify fails twice needs-pm'; check test "$code" -eq 6; check test "$(cat "$T/check-count")" -eq 2
reset_case; run_chain; name='single chain unchanged'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'State: READY'
# A held lock prevents Verify from starting until the holder exits.
reset_case; makebrief 'touch "$T/verify-started"'; rm -f "$T/verify-started" "$T/locked"
python3 "$SOURCE/lib/hostlock.py" run heavy -- bash -c 'touch "$T/locked"; sleep 2' & holder=$!
tries=0
while [[ ! -e $T/locked && $tries -lt 50 ]]; do sleep 0.1; tries=$((tries + 1)); done
if [[ ! -e $T/locked ]]; then kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; echo 'FAIL verify waits for heavy lock (holder did not start)'; exit 1; fi
run_chain & chain=$!; sleep 0.5
name='verify waits for heavy lock'; check test ! -e "$T/verify-started"
wait "$holder"; wait "$chain"; check test -e "$T/verify-started"
reset_case; rm -f build/tasks/task.json; rm -rf "$AGENT_RUNS_DIR/chains"
# Capture both directory snapshots before either admission writes when the lock is absent.
mkdir -p "$T/race-python"
cat > "$T/race-python/sitecustomize.py" <<'PYRACE'
import os, time
original = os.listdir
def delayed(path):
    result = original(path)
    if str(path).endswith('/chains'):
        time.sleep(0.8)
    return result
os.listdir = delayed
PYRACE
CODER_SLEEP=2 PYTHONPATH="$T/race-python${PYTHONPATH:+:$PYTHONPATH}"; export CODER_SLEEP PYTHONPATH
"$SOURCE/bin/agent-chain" raceA --brief brief.md --reviewer deepseek -- agent-agy raceA prompt >"$T/raceA.out" 2>&1 & race_a=$!
"$SOURCE/bin/agent-chain" raceB --brief brief.md --reviewer deepseek -- agent-agy raceB prompt >"$T/raceB.out" 2>&1 & race_b=$!
wait "$race_a"; race_a_status=$?; wait "$race_b"; race_b_status=$?
unset CODER_SLEEP PYTHONPATH
race_results_ok() {
    [[ ( $race_a_status == 0 && $race_b_status == 2 ) || ( $race_a_status == 2 && $race_b_status == 0 ) ]] &&
    [[ $(find "$AGENT_RUNS_DIR/chains" -name '*.json' ! -name '*.pipeline.json' ! -name '*.check.json' -type f | wc -l | tr -d ' ') == 1 ]]
}
name='parallel admission race'; check race_results_ok
# Workspace root is not a repository; tasks use independent external worktrees.
mkdir -p "$T/workspace/build/tasks"
git -C "$T/worktree" worktree add -q -b workspace-second "$T/worktree-second" HEAD
ln -s "$T/worktree" "$T/worktree-link"
for task in wsA wsB wsSame; do
    wt="$T/worktree"; [[ $task == wsB ]] && wt="$T/worktree-second"
    [[ $task == wsSame ]] && wt="$T/worktree-link/"
    python3 - "$T/workspace/build/tasks/$task.json" "$wt" <<'PYWORKSPACE'
import json, sys
with open(sys.argv[1], 'w') as f:
    json.dump({'base': 'dev', 'repos': [{'repo': 'app', 'worktree': sys.argv[2]}]}, f)
PYWORKSPACE
done
printf 'Owns: `alpha/`\n\n## Verify\n- true\n' > "$T/workspace/a.md"
printf 'Owns: `beta/`\n\n## Verify\n- true\n' > "$T/workspace/b.md"
: > "$T/calls"
( cd "$T/workspace" && "$SOURCE/bin/agent-chain" wsA --brief a.md --reviewer deepseek -- agent-agy wsA --model gemini-4-hydrogen-high prompt >"$T/ws-ready.out" 2>&1 ); ws_ready=$?
name='non-git workspace reaches coder and ready'; check test "$ws_ready" -eq 0; check contains "$T/calls" 'agent-agy'; check contains "$T/workspace/build/logs/wsA.chain.md" 'State: READY'
rm -rf "$AGENT_RUNS_DIR/chains"
( cd "$T/workspace" && MAX_WORKERS=2 CODER_SLEEP=8 "$SOURCE/bin/agent-chain" wsA --brief a.md --reviewer deepseek -- agent-agy wsA prompt >"$T/wsA.out" 2>&1 ) & ws_pid=$!
tries=0
while [[ ! -f $AGENT_RUNS_DIR/chains/wsA.json && $tries -lt 100 ]]; do sleep 0.05; tries=$((tries + 1)); done
wsA_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool"))' "$AGENT_RUNS_DIR/chains/wsA.json")
name='agy coder without --model gets agy-gemini pool'; check test "$wsA_pool" = "agy-gemini"
( cd "$T/workspace" && MAX_WORKERS=2 "$SOURCE/bin/agent-chain" wsSame --brief b.md --reviewer deepseek -- agent-agy wsSame --model claude-sonnet-5-5-medium prompt >"$T/wsSame.out" 2>&1 ); ws_same=$?
name='non-git workspace refuses symlinked same worktree'; check test "$ws_same" -eq 2; check contains "$T/wsSame.out" 'needs its own worktree'
( cd "$T/workspace" && MAX_WORKERS=2 "$SOURCE/bin/agent-chain" wsB --brief b.md --reviewer deepseek -- agent-agy wsB --model claude-sonnet-5-5-medium prompt >"$T/wsB.out" 2>&1 ); ws_b=$?
name='non-git workspace admits distinct worktree while live'; check test "$ws_b" -eq 0; check kill -0 "$ws_pid"; check contains "$T/workspace/build/logs/wsB.chain.md" 'State: READY'
wait "$ws_pid"; ws_a=$?; check test "$ws_a" -eq 0
ws_wait=$("$SOURCE/bin/agent-chain" --wait wsA --minutes 1); ws_wait_status=$?
name='workspace wait prints workspace report path'; check test "$ws_wait_status" -eq 0; check test "$ws_wait" = "$(printf 'wsA READY\nchain: %s/build/logs/wsA.chain.md' "$T/workspace")"

# Each task has two repos; their first worktrees differ but their second is shared.
git -C "$T/worktree" worktree add -q -b workspace-third "$T/worktree-third" HEAD
python3 - "$T/workspace/build/tasks" "$T/worktree" "$T/worktree-second" "$T/worktree-third" <<'PYMULTI'
import json, os, sys
state_dir, first, shared, third = sys.argv[1:]
for ident, wt in [('multiA', first), ('multiB', third)]:
    with open(os.path.join(state_dir, ident + '.json'), 'w') as f:
        json.dump({'base': 'dev', 'repos': [{'repo': 'first', 'worktree': wt}, {'repo': 'shared', 'worktree': shared}]}, f)
PYMULTI
printf 'Owns: `alpha/`\n\n## Verify\nVerify cwd: first\n- true\n' > "$T/workspace/multi-a.md"
printf 'Owns: `beta/`\n\n## Verify\nVerify cwd: first\n- true\n' > "$T/workspace/multi-b.md"
rm -rf "$AGENT_RUNS_DIR/chains"
( cd "$T/workspace" && MAX_WORKERS=2 CODER_SLEEP=8 "$SOURCE/bin/agent-chain" multiA --brief multi-a.md --reviewer deepseek -- agent-agy multiA --model gemini-4-hydrogen-high prompt >"$T/multiA.out" 2>&1 ) & multi_pid=$!
tries=0
while [[ ! -f $AGENT_RUNS_DIR/chains/multiA.json && $tries -lt 100 ]]; do sleep 0.05; tries=$((tries + 1)); done
( cd "$T/workspace" && MAX_WORKERS=2 "$SOURCE/bin/agent-chain" multiB --brief multi-b.md --reviewer deepseek -- agent-agy multiB --model claude-sonnet-5-5-medium prompt >"$T/multiB.out" 2>&1 ); multi_status=$?
name='workspace refuses shared second worktree'; check test "$multi_status" -eq 2; check contains "$T/multiB.out" 'needs its own worktree'; check kill -0 "$multi_pid"
wait "$multi_pid"; multi_a=$?; check test "$multi_a" -eq 0
# Capture the registry from inside each stage, including the fix Verify.
reset_case; CAPTURE_PHASE=1; export CAPTURE_PHASE
makebrief 'cat "$AGENT_RUNS_DIR/chains/task.json" >> "$T/verify-phases.jsonl"; echo >> "$T/verify-phases.jsonl"'
REVIEW_VERDICT=FIX; export REVIEW_VERDICT
run_chain; name='chain phase captures'; check test "$code" -eq 0
python3 - "$T" "$AGENT_RUNS_DIR" <<'PYPHASE' || failed=$((failed+1))
import json, os, sys
root, runs = sys.argv[1:]
assert json.load(open(os.path.join(root, 'coder-phase.json')))['phase'] == 'coding'
records = [json.loads(line) for line in open(os.path.join(root, 'verify-phases.jsonl'))]
assert [r['phase'] for r in records] == ['verify', 'verify-fix']
command = 'cat "$AGENT_RUNS_DIR/chains/task.json" >> "$T/verify-phases.jsonl"; echo >> "$T/verify-phases.jsonl"'
assert all(r['phase_detail'] == command and r['phase_started'] for r in records)
assert json.load(open(os.path.join(runs, 'chains', 'task.json')))['phase'] == 'done'
PYPHASE
unset CAPTURE_PHASE

# Resumed coder inherits quota pool of recorded run.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'gpt-6-luna', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last "x" >"$T/resume-codex.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool"))' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder inherits quota pool from run record'; check test "$resume_code" -eq 0; check test "$task_pool" = "codex"
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"

# Foreign-cwd record falls back to tool-default (empty for codex).
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
mkdir -p "$T/other-repo"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/other-repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'gpt-6-luna', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last "x" >"$T/resume-foreign.out" 2>"$T/resume-foreign.err"; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder ignores foreign cwd record'; check test "$resume_code" -eq 0; check test -z "$task_pool"; check contains "$T/resume-foreign.err" 'ignoring registry of resumedTask from another repo'
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"

# Missing run record falls back to tool default and chain starts.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last "x" >"$T/resume-missing.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder missing record uses tool default and starts'; check test "$resume_code" -eq 0; check test -z "$task_pool"

# Explicit --model on the coder line beats the record and keeps recorded provider.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'gpt-6-luna', 'provider': 'vercel', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last --model minimax/minimax-m3.1-flash "x" >"$T/resume-explicit.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool"))' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder explicit model beats record and keeps recorded provider'; check test "$resume_code" -eq 0; check test "$task_pool" = "vercel"
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"

# Differing --provider on coder line stops recorded model carry.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'minimax/minimax-m3.1-flash', 'provider': 'vercel', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last --provider other "x" >"$T/resume-differing.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='differing provider stops model carry'; check test "$resume_code" -eq 0; check test -z "$task_pool"
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"

# Exercise admission and batch waiting against isolated registry records.
python3 - "$SOURCE" "$T" <<'PYTEST' || failed=$((failed+1))
import json, os, subprocess, sys, time
source, tmp = sys.argv[1:]
lib = os.path.join(source, 'lib')
runs = os.path.join(tmp, 'parallel-runs')
env = dict(os.environ, AGENT_RUNS_DIR=runs, AGENT_CHAIN_WAIT_REGISTER_SECONDS='1')
registry = os.path.join(lib, 'chain_registry.py')
lock = os.path.join(lib, 'hostlock.py')
os.makedirs(runs, exist_ok=True)
def brief(name, owns):
 p = os.path.join(tmp, name + '.md')
 open(p, 'w').write('# Brief\nOwns: `' + owns + '`\n\n## Goal\n')
 return p
a = brief('pa', 'test/')
b = brief('pb', 'test/chain.sh')
c = brief('pc', 'other/file')
def clear():
 import shutil
 shutil.rmtree(os.path.join(runs, 'chains'), ignore_errors=True)
def admit(ident, root, pool, path, maximum=0, repo='/repo', account='', extra_env=None):
 cmd = [sys.executable, lock, 'run', 'chains', '--', sys.executable, registry, 'admit', ident, repo, root, str(os.getpid()), pool, path, str(maximum)]
 if account:
  cmd += [root, json.dumps([root]), 'normal', 'deepseek', account]
 run_env = dict(env, **(extra_env or {}))
 return subprocess.run(cmd, env=run_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
def check(name, condition):
 print(('ok   ' if condition else 'FAIL ') + name, flush=True)
 if not condition: failures.append(name)
failures=[]
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','b',c,1); check('parallel refuses max_workers', r.returncode == 2 and b'A' in r.stderr)
clear(); admit('A', '/a', 'a', a); path=os.path.join(runs,'chains','A.json'); data=json.load(open(path)); del data['roots']; json.dump(data,open(path,'w')); r=admit('B','/a','b',c); check('parallel refuses legacy same root', r.returncode == 2 and b'A' in r.stderr)
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','b',b); check('parallel refuses owns overlap', r.returncode == 2 and b'test/chain.sh' in r.stderr)
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','b',c); check('parallel allows disjoint owns', r.returncode == 0)
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','a',c); check('parallel refuses same pool', r.returncode == 2 and r.stderr.strip() == b'agent-chain: pool a limit 1 reached: A')
d = brief('pd', 'third/file')
e = brief('pe', 'fourth/file')
f = brief('pf', 'fifth/file')
g = brief('pg', 'sixth/file')
clear()
r1=admit('A','/a','codex',a); r2=admit('B','/b','deepseek',c); r3=admit('C','/c','claude',d)
check('default config admits three chains on different pools', r1.returncode == 0 and r2.returncode == 0 and r3.returncode == 0)
clear()
r1=admit('O1','/o1','opencode-free',a); r2=admit('O2','/o2','opencode-free',c); r3=admit('O3','/o3','opencode-free',d); r4=admit('O4','/o4','opencode-free',e)
check('opencode-free admits three and refuses fourth', r1.returncode == 0 and r2.returncode == 0 and r3.returncode == 0 and r4.returncode == 2 and b'opencode-free' in r4.stderr and b'limit 3' in r4.stderr and b'O1' in r4.stderr and b'O2' in r4.stderr and b'O3' in r4.stderr)
clear()
r1=admit('C1','/c1','codex',a,repo='/repo1'); r2=admit('C2','/c2','codex',c,repo='/repo1')
check('codex refuses second with pool limit and running id', r1.returncode == 0 and r2.returncode == 2 and b'codex' in r2.stderr and b'limit 1' in r2.stderr and b'C1' in r2.stderr)
r3=admit('C3','/c3','codex',a,repo='/repo2')
check('codex limit counts running chain in another repo', r3.returncode == 2 and b'codex' in r3.stderr and b'limit 1' in r3.stderr and b'C1' in r3.stderr)
codex_two = os.path.join(tmp, 'codex-two.toml')
open(codex_two, 'w').write('[pool_limits]\ncodex = 2\n')
r4=admit('C4','/c4','codex',c,repo='/repo2',extra_env={'AGENT_KIT_MODELS': codex_two})
r5=admit('C5','/c5','codex',d,repo='/repo3',extra_env={'AGENT_KIT_MODELS': codex_two})
check('user pool_limits codex = 2 admits second and refuses third', r4.returncode == 0 and r5.returncode == 2 and b'limit 2' in r5.stderr)
agy_accounts = os.path.join(tmp, 'agy-accounts.toml')
open(agy_accounts, 'w').write('[model.agy-hydrogen-high]\naccounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]\n[model.agy-neon-high]\naccounts = ["acc9"]\n')
clear()
ag1=admit('G1','/g1','agy-gemini',a,account='acc1',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag_dup=admit('GD','/gd','agy-gemini',c,account='acc1',extra_env={'AGENT_KIT_MODELS': agy_accounts})
check('agy-gemini refuses second chain on same account', ag1.returncode == 0 and ag_dup.returncode == 2 and b'acc1' in ag_dup.stderr and b'G1' in ag_dup.stderr)
ag2=admit('G2','/g2','agy-gemini',c,account='acc2',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag3=admit('G3','/g3','agy-gemini',d,account='acc3',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag4=admit('G4','/g4','agy-gemini',e,account='acc4',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag5=admit('G5','/g5','agy-gemini',f,account='acc5',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag6=admit('G6','/g6','agy-gemini',g,account='acc6',extra_env={'AGENT_KIT_MODELS': agy_accounts})
check('agy-gemini admits five distinct active accounts and refuses sixth', all(r.returncode == 0 for r in (ag2, ag3, ag4, ag5)) and ag6.returncode == 2 and b'agy-gemini' in ag6.stderr and b'limit 5' in ag6.stderr)
agy_override = os.path.join(tmp, 'agy-override.toml')
open(agy_override, 'w').write('[pool_limits]\nagy-gemini = 2\n[model.agy-hydrogen-high]\naccounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]\n')
clear()
ao1=admit('O1','/o1','agy-gemini',a,account='acc1',extra_env={'AGENT_KIT_MODELS': agy_override})
ao2=admit('O2','/o2','agy-gemini',c,account='acc2',extra_env={'AGENT_KIT_MODELS': agy_override})
ao3=admit('O3','/o3','agy-gemini',d,account='acc3',extra_env={'AGENT_KIT_MODELS': agy_override})
check('explicit pool_limits overrides account count', ao1.returncode == 0 and ao2.returncode == 0 and ao3.returncode == 2 and b'limit 2' in ao3.stderr)
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','',c); check('parallel refuses this chain unknown pool', r.returncode == 2 and r.stderr.strip() == b'agent-chain: B has unknown quota pool (coder line has no resolvable --model)')
clear(); admit('A', '/a', '', a); r=admit('B','/b','b',c); check('parallel refuses other chain unknown pool', r.returncode == 2 and r.stderr.strip() == b'agent-chain: A has unknown quota pool' and b'(coder line' not in r.stderr)
clear(); admit('A', '/a', 'a', a); path=os.path.join(runs,'chains','A.json'); data=json.load(open(path)); data['pid']=99999999; json.dump(data,open(path,'w')); r=admit('B','/b','a',a,1); check('parallel ignores dead record', r.returncode == 0)
clear(); admit('A', '/a', 'a', a); path=os.path.join(runs,'chains','A.json'); data=json.load(open(path)); data['pid_start']='recycled process'; json.dump(data,open(path,'w')); r=admit('B','/b','a',a,1); check('parallel ignores recycled pid', r.returncode == 0)
annotated = os.path.join(tmp, 'annotated.md')
open(annotated, 'w').write('# Brief\nOwns: `src/{one,two}/**` (`test/chain.sh`)\n\n## Goal\n')
clear(); admit('A', '/a', 'a', annotated); r=admit('B','/b','b',b); check('parallel ignores owns annotations', r.returncode == 0)
expanded = brief('expanded', 'src/two/file')
clear(); admit('A', '/a', 'a', annotated); r=admit('B','/b','b',expanded); check('parallel expands owns braces', r.returncode == 2)
clear(); processes=[]
for ident in ('A','B'):
 processes.append(subprocess.Popen([sys.executable, lock, 'run', 'chains', '--', sys.executable, registry, 'admit', ident, '/repo', '/'+ident, str(os.getpid()), ident, c, '1'], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
check('registry admission serialization', sorted(p.wait() for p in processes) == [0,2])
def state(ident, value, started=None):
 path=os.path.join(runs,'chains',ident+'.json'); os.makedirs(os.path.dirname(path),exist_ok=True)
 record=dict(id=ident, root=tmp, state=value, pid=os.getpid(), pid_start=subprocess.check_output(['ps','-o','lstart=','-p',str(os.getpid())], text=True, env=dict(os.environ, LC_ALL='C')).strip())
 if started is not None: record['started']=started
 json.dump(record,open(path,'w'))
def wait(*ids):
 return subprocess.run([sys.executable, registry, 'wait', *ids, '--minutes', '1'], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
clear(); state('A','NEEDS-PM: failed'); state('B','running'); check('wait returns on first needs-pm', wait('A','B').returncode == 6)
state('A','READY'); state('B','READY (1 fix round)'); check('wait returns when all ready', wait('A','B').returncode == 0)
check('wait unknown id', wait('missing').returncode == 7)
r=subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait','NOPE'],env=env,capture_output=True,timeout=5); check('wait unknown ID prints no such chain once and exits 7', r.returncode == 7 and r.stderr.decode().splitlines() == ['no such chain NOPE'])
r=subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait'],env=env,capture_output=True); check('wait no ID prints usage', r.returncode == 2 and b'usage:' in r.stderr)
for args in [('A','--minutes','0'), ('A','--minutes'), ('bad/id',)]:
 r=subprocess.run([sys.executable,registry,'wait',*args],env=env,capture_output=True)
 check('wait invalid arguments print usage',r.returncode == 2 and b'usage:' in r.stderr)
import threading
writer=threading.Thread(target=lambda: (time.sleep(1),state('delayed','READY')))
writer.start()
r=subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait','delayed'],env=dict(env,AGENT_CHAIN_WAIT_REGISTER_SECONDS='3'),capture_output=True,timeout=5)
writer.join(); check('wait picks up delayed registration',r.returncode == 0 and b'delayed READY' in r.stdout)
import datetime
def ago(seconds):
 return (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=seconds)).isoformat()
def wait_new(*args):
 return subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait',*args],env=dict(env,AGENT_CHAIN_WAIT_REGISTER_SECONDS='1',AGENT_CHAIN_WAIT_POLL_SECONDS='0.1'),capture_output=True,text=True,timeout=10)
state('old','READY',ago(600))
r=wait_new('old'); check('wait plain returns old terminal record at once',r.returncode == 0 and 'old READY' in r.stdout)
r=wait_new('old','--new'); check('wait new ignores old terminal record',r.returncode == 2 and 'no new chain old' in r.stderr)
r=wait_new('--new','old','--minutes','1'); check('wait new takes the flag before the ids',r.returncode == 2 and 'no new chain old' in r.stderr)
state('recent','NEEDS-PM: failed',ago(5))
r=wait_new('recent','--new'); check('wait new reports a recent terminal record',r.returncode == 6 and 'recent NEEDS-PM: failed' in r.stdout)
state('old','running',ago(600))
try:
 subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait','old','--new'],env=dict(env,AGENT_CHAIN_WAIT_REGISTER_SECONDS='1',AGENT_CHAIN_WAIT_POLL_SECONDS='0.1'),capture_output=True,timeout=3)
 running_reported=True
except subprocess.TimeoutExpired:
 running_reported=False
check('wait new keeps polling a running record', not running_reported)
writer=threading.Thread(target=lambda: (time.sleep(.6),state('relaunched','READY (1 fix round)',ago(0))))
writer.start()
r=wait_new('relaunched','--new'); writer.join()
check('wait new picks up the relaunched record',r.returncode == 0 and 'relaunched READY (1 fix round)' in r.stdout)
# The record keeps its old started time until the relaunch rewrites it; only then is it reported.
state('rewritten','READY',ago(600))
writer=threading.Thread(target=lambda: (time.sleep(.6),state('rewritten','NEEDS-PM: failed',ago(0))))
writer.start()
r=wait_new('rewritten','--new'); writer.join()
check('wait new reports a record rewritten during the wait',r.returncode == 6 and 'rewritten NEEDS-PM: failed' in r.stdout)
# A chain that was running when the wait began and goes terminal during it is still this wait's chain.
state('long','running',ago(600))
writer=threading.Thread(target=lambda: (time.sleep(.8),state('long','NEEDS-PM: no reviewer verdict',ago(600))))
writer.start()
r=wait_new('long','--new'); writer.join()
check('wait new reports a chain that went terminal after it began',r.returncode == 6 and 'no new chain' not in r.stderr and 'long NEEDS-PM: no reviewer verdict' in r.stdout)
# A stale ID must not hide the other IDs' states when the register window expires.
state('stale','READY',ago(600)); state('other','READY (1 fix round)',ago(5))
r=wait_new('stale','other','--new')
check('wait new reports other ids before exiting on a stale one',r.returncode == 2 and 'no new chain stale' in r.stderr and 'other READY (1 fix round)' in r.stdout)
# A live replacement owns the ID, so its old started does not make it stale.
state('swapping','NEEDS-PM: stopped by agent-stop',ago(600))
os.makedirs(os.path.join(runs,'chains','swapping.replacing'),exist_ok=True)
owner=subprocess.check_output(['ps','-o','lstart=','-p',str(os.getpid())], text=True, env=dict(os.environ, LC_ALL='C')).strip()
json.dump([os.getpid(),owner],open(os.path.join(runs,'chains','swapping.replacing','owner'),'w'))
try:
 subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait','swapping','--new','--minutes','1'],env=dict(env,AGENT_CHAIN_WAIT_REGISTER_SECONDS='1',AGENT_CHAIN_WAIT_POLL_SECONDS='0.1'),capture_output=True,text=True,timeout=3); swapping_rc='reported'
except subprocess.TimeoutExpired:
 swapping_rc='waiting'
check('wait new keeps waiting while a replacement is live', swapping_rc == 'waiting')
import shutil; shutil.rmtree(os.path.join(runs,'chains','swapping.replacing'), ignore_errors=True)
state('dead','running'); dead_path=os.path.join(runs,'chains','dead.json'); data=json.load(open(dead_path)); data['pid']=99999999; json.dump(data,open(dead_path,'w'))
r=wait('dead'); check('wait persists dead chain',r.returncode == 6 and b'dead NEEDS-PM: chain died' in r.stdout and json.load(open(dead_path))['state'] == 'NEEDS-PM: chain died')
sys.path.insert(0, lib)
import chain_registry
from unittest import mock
import contextlib, io
chain_registry.DIRECTORY = os.path.join(runs, 'chains')
for value, expected in [('60s', 60), ('', 60), ('nan', 60), ('inf', 60), ('-5', 0)]:
 out, err = io.StringIO(), io.StringIO()
 with mock.patch.dict(os.environ, {'AGENT_CHAIN_WAIT_REGISTER_SECONDS': value}), mock.patch.object(chain_registry.time, 'monotonic', side_effect=[0, 0, expected]), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
  code = chain_registry.wait(['not-registered'])
 check('wait registration value '+repr(value), code == 7 and 'no such chain not-registered' in err.getvalue())
data['state'] = 'running'; json.dump(data,open(dead_path,'w'))
out = io.StringIO()
with mock.patch.object(chain_registry, 'write', side_effect=OSError('disk full')), contextlib.redirect_stdout(out):
 code = chain_registry.wait(['dead'])
check('wait reports dead when persistence fails', code == 6 and 'dead NEEDS-PM: chain died' in out.getvalue())
for args in ([], ['phase'], ['phase', 'missing']):
 r=subprocess.run([sys.executable,registry,*args],env=env,capture_output=True)
 check('registry incomplete arguments '+repr(args), r.returncode == 2 and b'Traceback' not in r.stderr)
state('reused','running'); reused_path=os.path.join(runs,'chains','reused.json'); data=json.load(open(reused_path)); data['pid_start']='recycled'; json.dump(data,open(reused_path,'w'))
r=wait('reused'); check('wait persists reused pid',r.returncode == 6 and json.load(open(reused_path))['state'] == 'NEEDS-PM: chain died')
state('finished','READY'); finished_path=os.path.join(runs,'chains','finished.json'); before=open(finished_path,'rb').read()
for ident in ('absent','finished'):
 r=subprocess.run([sys.executable,registry,'phase',ident,'verify','ignored'],env=env,capture_output=True)
 check('phase ignores '+ident,r.returncode == 0)
check('phase preserves finished bytes',open(finished_path,'rb').read() == before and not os.path.exists(os.path.join(runs,'chains','absent.json')))
state('phase','running')
r=subprocess.run([sys.executable,registry,'phase','phase','verify','a\n\t\x1b'+('x'*210)],env=env,capture_output=True)
data=json.load(open(os.path.join(runs,'chains','phase.json')))
check('phase sanitizes and caps detail',r.returncode == 0 and data['phase_detail'] == ('a   '+('x'*210))[:200] and bool(data['phase_started']))
r=subprocess.run([sys.executable,registry,'phase','phase','review'],env=env,capture_output=True)
check('phase clears absent detail',r.returncode == 0 and json.load(open(os.path.join(runs,'chains','phase.json')))['phase_detail'] == '')
state('A','running'); os.makedirs(os.path.join(tmp,'build','logs'),exist_ok=True)
open(os.path.join(tmp,'build','logs','A.ask'),'w').write('Which option?')
json.dump(dict(id='A',status='running',runner=os.getpid(),cwd=tmp),open(os.path.join(runs,'A.run.json'),'w'))
r=wait('A'); check('wait returns on question', r.returncode == 4 and b'question: Which option?' in r.stdout)
sys.exit(bool(failures))
PYTEST
# Owns snapshots compare actual content, including across commits.
reset_case; rm -f build/tasks/task.json; printf 'Owns: `tracked`\n\n## Verify\n- true\n' > brief.md
CHANGE_TREE=1; export CHANGE_TREE; run_chain
name='review owns edit reports path'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'Changed during review: tracked'
reset_case; printf 'Owns: `tracked`\n\n## Verify\n- true\n' > brief.md
OUTSIDE_CHANGE=1; export OUTSIDE_CHANGE; run_chain; unset OUTSIDE_CHANGE
name='review outside commit preserves owns'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'Tree outside Owns changed during review: outside-review'
rm -f outside-review
reset_case; printf 'Owns: `tracked`\n\n## Verify\n- true\n' > brief.md
EMPTY_COMMIT=1; export EMPTY_COMMIT; run_chain; unset EMPTY_COMMIT
name='empty HEAD change preserves owns'; check test "$code" -eq 0; check not_contains build/logs/task.chain.md 'Tree outside Owns changed during review:'
git reset -q --hard HEAD~1
reset_case; REMOVE_CHAIN_RECORD=1; export REMOVE_CHAIN_RECORD; run_chain; unset REMOVE_CHAIN_RECORD
name='missing review registry is infrastructure failure'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot read tree'
# A real chain record guards manual run IDs, and stopping prevents the next stage.
reset_case; CODER_SLEEP=15; export CODER_SLEEP
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stop-chain.out" 2>&1 & chain_pid=$!
tries=0; while [[ ! -f $AGENT_RUNS_DIR/chains/task.json || ! -s $T/calls ]] && [[ $tries -lt 100 ]]; do sleep 0.05; tries=$((tries+1)); done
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
"$SOURCE/bin/agent-stop" task >"$T/stop.out" 2>&1; stop_code=$?; wait "$chain_pid" 2>/dev/null || true; unset CODER_SLEEP
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement refuses before Verify'; check test "$swap_code" -eq 2; check contains "$T/swap" 'never passed Verify'
name='stop chain in coding'; check test "$stop_code" -eq 0; check contains "$T/stop.out" 'stopped chain task'; check contains build/logs/task.chain.md 'State: NEEDS-PM: stopped by agent-stop'; check count_is agent-deepseek 0
python3 "$SOURCE/lib/chain_registry.py" owner task; owner_code=$?
name='finished chain does not own id'; check test "$owner_code" -eq 0
"$SOURCE/bin/agent-chain" --wait task >"$T/stopped-wait" 2>&1; wait_code=$?; check test "$wait_code" -eq 6; check contains "$T/stopped-wait" 'task NEEDS-PM: stopped by agent-stop'
reset_case; REVIEW_SLEEP=15; export REVIEW_SLEEP
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stop-review.out" 2>&1 & chain_pid=$!
tries=0; while [[ ! -f $T/review-count && $tries -lt 100 ]]; do sleep 0.05; tries=$((tries+1)); done
AGENT_CHAIN_OWNER=task "$SOURCE/bin/agent-run" task-review --minutes 1 -- bash -c 'sleep 30' >"$T/review-run.out" 2>&1 & review_runner=$!
tries=0; while [[ ! -f $AGENT_RUNS_DIR/task-review.run.json && $tries -lt 100 ]]; do sleep 0.05; tries=$((tries+1)); done
review_pid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$AGENT_RUNS_DIR/task-review.run.json")
"$SOURCE/bin/agent-stop" task >"$T/stop.out" 2>&1; stop_code=$?; wait "$chain_pid" 2>/dev/null || true; unset REVIEW_SLEEP
wait "$review_runner" 2>/dev/null || true
name='stop chain in review'; check test "$stop_code" -eq 0; check contains "$T/stop.out" 'stopped task-review (pid '; check not_running "$review_pid"; check contains build/logs/task.chain.md 'State: NEEDS-PM: stopped by agent-stop'; sleep 0.2; check test "$(cat "$T/review-count")" -eq 1; check count_is agent-route 0
# Replace the just-stopped chain and preserve its actual stop time.
STOP_END=$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["review_attempts"][-1]["end_reason"] == "stopped"; print(r["review_attempts"][-1]["end"])' "$AGENT_RUNS_DIR/chains/task.json") || failed=$((failed+1))
mkdir "$AGENT_RUNS_DIR/chains/task.replacing"
printf '[99999999,"old process"]\n' > "$AGENT_RUNS_DIR/chains/task.replacing/owner"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='replace stopped chain with dead marker owner'; check test "$STOP_END" = "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["review_attempts"][0]["end"])' "$AGENT_RUNS_DIR/chains/task.json")"; check test "$swap_code" -eq 0; check count_is agent-agy 1; check contains build/logs/task.chain.md 'State: READY'; check contains build/logs/task.chain.md 'stopped'; check test ! -e "$AGENT_RUNS_DIR/chains/task.replacing"
# An orphaned review run is still stopped when its chain is gone.
"$SOURCE/bin/agent-run" orphan-review --minutes 1 -- bash -c 'sleep 30' >"$T/orphan.out" 2>&1 & orphan_runner=$!
tries=0; while [[ ! -f $AGENT_RUNS_DIR/orphan-review.run.json && $tries -lt 100 ]]; do sleep 0.05; tries=$((tries+1)); done
orphan_pid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$AGENT_RUNS_DIR/orphan-review.run.json")
"$SOURCE/bin/agent-stop" orphan >"$T/orphan-stop.out" 2>&1; orphan_code=$?; wait "$orphan_runner" 2>/dev/null || true
name='stop orphan review without live chain'; check contains "$T/orphan-stop.out" 'no run file for orphan'; check contains "$T/orphan-stop.out" 'stopped orphan-review (pid '; check not_running "$orphan_pid"
python3 - "$SOURCE/lib" <<'PYGUARD' || failed=$((failed+1))
import os, signal, sys
from unittest import mock
sys.path.insert(0, sys.argv[1])
import chain_registry as c
record={'id':'T','pid':12345,'pid_start':'original','state':'running'}
signals=[]
with mock.patch.object(c,'live_records',return_value=[record]), mock.patch.object(c,'process_start',return_value='original'), mock.patch.object(c.os,'kill',side_effect=lambda p,s: signals.append((p,s))), mock.patch.object(c.subprocess,'check_output',side_effect=OSError('failure')):
 assert c.stop(['T']) == 1
assert signals == [(12345,signal.SIGSTOP),(12345,signal.SIGCONT)]
with mock.patch.object(c,'live_records',return_value=[dict(record,pid=None)]):
 assert c.stop(['T']) == 0
print('ok   stop resumes on failure and skips malformed pid')
PYGUARD
# Share the live replacement scenarios; the reviewer gate avoids fixed sleeps.
export AGENT_CHAIN_WAIT_POLL_SECONDS=0.2
start_slow_review() {
 reset_case; rm -f "$T/review-release"; REVIEW_GATE="$T/review-release"; export REVIEW_GATE
 if [[ ${START_TARGET_WAIT:-0} == 1 ]]; then
  rm -f "$AGENT_RUNS_DIR/chains/task.json"
  "$SOURCE/bin/agent-chain" --wait task >"$T/target-wait" 2>&1 & target_wait_pid=$!
 fi
 "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/swap-original" 2>&1 & chain_pid=$!
 tries=0; while [[ ! -s $T/review-count && $tries -lt 200 ]]; do sleep 0.05; tries=$((tries+1)); done
 unset REVIEW_GATE
}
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
tries=0; while [[ ! -s $T/review-2.argv && $tries -lt 200 ]]; do sleep 0.05; tries=$((tries+1)); done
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
# Stopping the review run alone leaves the chain live. Its replacement may fix once.
start_slow_review
rm -f "$AGENT_RUNS_DIR/task-review.run.json"
AGENT_CHAIN_OWNER=task AGENT_RUN_WATCHDOG_INTERVAL=0.1 "$SOURCE/bin/agent-run" task-review --minutes 1 -- bash -c 'sleep 30' >"$T/swap-run" 2>&1 & review_runner=$!
tries=0; while [[ ! -f $AGENT_RUNS_DIR/task-review.run.json && $tries -lt 100 ]]; do sleep 0.05; tries=$((tries+1)); done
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
name='replacement respects fix budget (default 1)'; check test "$swap_code" -eq 6; check count_is agent-route 1; check contains build/logs/task.chain.md 'FIX after one fix round'
reset_case; REVIEW_VERDICT=FIX REVIEW_VERDICT_AFTER_FIX=FIX; export REVIEW_VERDICT REVIEW_VERDICT_AFTER_FIX; run_chain; unset REVIEW_VERDICT REVIEW_VERDICT_AFTER_FIX
name='default budget 1 stops on second review FIX'; check test "$code" -eq 6; check count_is agent-route 1; check contains build/logs/task.chain.md 'FIX after one fix round'
# Review verdicts needing PM work can be verified and reviewed again, with the fix round spent.
pm_review_chain() { reset_case; REVIEW_VERDICT=$1; export REVIEW_VERDICT; run_chain; unset REVIEW_VERDICT; : > "$T/calls"; }
pm_review_chain DESIGN; printf changed >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek --review-effort high >"$T/swap" 2>&1; swap_code=$?
name='PM design fix verifies and reviews'; check test "$code" -eq 6; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY (1 fix round)'; check contains build/logs/task.chain.md 'Verify PASS'; check contains build/logs/task.chain.md 'Replacement: rerunning Verify after PM fix (NEEDS-PM: design finding)'; check count_is agent-route 0; check test "$(cat "$T/check-count")" -eq 2; check contains build/logs/task-review.attempt-1.out 'DESIGN: decide'; check python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["reviewer"] == "deepseek" and r["review_effort"] == "high"' "$AGENT_RUNS_DIR/chains/task.json"
pm_review_chain DESIGN
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='PM design second opinion reruns verify'; check test "$swap_code" -eq 0; check test "$(cat "$T/check-count")" -eq 2; check contains build/logs/task.chain.md 'State: READY (1 fix round)'
pm_review_chain IMPRECISE; printf changed >> tracked; REVIEW_VERDICT=FIX; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='PM imprecise fix cannot route again'; check test "$code" -eq 6; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: FIX after one fix round'; check count_is agent-route 0
printf more >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='second PM fix verifies and reviews'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY (1 fix round)'; check contains build/logs/task.chain.md 'Replacement: rerunning Verify after PM fix (NEEDS-PM: FIX after one fix round)'; check count_is agent-route 0
pm_review_chain DESIGN; printf changed >> tracked; CHECK_FAIL=always; export CHECK_FAIL
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset CHECK_FAIL
name='PM fix verify failure stops review'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check count_is agent-route 0; check count_is agent-deepseek 0
printf more >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='PM fix verify failure preserves fix round'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY (1 fix round)'; check test "$(cat "$T/check-count")" -eq 4
pm_review_chain DESIGN; REVIEW_VERDICT=DESIGN; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='PM replacement preserves design finding'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: design finding'
# Coder exits leave a checkpoint that permits a hand-resumed tree to be verified.
coder_failed_chain() { reset_case; CODER_FAIL=${1:-3}; export CODER_FAIL; run_chain; unset CODER_FAIL; }
entry_coder_failed() { python3 -c 'import json,sys; assert json.load(open(sys.argv[1])).get("coder_failed") is (sys.argv[2] == "true")' "$AGENT_RUNS_DIR/chains/task.entry" "$1"; }
coder_failed_chain; printf changed >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after coder exit verifies and reviews'; check test "$code" -eq 6; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; check contains build/logs/task.chain.md 'Coder exit: 3'; check contains build/logs/task.chain.md 'Replacement: running Verify after coder exit 3'; check count_is agent-deepseek 1; check count_is agent-agy 1; check entry_coder_failed false; check python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["verify_passed"] is True' "$AGENT_RUNS_DIR/chains/task.entry"
coder_failed_chain; CHECK_FAIL=always; export CHECK_FAIL
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset CHECK_FAIL
name='replacement after coder exit red verify needs pm'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check count_is agent-deepseek 0; check entry_coder_failed true
printf changed >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'
coder_failed_chain 7
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after coder interrupted reviews'; check test "$code" -eq 6; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; check contains build/logs/task.chain.md 'Coder exit: 7'
coder_failed_chain; REVIEW_VERDICT=FIX; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='replacement after coder exit FIX routes one round'; check test "$swap_code" -eq 0; check count_is agent-route 1; check contains build/logs/task.chain.md 'READY (1 fix round)'
coder_failed_chain
python3 - "$AGENT_RUNS_DIR/chains/task.entry" <<'PYLEGACYCODER'
import json,sys
p=sys.argv[1]; entry=json.load(open(p)); del entry['coder_failed']; json.dump(entry,open(p,'w'))
PYLEGACYCODER
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='coder exit entry without coder_failed is refused'; check test "$swap_code" -eq 2; check count_is agent-deepseek 0
# Failed initial Verify retains a checkpoint for replacement on the unchanged tree.
failed_verify_chain() {
 reset_case; rm -f "$T/verify-green"; makebrief '"$T/check" && test -f "$T/verify-green"'
 run_chain
}
entry_verified() { python3 -c 'import json,sys; assert json.load(open(sys.argv[1])).get("verify_passed") is (sys.argv[2] == "true")' "$AGENT_RUNS_DIR/chains/task.entry" "$1"; }
failed_verify_chain
name='replacement after verify failed reruns verify and reviews'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check entry_verified false
touch "$T/verify-green"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
check test "$swap_code" -eq 0; check contains build/logs/task.chain.log 'Replacement: rerunning Verify after verify failed'; check contains build/logs/task.chain.md 'State: READY'; check count_is agent-deepseek 1; check count_is agent-agy 1; check entry_verified true
reset_case; rm -f "$T/verify-green"
printf 'Owns: `tracked`\n\n## Verify\n- test -f "$T/verify-green" && echo reverified >> tracked\n' > brief.md
run_chain; touch "$T/verify-green"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after verify failed reverify writes owned file'; check test "$code" -eq 6; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; check not_contains build/logs/task.chain.md 'reviewer changed the tree'
check python3 -c 'import hashlib,json,sys; p=sys.argv[2]; digest=hashlib.sha256(b"file:0:"); digest.update(open(p,"rb").read()); assert json.load(open(sys.argv[1]))["tree"]["files"][p] == digest.hexdigest()' "$AGENT_RUNS_DIR/chains/task.entry" tracked
failed_verify_chain
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after verify failed red verify needs pm'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check count_is agent-deepseek 0; check entry_verified false
touch "$T/verify-green"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
check test "$swap_code" -eq 0; check entry_verified true
failed_verify_chain; touch "$T/verify-green"
REVIEW_VERDICT=FIX; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='replacement after verify failed keeps one fix round'; check test "$swap_code" -eq 0; check count_is agent-route 1; check contains build/logs/task.chain.md 'READY (1 fix round)'
failed_verify_chain; touch "$T/verify-green"; printf changed >> tracked
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement after verify failed and hand fix reruns verify'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.log 'Replacement: rerunning Verify after PM fix (NEEDS-PM: verify failed:'; check contains build/logs/task.chain.md 'State: READY'; check count_is agent-deepseek 1; check entry_verified true
git checkout -- tracked
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --no-review -- agent-agy task prompt >/dev/null 2>&1
python3 - "$AGENT_RUNS_DIR/chains/task.entry" <<'PYLEGACY'
import json,sys
p=sys.argv[1]; entry=json.load(open(p)); del entry['verify_passed']; json.dump(entry,open(p,'w'))
PYLEGACY
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='entry without verify_passed counts as verified'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; check test "$(cat "$T/check-count")" -eq 1
reset_case
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex -- agent-agy task prompt >"$T/swap" 2>&1; swap_code=$?
name='bare codex reviewer names the form'; check test "$swap_code" -eq 2; check contains "$T/swap" 'use codex:<model|key>'
"$SOURCE/bin/agent-chain" >"$T/swap" 2>&1; swap_code=$?
name='usage lists reviewer forms'; check test "$swap_code" -eq 2; check contains "$T/swap" 'codex:<model|key>'
# A chain that ran its fix round and then stopped keeps its pre-fix checkpoint with fix_ran true.
# Replacing its reviewer reruns Verify on the post-fix tree, refreshes the checkpoint and reviews it.
entry_tree() { # $1 = entry file, $2 = repo-relative file that must match the saved post-fix snapshot
 python3 - "$1" "$2" <<'PYENTRY'
import hashlib, json, os, sys
entry = json.load(open(sys.argv[1])); path = sys.argv[2]
st = os.stat(path); digest = hashlib.sha256(b'file:' + str(st.st_mode & 0o111).encode() + b':')
digest.update(open(path, 'rb').read())
assert entry['fix_ran'] is True, entry.get('fix_ran')
assert entry['tree']['files'][path] == digest.hexdigest(), (entry['tree']['files'].get(path), digest.hexdigest())
PYENTRY
}
post_fix_chain() { # ends after the fix round with a changed tree and the pre-fix checkpoint saved
 reset_case; REVIEW_VERDICT=FIX CHECK_FAIL=after_first FIX_PATH=tracked; export REVIEW_VERDICT CHECK_FAIL FIX_PATH
 run_chain; unset REVIEW_VERDICT CHECK_FAIL FIX_PATH
 : > "$T/calls"; rm -f "$T/review-count" "$T/check-count" "$T/review-1.argv" "$T/review-2.argv"
}
post_fix_chain
python3 - "$AGENT_RUNS_DIR/chains/task.json" <<'PYFAILED'
import json, sys
path = sys.argv[1]; record = json.load(open(path)); record.update(state='NEEDS-PM: fix failed', phase='done'); json.dump(record, open(path, 'w'))
PYFAILED
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='replacement after fix verifies and reviews post-fix tree'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check test "$(cat "$T/check-count")" -eq 1; check count_is agent-agy 0; check count_is agent-route 0; check entry_tree "$AGENT_RUNS_DIR/chains/task.entry" tracked; check contains build/logs/task.chain.log 'Replacement: tree differs from checkpoint after fix round; rerunning Verify'
post_fix_chain
CHECK_FAIL=always; export CHECK_FAIL
makebrief "\"$T/check\"
echo post-fix-only > \"$T/postfix-only\""
rm -f "$T/postfix-only"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?; unset CHECK_FAIL
name='replacement after fix red verify needs pm'; check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed after fix'; check test "$(cat "$T/check-count")" -eq 2; check test ! -e "$T/postfix-only"; check not_contains "$T/calls" 'agent-codex'
# A route failure after the fix round is replaceable too; its tree still matches, so no second Verify.
reset_case; REVIEW_VERDICT=FIX ROUTE_FAIL=always; export REVIEW_VERDICT ROUTE_FAIL; run_chain; unset REVIEW_VERDICT ROUTE_FAIL
: > "$T/calls"; rm -f "$T/review-count" "$T/review-1.argv" "$T/review-2.argv"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='replacement after route failure with fix_ran'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check count_is agent-route 0; check count_is agent-agy 0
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
# A changed tree whose Verify fails stops with the Verify result and never launches review.
reset_case; run_chain; : > "$T/calls"; rm -f "$T/review-count" "$T/review-1.argv" "$T/review-2.argv"
printf 'changed\n' >> tracked; CHECK_FAIL=always; export CHECK_FAIL
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset CHECK_FAIL
name='changed tree + failing Verify stops before review'
check test "$swap_code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: verify failed:'; check count_is agent-deepseek 0; check count_is agent-agy 0; check test ! -e "$T/review-count"
git checkout -- tracked
# A completed fix round saves the post-fix tree as the checkpoint.
reset_case; REVIEW_VERDICT=FIX FIX_PATH=tracked; export REVIEW_VERDICT FIX_PATH; run_chain; unset REVIEW_VERDICT FIX_PATH
name='fix round refreshes the checkpoint'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check entry_tree "$AGENT_RUNS_DIR/chains/task.entry" tracked
"$SOURCE/bin/agent-chain" --replace-reviewer no-such-chain --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement refuses unknown ID'; check test "$swap_code" -eq 2; check contains "$T/swap" 'unknown ID'
for target in 0 nope 15; do
 "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek --review-minutes 15 --review-target "$target" -- agent-agy task prompt >"$T/swap" 2>&1; swap_code=$?
 name='invalid review target'; check test "$swap_code" -eq 2
done
unset AGENT_CHAIN_WAIT_POLL_SECONDS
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
 with mock.patch.object(c,'read',side_effect=[base,record]), mock.patch.object(c.runstatus,'read_record',return_value=None), contextlib.redirect_stdout(out):
  result=c.wait(['x'])
 assert result==expected, (result,out.getvalue())
 if expected==5: assert 'reviewer unknown' in out.getvalue() and 'cap unknown' in out.getvalue()
print('ok   finished reviews do not wake waiters and missing review metadata is safe')
PYWAITREVIEW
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
# Activity uses the same Deepcode session selection as the Monitor, including a session with no inbox footer.
python3 - "$SOURCE/lib" "$T" <<'PYACTIVITY' || failed=$((failed+1))
import datetime, hashlib, json, os, sys, time
from unittest import mock
sys.path.insert(0,sys.argv[1]); import chain_registry as c
root=sys.argv[2]; cwd=os.path.join(root,'repo'); project=os.path.join(root,'.deepcode','projects')
name=os.path.basename(cwd)+'-'+hashlib.sha256(cwd.encode()).hexdigest()[:16]
os.makedirs(os.path.join(project,name),exist_ok=True)
p=os.path.join(project,name,'session.jsonl')
with open(p,'w') as f: f.write(json.dumps({'createTime':datetime.datetime.now(datetime.timezone.utc).isoformat()})+'\n')
run=dict(agent='deepcode',cwd=cwd,started=(datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(seconds=10)).isoformat())
record=dict(id='other',root=cwd,logs_root=cwd,review_started=run['started'])
with mock.patch.object(c.runstatus,'read_record',return_value=run), mock.patch.object(c.os.path,'expanduser',return_value=root):
 assert c.activity(record).endswith('s ago')
print('ok   review activity reads Monitor session')
PYACTIVITY
# Review input and replacement regressions.
reset_case; REVIEWER=agy:claude-sonnet-5-5-medium REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEWER REVIEW_VERDICT RESUME_VERDICT
run_chain; unset REVIEWER REVIEW_VERDICT RESUME_VERDICT
name='agy Claude resume keeps authorization'; check test "$code" -eq 0; check contains "$T/calls" $'--resume\tlast\t--minutes\t6\t--allow-claude'
reset_case; REVIEWER=agy:gemini-4-hydrogen-high; export REVIEWER; run_chain; unset REVIEWER
name='review diff path is absolute'; check contains "$T/calls" "$T/repo/build/logs/task-review.diff"
for extra in 'MISSING: review diff' 'wt/r@b/build/logs/task-review.diff:1 — Missing diff file'; do
 reset_case; REVIEW_VERDICT=FIX REVIEW_OUT_EXTRA="$extra"; export REVIEW_VERDICT REVIEW_OUT_EXTRA
 run_chain; unset REVIEW_VERDICT REVIEW_OUT_EXTRA
 name='missing review input does not route'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: review input missing'; check count_is agent-route 0
 "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; check test "$swap_code" -eq 0; check grep -qx 'State: READY' build/logs/task.chain.md
done
reset_case; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; run_chain; unset REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replace READY after fix'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check count_is agent-agy 1; check count_is agent-route 1
reset_case; run_chain; REVIEW_VERDICT=FIX; export REVIEW_VERDICT
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?; unset REVIEW_VERDICT
name='replace plain READY can fix'; check test "$swap_code" -eq 0; check contains build/logs/task.chain.md 'READY (1 fix round)'; check count_is agent-route 1; check count_is agent-agy 1
# AK-peak-review: DeepSeek review peak gate and --allow-peak.
PEAK_MSG='agent-chain: --reviewer deepseek is in a peak window (deepseek-flash); ask the user, then pass --allow-peak, or pick another reviewer'
reset_case
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" peak-deny --brief brief.md --reviewer deepseek -- agent-agy peak-deny prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='peak refuses deepseek reviewer without allow-peak'; check test "$code" -eq 2; check test "$(wc -l < "$T/stderr" | tr -d ' ')" -eq 1; check test "$(cat "$T/stderr")" = "$PEAK_MSG"; check test ! -s "$T/calls"; check test ! -e "$AGENT_RUNS_DIR/chains/peak-deny.json"
reset_case
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek --allow-peak -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='peak accepts deepseek reviewer with allow-peak'; check test "$code" -eq 0; check count_is agent-agy 1; check count_is agent-deepseek 1
reset_case
AGENT_KIT_NOW=2026-11-26T11:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='off-peak accepts deepseek reviewer without allow-peak'; check test "$code" -eq 0; check count_is agent-agy 1; check count_is agent-deepseek 1
reset_case
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:gpt-6-luna -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='peak accepts codex reviewer without allow-peak'; check test "$code" -eq 0; check count_is agent-agy 1; check count_is agent-codex 1
reset_case
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:gpt-6-luna --allow-peak -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='peak ignores allow-peak on non-deepseek reviewer'; check test "$code" -eq 0; check count_is agent-agy 1; check count_is agent-codex 1
reset_case; run_chain; : > "$T/calls"
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/stdout" 2>"$T/stderr"; swap_code=$?
name='replace-reviewer refuses deepseek in peak without allow-peak'; check test "$swap_code" -eq 2; check test "$(wc -l < "$T/stderr" | tr -d ' ')" -eq 1; check test "$(cat "$T/stderr")" = "$PEAK_MSG"; check test ! -s "$T/calls"
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek --allow-peak >"$T/stdout" 2>"$T/stderr"; swap_code=$?
name='replace-reviewer accepts deepseek in peak with allow-peak'; check test "$swap_code" -eq 0; check count_is agent-deepseek 1
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --no-review --allow-peak -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='no-review rejects allow-peak'; check test "$code" -eq 2; check test ! -s "$T/calls"
reset_case; rm -f "$AGENT_RUNS_DIR/chains/task.json"
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --allow-peak --detach --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='detach accepts allow-peak before detach'; check test "$code" -eq 0
"$SOURCE/bin/agent-chain" --wait task --new >/dev/null 2>&1; check test "$?" -eq 0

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
CODER_SLEEP=15 AGENT_KIT_MODELS="$T/agy-acc.toml" "$SOURCE/bin/agent-chain" acc-task1 --brief "$T/brief-acc1.md" --no-review -- agent-agy acc-task1 --model gemini-4-hydrogen-high --account acc2 prompt >"$T/acc1.out" 2>"$T/acc1.err" & acc1_pid=$!
tries=0; while [[ ! -f $AGENT_RUNS_DIR/chains/acc-task1.json && $tries -lt 100 ]]; do sleep 0.05; tries=$((tries+1)); done
(cd "$T/wt-acc2" && AGENT_KIT_MODELS="$T/agy-acc.toml" "$SOURCE/bin/agent-chain" acc-task2 --brief "$T/brief-acc2.md" --no-review -- agent-agy acc-task2 --model gemini-4-hydrogen-high --account acc2 prompt >"$T/acc2.out" 2>"$T/acc2.err"); acc2_rc=$?
name='agent-chain refuses second live chain on same agy account'; check test "$acc2_rc" -eq 2; check contains "$T/acc2.err" 'acc2'; check contains "$T/acc2.err" 'acc-task1'
"$SOURCE/bin/agent-stop" acc-task1 >/dev/null 2>&1 || true
wait "$acc1_pid" 2>/dev/null || true
git worktree remove --force "$T/wt-acc2" >/dev/null 2>&1 || true

exit "$failed"
