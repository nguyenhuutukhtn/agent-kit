#!/usr/bin/env bash
# Run the repository's check suites with isolated temporary directories.
export AGENT_KIT_JAIL=off
set -u
cd "$(dirname "$0")/.." || exit 1
jobs=${AGENT_TEST_JOBS:-2}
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
paseo-agy-accounts	bash test/paseo-agy-accounts.sh
paseo-agy-wrapper	bash test/paseo-agy-wrapper.sh
statusline	bash test/statusline.sh
addendum	bash test/addendum.sh
init-block	bash test/init-block.sh
codex-proxy	bash test/codex-proxy.sh
check-reuse	bash test/check-reuse.sh
all-selftest	bash test/all-selftest.sh
SUITES
)
fi
printf '%s\n' "$suites" >"$rundir/suites.in"
if grep -q '[^[:space:]]' "$rundir/suites.in"; then
    if [ "${AGENT_TEST_ALL:-}" = 1 ]; then
        echo 'SELECT all (AGENT_TEST_ALL=1)'
        if [ "${AGENT_TEST_DRY:-}" = 1 ]; then
            rm -rf "$rundir"
            exit 0
        fi
    elif [ -n "${AGENT_TASK_BASE:-}" ]; then
        if python3 - "$AGENT_TASK_BASE" "$rundir/suites.in" "$rundir/suites.out" <<'PYSELECT'
import fnmatch, glob, os, re, shlex, subprocess, sys

base_ref, in_path, out_path = sys.argv[1:4]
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

for p in changed:
    if p == "test/all.sh":
        select_all("test/all.sh changed")
    if p == "test/fake_agent.sh":
        select_all("test/fake_agent.sh changed")
    if p.startswith("test/fixtures/"):
        select_all("test/fixtures/ changed")

suite_names = {name for name, _ in suites}
sh_to_suites = {}
suite_files = {}
for name, cmd in suites:
    try:
        lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        args = list(lex)
    except ValueError:
        args = cmd.split()
    files = []
    for arg in args:
        norm = arg[2:] if arg.startswith("./") else arg
        if norm.startswith("test/"):
            if any(ch in norm for ch in "*?["):
                for match in sorted(glob.glob(norm)):
                    if os.path.isfile(match):
                        files.append(match)
            elif norm.endswith(".sh"):
                files.append(norm)
                sh_to_suites.setdefault(norm, []).append(name)
            elif os.path.isfile(norm):
                files.append(norm)
    suite_files[name] = files

tracked_sources = None
suite_contents = None

def load_sources():
    global tracked_sources, suite_contents
    if tracked_sources is not None:
        return
    tracked_sources = []
    ls = subprocess.run(
        ["git", "ls-files", "-z", "--", "bin/", "lib/", "hooks/", "share/"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    if ls.returncode == 0:
        for item in ls.stdout.split(b"\0"):
            if not item:
                continue
            sp = item.decode("utf-8", "surrogateescape")
            if not os.path.isfile(sp):
                continue
            try:
                with open(sp, encoding="utf-8", errors="ignore") as f:
                    content = f.read()
            except OSError:
                continue
            tracked_sources.append((sp, content))
    suite_contents = []
    for name, _ in suites:
        chunks = []
        for sf in suite_files.get(name, ()):
            if os.path.isfile(sf):
                try:
                    with open(sf, encoding="utf-8", errors="ignore") as f:
                        chunks.append(f.read())
                except OSError:
                    pass
        suite_contents.append((name, "\n".join(chunks)))

def ref_patterns(path):
    base = os.path.basename(path)
    pats = []
    if base:
        pats.append(re.compile(r"(?<![A-Za-z0-9_.-])" + re.escape(base) + r"(?![A-Za-z0-9_.-])"))
    if path.endswith(".py"):
        stem = os.path.splitext(base)[0]
        if stem and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", stem):
            s = re.escape(stem)
            pats.append(re.compile(
                r"^[ \t]*(?:from[ \t]+\.*(?:[A-Za-z0-9_]+\.)*" + s + r"[ \t]+import\b"
                r"|import[ \t]+(?:[A-Za-z0-9_.]+(?:[ \t]+as[ \t]+[A-Za-z0-9_]+)?[ \t]*,[ \t]*)*(?:[A-Za-z0-9_]+\.)*" + s + r"(?![A-Za-z0-9_]))",
                re.MULTILINE,
            ))
    return pats

def references_any(content, pats):
    return any(pat.search(content) for pat in pats)

selected = set()
for p in changed:
    if p in sh_to_suites:
        selected.update(sh_to_suites[p])
        continue
    file_selected = set()
    base = os.path.basename(p)
    if base.endswith((".js", ".mjs", ".ts")) or fnmatch.fnmatchcase(base, "package*.json"):
        if "node" in suite_names:
            file_selected.add("node")
    load_sources()
    direct_pats = ref_patterns(p)
    match_set = {p}
    if direct_pats:
        for sp, content in tracked_sources:
            if references_any(content, direct_pats):
                match_set.add(sp)
    if any(fnmatch.fnmatchcase(m, "lib/task-*.sh") or fnmatch.fnmatchcase(m, "lib/forge-*.sh") for m in match_set):
        match_set.add("bin/agent-task")
    all_pats = []
    for m in sorted(match_set):
        all_pats.extend(ref_patterns(m))
    if all_pats:
        for name, content in suite_contents:
            if content and references_any(content, all_pats):
                file_selected.add(name)
    if not file_selected:
        if p.endswith(".md"):
            continue
        select_all(f"unmapped file: {p}")
    selected.update(file_selected)

chosen = [(name, cmd) for name, cmd in suites if name in selected]
with open(out_path, "w", encoding="utf-8") as out:
    for name, cmd in chosen:
        out.write(f"{name}\t{cmd}\n")
names_str = " ".join(name for name, _ in chosen) if chosen else "none"
print(f"SELECT {len(chosen)}/{len(suites)} suites (base {sha7}): {names_str}")
PYSELECT
        then
            if [ "${AGENT_TEST_DRY:-}" = 1 ]; then
                rm -rf "$rundir"
                exit 0
            fi
            if [ ! -s "$rundir/suites.out" ]; then
                rm -rf "$rundir"
                echo 'ALL PASS 0 suites (no affected suites)'
                exit 0
            fi
            suites=$(cat "$rundir/suites.out")
        else
            echo 'SELECT all (selector error)'
            if [ "${AGENT_TEST_DRY:-}" = 1 ]; then
                rm -rf "$rundir"
                exit 0
            fi
        fi
    elif [ "${AGENT_TEST_DRY:-}" = 1 ]; then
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
    ( export TMPDIR="$rundir/tmp-$idx"; nice -n 10 bash -c "$command" ) >"$rundir/$name.log" 2>&1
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
