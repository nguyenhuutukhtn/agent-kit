#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
set -eu
export AGENT_KIT_JAIL=off
unset AGENT_TASK_BASE AGENT_TEST_ALL AGENT_TEST_DRY AGENT_TEST_JOBS AGENT_TEST_CHECK_MAP
cd "$(dirname "$0")/.."
[ -x .venv/bin/pytest ] && PATH="$PWD/.venv/bin:$PATH" && export PATH
t=$(mktemp -d "${TMPDIR:-/tmp}/all-selftest.XXXXXX")
trap 'rm -rf "$t"' EXIT
export TMPDIR="$t"
# The nested runs are tiny: a private lock directory keeps them from queueing behind another check on this host.
export AGENT_RUNS_DIR="$t/runs"
mkdir -p "$AGENT_RUNS_DIR"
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
grep -q '^ALL PASS 2 suites ' "$t/pass" && ! grep -q '^SELECT ' "$t/pass" || fail 'pass verdict'
a=$(cat "$t/first"); b=$(cat "$t/second")
[ "$a" != "$b" ] && [ ! -e "$(dirname "$a")" ] && [ ! -e "$(dirname "$b")" ] || fail 'temporary directories'
status=0
AGENT_TEST_SUITES="notifier${tab}notify-send hello
player${tab}paplay x" bash test/all.sh >"$t/notify" || status=$?
[ "$status" = 1 ] && grep -q '^RED:.* notify-guard$' "$t/notify" && grep -q '\[notifier\] notify-send <hello>' "$t/notify" && grep -q '\[player\] paplay <x>' "$t/notify" || fail 'notification guard'
# Remove the retained guard run after checking its output.
find "$t" -type d -name 'agent-tests.*' -prune -exec rm -rf {} \;
# AGENT_TEST_JOBS bounds concurrent suites (and xdist -n is capped at 4).
python3 - "$t" <<'PY'
import os, subprocess, sys
root = sys.argv[1]
for jobs in (2, 1):
    work = os.path.join(root, "conc-%d" % jobs)
    os.makedirs(os.path.join(work, "active"))
    os.makedirs(os.path.join(work, "obs"))
    lines = []
    for idx in (1, 2):
        script = os.path.join(work, "case%d.sh" % idx)
        with open(script, "w", encoding="utf-8") as fh:
            fh.write("#!/usr/bin/env bash\n")
            fh.write("touch '%s/active/%d'\n" % (work, idx))
            fh.write("sleep 1\n")
            fh.write("ls '%s/active' | wc -l > '%s/obs/%d'\n" % (work, work, idx))
            fh.write("rm -f '%s/active/%d'\n" % (work, idx))
        lines.append("c%d\tbash '%s'" % (idx, script))
    env = dict(os.environ, AGENT_TEST_SUITES="\n".join(lines), AGENT_TEST_JOBS=str(jobs), TMPDIR=root)
    subprocess.check_call(["bash", "test/all.sh"], env=env, stdout=subprocess.DEVNULL)
    vals = [int(open(os.path.join(work, "obs", str(i))).read().strip()) for i in (1, 2)]
    if max(vals) != jobs:
        raise SystemExit("FAIL all-selftest: jobs=%s expected concurrency %s, got %s" % (jobs, jobs, vals))
PY

# Default AGENT_TEST_JOBS must be 4.
mkdir -p "$t/active" "$t/obs"
def_suites="j1${tab}touch '$t/active/1'; sleep 0.3; printf '%s\n' \"\$(ls '$t/active' | wc -l)\" >'$t/obs/1'; sleep 0.3; rm -f '$t/active/1'
j2${tab}touch '$t/active/2'; sleep 0.3; printf '%s\n' \"\$(ls '$t/active' | wc -l)\" >'$t/obs/2'; sleep 0.3; rm -f '$t/active/2'
j3${tab}touch '$t/active/3'; sleep 0.3; printf '%s\n' \"\$(ls '$t/active' | wc -l)\" >'$t/obs/3'; sleep 0.3; rm -f '$t/active/3'
j4${tab}touch '$t/active/4'; sleep 0.3; printf '%s\n' \"\$(ls '$t/active' | wc -l)\" >'$t/obs/4'; sleep 0.3; rm -f '$t/active/4'"
AGENT_TEST_SUITES="$def_suites" bash test/all.sh >"$t/defjobs" || fail 'default jobs run'
max_active=$(python3 -c 'import glob, sys; vals = [int(open(p).read().strip()) for p in glob.glob(sys.argv[1] + "/*")]; print(max(vals) if vals else 0)' "$t/obs")
[ "$max_active" = 4 ] || fail "default jobs expected max concurrency 4, got $max_active"
! grep -q '^SELECT ' "$t/defjobs" || fail 'unexpected SELECT without AGENT_TASK_BASE'

# Positional suite names select only those suites (and unknown names fail).
AGENT_TEST_SUITES="one${tab}true
two${tab}true" bash test/all.sh one >"$t/named" || fail 'named suite run'
grep -q '^PASS one ' "$t/named" && ! grep -q ' two ' "$t/named" && grep -q '^ALL PASS 1 suites ' "$t/named" || fail 'named suite selection'
status=0
AGENT_TEST_SUITES="one${tab}true" bash test/all.sh missing >"$t/named-bad" 2>&1 || status=$?
[ "$status" = 1 ] && grep -q 'missing' "$t/named-bad" || fail 'named unknown suite'

# Named suites report progress as they finish, like the old bash runner.
python3 - "$t" <<'PY' || fail 'live suite progress'
import os, subprocess, sys, time
root = sys.argv[1]
env = dict(os.environ, AGENT_TEST_SUITES="quick\ttrue\nslow\tsleep 3")
p = subprocess.Popen(["bash", "test/all.sh", "quick", "slow"], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
try:
    deadline = time.monotonic() + 2.5
    seen = []
    while time.monotonic() < deadline:
        line = p.stdout.readline()
        if not line:
            break
        seen.append(line)
        if line.startswith("PASS quick "):
            break
    else:
        raise SystemExit("no early PASS quick line")
    if not any(line.startswith("PASS quick ") for line in seen):
        raise SystemExit("quick suite did not report before slow finished")
finally:
    p.wait(timeout=20)
PY

# Suites get the old runner environment, not pytest/xdist or installed-wrapper variables; caller COLUMNS/LINES are preserved.
python3 - "$t" <<'PY' || fail 'suite environment'
import os, subprocess, sys
root = sys.argv[1]
script = os.path.join(root, "env-check.sh")
leak_pat = "AGENT_KIT_(HOME|SOURCE|RELEASE|BIN_DIR|PYTHON|LIB|LIB_DIR|SHARE|UV)"
with open(script, "w", encoding="utf-8") as fh:
    fh.write("#!/usr/bin/env bash\n")
    fh.write("if env | grep -qE '^(%s|PYTEST_|PYTHONDONTWRITEBYTECODE=|AGENT_TEST_(ENV_FILE|SUITE_FILE|RUNDIR|RESULTS_DIR|GUARD_DIR)=)' ; then env | grep -E '^(%s|PYTEST_|PYTHONDONTWRITEBYTECODE=|AGENT_TEST_)' >&2; exit 9; fi\n" % (leak_pat, leak_pat))
    fh.write("printf '%s:%s' \"${COLUMNS-unset}\" \"${LINES-unset}\" > \"$OUT\"\n")
base = dict(os.environ)
for key in list(base):
    if key.startswith(("PYTEST_", "AGENT_TEST_")) or key in ("COLUMNS", "LINES", "PYTHONDONTWRITEBYTECODE"):
        base.pop(key, None)
leak = {
    "AGENT_KIT_HOME": "/nonexistent/agent-kit",
    "AGENT_KIT_SOURCE": "/nonexistent/source",
    "AGENT_KIT_RELEASE": "/nonexistent/release",
    "AGENT_KIT_BIN_DIR": "/nonexistent/bin",
    "AGENT_KIT_PYTHON": "/nonexistent/python",
    "AGENT_KIT_LIB": "/nonexistent/lib",
    "AGENT_KIT_LIB_DIR": "/nonexistent/lib-dir",
    "AGENT_KIT_SHARE": "/nonexistent/share",
    "AGENT_KIT_UV": "/nonexistent/uv",
}
for label, extra, expected in [("clean", {}, "unset:unset"), ("sized", {"COLUMNS": "123", "LINES": "45"}, "123:45"), ("leak", leak, "unset:unset")]:
    out = os.path.join(root, "env-" + label)
    env = dict(base, AGENT_TEST_SUITES="envcheck\tOUT='%s' bash '%s'" % (out, script), TMPDIR=root, **extra)
    subprocess.check_call(["bash", "test/all.sh", "envcheck"], env=env, stdout=subprocess.DEVNULL)
    got = open(out, encoding="utf-8").read()
    if got != expected:
        raise SystemExit("FAIL suite environment: %s expected %s got %s" % (label, expected, got))
PY

# Timing: TIMING line on every run, SLOWEST sorted descending, capped at 10, seconds equal the PASS lines.
grep -q '^TIMING ' "$t/pass" && grep -q '^TIMING ' "$t/fail" || fail 'TIMING line missing'
grep -q '^SLOWEST:$' "$t/pass" && grep -q '^  first [0-9]*s pass$' "$t/pass" || fail 'slowest list'
grep -q '^  bad-suite [0-9]*s fail$' "$t/fail" || fail 'slowest list (fail)'
tsuites=''
for n in 1 2 3 4 5 6 7 8 9 10 11; do tsuites="$tsuites${tsuites:+
}t$n${tab}true"; done
tsuites="$tsuites
slow${tab}sleep 2"
AGENT_TEST_SUITES="$tsuites" AGENT_TEST_JOBS=12 bash test/all.sh >"$t/timing" || fail 'timing run'
python3 - "$t/timing" <<'PY' || fail 'slowest ordering/limit/consistency'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
passed = dict((m.group(1), int(m.group(2))) for m in (re.match(r'PASS (\S+) (\d+)s$', l) for l in lines) if m)
i = lines.index('SLOWEST:')
rows = [re.match(r'  (\S+) (\d+)s pass$', l) for l in lines[i + 1:] if l.startswith('  ')]
assert all(rows) and len(rows) == 10, rows
secs = [int(m.group(2)) for m in rows]
assert secs == sorted(secs, reverse=True), secs
assert rows[0].group(1) == 'slow', rows[0].group(0)
assert all(passed[m.group(1)] == int(m.group(2)) for m in rows)
PY
dry=$(AGENT_TEST_DRY=1 AGENT_TASK_BASE=HEAD bash test/all.sh) || fail 'dry run'
printf '%s\n' "$dry" | grep -q '^TIMING ' || fail 'TIMING line missing on dry run'
# A suite that outlives its per-suite pytest-timeout is killed with its descendants and reported as exit 124.
cat >"$t/hang-tree.sh" <<'SH'
#!/usr/bin/env bash
( while :; do printf x >> "$TICK"; sleep 0.05; done ) &
printf '%s\n' "$!" >"$CHILD_PID"
sleep 30
SH
tick="$t/hang-tick"; child_pid="$t/hang-child"
status=0
AGENT_TEST_SUITES="hang${tab}TICK='$tick' CHILD_PID='$child_pid' bash '$t/hang-tree.sh'" AGENT_TEST_SUITE_TIMEOUT=1 bash test/all.sh >"$t/timeout" || status=$?
[ "$status" = 1 ] && grep -q '^FAIL hang exit 124 ' "$t/timeout" && grep -q '^RED: hang$' "$t/timeout" || fail 'suite timeout report'
timeout_log=$(sed -n 's/^FAIL hang exit 124 (log: \(.*\))$/\1/p' "$t/timeout")
[ -n "$timeout_log" ] && grep -q TIMEOUT "$timeout_log" || fail 'suite timeout log'
[ -s "$tick" ] || fail 'suite timeout descendant did not start'
python3 - "$tick" <<'PY' || fail 'timeout kills suite descendants'
import os, sys, time
p = sys.argv[1]
time.sleep(0.4)
a = os.path.getsize(p) if os.path.exists(p) else 0
time.sleep(0.4)
b = os.path.getsize(p) if os.path.exists(p) else 0
if a != b:
    raise SystemExit(1)
PY
child=$(cat "$child_pid" 2>/dev/null || true)
[ -n "$child" ] && kill -9 "$child" 2>/dev/null || true
rm -rf "$(dirname "$timeout_log")"
# Suites stay in the caller's process group, so an outer killpg (e.g. Verify timeout) reaps them.
python3 - "$t" <<'PY' || fail 'process-group kill reaches suite descendants'
import os, signal, subprocess, sys, time
root = sys.argv[1]
tick = os.path.join(root, "pg-tick")
child = os.path.join(root, "pg-child")
script = os.path.join(root, "hang-tree.sh")
env = dict(os.environ, TMPDIR=root, AGENT_TEST_JOBS="1",
           AGENT_TEST_SUITES="g\tTICK='%s' CHILD_PID='%s' bash '%s'" % (tick, child, script))
p = subprocess.Popen(["bash", "test/all.sh"], env=env,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True)
try:
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if os.path.exists(tick) and os.path.getsize(tick) > 0:
            break
        if p.poll() is not None:
            raise SystemExit("test/all.sh exited before suite started")
        time.sleep(0.05)
    else:
        raise SystemExit("suite descendant never started")
    os.killpg(p.pid, signal.SIGKILL)
    p.wait(timeout=5)
    time.sleep(0.3)
    a = os.path.getsize(tick)
    time.sleep(0.4)
    b = os.path.getsize(tick)
    if a != b:
        raise SystemExit("suite descendant survived process-group kill")
finally:
    if p.poll() is None:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
    try:
        with open(child, encoding="utf-8") as fh:
            os.kill(int(fh.read().strip()), signal.SIGKILL)
    except (OSError, ValueError):
        pass
PY
# Unit runner: a deliberately failing unit test makes all.sh red; a passing tree is green.
ur="$t/unitrepo"
mkdir -p "$ur/test" "$ur/agentkit/tests"
cp test/unit.sh "$ur/test/unit.sh"
cp test/quiet.sh "$ur/test/quiet.sh"
: >"$ur/agentkit/__init__.py"; : >"$ur/agentkit/tests/__init__.py"
printf 'import unittest\nclass T(unittest.TestCase):\n    def test_ok(self): pass\n' >"$ur/agentkit/tests/test_ok.py"
printf 'import os, unittest\nNAMES = "AGENT_KIT_HOME AGENT_KIT_SOURCE AGENT_KIT_RELEASE AGENT_KIT_BIN_DIR AGENT_KIT_PYTHON AGENT_KIT_LIB AGENT_KIT_LIB_DIR AGENT_KIT_SHARE AGENT_KIT_UV".split()\nclass E(unittest.TestCase):\n    def test_scrubbed(self):\n        self.assertEqual([k for k in NAMES if k in os.environ], [])\n' >"$ur/agentkit/tests/test_env.py"
AGENT_TEST_SUITES="unit${tab}bash '$ur/test/unit.sh'" bash test/all.sh >"$t/unit-ok" || fail 'unit runner green case'
env AGENT_KIT_HOME="$t/leak/agent-kit" AGENT_KIT_SOURCE=/nonexistent AGENT_KIT_RELEASE="$t/leak/release" AGENT_KIT_BIN_DIR="$t/leak/bin" AGENT_KIT_PYTHON=/nonexistent/python AGENT_KIT_LIB="$t/leak/lib" AGENT_KIT_SHARE="$t/leak/share" AGENT_KIT_UV=/nonexistent/uv bash "$ur/test/unit.sh" >"$t/unit-leak" 2>&1 || { cat "$t/unit-leak"; fail 'install env leaked into unit runner'; }
printf 'import unittest\nclass F(unittest.TestCase):\n    def test_bad(self): self.fail("deliberate-unit-failure")\n' >"$ur/agentkit/tests/test_bad.py"
status=0
AGENT_TEST_SUITES="unit${tab}bash '$ur/test/unit.sh'" bash test/all.sh >"$t/unit-bad" || status=$?
[ "$status" = 1 ] && grep -q '^FAIL unit exit ' "$t/unit-bad" && grep -q '^RED: unit$' "$t/unit-bad" && grep -q deliberate-unit-failure "$t/unit-bad" || fail 'failing unit test must turn all.sh red'
find "$t" -type d -name 'agent-tests.*' -prune -exec rm -rf {} \;
# Regression: the pytest conftest clears installed-wrapper variables for an install-sensitive case.
py=python3; [ -x .venv/bin/python ] && py=.venv/bin/python
env AGENT_KIT_HOME="$t/leak/agent-kit" AGENT_KIT_SOURCE=/nonexistent AGENT_KIT_RELEASE="$t/leak/release" AGENT_KIT_BIN_DIR="$t/leak/bin" AGENT_KIT_PYTHON=/nonexistent/python AGENT_KIT_LIB="$t/leak/lib" AGENT_KIT_LIB_DIR="$t/leak/lib-dir" AGENT_KIT_SHARE="$t/leak/share" AGENT_KIT_UV=/nonexistent/uv \
    "$py" -m pytest -q -p no:cacheprovider agentkit/tests/test_release_install.py -k rollback_switches >"$t/pytest-leak" 2>&1 || { cat "$t/pytest-leak"; fail 'install env leaked into pytest'; }
python3 agentkit/tests/test_suites.py list | grep -q '^unit	bash test/unit.sh$' \
    && python3 agentkit/tests/test_suites.py list | grep -q '^contract	bash test/contract.sh$' \
    || fail 'unit/contract suites registered in test_suites.py'

# Real-repo guard: every tracked file under bin/, lib/, share/, test/ is mapped and every map suite exists.
AGENT_TEST_CHECK_MAP=1 bash test/all.sh || fail 'repo suite-map guard'

# Real map: changing test/suite-map.txt selects the built-in all-selftest suite (not SELECT all).
realmap="$t/realmap"
mkdir -p "$realmap/test" "$realmap/lib" "$realmap/agentkit/tests"
cp test/all.sh "$realmap/test/all.sh"
cp test/quiet.sh "$realmap/test/quiet.sh"
cp test/suite-map.txt "$realmap/test/suite-map.txt"
cp lib/config.py "$realmap/lib/config.py"
cp agentkit/tests/test_suites.py "$realmap/agentkit/tests/test_suites.py"
cp .agent-kit.toml "$realmap/.agent-kit.toml"
git -C "$realmap" init -q -b main
git -C "$realmap" config user.email test@example.com
git -C "$realmap" config user.name Test
git -C "$realmap" add .
git -C "$realmap" commit -qm init
realmap_base=$(git -C "$realmap" rev-parse HEAD)
printf '\n# map tweak\n' >>"$realmap/test/suite-map.txt"
AGENT_TASK_BASE="$realmap_base" AGENT_TEST_DRY=1 bash "$realmap/test/all.sh" >"$t/sel-realmap" || fail 'real suite-map change run'
grep -q '^SELECT 1/[0-9][0-9]* suites .*: all-selftest$' "$t/sel-realmap" || fail 'real suite-map change output'

# Changed-path selection in an isolated git repository.
repo="$t/selrepo"
mkdir -p "$repo/test/fixtures" "$repo/lib" "$repo/bin" "$repo/share" "$repo/docs" "$repo/agentkit/tests"
cp test/all.sh "$repo/test/all.sh"
cp test/quiet.sh "$repo/test/quiet.sh"
cp lib/config.py "$repo/lib/config.py"
cp agentkit/tests/test_suites.py "$repo/agentkit/tests/test_suites.py"
cat >"$repo/.agent-kit.toml" <<'TOML'
[repo]
check_ignore_paths = ["docs/STATUS.md", "docs/tasks/*"]
TOML
cat >"$repo/test/suite-map.txt" <<'MAP'
test/all.sh all
test/fake_agent.sh all
test/quiet.sh all
test/fixtures/* all
test/suite-map.txt alpha
test/*.test.js node
test/*.sh @self
lib/config.py alpha
lib/helperlib.py beta
bin/agent-task beta gamma delta
share/data.toml delta
docs/tested.md gamma
docs/*.md none
MAP
printf 'status\n' >"$repo/docs/STATUS.md"
printf 'readme\n' >"$repo/docs/README.md"
printf 'tested\n' >"$repo/docs/tested.md"
printf '# helper\n' >"$repo/lib/helperlib.py"
printf '#!/usr/bin/env bash\n# hub\n' >"$repo/bin/agent-task"
printf 'k = "v"\n' >"$repo/share/data.toml"
cat >"$repo/test/alpha.sh" <<'SH'
#!/usr/bin/env bash
touch "$TMPDIR/alpha-marker"
echo alpha-ran
SH
cat >"$repo/test/beta.sh" <<'SH'
#!/usr/bin/env bash
echo beta-ran
SH
cat >"$repo/test/gamma.sh" <<'SH'
#!/usr/bin/env bash
echo gamma-ran
SH
cat >"$repo/test/delta.sh" <<'SH'
#!/usr/bin/env bash
echo delta-ran
SH
printf '// node test\n' >"$repo/test/sample.test.js"
printf '#!/usr/bin/env bash\n' >"$repo/test/fake_agent.sh"
printf 'fixture\n' >"$repo/test/fixtures/sample.txt"
printf 'all:\n' >"$repo/Makefile"
git -C "$repo" init -q -b main
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name Test
git -C "$repo" add .
git -C "$repo" commit -qm init
base_sha=$(git -C "$repo" rev-parse HEAD)
sel_suites="alpha${tab}bash test/alpha.sh
beta${tab}bash test/beta.sh
gamma${tab}bash test/gamma.sh
delta${tab}bash test/delta.sh
node${tab}echo node-ran test/*.test.js
static-full${tab}echo static-full-ran"

# 1. Only ignored path changed -> 0 suites.
printf 'updated\n' >>"$repo/docs/STATUS.md"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-ignored" || fail 'ignored path run'
grep -q '^SELECT 0/6 suites ' "$t/sel-ignored" && grep -q '^ALL PASS 0 suites (no affected suites)$' "$t/sel-ignored" || fail 'ignored path output'
git -C "$repo" checkout -q -- docs/STATUS.md

# 2. A .sh change selects its suite plus static-full.
printf '# tweak\n' >>"$repo/test/alpha.sh"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-one" || fail 'single suite run'
grep -q '^SELECT 2/6 suites .*: alpha static-full$' "$t/sel-one" && grep -q '^PASS alpha ' "$t/sel-one" && grep -q '^PASS static-full ' "$t/sel-one" && ! grep -q '^PASS beta ' "$t/sel-one" && grep -q '^ALL PASS 2 suites ' "$t/sel-one" || fail 'single suite output'

# 2b. Dry run prints SELECT and exits 0 without executing suites.
AGENT_TEST_SUITES="alpha${tab}touch '$t/dry-ran'; bash test/alpha.sh
beta${tab}bash test/beta.sh" AGENT_TASK_BASE="$base_sha" AGENT_TEST_DRY=1 bash "$repo/test/all.sh" >"$t/sel-dry" || fail 'dry run'
grep -q '^SELECT 1/2 suites .*: alpha$' "$t/sel-dry" && ! grep -q '^PASS ' "$t/sel-dry" && [ ! -e "$t/dry-ran" ] || fail 'dry run output'

# 2c. AGENT_TEST_ALL=1 forces full list even when only one suite changed.
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" AGENT_TEST_ALL=1 bash "$repo/test/all.sh" >"$t/sel-force-all" || fail 'AGENT_TEST_ALL run'
grep -q '^SELECT all (AGENT_TEST_ALL=1)$' "$t/sel-force-all" && grep -q '^ALL PASS 6 suites ' "$t/sel-force-all" || fail 'AGENT_TEST_ALL output'
git -C "$repo" checkout -q -- test/alpha.sh

# 3. A .py change selects its mapped suite plus static-full, without transitive fan-out.
printf '# change\n' >>"$repo/lib/helperlib.py"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-mapped" || fail 'mapped source run'
grep -q '^SELECT 2/6 suites .*: beta static-full$' "$t/sel-mapped" && grep -q '^PASS beta ' "$t/sel-mapped" && grep -q '^PASS static-full ' "$t/sel-mapped" && ! grep -q '^PASS gamma ' "$t/sel-mapped" && ! grep -q '^PASS alpha ' "$t/sel-mapped" || fail 'mapped source output'
git -C "$repo" checkout -q -- lib/helperlib.py

# 3b. Hub mapping (bin/agent-task) selects all listed suites plus static-full.
printf '# hub change\n' >>"$repo/bin/agent-task"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-hub" || fail 'hub run'
grep -q '^SELECT 4/6 suites .*: beta gamma delta static-full$' "$t/sel-hub" && grep -q '^ALL PASS 4 suites ' "$t/sel-hub" || fail 'hub output'
git -C "$repo" checkout -q -- bin/agent-task

# 4. Changed test/*.test.js selects node suite.
printf '// change\n' >>"$repo/test/sample.test.js"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-js" || fail 'js run'
grep -q '^SELECT 1/6 suites .*: node$' "$t/sel-js" && grep -q '^PASS node ' "$t/sel-js" || fail 'js output'
git -C "$repo" checkout -q -- test/sample.test.js

# 5. Changed Markdown under docs/ selects no suite (and no static-full) unless named in the map.
printf 'more docs\n' >>"$repo/docs/README.md"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-md" || fail 'md run'
grep -q '^SELECT 0/6 suites ' "$t/sel-md" && grep -q '^ALL PASS 0 suites (no affected suites)$' "$t/sel-md" && ! grep -q 'static-full' "$t/sel-md" || fail 'md output'
git -C "$repo" checkout -q -- docs/README.md

# 5b. Named doc in map selects its suite without adding static-full.
printf 'more tested doc\n' >>"$repo/docs/tested.md"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-doc-mapped" || fail 'mapped doc run'
grep -q '^SELECT 1/6 suites .*: gamma$' "$t/sel-doc-mapped" && grep -q '^PASS gamma ' "$t/sel-doc-mapped" && ! grep -q 'static-full' "$t/sel-doc-mapped" || fail 'mapped doc output'
git -C "$repo" checkout -q -- docs/tested.md

# 6. Unmapped path triggers SELECT all (unmapped: <path>).
printf 'target:\n' >>"$repo/Makefile"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-unmapped" || fail 'unmapped run'
grep -q '^SELECT all (unmapped: Makefile)$' "$t/sel-unmapped" && grep -q '^ALL PASS 6 suites ' "$t/sel-unmapped" || fail 'unmapped output'
git -C "$repo" checkout -q -- Makefile

# 6b. Non-suite script under test/ does not match @self and triggers unmapped.
printf '#!/usr/bin/env bash\n' >"$repo/test/helper.sh"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-test-helper" || fail 'unmapped test helper run'
grep -q '^SELECT all (unmapped: test/helper.sh)$' "$t/sel-test-helper" || fail 'unmapped test helper output'
rm -f "$repo/test/helper.sh"

# 7. test/all.sh changed -> SELECT all.
printf '# comment\n' >>"$repo/test/all.sh"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-allsh" || fail 'all.sh changed run'
grep -q '^SELECT all (test/all.sh changed)$' "$t/sel-allsh" && grep -q '^ALL PASS 6 suites ' "$t/sel-allsh" || fail 'all.sh changed output'
git -C "$repo" checkout -q -- test/all.sh

# 8. test/fake_agent.sh and test/fixtures/ changed -> SELECT all.
printf '# comment\n' >>"$repo/test/fake_agent.sh"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-fake" || fail 'fake_agent changed run'
grep -q '^SELECT all (test/fake_agent.sh changed)$' "$t/sel-fake" || fail 'fake_agent changed output'
git -C "$repo" checkout -q -- test/fake_agent.sh

printf 'more\n' >>"$repo/test/fixtures/sample.txt"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-fix" || fail 'fixtures changed run'
grep -q '^SELECT all (test/fixtures/ changed)$' "$t/sel-fix" || fail 'fixtures changed output'
git -C "$repo" checkout -q -- test/fixtures/sample.txt

# 9. Invalid AGENT_TASK_BASE -> SELECT all.
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="not-a-valid-commit" bash "$repo/test/all.sh" >"$t/sel-badbase" || fail 'invalid base run'
grep -q '^SELECT all (invalid AGENT_TASK_BASE)$' "$t/sel-badbase" && grep -q '^ALL PASS 6 suites ' "$t/sel-badbase" || fail 'invalid base output'

# 10. Empty AGENT_TEST_SUITES still fails even with AGENT_TASK_BASE set.
status=0
AGENT_TEST_SUITES="" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-empty" || status=$?
[ "$status" = 1 ] && grep -q 'FAIL suites exit 1 (log: empty suite list)' "$t/sel-empty" || fail 'empty suites with base'

# 11. Map guard passes on clean isolated repo, fails listing paths for unmapped bin/lib/share/test, and fails on unknown suites.
AGENT_TEST_SUITES="$sel_suites" AGENT_TEST_CHECK_MAP=1 bash "$repo/test/all.sh" || fail 'clean repo map guard'

printf '#!/usr/bin/env bash\n' >"$repo/bin/unmapped-bin"
printf '# lib\n' >"$repo/lib/unmapped-lib.py"
printf 'x = 1\n' >"$repo/share/unmapped.toml"
printf '#!/usr/bin/env bash\n' >"$repo/test/unmapped-helper.sh"
git -C "$repo" add bin/unmapped-bin lib/unmapped-lib.py share/unmapped.toml test/unmapped-helper.sh
status=0
AGENT_TEST_SUITES="$sel_suites" AGENT_TEST_CHECK_MAP=1 bash "$repo/test/all.sh" 2>"$t/guard-unmapped" || status=$?
[ "$status" = 1 ] \
    && grep -q 'bin/unmapped-bin' "$t/guard-unmapped" \
    && grep -q 'lib/unmapped-lib.py' "$t/guard-unmapped" \
    && grep -q 'share/unmapped.toml' "$t/guard-unmapped" \
    && grep -q 'test/unmapped-helper.sh' "$t/guard-unmapped" \
    || fail 'map guard unmapped paths'
git -C "$repo" rm -qf bin/unmapped-bin lib/unmapped-lib.py share/unmapped.toml test/unmapped-helper.sh

printf 'bin/agent-task nonexistent-suite\n' >>"$repo/test/suite-map.txt"
status=0
AGENT_TEST_SUITES="$sel_suites" AGENT_TEST_CHECK_MAP=1 bash "$repo/test/all.sh" 2>"$t/guard-badsuite" || status=$?
[ "$status" = 1 ] && grep -q 'nonexistent-suite' "$t/guard-badsuite" || fail 'map guard unknown suite'
git -C "$repo" checkout -q -- test/suite-map.txt

echo 'PASS all-selftest'
