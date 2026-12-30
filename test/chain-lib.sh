#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
unset AGENT_CHAIN_DETACHED AGENT_CHAIN_OWNER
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
case $1 in root) pwd; [[ ${2:-} != --both ]] || echo repo;; config) if [[ $2 == pm.max_workers ]]; then echo "${MAX_WORKERS:-0}"; elif [[ $2 == chain.max_fix_rounds ]]; then echo "${MAX_FIX_ROUNDS:-1}"; elif [[ $2 == chain.fix_scope ]]; then echo "${FIX_SCOPE:-in-scope}"; elif [[ $2 == chain.catch_up ]]; then echo "${CATCH_UP:-auto}"; elif [[ $2 == chain.diverge_growth_pct ]]; then echo "${DIVERGE_PCT:-30}"; elif [[ $2 == review.shell ]]; then echo "${REVIEW_SHELL:-false}"; elif [[ $2 == verify.parallel ]]; then echo "${VERIFY_PARALLEL:-3}"; elif [[ $2 == verify.retry_max_minutes ]]; then echo "${VERIFY_RETRY_MIN:-3}"; elif [[ $2 == repo.check ]]; then echo ""; elif [[ $2 == agents.allowed ]]; then printf "codex\nclaude\n"; else echo main; fi;; esac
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
    if [[ -n ${CODER_HOOK:-} ]]; then bash "$CODER_HOOK" "$@"; fi
    if [[ ${CAPTURE_PHASE:-0} == 1 ]]; then cat "$AGENT_RUNS_DIR/chains/$1.json" > "$T/coder-phase.json"; fi
    [[ -z ${CODER_SLEEP:-} ]] || sleep "$CODER_SLEEP"
    if [[ -n ${CODER_GATE:-} ]]; then while [[ ! -e $CODER_GATE && -d $T ]]; do sleep 0.2; done; fi
    if [[ -n ${REMOVE_CODER_DIR:-} ]]; then mv "$REMOVE_CODER_DIR" "$REMOVE_CODER_DIR.gone"; fi
    exit "${CODER_FAIL:-0}"
  fi
  if [[ -n ${REMOVE_REVIEW_DIR:-} ]]; then mv "$REMOVE_REVIEW_DIR" "$REMOVE_REVIEW_DIR.gone"; fi
  if [[ ${REMOVE_CHAIN_RECORD:-0} == 1 ]]; then rm -f "$AGENT_RUNS_DIR/chains/task.json"; fi
  if [[ -n ${TEST_WRITE:-} && $1 == *-test ]]; then echo tester-test > "$TEST_WRITE"; fi
  if [[ -n ${REVIEW_GIT_NOISE:-} && $1 == *-review ]]; then bash "$REVIEW_GIT_NOISE"; fi
  if [[ ${CHANGE_TREE:-0} == 1 ]]; then echo changed >> "${CHANGE_PATH:-tracked}"; fi
  if [[ ${OUTSIDE_CHANGE:-0} == 1 ]]; then echo outside > outside-review; fi
  if [[ ${EMPTY_COMMIT:-0} == 1 ]]; then git commit --allow-empty -qm outside; fi
  if [[ -n ${REVIEW_SLEEP:-} ]]; then printf "in progress\n" > "build/logs/$1.out"; printf "review in progress\n" >> "build/logs/$1.log"; sleep "$REVIEW_SLEEP"; fi
  if [[ -n ${REVIEW_GATE:-} ]]; then
    printf "in progress\n" > "build/logs/$1.out"; printf "review in progress\n" >> "build/logs/$1.log"
    while [[ ! -e $REVIEW_GATE && -d $T ]]; do sleep 0.2; done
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
  if [[ -n ${REVIEW_SEQ:-} && -f $REVIEW_SEQ/$count ]]; then { echo 'session: abc'; cat "$REVIEW_SEQ/$count"; } > "build/logs/$1.out"; else
  { echo 'session: abc'; [[ -z ${REVIEW_OUT_EXTRA:-} ]] || printf '%s\n' "$REVIEW_OUT_EXTRA"; case $verdict in PASS) echo 'VERDICT: PASS';; FIX) printf '%s\n' 'a:1 — fix one' 'b:2 — fix two' 'VERDICT: FIX';; BULLETS) printf '%s\n' '- `src/x.tsx:25` — fix it' '* `src/y.ts:3` — fix too' 'VERDICT: FIX';; DESIGN) printf '%s\n' 'DESIGN: decide' 'VERDICT: FIX';; IMPRECISE) echo 'VERDICT: FIX';; BULLET_DESIGN) printf '%s\n' '- DESIGN: decide' 'VERDICT: FIX';; esac; } > "build/logs/$1.out"
  fi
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
  cp "$2" "$T/routed"; if [[ -n ${FIX_PATH:-} ]]; then for ((i = 0; i < ${FIX_LINES:-1}; i++)); do echo fix >> "$FIX_PATH"; done; [[ -z ${FIX_STAGE:-} ]] || git add "$FIX_PATH"; fi; exit "${ROUTE_EXIT:-0}" ;;
 agent-status)
  [[ -z ${STATUS_LINE:-} ]] || echo "$STATUS_LINE"; exit "${STATUS_EXIT:-0}" ;;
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
reset_case() {
    : > "$T/calls"
    rm -rf "$AGENT_RUNS_DIR/chains" "$T"/review-*.argv "$T/check-count" "$T/routed" "$T/review-count" "$T/review-started" "$T/route-attempts" "$T/review-release" build/logs/task-review.log build/logs/task-review.diff build/tasks/task.json extra-file outside-review outside-link "${AGENT_KIT_MODELS:-}" "${AGENT_KIT_CACHE:-/nonexistent}/provider-health.json"
    git checkout -- tracked
    export AGENT_KIT_CACHE="$T/cache" AGENT_KIT_MODELS="$T/no-model-override.toml" AGENT_KIT_NOW=2026-11-26T11:00:00Z
    unset TEST_WRITE REVIEW_GIT_NOISE REVIEW_SEQ CODER_HOOK FIX_LINES DIVERGE_PCT CATCH_UP DOWN_ON_RESUME FRESH_RETRY_VERDICT CODER_FAIL CHECK_FAIL CHANGE_TREE REVIEW_VERDICT REVIEW_VERDICT_AFTER_FIX RESUME_VERDICT AGENT_CHAIN_VERIFY_SECONDS REVIEW_START_FAIL REVIEW_NO_SESSION ROUTE_FAIL REVIEW_OUT_EXTRA MAX_FIX_ROUNDS FIX_SCOPE TASK_CHECK_FAIL CODER_SLEEP CODER_GATE REVIEW_SLEEP REVIEW_GATE CAPTURE_PHASE REMOVE_CODER_DIR REMOVE_REVIEW_DIR REMOVE_CHAIN_RECORD CHANGE_PATH FIX_PATH OUTSIDE_CHANGE EMPTY_COMMIT REVIEWER MAX_WORKERS REVIEW_SHELL FIX_STAGE VERIFY_PARALLEL VERIFY_RETRY_MIN CODER_EXIT_CODE ROUTE_EXIT STATUS_EXIT STATUS_LINE
    EXTRA=()
    makebrief '"$T/check"'
}
run_chain() { "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "${REVIEWER:-deepseek}" "${EXTRA[@]+"${EXTRA[@]}"}" -- agent-agy task prompt >/dev/null 2>&1; code=$?; }
check() { if "$@"; then printf 'ok   %s\n' "$name"; else printf 'FAIL %s\n' "$name"; failed=$((failed+1)); fi; }
contains() { grep -Fq -- "$2" "$1"; }
not_contains() { ! contains "$@"; }
count_is() { [[ $(grep -c "^$1" "$T/calls" || true) -eq $2 ]]; }
not_running() { ! kill -0 "$1" 2>/dev/null; }
no_sleep() { ! pgrep -f '^[s]leep 600$' >/dev/null; }
# Only this suite's processes count: parallel suites run their own chains with the same binary, so match this run's AGENT_RUNS_DIR.
no_detached_chain() { python3 - "$SOURCE/bin/agent-chain" "AGENT_RUNS_DIR=$AGENT_RUNS_DIR" <<'PYPROCS'
import subprocess, sys
for line in subprocess.check_output(['ps', '-axeww', '-o', 'stat=', '-o', 'args='], text=True).splitlines():
    fields = line.strip().split()
    if fields and not fields[0].startswith('Z') and sys.argv[1] in fields[1:] and 'task' in fields[1:] and sys.argv[2] in fields[1:]:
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
cat >"$T/opencode-go.toml" <<'TOML'
[model.opencode-go]
like = "opencode-free"
id = "opencode-go/deepseek-v4.1-flash"
roles = ["coding", "research", "review", "qc"]
launch = "agent-opencode {ID} --role coding --minutes {minutes}"
status = "active"
TOML
. "$SOURCE/test/lib-installed.sh"; installed_layout_copy "$T/old-home" || exit 1
OLD_KIT=$INST_KIT; OLD_BIN=$INST_BIN
python3 - "$SOURCE/share/models.toml" "$OLD_KIT/current/share/models.toml" "$OLD_KIT/share/models.toml" <<'PYOLD'
import re, sys
text = open(sys.argv[1]).read()
text = re.sub(r'(?ms)^\[model\.opencode-deploy\]\n.*?(?=^\[|\Z)', '', text)
for path in sys.argv[2:]:
    open(path, 'w').write(text)
PYOLD
mkdir -p "$T/worktree" build/tasks
( cd "$T/worktree" && git init -q && git config user.email test@example.com && git config user.name test && printf 'workspace base\n' > base-only && printf 'original\n' > tracked && git add tracked base-only && git commit -qm base && git update-ref refs/remotes/origin/dev HEAD && printf 'workspace change\n' >> tracked && git commit -qam change )
PEAK_MSG='agent-chain: --reviewer deepseek is in a peak window (deepseek-flash); ask the user, then pass --allow-peak, or pick another reviewer'
failed=0; EXTRA=()
stale_review_log() { mkdir -p build/logs; printf 'session: old\n' > build/logs/task-review.log; }
trap_clean() { [[ $code -eq 2 && -c /dev/null ]] && ! grep -Fq 'cannot remove' "$T/trap.err"; }
workspace_state() { python3 - "$T/worktree" "$1" <<'PYTEST'
import json, sys
repos = [{'repo': 'app', 'worktree': sys.argv[1]}] * int(sys.argv[2])
with open('build/tasks/task.json', 'w') as f: json.dump({'base': 'dev', 'repos': repos}, f)
PYTEST
}
run_err() { "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "${REVIEWER:-deepseek}" -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; }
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
race_results_ok() {
    [[ ( $race_a_status == 0 && $race_b_status == 2 ) || ( $race_a_status == 2 && $race_b_status == 0 ) ]] &&
    [[ $(find "$AGENT_RUNS_DIR/chains" -name '*.json' ! -name '*.pipeline.json' ! -name '*.check.json' -type f | wc -l | tr -d ' ') == 1 ]]
}
start_slow_review() {
 reset_case; rm -f "$T/review-release"; REVIEW_GATE="$T/review-release"; export REVIEW_GATE
 if [[ ${START_TARGET_WAIT:-0} == 1 ]]; then
  rm -f "$AGENT_RUNS_DIR/chains/task.json"
  "$SOURCE/bin/agent-chain" --wait task >"$T/target-wait" 2>&1 & target_wait_pid=$!
 fi
 "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/swap-original" 2>&1 & chain_pid=$!
 wait_for 60 test -s "$T/review-count"
 unset REVIEW_GATE
}
pm_review_chain() { reset_case; REVIEW_VERDICT=$1; export REVIEW_VERDICT; run_chain; unset REVIEW_VERDICT; : > "$T/calls"; }
coder_failed_chain() { reset_case; CODER_FAIL=${1:-3}; export CODER_FAIL; run_chain; unset CODER_FAIL; }
entry_coder_failed() { python3 -c 'import json,sys; assert json.load(open(sys.argv[1])).get("coder_failed") is (sys.argv[2] == "true")' "$AGENT_RUNS_DIR/chains/task.entry" "$1"; }
failed_verify_chain() {
 reset_case; rm -f "$T/verify-green"; makebrief '"$T/check" && test -f "$T/verify-green"'
 run_chain
}
entry_verified() { python3 -c 'import json,sys; assert json.load(open(sys.argv[1])).get("verify_passed") is (sys.argv[2] == "true")' "$AGENT_RUNS_DIR/chains/task.entry" "$1"; }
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
 reset_case; makebrief '"$T/check" tracked'; REVIEW_VERDICT=FIX CHECK_FAIL=after_first FIX_PATH=tracked; export REVIEW_VERDICT CHECK_FAIL FIX_PATH
 run_chain; unset REVIEW_VERDICT CHECK_FAIL FIX_PATH
 : > "$T/calls"; rm -f "$T/review-count" "$T/check-count" "$T/review-1.argv" "$T/review-2.argv"
}
# wait_for <seconds> <command...>: poll until the command succeeds. The bound is generous so host load does not fail a case.
wait_for() { local end=$((SECONDS + $1)); shift; until "$@"; do [[ $SECONDS -lt $end ]] || return 1; sleep 0.05; done; }
# chain_phase_is <phase>: the registry record of chain "task" is in that phase.
chain_phase_is() { python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])).get("phase") != sys.argv[2])' "$AGENT_RUNS_DIR/chains/task.json" "$1" 2>/dev/null; }
oc_models() { printf '[model.opencode-deploy]\nstatus = "active"\n' > "$AGENT_KIT_MODELS"; }
provider_env() {
    export AGENT_KIT_CACHE="$T/chain-provider-cache" AGENT_KIT_MODELS="$T/chain-providers.toml"
    if [[ ${1:-} == codex ]]; then printf '[model.codex-terra]\nproviders = ["default", "gateway"]\n' > "$AGENT_KIT_MODELS"; REVIEWER=codex:terra; export REVIEWER
    else printf '[model.deepseek-flash]\nproviders = ["default", "gateway"]\n' > "$AGENT_KIT_MODELS"; fi
    rm -f "$AGENT_KIT_CACHE/provider-health.json"
}
# Run each named case in its own child process with a fresh repo; print child output and count failures.
# Globals: T (read/write), SOURCE (read), failed (write)
# Arguments: $1 suite script, $2 child marker env name, $3 max parallel jobs, $4... case patterns
run_cases_parallel() {
    local suite=$1 child_marker=$2 jobs=$3
    shift 3
    local -a cases=("$@")
    local total=${#cases[@]} launched=0 active=0 case_index case_name case_log case_rc changed
    local -a active_indexes=() still=()
    while (( launched < total || active > 0 )); do
        while (( launched < total && active < jobs )); do
            case_index=$launched; case_name=${cases[$case_index]}; case_log="$T/case-$case_index.out"
            (
                env CHAIN_CASE="$case_name" "$child_marker=1" bash "$suite" >"$case_log" 2>&1
                echo $? >"$T/case-$case_index.rc"
            ) &
            active_indexes+=("$case_index")
            launched=$((launched + 1)); active=$((active + 1))
        done
        changed=0
        still=()
        for case_index in ${active_indexes[@]+"${active_indexes[@]}"}; do
            if [[ -f "$T/case-$case_index.rc" ]]; then
                cat "$T/case-$case_index.out"
                case_rc=$(cat "$T/case-$case_index.rc")
                [[ $case_rc == 0 ]] || failed=$((failed + 1))
                active=$((active - 1)); changed=1
            else
                still+=("$case_index")
            fi
        done
        active_indexes=(${still[@]+"${still[@]}"})
        (( changed == 1 )) || sleep 0.05
    done
    wait
}
# CHAIN_CASE=<glob>: run only the cases whose check names match it (e.g. CHAIN_CASE='*stop chain*').
_unit_hits=0
_now_ns() { python3 -c 'import time; print(time.monotonic_ns())'; }
_unit_log() { [[ -z ${CHAIN_TIMING_LOG:-} || -z ${_unit_t0:-} ]] || printf '%s\t%s\t%s\n' "$(( $(_now_ns) - _unit_t0 ))" "${0##*/}" "$_unit_name" >>"$CHAIN_TIMING_LOG"; }
case_wanted() { _unit_log; _unit_name=$1; _unit_t0=$(_now_ns); [[ -z ${CHAIN_CASE:-} ]] && return 0; local n=$1; [[ $n == *$CHAIN_CASE* ]] || return 1; _unit_hits=$((_unit_hits+1)); }
# A non-empty CHAIN_CASE that matches no unit in this suite is an error, not a pass.
suite_done() { _unit_log; if [[ -n ${CHAIN_CASE:-} && $_unit_hits -eq 0 ]]; then echo "chain-lib: CHAIN_CASE='$CHAIN_CASE' matches no unit in ${0##*/}" >&2; exit 3; fi; exit "$failed"; }
