#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Run the repository's check suites with isolated temporary directories.
export AGENT_KIT_JAIL=off
set -u
cd "$(dirname "$0")/.." || exit 1
jobs=${AGENT_TEST_JOBS:-2}
case $jobs in ''|*[!0-9]*|0) echo 'AGENT_TEST_JOBS must be a positive integer' >&2; exit 1;; esac
rundir=$(mktemp -d "${TMPDIR:-/tmp}/agent-tests.XXXXXX") || exit 1
timing=$(mktemp "${TMPDIR:-/tmp}/agent-test-timing.XXXXXX") || exit 1  # kept after the run: the timing file is the result
: >"$timing"
mkdir -p "$rundir/guard"
export AGENT_NOTIFY=0
export AGENT_TEST_NOTIFY_LOG="$rundir/notify-calls.log"
for notifier in notify-send osascript paplay pw-play canberra-gtk-play aplay play; do
    cat >"$rundir/guard/$notifier" <<'STUB'
#!/usr/bin/env bash
args=''; for a in "$@"; do args="$args <$a>"; done
printf '[%s] %s%s\n' "${AGENT_TEST_SUITE:-?}" "${0##*/}" "$args" >> "$AGENT_TEST_NOTIFY_LOG"
exit 99
STUB
    chmod +x "$rundir/guard/$notifier"
done
export PATH="$rundir/guard:$PATH"
# Test hook: newline-separated name<TAB>command entries replace the built-in suites.
if [ "${AGENT_TEST_SUITES+x}" ]; then
    suites=$AGENT_TEST_SUITES
else
    suites=$(cat <<'SUITES'
unit	bash test/unit.sh
qc-refactor-r3-consumer	bash test/qc-refactor-r3-consumer.sh
qc-pkg-uv-consumer	bash test/qc-pkg-uv-consumer.sh
installed-smoke	bash test/installed-smoke.sh
contract	bash test/contract.sh
pm-guard	bash test/pm-guard.sh
wait	bash test/wait.sh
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
hostlock	bash test/hostlock.sh
static	bash test/static.sh
static-full	bin/agent-kit static --full --require
cache	bash test/cache.sh
task-ws	bash test/task-ws.sh
gitlab	bash test/gitlab.sh
claude	bash test/claude.sh
chain-cli	bash test/chain-cli.sh
chain-flow	bash test/chain-flow.sh
chain-verify-output	bash test/chain-verify-output.sh
chain-peak	bash test/chain-peak.sh
chain-ready	bash test/chain-ready.sh
chain-owns-soft	bash test/chain-owns-soft.sh
chain-rebase	bash test/chain-rebase.sh
chain-fix-scope	bash test/chain-fix-scope.sh
chain-severity	bash test/chain-severity.sh
chain-reviewers	bash test/chain-reviewers.sh
chain-guard-metadata	bash test/chain-guard-metadata.sh
chain-opencode	bash test/chain-opencode.sh
chain-workspace	bash test/chain-workspace.sh
chain-admission	bash test/chain-admission.sh
chain-admission-2	bash test/chain-admission-2.sh
chain-replace-pm	bash test/chain-replace-pm.sh
chain-replace-verify	bash test/chain-replace-verify.sh
chain-replace-verify-2	bash test/chain-replace-verify-2.sh
pipeline	bash test/pipeline.sh
pipeline-auto	bash test/pipeline-auto.sh
pipeline-escalate	bash test/pipeline-escalate.sh
pipeline-fix-budget	bash test/pipeline-fix-budget.sh
pipeline-fix-rounds	bash test/pipeline-fix-rounds.sh
pipeline-gate	bash test/pipeline-gate.sh
pipeline-hold	bash test/pipeline-hold.sh
pipeline-policy	bash test/pipeline-policy.sh
pipeline-quality-gate	bash test/pipeline-quality-gate.sh
pipeline-quality-levels	bash test/pipeline-quality-levels.sh
pipeline-quality-tier1	bash test/pipeline-quality-tier1.sh
pipeline-route	bash test/pipeline-route.sh
pipeline-stages	bash test/pipeline-stages.sh
pipeline-tester-launch	bash test/pipeline-tester-launch.sh
pipeline-tester-smoke	bash test/pipeline-tester-smoke.sh
brief-lint	bash test/brief-lint.sh
bugbrief	bash test/bugbrief.sh
tracker	bash test/tracker.sh
close	bash test/close.sh
worker-consumers	bash test/worker-consumers.sh
agy-accounts	bash test/agy-accounts.sh
agy-edit-only	bash test/agy-edit-only.sh
agy-status	bash test/agy-status.sh
agy-interrupt	bash test/agy-interrupt.sh
models	bash test/models.sh
config	bash test/config.sh
parallel-acceptance	bash test/parallel-acceptance.sh
orient	bash test/orient.sh
provider-failover	bash test/provider-failover.sh
opencode	bash test/opencode.sh
quota	bash test/quota.sh
paseo-quota	bash test/paseo-quota.sh
paseo-pipeline	bash test/paseo-pipeline.sh
paseo-agy-accounts	bash test/paseo-agy-accounts.sh
paseo-agy-wrapper	bash test/paseo-agy-wrapper.sh
statusline	bash test/statusline.sh
addendum	bash test/addendum.sh
init-block	bash test/init-block.sh
codex-proxy	bash test/codex-proxy.sh
codex-loopback	bash test/codex-loopback.sh
check-reuse	bash test/check-reuse.sh
check-scope	bash test/check-scope.sh
all-selftest	bash test/all-selftest.sh
SUITES
)
fi
printf '%s\n' "$suites" >"$rundir/suites.in"
if [ "${AGENT_TEST_CHECK_MAP:-}" = 1 ]; then
    check_status=0
    python3 - "$rundir/suites.in" "test/suite-map.txt" <<'PYCHECK' || check_status=$?
import fnmatch, shlex, subprocess, sys

in_path, map_path = sys.argv[1:3]
SPECIAL = {"all", "none", "@self"}
suites = []
with open(in_path, encoding="utf-8") as fh:
    for raw in fh:
        line = raw.rstrip("\r\n")
        if not line:
            continue
        name, cmd = line.split("\t", 1) if "\t" in line else (line, "")
        if name:
            suites.append((name, cmd))
suite_names = {name for name, _ in suites}
sh_to_suites = {}
for name, cmd in suites:
    try:
        lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        args = list(lex)
    except ValueError:
        args = cmd.split()
    for arg in args:
        norm = arg[2:] if arg.startswith("./") else arg
        if norm.startswith("test/") and norm.endswith(".sh") and not any(c in norm for c in "*?["):
            sh_to_suites.setdefault(norm, []).append(name)

errors = []
rules = []
try:
    with open(map_path, encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split()
            if len(parts) < 2:
                errors.append(f"{map_path}:{lineno}: missing suite target for {parts[0]}")
                continue
            pat, targets = parts[0], parts[1:]
            if any(t in SPECIAL for t in targets) and len(targets) != 1:
                errors.append(f"{map_path}:{lineno}: special target must stand alone: {line}")
                continue
            for t in targets:
                if t not in SPECIAL and t not in suite_names:
                    errors.append(f"{map_path}:{lineno}: unknown suite '{t}' for pattern '{pat}'")
            rules.append((pat, targets))
except OSError as exc:
    errors.append(f"cannot read {map_path}: {exc}")

ls = subprocess.run(
    ["git", "ls-files", "-z", "--", "bin/", "lib/", "share/", "test/"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
)
if ls.returncode != 0:
    errors.append("git ls-files failed")
else:
    unmapped = []
    for item in ls.stdout.split(b"\0"):
        if not item:
            continue
        p = item.decode("utf-8", "surrogateescape")
        matched = False
        for pat, targets in rules:
            if not fnmatch.fnmatchcase(p, pat):
                continue
            if targets == ["@self"]:
                if sh_to_suites.get(p):
                    matched = True
                    break
                continue
            matched = True
            break
        if not matched:
            unmapped.append(p)
    if unmapped:
        errors.append("unmapped tracked paths:\n  " + "\n  ".join(sorted(unmapped)))

if errors:
    for msg in errors:
        sys.stderr.write(f"FAIL suite-map: {msg}\n")
    sys.exit(1)
PYCHECK
    rm -rf "$rundir"
    exit "$check_status"
fi
if grep -q '[^[:space:]]' "$rundir/suites.in"; then
    if [ "${AGENT_TEST_ALL:-}" = 1 ]; then
        echo 'SELECT all (AGENT_TEST_ALL=1)'
        if [ "${AGENT_TEST_DRY:-}" = 1 ]; then
            rm -rf "$rundir"
            exit 0
        fi
    elif [ -n "${AGENT_TASK_BASE:-}" ]; then
        custom_suites=0
        [ "${AGENT_TEST_SUITES+x}" ] && custom_suites=1
        if python3 - "$AGENT_TASK_BASE" "$rundir/suites.in" "$rundir/suites.out" "test/suite-map.txt" "$custom_suites" <<'PYSELECT'
import fnmatch, shlex, subprocess, sys

base_ref, in_path, out_path, map_path, custom_flag = sys.argv[1:6]
custom_suites = custom_flag == "1"
SPECIAL = {"all", "none", "@self"}
suites = []
with open(in_path, encoding="utf-8") as fh:
    for raw in fh:
        line = raw.rstrip("\r\n")
        if not line:
            continue
        if "\t" in line:
            name, cmd = line.split("\t", 1)
        else:
            name, cmd = line, ""
        if name:
            suites.append((name, cmd))
if not suites:
    sys.exit(0)

def select_all(reason):
    with open(out_path, "w", encoding="utf-8") as out:
        for name, cmd in suites:
            out.write(f"{name}\t{cmd}\n")
    print(f"SELECT all ({reason})")
    sys.exit(0)

if base_ref.startswith("-"):
    select_all("invalid AGENT_TASK_BASE")
rev = subprocess.run(
    ["git", "rev-parse", "--verify", "--quiet", base_ref + "^{commit}"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
)
if rev.returncode != 0 or not rev.stdout.strip():
    select_all("invalid AGENT_TASK_BASE")
base_sha = rev.stdout.strip()
sha7 = base_sha[:7]

cfg = subprocess.run(
    [sys.executable, "lib/config.py", "repo.check_ignore_paths"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
)
if cfg.returncode != 0:
    select_all("config read failed")
ignore_pats = [line for line in cfg.stdout.splitlines() if line]

diff = subprocess.run(
    ["git", "diff", "--name-only", "--no-renames", "-z", base_sha],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
)
untracked = subprocess.run(
    ["git", "ls-files", "--others", "--exclude-standard", "-z"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
)
if diff.returncode != 0 or untracked.returncode != 0:
    select_all("git diff failed")
raw_changed = set()
for blob in (diff.stdout, untracked.stdout):
    for item in blob.split(b"\0"):
        if item:
            raw_changed.add(item.decode("utf-8", "surrogateescape"))

changed = sorted(
    p for p in raw_changed
    if not any(fnmatch.fnmatchcase(p, pat) for pat in ignore_pats)
)

rules = []
try:
    with open(map_path, encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split()
            if len(parts) < 2:
                select_all(f"invalid map line {lineno}")
            pat, targets = parts[0], parts[1:]
            if any(t in SPECIAL for t in targets) and len(targets) != 1:
                select_all(f"invalid map line {lineno}")
            rules.append((pat, targets))
except OSError:
    select_all(f"map missing: {map_path}")

suite_names = {name for name, _ in suites}
sh_to_suites = {}
for name, cmd in suites:
    try:
        lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        args = list(lex)
    except ValueError:
        args = cmd.split()
    for arg in args:
        norm = arg[2:] if arg.startswith("./") else arg
        if norm.startswith("test/") and norm.endswith(".sh") and not any(c in norm for c in "*?["):
            sh_to_suites.setdefault(norm, []).append(name)

all_reason = None
unmapped_path = None
unknown_suite = None
selected = set()

for p in changed:
    matched = False
    for pat, targets in rules:
        if not fnmatch.fnmatchcase(p, pat):
            continue
        if targets == ["all"]:
            if all_reason is None:
                all_reason = f"{pat[:-1]} changed" if pat.endswith("/*") else f"{p} changed"
            matched = True
            break
        if targets == ["none"]:
            matched = True
            break
        if targets == ["@self"]:
            own = sh_to_suites.get(p)
            if own:
                selected.update(own)
                matched = True
                break
            continue
        if not custom_suites:
            for t in targets:
                if t not in suite_names and unknown_suite is None:
                    unknown_suite = t
        selected.update(t for t in targets if t in suite_names)
        matched = True
        break
    if not matched and unmapped_path is None:
        unmapped_path = p

if all_reason is not None:
    select_all(all_reason)
if unmapped_path is not None:
    select_all(f"unmapped: {unmapped_path}")
if unknown_suite is not None:
    select_all(f"unknown suite: {unknown_suite}")

chosen = [(name, cmd) for name, cmd in suites if name in selected]
with open(out_path, "w", encoding="utf-8") as out:
    for name, cmd in chosen:
        out.write(f"{name}\t{cmd}\n")
names_str = " ".join(name for name, _ in chosen) if chosen else "none"
print(f"SELECT {len(chosen)}/{len(suites)} suites (base {sha7}): {names_str}")
PYSELECT
        then
            if [ "${AGENT_TEST_DRY:-}" = 1 ]; then
                printf 'TIMING %s\n' "$timing"
                rm -rf "$rundir"
                exit 0
            fi
            if [ ! -s "$rundir/suites.out" ]; then
                printf 'TIMING %s\n' "$timing"
                rm -rf "$rundir"
                echo 'ALL PASS 0 suites (no affected suites)'
                exit 0
            fi
            suites=$(cat "$rundir/suites.out")
        else
            echo 'SELECT all (selector error)'
            if [ "${AGENT_TEST_DRY:-}" = 1 ]; then
                printf 'TIMING %s\n' "$timing"
                rm -rf "$rundir"
                exit 0
            fi
        fi
    elif [ "${AGENT_TEST_DRY:-}" = 1 ]; then
        printf 'TIMING %s\n' "$timing"
        rm -rf "$rundir"
        exit 0
    fi
fi
start=$SECONDS
count=0
active=0
red=''
pids=() names=() starts=()
run_suite() {
    local name=$1 command=$2 idx=$3
    mkdir -p "$rundir/tmp-$idx"
    ( export TMPDIR="$rundir/tmp-$idx" AGENT_TEST_SUITE="$name"; nice -n 10 bash -c "$command" ) >"$rundir/$name.log" 2>&1
    printf '%s\n' "$?" >"$rundir/status-$idx"
}
collect() {
    local i status dur
    for ((i=0; i<count; i++)); do
        if [ "${pids[$i]:-}" ] && [ -f "$rundir/status-$i" ]; then
            wait "${pids[$i]}" || :
            status=$(cat "$rundir/status-$i")
            dur=$((SECONDS - starts[i]))
            if [ "$status" -eq 0 ]; then
                printf 'PASS %s %ss\n' "${names[$i]}" "$dur"
                printf '%s\t%s\tpass\n' "${names[$i]}" "$dur" >>"$timing"
            else
                printf 'FAIL %s exit %s (log: %s)\n' "${names[$i]}" "$status" "$rundir/${names[$i]}.log"
                printf '%s\t%s\tfail\n' "${names[$i]}" "$dur" >>"$timing"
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
printf 'TIMING %s\n' "$timing"
echo 'SLOWEST:'
sort -t "$(printf '\t')" -k2,2nr "$timing" | head -n 10 | while IFS="$(printf '\t')" read -r tname tsecs tres; do
    printf '  %s %ss %s\n' "$tname" "$tsecs" "$tres"
done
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
