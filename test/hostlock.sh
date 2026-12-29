#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -uo pipefail
SOURCE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/hostlock-test.XXXXXX")
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
export AGENT_RUNS_DIR="$T/runs"
HL="$SOURCE/lib/hostlock.py"
fails=0
# Assert two values are equal and count failures.
check() { if [[ $2 == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: got [$2] want [$3]"
    fails=$((fails + 1))
fi; }
# Wait until a path exists (uploaded order marker).
waitfor() {
    local n=0
    while [[ ! -e $1 && $n -lt 100 ]]; do
        sleep 0.1
        n=$((n + 1))
    done
}
# wait_for <seconds> <command...>: poll until the command succeeds; the bound is generous so host load does not fail a case.
wait_for() {
    local end=$((SECONDS + $1)); shift
    until "$@"; do
        [[ $SECONDS -lt $end ]] || return 1
        sleep 0.05
    done
}
# gone PATTERN: condition true when no process matches the pattern.
gone() { ! pgrep -f "$1" >/dev/null 2>&1; }
# present PATTERN: condition true when a process matches the pattern.
present() { pgrep -f "$1" >/dev/null 2>&1; }
# ticket_ready: a waiter ticket exists in the heavy queue (Q2 set by the case).
ticket_ready() { [[ -n $(ls "$Q2" 2>/dev/null) ]]; }
# lock NAME CLASS LABEL SLEEP: holds heavy, appends label to $T/order once held
lock() { AGENT_HOSTLOCK_CLASS=$2 AGENT_HOSTLOCK_LABEL=$3 python3 "$HL" run heavy -- bash -c "echo $3 >> '$T/order'; sleep $4" 2>/dev/null; }
reset() { rm -rf "$T/runs" "$T/order"; }

# priority: selftest waits first, other-repo second; other goes first on release
reset
lock x other holder 1.5 &
waitfor "$T/order"
lock x selftest self 0.2 &
sleep 0.3
lock x other other1 0.2 &
wait
check "priority: other-repo before earlier selftest" "$(paste -sd, "$T/order")" "holder,other1,self"

# FIFO within a class
reset
lock x other holder 1.5 &
waitfor "$T/order"
lock x selftest selfA 0.2 &
sleep 0.2
lock x selftest selfB 0.2 &
sleep 0.2
lock x other otherA 0.2 &
sleep 0.2
lock x other otherB 0.2 &
wait
check "fifo within a class" "$(paste -sd, "$T/order")" "holder,otherA,otherB,selfA,selfB"

# starvation bound: a selftest waiter past the bound takes its FIFO turn
reset
export AGENT_HOSTLOCK_STARVE_SECONDS=1
lock x other holder 2.5 &
waitfor "$T/order"
lock x selftest self 0.2 &
sleep 1.5
lock x other late 0.2 &
wait
unset AGENT_HOSTLOCK_STARVE_SECONDS
check "starvation bound: old selftest not passed" "$(paste -sd, "$T/order")" "holder,self,late"

# chain Verify: extract the embedded verify() program and run it against a stub holder
mkdir -p "$T/lib"
cp "$SOURCE/lib/verify.py" "$SOURCE/lib/safefile.py" "$T/lib/"
cp -r "$SOURCE/agentkit" "$T/agentkit"
verify() { # $1 = command, $2 = override seconds, $3 = lock cap seconds
    printf '[[%s, "%s"]]' "$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1")" "$T" >"$T/pairs.json"
    python3 "$T/lib/verify.py" "$T/pairs.json" 1 "$T/log" "$2" "$HL" chain-x "$T/flaky" verify "$SOURCE/lib/chain_registry.py" other "$3" "$T/verify-pass.json" "$T/build/logs/x.verify.log" build/logs/x.verify.log 3 3 no "$SOURCE/lib/verify_run.py" "$T/verify-detail" >"$T/verify.out" 2>/dev/null
    echo $?
}
reset
: >"$T/log"
lock x other holder 4 &
waitfor "$T/order"
check "wait excluded from verify deadline" "$(verify ': make; sleep 0.5' 2 30)" 0
wait
check "log shows lock wait and holder" "$(grep -c 'Verify lock wait: .*held by holder' "$T/log")|$(grep -c 'Verify PASS' "$T/log")" "1|1"

reset
: >"$T/log"
lock x other holder 4 &
waitfor "$T/order"
check "lock-wait cap exit status" "$(verify ': make; true' 5 1)" 3
check "lock-wait cap names holder" "$(cat "$T/verify.out")" "host lock held by holder"
check "lock-wait cap is not a verify failure" "$(grep -c 'Verify FAIL' "$T/log")|$(grep -c 'Verify BLOCKED' "$T/log")" "0|1"
wait

# lockwait config: the lock-wait cap is a config key defaulting to 60 minutes
check "lockwait config: verify.lock_wait_minutes defaults to 60" "$(cd "$SOURCE" && python3 lib/config.py verify.lock_wait_minutes 2>&1)" 60
# lockwait (a): the holder outlasts the Verify cap; a 1 s line passes once the lock frees, wait logged with the holder
reset
: >"$T/log"
lock x other holder 4 &
waitfor "$T/order"
check "lockwait a: lock held past the Verify cap, 1 s line passes" "$(verify ': make; sleep 1' 2 60)|$(grep -c 'Verify lock wait: .*held by holder' "$T/log")|$(grep -c 'Verify PASS' "$T/log")|$(grep -c 'Verify TIMEOUT' "$T/log")" "0|1|1|0"
wait
# lockwait (b): a wait over its own cap ends blocked, names the holder, and still logs the waited seconds and holder
reset
: >"$T/log"
lock x other holder 4 &
waitfor "$T/order"
check "lockwait b: cap ends blocked with holder" "$(verify ": make; sleep 603.$$" 30 1)|$(cat "$T/verify.out")" "3|host lock held by holder"
check "lockwait b: capped wait logs seconds and holder" "$(grep -c 'Verify lock wait: [0-9]*s (was held by holder)' "$T/log")" 1
wait
wait_for 60 gone "603.$$"
check "lockwait b: no wrapper or line left" "$(pgrep -f "603.$$" | wc -l)" 0
# lockwait (c): no contention, the Verify cap still kills a long line (state timeout) and nothing is left
reset
: >"$T/log"
check "lockwait c: Verify cap kills a long line without contention" "$(verify ": make; sleep 604.$$" 1 30)|$(grep -c 'Verify TIMEOUT' "$T/log")|$(grep -c 'Verify lock wait' "$T/log")" "4|1|0"
wait_for 60 gone "604.$$"
check "lockwait c: no line left after the cap" "$(pgrep -f "604.$$" | wc -l)" 0
# verify-fail.txt refused (symlink): a real Verify failure keeps its failure status, not 'verify blocked'
reset
: >"$T/log"
mkdir -p "$T/build/logs"
ln -sf "$T/elsewhere" "$T/build/logs/x.verify-fail.txt"
check "verify-fail.txt symlink: failure status kept" "$(verify ': make; false' 20 30)" 1
rm -f "$T/build/logs/x.verify-fail.txt"

# lockwait (d): a Verify killed while waiting leaves no wrapper and never takes the lock afterwards
reset
: >"$T/log"
lock x other holder 4 &
waitfor "$T/order"
printf '[[": make; sleep 601.%s", "%s"]]' "$$" "$T" >"$T/pairs.json"
python3 "$T/lib/verify.py" "$T/pairs.json" 1 "$T/log" 60 "$HL" chain-x "$T/flaky" verify "$SOURCE/lib/chain_registry.py" other 600 "$T/verify-pass.json" "$T/build/logs/x.verify.log" build/logs/x.verify.log 3 3 no "$SOURCE/lib/verify_run.py" "$T/verify-detail" >/dev/null 2>&1 &
vpid=$!
wait_for 60 present "hostlock.py run heavy -- .*verify_run.py .*$T/"
kill -TERM "$vpid"
wait "$vpid" 2>/dev/null
wait
wait_for 60 gone "sleep 601.$$"
wait_for 60 gone "hostlock.py run heavy -- .*verify_run.py .*$T/"
check "lockwait d: no wrapper left after the kill, lock never acquired afterwards" "$(pgrep -f "hostlock.py run heavy -- .*verify_run.py .*$T/" | wc -l)|$(pgrep -f "sleep 601.$$" | wc -l)" "0|0"
# lockwait (d2): a wrapper whose parent vanished while waiting leaves the queue
reset
lock x other holder 4 &
waitfor "$T/order"
# exec: the sleeper IS $orph, so the KILL leaves no stray process; pids are scoped by the test's own $$ in the sleep argument
bash -c "python3 '$HL' run heavy -- sleep 602.$$ >/dev/null 2>&1 & exec sleep 600.$$" >/dev/null 2>&1 &
orph=$!
# Wait for the wrapper's queue ticket before killing its parent, so it has recorded the parent pid.
Q2="$AGENT_RUNS_DIR/locks/heavy.queue"
wait_for 60 ticket_ready
kill -KILL "$orph"
wait "$orph" 2>/dev/null
wait_for 60 gone "sleep 602.$$"
wait_for 60 gone "hostlock.py run heavy -- sleep 602.$$"
check "lockwait d2: orphaned waiter exits" "$(pgrep -f "sleep 602.$$" | wc -l)|$(pgrep -f "hostlock.py run heavy -- sleep 602.$$" | wc -l)" "0|0"
check "lockwait d2: no sleep 600 left by the test" "$(pgrep -f "sleep 600.$$" | wc -l)" 0
wait
# lockwait (d3): the expected parent died before the wrapper started (lock free): the command never runs
reset
rm -f "$T/d3-ran"
AGENT_HOSTLOCK_PARENT=999999 python3 "$HL" run heavy -- touch "$T/d3-ran" >/dev/null 2>&1
code=$?
check "lockwait d3: dead parent, lock free: command not run" "$code|$([[ -e $T/d3-ran ]] && echo ran || echo no)" "143|no"

# Full chain: reuse test/chain-lib.sh's fixture (repo, fake agents) and run agent-chain with --verify-minutes
sed -n '/^export AGENT_AGY_ACCOUNTS_DIR/,/^export AGENT_KIT_NOW/p' "$SOURCE/test/chain-lib.sh" >"$T/fixture.sh"
sed -n '/^cd "\$T\/repo"/,/^export PATH=/p' "$SOURCE/test/chain-lib.sh" >>"$T/fixture.sh"
mkdir -p "$T/bin" "$T/repo"
export T SOURCE
source "$T/fixture.sh"
cd "$T/repo" || exit 1
printf '## Decisions\nSigned choice\n\n## Verify\n\n```sh\n: make; touch "$T/verify-ran"\n```\n' >brief.md
reset
rm -f "$T/verify-ran" "$T/release"
# Hold the lock until the chain has exited: a fixed hold ends before Verify starts on a busy host.
lock x other holder "0; until [[ -e '$T/release' ]]; do sleep 0.1; done" &
waitfor "$T/order"
AGENT_CHAIN_LOCK_WAIT_SECONDS=1 agent-chain task --brief brief.md --reviewer deepseek --verify-minutes 1 -- agent-agy task prompt >/dev/null 2>&1
code=$?
check "chain exits NEEDS-PM on lock-wait cap" "$code" 6
check "chain state is verify blocked" "$(grep -m1 '^State:' build/logs/task.chain.md)" "State: NEEDS-PM: verify blocked: host lock held by holder"
check "chain did not run Verify" "$([[ -e $T/verify-ran ]] && echo ran || echo no)" no
touch "$T/release"
wait

# bounded CMD...: run in background, kill after 10 s (exit 124), else pass the exit code through
bounded() {
    "$@" &
    local pid=$! n=0
    while kill -0 "$pid" 2>/dev/null && [[ $n -lt 100 ]]; do
        sleep 0.1
        n=$((n + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null; return 124
    fi
    wait "$pid"
}
# re-entrant: nested run of the held name runs at once; exit code passes through; child env is scrubbed
reset
start=$SECONDS
bounded python3 "$HL" run heavy -- python3 "$HL" run heavy -- true
code=$?
check "nested same-name run: exit 0" "$code" 0
check "nested same-name run: under 2 s" "$((SECONDS - start < 2))" 1
bounded python3 "$HL" run heavy -- python3 "$HL" run heavy -- bash -c 'exit 7'
check "nested exit code passed through" "$?" 7
D=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$T/runs/locks")
out=$(AGENT_HOSTLOCK_STATUS="$T/st" AGENT_HOSTLOCK_MAX_WAIT=5 python3 "$HL" run heavy -- bash -c 'echo "${AGENT_HOSTLOCK_STATUS-u}/${AGENT_HOSTLOCK_MAX_WAIT-u}/$AGENT_HOSTLOCK_HELD"')
check "child env drops STATUS and MAX_WAIT" "$(
    rest=${out#u/u/}
    [[ $out == u/u/* && ${rest##*:} == "heavy@$D" ]] && echo ok || echo "$out"
)" ok
check "nested same-name child env drops STATUS and MAX_WAIT" "$(AGENT_HOSTLOCK_STATUS="$T/st" AGENT_HOSTLOCK_MAX_WAIT=5 AGENT_HOSTLOCK_HELD="heavy@$D" python3 "$HL" run heavy -- bash -c 'echo "${AGENT_HOSTLOCK_STATUS-u}/${AGENT_HOSTLOCK_MAX_WAIT-u}/$AGENT_HOSTLOCK_HELD"')" "u/u/heavy@$D"
out=$(python3 "$HL" run heavy -- python3 "$HL" run other -- bash -c 'echo $AGENT_HOSTLOCK_HELD')
check "nested different name still locks" "$([[ $out == *"heavy@$D:other@$D" ]] && echo ok || echo "$out")" ok

# held scope: same lock name in a different lock directory is a different lock and must wait
reset
rm -rf "$T/runsB"
B="$T/runsB"
AGENT_RUNS_DIR="$B" AGENT_HOSTLOCK_LABEL=holderB python3 "$HL" run heavy -- bash -c "echo holderB >> '$T/order'; sleep 1; echo holderB-done >> '$T/order'" 2>/dev/null &
waitfor "$T/order"
AGENT_HOSTLOCK_LABEL=parent python3 "$HL" run heavy -- bash -c "AGENT_RUNS_DIR='$B' python3 '$HL' run heavy -- bash -c \"echo child >> '$T/order'\"" 2>/dev/null
wait
check "different lock dir is a different lock" "$(paste -sd, "$T/order")" "holderB,holderB-done,child"

# held scope: a bare name from an older outer hostlock counts only in the default lock directory
reset
rm -rf "$T/home"
mkdir -p "$T/home"
env -u AGENT_RUNS_DIR HOME="$T/home" AGENT_HOSTLOCK_LABEL=holderD python3 "$HL" run heavy -- bash -c "echo holderD >> '$T/order'; sleep 1; echo holderD-done >> '$T/order'" 2>/dev/null &
waitfor "$T/order"
env -u AGENT_RUNS_DIR HOME="$T/home" AGENT_HOSTLOCK_HELD=heavy python3 "$HL" run heavy -- bash -c "echo childD >> '$T/order'" 2>/dev/null
wait
check "bare held entry counts in default lock dir" "$(paste -sd, "$T/order")" "holderD,childD,holderD-done"

reset
rm -rf "$T/runsB"
B="$T/runsB"
AGENT_RUNS_DIR="$B" AGENT_HOSTLOCK_LABEL=holderB python3 "$HL" run heavy -- bash -c "echo holderB >> '$T/order'; sleep 1; echo holderB-done >> '$T/order'" 2>/dev/null &
waitfor "$T/order"
AGENT_HOSTLOCK_HELD=heavy AGENT_RUNS_DIR="$B" python3 "$HL" run heavy -- bash -c "echo childB >> '$T/order'" 2>/dev/null
wait
check "bare held entry does not count for another lock dir" "$(paste -sd, "$T/order")" "holderB,holderB-done,childB"

# configured locks path that is a symlink is refused (even though it resolves to a real directory)
reset
mkdir -p "$T/runs" "$T/target"
ln -s "$T/target" "$T/runs/locks"
out=$(AGENT_RUNS_DIR="$T/runs" python3 "$HL" run heavy -- true 2>&1)
code=$?
check "symlinked locks directory refused: exit 2" "$code" 2
check "symlinked locks directory refused: message" "$out" "hostlock: locks directory must not be a symlink"

# Full chain: the holder keeps the lock longer than the Verify deadline; a 1 s Verify passes after release
printf '## Decisions\nSigned choice\n\n## Verify\n\n```sh\n: npm; sleep 1; touch "$T/verify-ran"\n```\n' >brief.md
reset
rm -f "$T/verify-ran"
# holder releases only once a waiter's ticket is queued behind it (bounded 60 s), then outlasts the 2 s deadline
Q="$AGENT_RUNS_DIR/locks/heavy.queue"
AGENT_HOSTLOCK_CLASS=x AGENT_HOSTLOCK_LABEL=holder python3 "$HL" run heavy -- bash -c "echo holder >> '$T/order'; for _ in \$(seq 600); do [[ -n \$(ls '$Q' 2>/dev/null) ]] && break; sleep 0.1; done; sleep 2.5" 2>/dev/null &
waitfor "$T/order"
AGENT_CHAIN_VERIFY_SECONDS=2 agent-chain task --brief brief.md --reviewer deepseek --verify-minutes 1 -- agent-agy task prompt >/dev/null 2>&1
code=$?
check "full chain: Verify ran after a wait longer than its deadline" "$([[ -e $T/verify-ran ]] && echo ran || echo no)" ran
check "full chain: no verify failure" "$(grep -c 'verify failed\|Verify FAIL' build/logs/task.chain.md)" 0
check "full chain: log shows wait" "$(grep -c 'Verify lock wait: .*held by holder' build/logs/task.chain.md)" 1
wait

# Docs-only Verify runs without the heavy lock even while another holder keeps it
printf '## Decisions\nSigned choice\n\n## Verify\n\n```sh\ntest -s brief.md\n```\n' >brief.md
reset
rm -f "$T/docs-done"
# holder keeps the lock until the chain returns (bounded at 120 s), then marks that it released
AGENT_HOSTLOCK_CLASS=x AGENT_HOSTLOCK_LABEL=holder python3 "$HL" run heavy -- bash -c "echo holder >> '$T/order'; n=0; while [[ ! -e '$T/docs-done' && \$n -lt 1200 ]]; do sleep 0.1; n=\$((n + 1)); done; echo released >> '$T/order'" 2>/dev/null &
waitfor "$T/order"
AGENT_CHAIN_VERIFY_SECONDS=2 agent-chain task --brief brief.md --reviewer deepseek --verify-minutes 1 -- agent-agy task prompt >/dev/null 2>&1
check "docs-only Verify: passes while the heavy lock is held" "$(grep -c 'Verify PASS: test -s brief.md' build/logs/task.chain.md)" 1
check "docs-only Verify: no lock wait" "$(grep -c 'Verify lock wait\|BLOCKED' build/logs/task.chain.md)" 0
check "docs-only Verify: finished while the holder still held the lock" "$(grep -c '^released$' "$T/order")" 0
touch "$T/docs-done"
wait
exit $((fails > 0))
