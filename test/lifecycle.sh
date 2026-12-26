#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Lifecycle tests: the status waiter's question channel, the watchdog soft cap note, and the
# stale-question cleanup at run start. No paid agents; every wait carries a --minutes bound.
export AGENT_NOTIFY=0
export AGENT_KIT_NO_ADDENDUM=1  # launchers skip the registry prompt addendum (tested in test/addendum.sh)
export AGENT_AGY_NO_MODEL_CHECK=1
export AGENT_RUN_WATCHDOG_INTERVAL=0.1
export AGENT_RUN_NETWATCH_INTERVAL=0.05
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"
PIDS=""
# agent-run disowns its watchdog and netwatch and the worker is a grandchild: kill the whole tree.
kill_tree() {
    local pid=$1 child
    for child in $(pgrep -P "$pid" 2>/dev/null); do kill_tree "$child"; done
    kill "$pid" 2>/dev/null || true
}
cleanup() {
    trap - EXIT HUP INT TERM
    local pid
    for pid in ${PIDS}; do kill_tree "$pid"; done
    for pid in ${PIDS}; do wait "$pid" 2>/dev/null || true; done
    rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM
export AGENT_RUNS_DIR="$T/runs"
mkdir -p "$AGENT_RUNS_DIR"
REPO="$T/repo"
mkdir -p "$REPO/build/logs"
git -C "$REPO" init -q
export REPO
cd "$REPO" || exit 1
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
# Run a command in the background and wait at most 200 ticks: a missing --help guard
# would park the call on a real 15-minute question, so report a timeout instead of hanging.
bounded_run() { # out-file command...
    local out=$1 pid tries=0 status
    shift
    "$@" >"$out" 2>/dev/null &
    pid=$!
    PIDS="$PIDS $pid"
    while ((tries < 200)) && kill -0 "$pid" 2>/dev/null; do tries=$((tries + 1)); sleep 0.05; done
    if kill -0 "$pid" 2>/dev/null; then
        kill_tree "$pid"; wait "$pid" 2>/dev/null || true
        echo timeout
        return 0
    fi
    wait "$pid" 2>/dev/null; status=$?
    echo "$status"
}
ask_files() { ls build/logs/*.ask 2>/dev/null | wc -l | tr -d ' '; }
help_out="$T/help.out"
rm -f build/logs/*.ask
help_status=$(bounded_run "$help_out" agent-ask HELPCHK --help)
ok "agent-ask <ID> --help has no side effect" "$help_status|$(grep -ci usage "$help_out")|$([[ -e build/logs/HELPCHK.ask ]] && echo exists || echo absent)" "0|1|absent"
help_status=$(bounded_run "$help_out" agent-ask -h)
ok "agent-ask -h prints usage on stdout only" "$help_status|$(grep -ci usage "$help_out")|$(ask_files)" "0|1|0"
rm -f build/logs/HELPCHK.ask
agent-ask HELPCHKQ -- '-x' >"$T/helpchkq.out" 2>&1 &
help_question_pid=$!; PIDS="$PIDS $help_question_pid"
tries=0
while ((tries < 200)) && [[ ! -f build/logs/HELPCHKQ.ask ]]; do tries=$((tries + 1)); sleep 0.05; done
ok "agent-ask accepts dash question after separator" "$(cat build/logs/HELPCHKQ.ask 2>/dev/null)" "-x"
kill_tree "$help_question_pid"; wait "$help_question_pid" 2>/dev/null || true
rm -f build/logs/HELPCHKQ.ask
printf 'original question\n' > build/logs/ASK-GUARD.ask
agent-ask ASK-GUARD --list >"$T/guard.out" 2>&1; guard_status=$?
ok "unknown flag preserves question" "$guard_status|$(cat build/logs/ASK-GUARD.ask)" "2|original question"
no_wait_status=$(bounded_run "$T/no-wait.out" agent-ask ASK-GUARD --no-wait 'q?')
ok "no-wait records question" "$no_wait_status|$(cat build/logs/ASK-GUARD.ask)" "0|q?"
agent-ask ASK-GUARD --inbox >/dev/null
agent-ask ASK-GUARD --inbox >/dev/null
idle_out=$(agent-ask ASK-GUARD --inbox)
ok "third empty inbox poll warns" "$idle_out" "(no new notes) No answer yet: end the run now and state the open question in your final message."
printf 'note\n' > build/logs/ASK-GUARD.inbox
agent-ask ASK-GUARD --inbox >/dev/null
idle_out=$(agent-ask ASK-GUARD --inbox)
ok "delivered note resets idle count" "$idle_out" "(no new notes)"
wait_for_file() {
    local path=$1 tries=0
    while ((tries < 200)) && [[ ! -e "$path" ]]; do tries=$((tries + 1)); sleep 0.05; done
    [[ -e "$path" ]]
}
status_write() {
    python3 - "$1" "$2" "$$" <<'PY'
import json, os, sys
run_id, status, runner = sys.argv[1:]
with open(os.path.join(os.environ['AGENT_RUNS_DIR'], run_id + '.run.json'), 'w') as f:
    json.dump({'id': run_id, 'cwd': os.environ['REPO'], 'status': status, 'runner': int(runner)}, f)
PY
}
status_write Q1 running
agent-ask Q1 'q?' >"$T/Q1.out" 2>&1 &
q1_pid=$!; PIDS="$PIDS $q1_pid"
if wait_for_file build/logs/Q1.ask; then
    q1_answer=$(agent-answer Q1 'do X'); q1_answer_status=$?
else
    q1_answer=missing-ask; q1_answer_status=1
fi
tries=0
while ((tries < 200)) && kill -0 "$q1_pid" 2>/dev/null; do tries=$((tries + 1)); sleep 0.05; done
if kill -0 "$q1_pid" 2>/dev/null; then kill_tree "$q1_pid"; fi
wait "$q1_pid"; q1_status=$?
ok "blocking answer is labeled" "$q1_answer_status|$q1_answer|$q1_status|$(cat "$T/Q1.out")" "0|answered|0|ASK-PM: q?
PM-ANSWER (the PM's reply to your question above; act on it now):
do X"
status_write Q2 running
q2_answer=$(agent-answer Q2 'do Y'); q2_status=$?
ok "late answer is queued and consumed once" "$q2_status|$q2_answer|$(agent-ask Q2 --inbox)|$(agent-ask Q2 --inbox)" "0|answered: no worker was waiting; queued in the inbox for its next agent-ask --inbox|PM-ANSWER to your earlier question: do Y|(no new notes)"
agent-answer Q2 $'first\r\n\tsecond' >/dev/null
ok "late multiline answer is one inbox line" "$(agent-ask Q2 --inbox)" 'PM-ANSWER to your earlier question: first second'
status_write Q3 running
agent-ask Q3 --no-wait 'q?' >/dev/null
agent-answer Q3 'raw answer' >/dev/null
q3_answer=$(agent-ask Q3 --await 1); q3_status=$?
ok "await answer stays raw" "$q3_status|$q3_answer" '0|raw answer'
status_write Q4 'exit 0'
printf 'old question\n' > build/logs/Q4.ask
q4_answer=$(agent-answer Q4 'resume work'); q4_status=$?
ok "ended run queues stale ask answer" "$q4_status|$q4_answer|$(agent-ask Q4 --inbox)|$([[ -e build/logs/Q4.ask ]] && echo kept || echo removed)" "0|answered: no worker was waiting; queued in the inbox for its next agent-ask --inbox
run Q4 is not running; resume it so the worker reads its inbox|PM-ANSWER to your earlier question: resume work|removed"
status_write Q5 'exit 0'
printf 'old question\n' > build/logs/Q5.ask
printf 'untouched\n' > "$T/inbox-target"
ln -s "$T/inbox-target" build/logs/Q5.inbox
agent-answer Q5 'answer' >"$T/Q5.out" 2>"$T/Q5.err"; q5_status=$?
ok "unsafe inbox preserves answer and removes ask" "$q5_status|$(grep -c 'agent-answer: could not append' "$T/Q5.err")|$([[ -e build/logs/Q5.ask ]] && echo kept || echo removed)|$(cat build/logs/Q5.answer)|$(cat "$T/inbox-target")|$(cat "$T/Q5.out")" "0|1|removed|answer|untouched|answered: no worker was waiting; queued in the inbox for its next agent-ask --inbox
run Q5 is not running; resume it so the worker reads its inbox"
wait_for_grep() {
    local path=$1 pattern=$2 tries=0
    while ((tries < 200)); do
        if [[ -f "$path" ]] && grep -q "$pattern" "$path"; then return 0; fi
        tries=$((tries + 1)); sleep 0.05
    done
    return 1
}
launch_run() { # ID [flags]: sleeps 3 s under a 1-minute cap; the caller reads RUNPID
    local id=$1; shift
    agent-run "$id" "$@" --minutes 1 -- bash -c 'sleep 3' >/dev/null 2>&1 &
    RUNPID=$!
    PIDS="$PIDS $RUNPID"
}
start_wait() { # ID [flags]: always bounded, so a broken waiter fails instead of hanging the suite
    local id=$1; shift
    agent-status "$id" --wait "$@" --minutes 1 >"$T/$id.wait.out" 2>&1 &
    WAITPID=$!
    PIDS="$PIDS $WAITPID"
}
agent-asking >"$T/asking.out" 2>"$T/asking.err"; code=$?
ok "agent-asking requires ID" "$code|$(cat "$T/asking.err")|$(cat "$T/asking.out")" "2|usage: agent-asking <ID>|"
status_write EMPTY-Q 'exit 0'
: > build/logs/EMPTY-Q.ask
ok "empty ask is not asking" "$(agent-status EMPTY-Q)" "EMPTY-Q exit 0"
status_write EMPTY-Q running
out="$(agent-status EMPTY-Q --wait --minutes 0.01 2>&1)"; code=$?
ok "wait ignores empty ask" "$code|$out" "3|"
status_write Q running
printf 'please clarify\n' > build/logs/Q.ask
out="$(agent-status Q --wait --minutes 0.2 2>&1)"; code=$?
ok "wait returns 4 on a question" "$code|$out" "4|Q running asking
question: please clarify"
status_write QLINE running
python3 - <<'PY'
open('build/logs/QLINE.ask', 'w').write('one\ntwo\n' + 'x' * 400)
PY
out="$(agent-status QLINE --wait --minutes 0.2 2>&1)"; code=$?
question="$(printf '%s\n' "$out" | tail -1)"
ok "wait question is one line" \
    "$code|$(printf '%s' "$question" | wc -c | tr -d ' ')|$(printf '%s' "$question" | cut -c1-19)" \
    "4|310|question: one two x"
# agent-run clears ask/answer at start, so fixtures are written only once the new record exists.
launch_run IGNORE
wait_for_file "$AGENT_RUNS_DIR/IGNORE.run.json"
printf 'pending\n' > build/logs/IGNORE.ask
ok "wait ignore-ask fixture is pending" "$(agent-status IGNORE)" "IGNORE running asking"
start_wait IGNORE --ignore-ask
wait "$RUNPID"; wait "$WAITPID"; code=$?
# --ignore-ask waits for the end: no `question:` line, but the run's real (unanswered) state is still shown.
ok "wait ignore-ask waits for the end" "$code|$(cat "$T/IGNORE.wait.out")" "0|IGNORE exit 0 asking"
launch_run ANSWERED
wait_for_file "$AGENT_RUNS_DIR/ANSWERED.run.json"
printf 'pending\n' > build/logs/ANSWERED.ask
sleep 0.05
printf 'answer\n' > build/logs/ANSWERED.answer
ok "wait answered ask fixture is answered" "$(agent-status ANSWERED)" "ANSWERED running"
start_wait ANSWERED
wait "$RUNPID"; wait "$WAITPID"; code=$?
ok "wait answered ask keeps waiting" "$code|$(cat "$T/ANSWERED.wait.out")" "0|ANSWERED exit 0"
# An end state with a pending question still reports the question; only a running ask exits 4.
status_write END-ASK 'exit 0'
printf 'ended but pending\n' > build/logs/END-ASK.ask
out="$(agent-status END-ASK --wait --minutes 0.5 2>&1)"; code=$?
ok "wait end state keeps question line" "$code|$out" "0|END-ASK exit 0 asking
question: ended but pending"
status_write STALE-ASK 'exit 7'
printf 'failed and pending\n' > build/logs/STALE-ASK.ask
out="$(agent-status STALE-ASK --wait --minutes 0.5 2>&1)"; code=$?
ok "wait end state keeps exit code" "$code|$out" "1|STALE-ASK exit 7 asking
question: failed and pending"
status_write WAIT-EXIT-1 'exit 1'
out="$(agent-status WAIT-EXIT-1 --wait --minutes 0.5 2>&1)"; code=$?
ok "wait reports exit 1 status as exit 1" "$code|$out" "1|WAIT-EXIT-1 exit 1"
status_write WAIT-CAP 'exit 124'
out="$(agent-status WAIT-CAP --wait --minutes 0.5 2>&1)"; code=$?
ok "wait reports capped run as exit 1 with its exit 124 status" "$code|$out" "1|WAIT-CAP exit 124"
status_write WAIT-CAP-ASK 'exit 124'
printf 'cap question\n' > build/logs/WAIT-CAP-ASK.ask
out="$(agent-status WAIT-CAP-ASK --wait --minutes 0.5 2>&1)"; code=$?
ok "wait reports capped run with a question as exit 1" "$code|$out" "1|WAIT-CAP-ASK exit 124 asking
question: cap question"
status_write WAIT-CAP-IGNORE 'exit 124'
printf 'ignored cap question\n' > build/logs/WAIT-CAP-IGNORE.ask
out="$(agent-status WAIT-CAP-IGNORE --wait --ignore-ask --minutes 0.5 2>&1)"; code=$?
ok "wait --ignore-ask still reports capped run as exit 1" "$code|$out" "1|WAIT-CAP-IGNORE exit 124 asking"
# An unsafe .ask keeps counting as asking, but the waiter must never read through the symlink.
printf 'TOP_SECRET\n' > "$T/target"
ln -s "$T/target" build/logs/SYM.ask
launch_run SYM
wait_for_file "$AGENT_RUNS_DIR/SYM.run.json"
out="$(agent-status SYM --wait --minutes 0.2 2>&1)"; code=$?
ok "wait refuses symlinked ask" \
    "$code|$(printf '%s\n' "$out" | grep -c 'question: (unavailable' || true)|$(printf '%s\n' "$out" | grep -c TOP_SECRET || true)|$(printf '%s\n' "$out" | head -1)|$(cat "$T/target")" \
    "4|1|0|SYM running asking|TOP_SECRET"
wait "$RUNPID"
AGENT_RUN_TEST_CAP_SECONDS=10 agent-run SOFT --minutes 1 -- bash -c 'sleep 8' >/dev/null 2>&1 & pid=$!; PIDS="$PIDS $pid"
wait "$pid"; code=$?
ok "soft cap note once" \
    "$code|$(grep -c 'PM (automatic):.*report and final verdict' build/logs/SOFT.inbox 2>/dev/null || true)|$(grep -c 'soft cap note sent' build/logs/SOFT.pm 2>/dev/null || true)" \
    "0|1|1"
AGENT_RUN_TEST_CAP_SECONDS=10 agent-run SHORT --minutes 1 -- bash -c 'sleep 1' >/dev/null 2>&1
if [[ -e build/logs/SHORT.inbox ]]; then short_notes="$(grep -c 'PM (automatic):' build/logs/SHORT.inbox || true)"
else short_notes=0; fi
ok "no soft cap note for short run" "$short_notes" "0"
run_stale() { # ID append-yes|no [question]: starts a sleeping run over a leftover unanswered question
    local id=$1 append=$2 question='old unanswered question' ask_state stat note note_len pid
    if (( $# > 2 )); then question=$3; fi
    printf '%s\n' "$question" > "build/logs/$id.ask"
    if [[ "$append" == yes ]]; then launch_run "$id" --append; else launch_run "$id"; fi
    pid=$RUNPID
    wait_for_file "$AGENT_RUNS_DIR/$id.run.json"
    wait_for_grep "build/logs/$id.pm" 'cleared unanswered question'
    if [[ -e "build/logs/$id.ask" ]]; then ask_state=yes; else ask_state=no; fi
    stat="$(agent-status "$id")"
    note="$(grep -c 'cleared unanswered question' "build/logs/$id.pm" 2>/dev/null || true)"
    note_len="$(sed -n 's/.*cleared unanswered question from the previous run: //p' "build/logs/$id.pm" 2>/dev/null | head -1 | tr -d '\n' | wc -c | tr -d ' ')"
    wait "$pid"
    echo "$ask_state|$stat|$note|$note_len"
}
ok "stale ask cleared on new run" "$(run_stale FRESH no)" "no|FRESH running|1|23"
# An unanswered but empty .ask still means a question was cleared, so the note must appear.
ok "stale empty ask still noted" "$(run_stale EMPTY no '')" "no|EMPTY running|1|0"
# A resume clears the question too, but the PM note keeps the first 300 characters of it.
long_question="old unanswered question $(python3 -c 'print("y" * 400)')"
ok "stale ask cleared on append" "$(run_stale APPEND yes "$long_question")" "no|APPEND running|1|300"
printf 'untouched\n' > "$T/symtarget"
ln -s "$T/symtarget" build/logs/KEPT.ask
agent-run KEPT --minutes 1 -- bash -c 'sleep 0.1' >/dev/null 2>&1; kept_code=$?
kept_link=no; [[ -L build/logs/KEPT.ask ]] && kept_link=yes
kept_status="$(python3 -c 'import json,os; print(json.load(open(os.path.join(os.environ["AGENT_RUNS_DIR"], "KEPT.run.json")))["status"])')"
ok "stale ask symlink kept" "$kept_code|$kept_link|$(cat "$T/symtarget")|$kept_status" "0|yes|untouched|exit 0"
# ---- AK-pm-tool-gaps: agent-task defaults and --help ----
mk_task_repo() { # name -> repo path with origin and a committed brief
    local name=$1 origin="$T/origins/$1.git" repo="$T/$1"
    mkdir -p "$T/origins"
    git init -q --bare "$origin"
    git init -q "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name test
    mkdir -p "$repo/docs/tasks"
    printf '# W1 — Test\n\n## Goal\nG\n' >"$repo/docs/tasks/W1.md"
    git -C "$repo" add docs
    git -C "$repo" commit -qm init
    git -C "$repo" branch -M main
    git -C "$repo" remote add origin "$origin"
    git -C "$repo" push -q -u origin main
    printf '%s\n' "$repo"
}
for mode in default no-worktree; do
    R=$(mk_task_repo "skl-$mode")
    H="$T/home-$mode"; mkdir -p "$H/.claude/skills" "$R/skill/pm-core"
    ln -s "$R/skill/pm-core" "$H/.claude/skills/pm-core"
    flag=(); [[ $mode == default ]] || flag=(--no-worktree)
    (cd "$R" && HOME="$H" agent-task start W1 ${flag[@]+"${flag[@]}"} >"$T/skl.out" 2>"$T/skl.err"); skl_rc=$?
    if [[ $mode == default ]]; then
        ok "start defaults to worktree when skills link to the main checkout" \
            "$skl_rc|$(git -C "$R" branch --show-current)|$([[ -d $R-W1 ]] && echo wt || echo none)" "0|main|wt"
    else
        ok "start --no-worktree keeps the old in-place switch" \
            "$skl_rc|$(git -C "$R" branch --show-current)|$([[ -d $R-W1 ]] && echo wt || echo none)" "0|task/W1|none"
    fi
done
R=$(mk_task_repo skl-codex)
H="$T/home-codex"; mkdir -p "$H/.codex/skills" "$R/skill/pm-core"
ln -s "$R/skill/pm-core" "$H/.codex/skills/pm-core"
(cd "$R" && HOME="$H" CODEX_HOME="$H/.codex" agent-task start W1 >"$T/skl.out" 2>"$T/skl.err"); skl_rc=$?
ok "start defaults to worktree for Codex-only skill links" "$skl_rc|$(git -C "$R" branch --show-current)|$([[ -d $R-W1 ]] && echo wt || echo none)" "0|main|wt"
for helpargs in "--help" "start --help" "check --help" "start W1 --help" "close --help"; do
    # shellcheck disable=SC2086
    help_out=$(cd "$REPO" && agent-task $helpargs 2>"$T/help.err"); help_rc=$?
    ok "agent-task $helpargs prints usage, exit 0" "$help_rc|$([[ $help_out == usage:* ]] && echo usage)|$(wc -c <"$T/help.err" | tr -d ' ')" "0|usage|0"
done

exit "$FAIL"
