#!/usr/bin/env bash
# Run the repository's check suites with isolated temporary directories.
export AGENT_KIT_JAIL=off
set -u
cd "$(dirname "$0")/.." || exit 1
jobs=${AGENT_TEST_JOBS:-4}
case $jobs in ''|*[!0-9]*|0) echo 'AGENT_TEST_JOBS must be a positive integer' >&2; exit 1;; esac
rundir=$(mktemp -d "${TMPDIR:-/tmp}/agent-tests.XXXXXX") || exit 1
mkdir -p "$rundir/guard"
export AGENT_NOTIFY=0
export AGENT_TEST_NOTIFY_LOG="$rundir/notify-calls.log"
for notifier in notify-send osascript; do
    cat >"$rundir/guard/$notifier" <<'STUB'
#!/usr/bin/env bash
printf '%s' "${0##*/}" >> "$AGENT_TEST_NOTIFY_LOG"
printf ' <%s>' "$@" >> "$AGENT_TEST_NOTIFY_LOG"
printf '\n' >> "$AGENT_TEST_NOTIFY_LOG"
STUB
    chmod +x "$rundir/guard/$notifier"
done
export PATH="$rundir/guard:$PATH"
# Test hook: newline-separated name<TAB>command entries replace the built-in suites.
if [ "${AGENT_TEST_SUITES+x}" ]; then
    suites=$AGENT_TEST_SUITES
else
    suites=$(cat <<'SUITES'
pm-guard	bash test/pm-guard.sh
status-archive	bash test/status-archive.sh
snapshot	bash test/snapshot.sh
tokencap	bash test/tokencap.sh
redact	bash test/redact.sh
lifecycle	bash test/lifecycle.sh
node	NODE_OPTIONS=--max-old-space-size=2048 node --test test/*.test.js
run	bash test/run.sh
log-rotate	bash test/log-rotate.sh
jail-wrappers	bash test/jail-wrappers.sh
prcomments	bash test/prcomments.sh
ci	bash test/ci.sh
forge	bash test/forge.sh
cache	bash test/cache.sh
task-ws	bash test/task-ws.sh
gitlab	bash test/gitlab.sh
claude	bash test/claude.sh
chain	bash test/chain.sh
brief-lint	bash test/brief-lint.sh
bugbrief	bash test/bugbrief.sh
tracker	bash test/tracker.sh
close	bash test/close.sh
agy-accounts	bash test/agy-accounts.sh
agy-edit-only	bash test/agy-edit-only.sh
agy-status	bash test/agy-status.sh
agy-interrupt	bash test/agy-interrupt.sh
models	bash test/models.sh
orient	bash test/orient.sh
provider-failover	bash test/provider-failover.sh
opencode	bash test/opencode.sh
quota	bash test/quota.sh
paseo-quota	bash test/paseo-quota.sh
statusline	bash test/statusline.sh
addendum	bash test/addendum.sh
init-block	bash test/init-block.sh
codex-proxy	bash test/codex-proxy.sh
all-selftest	bash test/all-selftest.sh
SUITES
)
fi
start=$SECONDS
count=0
active=0
red=''
pids=() names=() starts=()
run_suite() {
    local name=$1 command=$2 idx=$3
    mkdir -p "$rundir/tmp-$idx"
    ( export TMPDIR="$rundir/tmp-$idx"; bash -c "$command" ) >"$rundir/$name.log" 2>&1
    printf '%s\n' "$?" >"$rundir/status-$idx"
}
collect() {
    local i status
    for ((i=0; i<count; i++)); do
        if [ "${pids[$i]:-}" ] && [ -f "$rundir/status-$i" ]; then
            wait "${pids[$i]}" || :
            status=$(cat "$rundir/status-$i")
            if [ "$status" -eq 0 ]; then
                printf 'PASS %s %ss\n' "${names[$i]}" "$((SECONDS - starts[i]))"
            else
                printf 'FAIL %s exit %s (log: %s)\n' "${names[$i]}" "$status" "$rundir/${names[$i]}.log"
                red="$red ${names[$i]}"
            fi
            pids[$i]=''
            active=$((active - 1))
        fi
    done
}
while IFS="$(printf '\t')" read -r name command || [ -n "$name" ]; do
    [ -n "$name" ] || continue
    while [ "$active" -ge "$jobs" ]; do collect; [ "$active" -lt "$jobs" ] || sleep 0.1; done
    names[$count]=$name; starts[$count]=$SECONDS
    run_suite "$name" "$command" "$count" </dev/null & pids[$count]=$!
    count=$((count + 1)); active=$((active + 1))
done <<EOF_SUITES
$suites
EOF_SUITES
if [ "$count" -eq 0 ]; then echo "FAIL suites exit 1 (log: empty suite list)"; red="$red suites"; fi
while [ "$active" -gt 0 ]; do collect; [ "$active" -eq 0 ] || sleep 0.1; done
if [ -s "$AGENT_TEST_NOTIFY_LOG" ]; then
    echo 'FAIL notify-guard'
    red="$red notify-guard"
fi
if [ -n "$red" ]; then
    for name in $red; do
        if [ "$name" = notify-guard ]; then cat "$AGENT_TEST_NOTIFY_LOG"; elif [ "$name" = suites ]; then :; else
            printf '%s\n' "--- $name (last 20 lines) ---"
            tail -n 20 "$rundir/$name.log"
        fi
    done
    echo "RED:$red"
    exit 1
fi
rm -rf "$rundir"
printf 'ALL PASS %s suites %ss\n' "$count" "$((SECONDS - start))"
