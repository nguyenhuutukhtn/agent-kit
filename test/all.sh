#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Run the repository's check suites with isolated temporary directories.
export AGENT_KIT_JAIL=off
set -u
cd "$(dirname "$0")/.." || exit 1
repo=$PWD
jobs=${AGENT_TEST_JOBS:-4}
case $jobs in ''|*[!0-9]*|0) echo 'AGENT_TEST_JOBS must be a positive integer' >&2; exit 1;; esac
[ "$jobs" -le 4 ] || jobs=4
ncpu=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)
case $ncpu in ''|*[!0-9]*|0) ncpu=4;; esac
[ "$jobs" -le "$ncpu" ] || jobs=$ncpu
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
# Give suites the same environment the old bash runner did, not pytest/xdist additions.
env -0 >"$rundir/suite-env"
# Test hook: newline-separated name<TAB>command entries replace the built-in suites.
if [ "${AGENT_TEST_SUITES+x}" ]; then
    suites=$AGENT_TEST_SUITES
else
    suites=$(python3 "$repo/agentkit/tests/test_suites.py" list) || { echo 'FAIL suites exit 1 (log: cannot list built-in suites)'; exit 1; }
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
cli_suites=0
if [ "$#" -gt 0 ]; then
    cli_suites=1
    python3 - "$rundir/suites.in" "$rundir/suites.cli" "$@" <<'PYCLI' || { echo 'FAIL suites exit 1 (log: unknown suite name)'; rm -rf "$rundir"; exit 1; }
import sys

in_path, out_path, names = sys.argv[1], sys.argv[2], sys.argv[3:]
with open(in_path, encoding="utf-8") as fh:
    lines = [line.rstrip("\r\n") for line in fh if line.strip()]
available = {}
for line in lines:
    available.setdefault(line.split("\t", 1)[0], line)
missing = [name for name in names if name not in available]
if missing:
    for name in missing:
        sys.stderr.write("FAIL unknown suite: %s\n" % name)
    sys.exit(1)
chosen = {name for name in names}
with open(out_path, "w", encoding="utf-8") as out:
    for line in lines:
        if line.split("\t", 1)[0] in chosen:
            out.write(line + "\n")
PYCLI
    suites=$(cat "$rundir/suites.cli")
    if [ "${AGENT_TEST_DRY:-}" = 1 ]; then
        printf 'TIMING %s\n' "$timing"
        rm -rf "$rundir"
        exit 0
    fi
fi
if [ "$cli_suites" = 0 ] && grep -q '[^[:space:]]' "$rundir/suites.in"; then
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

source_patterns = ("*.py", "*.sh", "bin/*", "lib/*")
if any(fnmatch.fnmatchcase(p, pat) for p in changed for pat in source_patterns):
    selected.add("static-full")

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
red=''
printf '%s\n' "$suites" >"$rundir/suites.selected"
if grep -q '[^[:space:]]' "$rundir/suites.selected"; then
    while IFS="$(printf '\t')" read -r sname scommand || [ -n "$sname" ]; do
        [ -n "$sname" ] || continue
        : >"$rundir/$sname.log"
    done <"$rundir/suites.selected"
    export AGENT_TEST_RUNDIR="$rundir"
    export AGENT_TEST_GUARD_DIR="$rundir/guard"
    export AGENT_TEST_RESULTS_DIR="$rundir/results"
    export AGENT_TEST_SUITE_FILE="$rundir/suites.selected"
    export AGENT_TEST_ENV_FILE="$rundir/suite-env"
    export PYTHONDONTWRITEBYTECODE=1
    mkdir -p "$rundir/results"
    # The full run takes the heavy hostlock once per suite batch and releases between batches, so a waiting
    # other-class Verify gets the host before the rest of the run. An outer hostlock hold stays re-entrant.
    lock_prefix=()
    if [ -f "$repo/lib/hostlock.py" ] && [ "${AGENT_TEST_LOCK:-1}" != 0 ]; then
        lock_class=${AGENT_HOSTLOCK_CLASS:-}
        if [ -z "$lock_class" ]; then
            if [ "$(cd "$repo" && python3 lib/config.py hostlock.selftest 2>/dev/null)" = true ]; then
                lock_class=selftest
            else
                lock_class=other
            fi
        fi
        export AGENT_HOSTLOCK_CLASS="$lock_class"
        export AGENT_HOSTLOCK_LABEL="${AGENT_HOSTLOCK_LABEL:-tests}"
        lock_prefix=(python3 "$repo/lib/hostlock.py" run heavy --)
    fi
    python3 - "$rundir/suites.selected" "$rundir" "$timing" "$rundir/verdict.tsv" "$rundir/red.txt" "$jobs" "$repo" "${lock_prefix[@]+"${lock_prefix[@]}"}" <<'PYRUN'
import json, os, shutil, subprocess, sys, time

selected_path, run_dir, timing_path, verdict_path, red_path, jobs_arg, repo = sys.argv[1:8]
jobs = int(jobs_arg)
lock_prefix = sys.argv[8:]
with open(selected_path, encoding="utf-8") as handle:
    lines = [line.rstrip("\n") for line in handle if line.strip()]
suites = [line.split("\t", 1)[0] for line in lines]
line_by_name = dict(zip(suites, lines))

def pytest_base():
    venv = os.path.join(repo, ".venv", "bin", "pytest")
    if os.access(venv, os.X_OK):
        return [venv]
    found = shutil.which("pytest")
    if found:
        return [found]
    check = subprocess.run(
        [sys.executable, "-m", "pytest", "--version"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if check.returncode == 0:
        return [sys.executable, "-m", "pytest"]
    return None

base = pytest_base()

def read_results(results_dir):
    found = {}
    try:
        entries = os.listdir(results_dir)
    except OSError:
        return found
    for entry in entries:
        if not (entry.startswith("result-") and entry.endswith(".json")):
            continue
        try:
            with open(os.path.join(results_dir, entry), encoding="utf-8") as handle:
                rec = json.load(handle)
        except (OSError, ValueError, TypeError):
            continue
        name = rec.get("name")
        if not isinstance(name, str):
            continue
        log_default = os.path.join(run_dir, name + ".log")
        found[name] = (
            int(rec.get("status", 124)),
            int(rec.get("dur", 0)),
            str(rec.get("log", log_default)),
        )
    return found

batch_id = 0

def run_batch(batch_lines, parallel, live):
    global batch_id
    index = batch_id
    batch_id += 1
    batch_file = os.path.join(run_dir, "batch-%d.suites" % index)
    results_dir = os.path.join(run_dir, "results-%d" % index)
    shutil.rmtree(results_dir, ignore_errors=True)
    os.makedirs(results_dir)
    with open(batch_file, "w", encoding="utf-8") as handle:
        handle.write("\n".join(batch_lines) + "\n")
    expected = [line.split("\t", 1)[0] for line in batch_lines]
    log_path = os.path.join(run_dir, "pytest-%d.log" % index)
    if base is None:
        with open(log_path, "w", encoding="utf-8") as handle:
            handle.write("pytest is not installed (run: uv sync)\n")
        outcomes = [(name, 124, 0, os.path.join(run_dir, name + ".log")) for name in expected]
        return outcomes, 1, log_path
    cmd = lock_prefix + base + [
        "-n", str(parallel), "--max-worker-restart=0", "-q", "-p", "no:cacheprovider",
        os.path.join(repo, "agentkit", "tests", "test_suites.py"),
    ]
    env = dict(os.environ, AGENT_TEST_SUITE_FILE=batch_file, AGENT_TEST_RESULTS_DIR=results_dir)
    seen = {}
    with open(log_path, "wb") as log:
        proc = subprocess.Popen(
            cmd, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, env=env
        )
        while True:
            for name, rec in read_results(results_dir).items():
                if name in seen or name not in expected:
                    continue
                seen[name] = rec
                if live and rec[0] == 0:
                    print("PASS %s %ss" % (name, rec[1]), flush=True)
            if proc.poll() is not None:
                break
            time.sleep(0.05)
        for name, rec in read_results(results_dir).items():
            if name in seen or name not in expected:
                continue
            seen[name] = rec
            if live and rec[0] == 0:
                print("PASS %s %ss" % (name, rec[1]), flush=True)
    if proc.returncode != 0 and not seen:
        try:
            with open(log_path, encoding="utf-8", errors="replace") as handle:
                sys.stderr.write(handle.read())
        except OSError:
            pass
    outcomes = []
    for name in expected:
        if name in seen:
            outcomes.append((name,) + seen[name])
        else:
            outcomes.append((name, 124, 0, os.path.join(run_dir, name + ".log")))
    return outcomes, proc.returncode, log_path

verdict = open(verdict_path, "w", encoding="utf-8")
timing = open(timing_path, "a", encoding="utf-8")
reds = []
reported = 0
for offset in range(0, len(lines), jobs):
    batch_lines = lines[offset:offset + jobs]
    outcomes, _, _ = run_batch(batch_lines, jobs, True)
    for name, status, dur, log_path in outcomes:
        if status == 124:
            retry_outcomes, _, _ = run_batch([line_by_name[name]], 1, False)
            _, retry_status, retry_dur, retry_log = retry_outcomes[0]
            total = dur + retry_dur
            if retry_status == 0:
                print("FLAKY-TIMEOUT %s %ss" % (name, total), flush=True)
                verdict.write("%s\t0\t%d\t%s\n" % (name, total, retry_log))
                timing.write("%s\t%d\tflaky-timeout\n" % (name, total))
                reported += 1
                continue
            print("FAIL %s exit %s (log: %s)" % (name, retry_status, retry_log), flush=True)
            verdict.write("%s\t%d\t%d\t%s\n" % (name, retry_status, total, retry_log))
            timing.write("%s\t%d\tfail\n" % (name, total))
            reds.append(name)
            reported += 1
            continue
        verdict.write("%s\t%d\t%d\t%s\n" % (name, status, dur, log_path))
        if status == 0:
            timing.write("%s\t%d\tpass\n" % (name, dur))
        else:
            print("FAIL %s exit %s (log: %s)" % (name, status, log_path), flush=True)
            timing.write("%s\t%d\tfail\n" % (name, dur))
            reds.append(name)
        reported += 1
    verdict.flush()
    timing.flush()
verdict.close()
timing.close()
with open(red_path, "w", encoding="utf-8") as handle:
    for name in reds:
        handle.write(name + "\n")
with open(os.path.join(run_dir, "count.txt"), "w", encoding="utf-8") as handle:
    handle.write(str(reported) + "\n")
PYRUN
    count=$(cat "$rundir/count.txt" 2>/dev/null || echo 0)
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        red="$red $name"
    done <"$rundir/red.txt"
else
    echo "FAIL suites exit 1 (log: empty suite list)"
    red="$red suites"
fi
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
