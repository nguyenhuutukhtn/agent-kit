#!/usr/bin/env bash
set -eu
export AGENT_KIT_JAIL=off
cd "$(dirname "$0")/.."
t=$(mktemp -d "${TMPDIR:-/tmp}/all-selftest.XXXXXX")
trap 'rm -rf "$t"' EXIT
export TMPDIR="$t"
tab=$(printf '\t')
fail() { echo "FAIL all-selftest: $*" >&2; exit 1; }
status=0
AGENT_TEST_SUITES="ok-suite${tab}echo ok
bad-suite${tab}echo distinctive-failure; exit 7" bash test/all.sh >"$t/fail" || status=$?
[ "$status" = 1 ] && grep -q '^PASS ok-suite ' "$t/fail" && grep -q '^FAIL bad-suite exit 7 ' "$t/fail" && grep -q '^RED: bad-suite$' "$t/fail" && grep -q distinctive-failure "$t/fail" || fail 'failure output'
log=$(sed -n 's/^FAIL bad-suite exit 7 (log: \(.*\))$/\1/p' "$t/fail")
[ -n "$log" ] && [ -d "$(dirname "$log")" ] || fail 'failure log path'
rm -rf "$(dirname "$log")"
AGENT_TEST_SUITES="first${tab}printf '%s' \"\$TMPDIR\" > '$t/first'; test \"\$AGENT_NOTIFY\" = 0
second${tab}printf '%s' \"\$TMPDIR\" > '$t/second'; test \"\$AGENT_NOTIFY\" = 0" bash test/all.sh >"$t/pass" || fail 'passing suites'
grep -q '^ALL PASS 2 suites ' "$t/pass" || fail 'pass verdict'
a=$(cat "$t/first"); b=$(cat "$t/second")
[ "$a" != "$b" ] && [ ! -e "$(dirname "$a")" ] && [ ! -e "$(dirname "$b")" ] || fail 'temporary directories'
status=0
AGENT_TEST_SUITES="notifier${tab}notify-send hello" bash test/all.sh >"$t/notify" || status=$?
[ "$status" = 1 ] && grep -q '^RED: notify-guard$' "$t/notify" && grep -q 'notify-send <hello>' "$t/notify" || fail 'notification guard'
# Remove the retained guard run after checking its output.
find "$t" -type d -name 'agent-tests.*' -prune -exec rm -rf {} \;
suites="one${tab}sleep 1
two${tab}sleep 1
three${tab}sleep 1"
python3 - "$t" "$suites" <<'PY'
import os, subprocess, sys, time
root, suites = sys.argv[1:]
for jobs, low, high in [(2, 0, 2.8), (1, 3, 10)]:
    env = dict(os.environ, AGENT_TEST_SUITES=suites, AGENT_TEST_JOBS=str(jobs), TMPDIR=root)
    start = time.monotonic()
    subprocess.check_call(['bash', 'test/all.sh'], env=env, stdout=subprocess.DEVNULL)
    elapsed = time.monotonic() - start
    if not low <= elapsed < high:
        raise SystemExit('FAIL all-selftest: jobs=%s took %.2fs' % (jobs, elapsed))
PY
echo 'PASS all-selftest'
