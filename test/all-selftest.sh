#!/usr/bin/env bash
set -eu
export AGENT_KIT_JAIL=off
unset AGENT_TASK_BASE AGENT_TEST_ALL AGENT_TEST_DRY AGENT_TEST_JOBS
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
grep -q '^ALL PASS 2 suites ' "$t/pass" && ! grep -q '^SELECT ' "$t/pass" || fail 'pass verdict'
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

# Default AGENT_TEST_JOBS must be 2.
mkdir -p "$t/active" "$t/obs"
def_suites="j1${tab}touch '$t/active/1'; sleep 0.3; printf '%s\n' \"\$(ls '$t/active' | wc -l)\" >'$t/obs/1'; sleep 0.3; rm -f '$t/active/1'
j2${tab}touch '$t/active/2'; sleep 0.3; printf '%s\n' \"\$(ls '$t/active' | wc -l)\" >'$t/obs/2'; sleep 0.3; rm -f '$t/active/2'
j3${tab}touch '$t/active/3'; sleep 0.3; printf '%s\n' \"\$(ls '$t/active' | wc -l)\" >'$t/obs/3'; sleep 0.3; rm -f '$t/active/3'
j4${tab}touch '$t/active/4'; sleep 0.3; printf '%s\n' \"\$(ls '$t/active' | wc -l)\" >'$t/obs/4'; sleep 0.3; rm -f '$t/active/4'"
AGENT_TEST_SUITES="$def_suites" bash test/all.sh >"$t/defjobs" || fail 'default jobs run'
max_active=$(python3 -c 'import glob, sys; vals = [int(open(p).read().strip()) for p in glob.glob(sys.argv[1] + "/*")]; print(max(vals) if vals else 0)' "$t/obs")
[ "$max_active" = 2 ] || fail "default jobs expected max concurrency 2, got $max_active"
! grep -q '^SELECT ' "$t/defjobs" || fail 'unexpected SELECT without AGENT_TASK_BASE'

# Changed-path selection in an isolated git repository.
repo="$t/selrepo"
mkdir -p "$repo/test/fixtures" "$repo/lib" "$repo/bin" "$repo/docs"
cp test/all.sh "$repo/test/all.sh"
cp lib/config.py "$repo/lib/config.py"
cat >"$repo/.agent-kit.toml" <<'TOML'
[repo]
check_ignore_paths = ["docs/STATUS.md", "docs/tasks/*"]
TOML
printf 'status\n' >"$repo/docs/STATUS.md"
printf 'readme\n' >"$repo/docs/README.md"
printf '# helper\n' >"$repo/lib/helperlib.py"
printf '# python module\n' >"$repo/lib/pymod.py"
printf '# task helper\n' >"$repo/lib/task-sample.sh"
printf '#!/usr/bin/env bash\n# calls helperlib.py\n' >"$repo/bin/my-tool"
printf '#!/usr/bin/env bash\n# invokes my-tool\n' >"$repo/bin/outer-tool"
printf '#!/usr/bin/env python3\nfrom pymod import fn\n' >"$repo/bin/py-tool"
printf '#!/usr/bin/env bash\n# bare pymod comment and ahelperlib.py must not match\n' >"$repo/bin/decoy-tool"
cat >"$repo/test/alpha.sh" <<'SH'
#!/usr/bin/env bash
touch "$TMPDIR/alpha-marker"
echo alpha-ran
SH
cat >"$repo/test/beta.sh" <<'SH'
#!/usr/bin/env bash
# tests my-tool
echo beta-ran
SH
cat >"$repo/test/gamma.sh" <<'SH'
#!/usr/bin/env bash
# tests outer-tool and decoy-tool
echo gamma-ran
SH
cat >"$repo/test/delta.sh" <<'SH'
#!/usr/bin/env bash
# tests py-tool and agent-task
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
node${tab}echo node-ran test/*.test.js"

# 1. Only ignored path changed -> 0 suites.
printf 'updated\n' >>"$repo/docs/STATUS.md"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-ignored" || fail 'ignored path run'
grep -q '^SELECT 0/5 suites ' "$t/sel-ignored" && grep -q '^ALL PASS 0 suites (no affected suites)$' "$t/sel-ignored" || fail 'ignored path output'
git -C "$repo" checkout -q -- docs/STATUS.md

# 2. Only one suite file changed -> exactly that suite.
printf '# tweak\n' >>"$repo/test/alpha.sh"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-one" || fail 'single suite run'
grep -q '^SELECT 1/5 suites .*: alpha$' "$t/sel-one" && grep -q '^PASS alpha ' "$t/sel-one" && ! grep -q '^PASS beta ' "$t/sel-one" && grep -q '^ALL PASS 1 suites ' "$t/sel-one" || fail 'single suite output'

# 2b. Dry run prints SELECT and exits 0 without executing suites.
AGENT_TEST_SUITES="alpha${tab}touch '$t/dry-ran'; bash test/alpha.sh
beta${tab}bash test/beta.sh" AGENT_TASK_BASE="$base_sha" AGENT_TEST_DRY=1 bash "$repo/test/all.sh" >"$t/sel-dry" || fail 'dry run'
grep -q '^SELECT 1/2 suites .*: alpha$' "$t/sel-dry" && ! grep -q '^PASS ' "$t/sel-dry" && [ ! -e "$t/dry-ran" ] || fail 'dry run output'

# 2c. AGENT_TEST_ALL=1 forces full list even when only one suite changed.
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" AGENT_TEST_ALL=1 bash "$repo/test/all.sh" >"$t/sel-force-all" || fail 'AGENT_TEST_ALL run'
grep -q '^SELECT all (AGENT_TEST_ALL=1)$' "$t/sel-force-all" && grep -q '^ALL PASS 5 suites ' "$t/sel-force-all" || fail 'AGENT_TEST_ALL output'
git -C "$repo" checkout -q -- test/alpha.sh

# 3. One-hop rule: lib/helperlib.py -> bin/my-tool -> beta; second hop (bin/outer-tool -> gamma) and ahelperlib.py decoy do NOT match.
printf '# change\n' >>"$repo/lib/helperlib.py"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-onehop" || fail 'one-hop run'
grep -q '^SELECT 1/5 suites .*: beta$' "$t/sel-onehop" && grep -q '^PASS beta ' "$t/sel-onehop" && ! grep -q '^PASS gamma ' "$t/sel-onehop" && ! grep -q '^PASS alpha ' "$t/sel-onehop" || fail 'one-hop output'
git -C "$repo" checkout -q -- lib/helperlib.py

# 3b. Python import/from rule matches stem on import lines, not bare stem comments.
printf '# change\n' >>"$repo/lib/pymod.py"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-pyimp" || fail 'py import run'
grep -q '^SELECT 1/5 suites .*: delta$' "$t/sel-pyimp" && grep -q '^PASS delta ' "$t/sel-pyimp" && ! grep -q '^PASS gamma ' "$t/sel-pyimp" || fail 'py import output'
git -C "$repo" checkout -q -- lib/pymod.py

# 3c. lib/task-*.sh adds bin/agent-task to match set.
printf '# change\n' >>"$repo/lib/task-sample.sh"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-tasklib" || fail 'task lib run'
grep -q '^SELECT 1/5 suites .*: delta$' "$t/sel-tasklib" && grep -q '^PASS delta ' "$t/sel-tasklib" || fail 'task lib output'
git -C "$repo" checkout -q -- lib/task-sample.sh

# 4. Changed *.js selects node suite.
printf 'export const x = 1;\n' >"$repo/app.js"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-js" || fail 'js run'
grep -q '^SELECT 1/5 suites .*: node$' "$t/sel-js" && grep -q '^PASS node ' "$t/sel-js" || fail 'js output'
rm -f "$repo/app.js"

# 5. Changed .md that selects no suite contributes nothing.
printf 'more docs\n' >>"$repo/docs/README.md"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-md" || fail 'md run'
grep -q '^SELECT 0/5 suites ' "$t/sel-md" && grep -q '^ALL PASS 0 suites (no affected suites)$' "$t/sel-md" || fail 'md output'
git -C "$repo" checkout -q -- docs/README.md

# 6. Unmapped non-.md file triggers SELECT all.
printf 'target:\n' >>"$repo/Makefile"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-unmapped" || fail 'unmapped run'
grep -q '^SELECT all (unmapped file: Makefile)$' "$t/sel-unmapped" && grep -q '^ALL PASS 5 suites ' "$t/sel-unmapped" || fail 'unmapped output'
git -C "$repo" checkout -q -- Makefile

# 7. test/all.sh changed -> SELECT all.
printf '# comment\n' >>"$repo/test/all.sh"
AGENT_TEST_SUITES="$sel_suites" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-allsh" || fail 'all.sh changed run'
grep -q '^SELECT all (test/all.sh changed)$' "$t/sel-allsh" && grep -q '^ALL PASS 5 suites ' "$t/sel-allsh" || fail 'all.sh changed output'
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
grep -q '^SELECT all (invalid AGENT_TASK_BASE)$' "$t/sel-badbase" && grep -q '^ALL PASS 5 suites ' "$t/sel-badbase" || fail 'invalid base output'

# 10. Empty AGENT_TEST_SUITES still fails even with AGENT_TASK_BASE set.
status=0
AGENT_TEST_SUITES="" AGENT_TASK_BASE="$base_sha" bash "$repo/test/all.sh" >"$t/sel-empty" || status=$?
[ "$status" = 1 ] && grep -q 'FAIL suites exit 1 (log: empty suite list)' "$t/sel-empty" || fail 'empty suites with base'

echo 'PASS all-selftest'
