#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d "${TMPDIR:-/tmp}/all-yield.XXXXXX")
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
export AGENT_RUNS_DIR="$T/runs"
tab=$(printf '\t')
fails=0
# Record a failed assertion; the script exits non-zero at the end when any failed.
fail() {
    echo "FAIL all-yield: $*" >&2
    fails=$((fails + 1))
}
# Print the current time in nanoseconds.
now_ns() { python3 -c 'import time; print(time.time_ns())'; }

# Wait until a path exists or the bounded loop times out (condition, not a fixed sleep).
waitfile() {
    local n=0
    while [[ ! -e $1 && $n -lt 400 ]]; do
        sleep 0.05
        n=$((n + 1))
    done
    [[ -e $1 ]]
}

mkdir -p "$T/fake"
cat >"$T/fake.sh" <<'SCRIPT'
#!/usr/bin/env bash
sleep 3
SCRIPT
cat >"$T/flaky.sh" <<'SCRIPT'
#!/usr/bin/env bash
if [[ ! -e $FLAG ]]; then
    touch "$FLAG"
    sleep 5
fi
SCRIPT
fake_suites="s1${tab}bash '$T/fake.sh'
s2${tab}bash '$T/fake.sh'
s3${tab}bash '$T/fake.sh'
s4${tab}bash '$T/fake.sh'"

# 1. A waiting other-class job takes heavy at a suite-batch boundary while the full run keeps going.
AGENT_HOSTLOCK_CLASS=selftest AGENT_TEST_SUITES="$fake_suites" AGENT_TEST_JOBS=2 \
    bash test/all.sh >"$T/yield.out" 2>&1 &
run_pid=$!
n=0
while [[ ! -s $AGENT_RUNS_DIR/locks/heavy.lock && $n -lt 400 ]]; do
    sleep 0.05
    n=$((n + 1))
done
start_ns=$(now_ns)
AGENT_HOSTLOCK_CLASS=other AGENT_HOSTLOCK_LABEL=waiter python3 lib/hostlock.py run heavy -- \
    python3 -c "import pathlib, time; pathlib.Path('$T/waiter-held').write_text(str(time.time_ns()))" \
    >/dev/null 2>&1 &
wait_pid=$!
got_waiter=no
if waitfile "$T/waiter-held"; then got_waiter=yes; fi
acquired_ns=$(cat "$T/waiter-held" 2>/dev/null || echo 0)
elapsed_ms=$(((acquired_ns - start_ns) / 1000000))
if kill -0 "$run_pid" 2>/dev/null; then run_alive=yes; else run_alive=no; fi
wait "$wait_pid" 2>/dev/null || true
run_rc=0
wait "$run_pid" || run_rc=$?
if [[ $got_waiter == yes && $run_alive == yes && $elapsed_ms -lt 10000 && $run_rc -eq 0 ]] \
    && grep -q '^ALL PASS 4 suites ' "$T/yield.out"; then
    echo 'ok yield to other waiter'
else
    fail "yield to other waiter (got=$got_waiter elapsed=${elapsed_ms}ms run-alive=$run_alive rc=$run_rc)"
fi

# 2. With no waiter, per-batch locking costs at most 10% against one whole-run lock.
t0=$(now_ns)
AGENT_TEST_SUITES="$fake_suites" AGENT_TEST_JOBS=2 bash test/all.sh >"$T/over-yield.out" 2>&1 || fail 'overhead yield run'
t1=$(now_ns)
t2=$(now_ns)
AGENT_HOSTLOCK_CLASS=selftest AGENT_HOSTLOCK_LABEL=whole AGENT_TEST_SUITES="$fake_suites" AGENT_TEST_JOBS=2 \
    python3 lib/hostlock.py run heavy -- bash test/all.sh >"$T/over-whole.out" 2>&1 || fail 'overhead whole-lock run'
t3=$(now_ns)
if python3 - "$((t1 - t0))" "$((t3 - t2))" <<'PY'
import sys
yield_ns, whole_ns = float(sys.argv[1]), float(sys.argv[2])
pct = (yield_ns / whole_ns - 1) * 100 if whole_ns else 0.0
print("overhead: yield %.0f ms, whole-lock %.0f ms (+%.1f%%)" % (yield_ns / 1e6, whole_ns / 1e6, pct))
raise SystemExit(0 if yield_ns <= whole_ns * 1.10 else 1)
PY
then
    echo 'ok yield overhead'
else
    fail 'yield overhead above 10%'
fi

# 3. A suite that times out once passes on its solo rerun; one that times out twice stays red.
case3_ok=1
status=0
FLAG="$T/flaky.flag" AGENT_TEST_SUITES="flaky${tab}bash '$T/flaky.sh'" AGENT_TEST_SUITE_TIMEOUT=1 AGENT_TEST_JOBS=1 \
    bash test/all.sh >"$T/flaky.out" 2>&1 || status=$?
if ! { [[ $status -eq 0 ]] && grep -q '^FLAKY-TIMEOUT flaky' "$T/flaky.out" && ! grep -q '^RED:' "$T/flaky.out" \
    && grep -q '^ALL PASS 1 suites ' "$T/flaky.out"; }; then
    fail "timeout rerun pass (status=$status)"
    case3_ok=0
fi
status=0
AGENT_TEST_SUITES="hang${tab}sleep 5" AGENT_TEST_SUITE_TIMEOUT=1 AGENT_TEST_JOBS=1 \
    bash test/all.sh >"$T/hang.out" 2>&1 || status=$?
if [[ $status -eq 1 ]] && grep -q '^FAIL hang exit 124 ' "$T/hang.out" && grep -q '^RED: hang$' "$T/hang.out"; then
    :
else
    fail "timeout rerun twice (status=$status)"
    case3_ok=0
fi
if [[ $case3_ok -eq 1 ]]; then
    echo 'ok timeout rerun once'
fi
exit $((fails > 0))
