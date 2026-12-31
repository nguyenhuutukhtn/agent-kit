#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Acceptance tests for agent-task check: known reds, fix-round scope (Parent:), typecheck reuse.
export AGENT_NOTIFY=0
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"; T="$(cd "$T" && pwd -P)"
trap '[[ -n ${KEEP:-} ]] || rm -rf "$T"' EXIT
export AGENT_RUNS_DIR="$T/runs"
FAIL=0
result() { local label=$1; shift; if "$@"; then echo "ok   $label"; else echo "FAIL $label"; FAIL=1; fi; }

setup() { # $1 name $2 check cmd $3 extra [repo] toml
    local name=$1 bare="$T/$1.git"
    REPO="$T/$name"
    git init -q --bare "$bare"; git init -q -b main "$REPO"
    git -C "$REPO" config user.email t@example.com; git -C "$REPO" config user.name Test
    mkdir -p "$REPO/docs/tasks"; printf 'initial\n' >"$REPO/file.txt"; printf 'status\n' >"$REPO/docs/STATUS.md"
    printf 'build/\n' >"$REPO/.gitignore"
    cat >"$REPO/.agent-kit.toml" <<TOML
[repo]
forge = "github"
base_branch = "main"
check = "$2"
${3:-}

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "none"
TOML
    git -C "$REPO" add -A; git -C "$REPO" commit -qm initial
    git -C "$REPO" remote add origin "$bare"; git -C "$REPO" push -q -u origin main
    printf '# R1 — Scope test\n\n## Goal\nG\n\n## Acceptance\nA\n' >"$REPO/docs/tasks/R1.md"
    (cd "$REPO" && agent-task start R1 >/dev/null 2>&1)
    printf 'work\n' >>"$REPO/file.txt"; git -C "$REPO" commit -qam work
}

printf 'echo "STEP typecheck ok"\necho "STEP test FAIL"\necho "FAIL src/a.test.ts > case"\necho "FAIL src/b.test.ts > case"\nexit 1\n' >"$T/red.sh"
printf 'echo "STEP typecheck ok"\necho "STEP test FAIL"\necho "FAIL src/a.test.ts > case"\nexit 1\n' >"$T/one.sh"
RED="bash $T/red.sh"; ONE="bash $T/one.sh"

# 1. A failing test file on the known-reds list passes and is named.
setup kr "$ONE"
printf '# Known reds\n- `src/a.test.ts` red on main\n' >"$REPO/docs/known-reds.md"
(cd "$REPO" && agent-task check R1 >"$T/kr.out" 2>&1); rc=$?
result "known red only -> PASS with KNOWN-RED" test "$rc|$(grep -c '^KNOWN-RED src/a.test.ts$' "$T/kr.out")|$(grep -c '^CHECK PASS' "$T/kr.out")" = "0|1|1"

# 2. Known red plus an unknown red fails and names the unknown one.
setup kr2 "$RED"
printf -- '- src/a.test.ts\n' >"$REPO/docs/known-reds.md"
(cd "$REPO" && agent-task check R1 >"$T/kr2.out" 2>&1); rc=$?
result "known + unknown red -> FAIL naming the unknown" test "$rc|$(grep -c '^UNKNOWN-RED src/b.test.ts$' "$T/kr2.out")|$(grep -c '^CHECK FAIL' "$T/kr2.out")" = "1|1|1"

# 3. No list: unchanged failure.
setup kr3 "$ONE"
(cd "$REPO" && agent-task check R1 >"$T/kr3.out" 2>&1); rc=$?
result "no known-reds list -> unchanged FAIL" test "$rc|$(grep -c 'KNOWN-RED' "$T/kr3.out")|$(grep -c '^CHECK FAIL' "$T/kr3.out")" = "1|0|1"

# 4. Parent sub-task scopes the changed base; --full (pre-PR) keeps origin/main.
setup sc "echo \$AGENT_TASK_BASE >> $T/base.txt"
parent_head=$(git -C "$REPO" rev-parse HEAD); main_sha=$(git -C "$REPO" rev-parse origin/main)
git -C "$REPO" checkout -q -b task/R2
printf '# R2 — Fix\nParent: R1\n\n## Goal\nG\n\n## Acceptance\nA\n' >"$REPO/docs/tasks/R2.md"
git -C "$REPO" add docs/tasks/R2.md; git -C "$REPO" commit -qm brief
printf 'fix\n' >>"$REPO/file.txt"; git -C "$REPO" commit -qam fix
(cd "$REPO" && agent-task check R2 >/dev/null 2>&1); [[ -s $T/base.txt ]] || echo "no base recorded"
got_scoped=$(tail -n1 "$T/base.txt" 2>/dev/null); rm -f "$T/base.txt"
(cd "$REPO" && agent-task check R2 --full --force >/dev/null 2>&1)
got_full=$(tail -n1 "$T/base.txt" 2>/dev/null)
result "Parent sub-task -> changed base is the parent branch HEAD" test "$got_scoped" = "$parent_head"
result "pre-PR check --full -> origin/main base" test "$got_full" = "$main_sha"

# 5. Typecheck reuse on the same tree; rerun after a tree change or a different command.
setup tc 'true' 'typecheck = "echo TC"'
(cd "$REPO" && python3 "$HERE/lib/pipeline.py" verify-record "$REPO" "echo TC")
(cd "$REPO" && agent-task check R1 --force >"$T/tc1.out" 2>&1)
printf 'more\n' >>"$REPO/file.txt"; git -C "$REPO" commit -qam more
(cd "$REPO" && agent-task check R1 --force >"$T/tc2.out" 2>&1)
(cd "$REPO" && python3 "$HERE/lib/pipeline.py" verify-record "$REPO" "echo OTHER")
(cd "$REPO" && agent-task check R1 --force >"$T/tc3.out" 2>&1)
result "typecheck reused on the same tree, rerun after a change or other command" test "$(grep -c 'typecheck ok (reused)' "$T/tc1.out")|$(grep -c 'typecheck ok (reused)' "$T/tc2.out")|$(grep -c 'typecheck ok (reused)' "$T/tc3.out")" = "1|0|0"

# 6. Known red plus another failing step / killed run / no step markers must still fail.
printf 'echo "STEP typecheck FAIL"\necho "STEP test FAIL"\necho "FAIL src/a.test.ts > case"\nexit 1\n' >"$T/tsred.sh"
printf 'echo "STEP typecheck ok"\necho "STEP test FAIL"\necho "FAIL src/a.test.ts > case"\nexit 124\n' >"$T/killed.sh"
printf 'echo "FAIL src/a.test.ts > case"\nexit 1\n' >"$T/nostep.sh"
printf 'echo "STEP typecheck ok"\necho "STEP test FAIL"\nexit 1\n' >"$T/nofail.sh"
for k in tsred killed nostep nofail; do
    setup "kr_$k" "bash $T/$k.sh"
    printf -- '- src/a.test.ts\n' >"$REPO/docs/known-reds.md"
    (cd "$REPO" && agent-task check R1 >"$T/kr_$k.out" 2>&1); rc=$?
    result "known red + $k -> FAIL" test "$((rc != 0))|$(grep -c "^CHECK PASS" "$T/kr_$k.out")|$(grep -c "^CHECK FAIL" "$T/kr_$k.out")" = "1|0|1"
done

# 7. agent-task pr for a Parent: sub-task refuses without a passing full check on this tree.
setup pr "true"
git -C "$REPO" checkout -q -b task/R3
printf '# R3 — Fix\nParent: R1\n\n## Goal\nG\n\n## Acceptance\nA\n' >"$REPO/docs/tasks/R3.md"
git -C "$REPO" add docs/tasks/R3.md; git -C "$REPO" commit -qm brief
printf 'fix\n' >>"$REPO/file.txt"; git -C "$REPO" commit -qam fix
(cd "$REPO" && agent-task pr R3 >"$T/pr1.out" 2>&1); rc1=$?
(cd "$REPO" && agent-task check R3 --full >/dev/null 2>&1)
(cd "$REPO" && agent-task pr R3 >"$T/pr2.out" 2>&1)
result "Parent pr refuses without full check, names --full" test "$rc1|$(grep -c 'agent-task check R3 --full' "$T/pr1.out")|$(grep -c 'no passing full check' "$T/pr2.out")" = "1|1|0"

# 8. `Parent: none` is no parent: check is unscoped and pr does not demand --full.
setup pn "echo \$AGENT_TASK_BASE >> $T/pnbase.txt"
main_sha=$(git -C "$REPO" rev-parse origin/main)
git -C "$REPO" checkout -q -b task/R4
printf '# R4 — Plain\nParent: none\n\n## Goal\nG\n\n## Acceptance\nA\n' >"$REPO/docs/tasks/R4.md"
git -C "$REPO" add docs/tasks/R4.md; git -C "$REPO" commit -qm brief
printf 'x\n' >>"$REPO/file.txt"; git -C "$REPO" commit -qam x
(cd "$REPO" && agent-task check R4 >/dev/null 2>&1)
(cd "$REPO" && agent-task pr R4 >"$T/pn.out" 2>&1)
result "Parent: none -> origin/main base, pr not refused" test "$(tail -n1 "$T/pnbase.txt")|$(grep -c 'no passing full check' "$T/pn.out")" = "$main_sha|0"

# 9. No code change: docs-only, assets-only, mixed, untracked code, missing merge-base, --force/--full.
setup_clean() { # $1 name $2 check cmd [$3 extra repo toml]
    setup "$1" "$2" "${3:-}"
    repo_dir=$REPO
    repo_git reset --hard -q HEAD~1
}
# Run agent-task inside the fixture repo.
run_task() { (cd "$repo_dir" && agent-task "$@"); }
# Run git inside the fixture repo.
repo_git() { git -C "$repo_dir" "$@"; }
# Write one line to a repo-relative fixture file, creating parent directories.
repo_write() { mkdir -p "$(dirname "$repo_dir/$1")"; printf '%s\n' "$2" >"$repo_dir/$1"; }
# Stage and commit the given repo-relative paths.
repo_commit() { local message=$1; shift; repo_git add "$@"; repo_git commit -qm "$message"; }
# Counts runs written by the fixture check command, zero when the file is missing.
count_runs() { [[ -e $1 ]] && wc -l <"$1" | tr -d ' ' || echo 0; }
# Counts files in the repo's check pass record directory, zero when missing.
record_count() {
    local dir
    dir="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir)/agent-kit-check"
    [[ -d $dir ]] && ls "$dir" | wc -l | tr -d ' ' || echo 0
}
# Counts skip reason lines in a check output file.
skip_hits() { grep -c '^check skipped: no code change' "$1"; }
# Prints skip lines, check runs, and optional record count joined by pipes.
skip_counts() { # $1 output file $2 runs counter [$3 record repo]
    local matched runs records
    matched=$(skip_hits "$1")
    runs=$(count_runs "$2")
    if [[ -z ${3:-} ]]; then printf '%s|%s' "$matched" "$runs"; return; fi
    records=$(record_count "$3")
    printf '%s|%s|%s' "$matched" "$runs" "$records"
}
# Run one check in the fixture and assert status, skip lines, runs and optional record count.
run_skip_case() { # $1 label $2 output file $3 runs counter $4 expected [$5 record repo]
    local label=$1 out=$2 counter=$3 expected=$4 record=${5:-} status counters
    run_task check R1 >"$out" 2>&1
    status=$?
    counters=$(skip_counts "$out" "$counter" "$record")
    result "$label" test "$status|$counters" = "$expected"
}

setup_clean skipdocs "echo run >> $T/skip-docs.count; echo CHECK-OK"
repo_write docs/guide.md guide
repo_commit docs docs/guide.md
run_skip_case "docs-only diff skips repo.check with one reason line and no record" "$T/skipdocs.out" "$T/skip-docs.count" "0|1|0|0" "$repo_dir"

setup_clean skipassets "echo run >> $T/skip-assets.count; echo CHECK-OK"
repo_write docs/assets/logo.png png
repo_write docs/assets/demo.mp4 mp4
repo_commit assets docs/assets
run_skip_case "assets-only diff skips repo.check" "$T/skipassets.out" "$T/skip-assets.count" "0|1|0"

setup_clean skipmixed "echo run >> $T/skip-mixed.count; echo CHECK-OK"
repo_write docs/guide.md guide
repo_write src/app.py 'print(1)'
repo_commit mixed docs/guide.md src/app.py
run_task check R1 >"$T/skipmixed.out" 2>&1; status=$?
counters=$(skip_counts "$T/skipmixed.out" "$T/skip-mixed.count")
passes=$(grep -c '^CHECK PASS' "$T/skipmixed.out")
result "mixed docs+code diff runs repo.check" test "$status|$counters|$passes" = "0|0|1|1"

setup_clean skipuntracked "echo run >> $T/skip-untracked.count; echo CHECK-OK"
repo_write docs/guide.md guide
repo_commit docs docs/guide.md
repo_write new.py 'print(2)'
run_skip_case "untracked code file runs repo.check" "$T/skipuntracked.out" "$T/skip-untracked.count" "0|0|1"

setup_clean skipbase "echo run >> $T/skip-base.count; echo CHECK-OK"
repo_write docs/guide.md guide
repo_commit docs docs/guide.md
repo_git update-ref -d refs/remotes/origin/main
run_skip_case "missing merge-base runs repo.check" "$T/skipbase.out" "$T/skip-base.count" "0|0|1"

setup_clean skipforce "echo run >> $T/skip-force.count; echo CHECK-OK"
repo_write docs/guide.md guide
repo_commit docs docs/guide.md
run_task check R1 --full >"$T/skipforce1.out" 2>&1; rc1=$?
run_task check R1 --force >"$T/skipforce2.out" 2>&1; rc2=$?
skip1=$(skip_hits "$T/skipforce1.out")
skip2=$(skip_hits "$T/skipforce2.out")
runs=$(count_runs "$T/skip-force.count")
result "docs-only --force and --full still run repo.check" test "$rc1|$rc2|$skip1$skip2|$runs" = "0|0|00|2"

setup_clean skipmdinput "echo run >> $T/skip-mdinput.count; echo CHECK-OK"
repo_git checkout -q main
repo_write test/read.sh 'cat docs/input.md'
repo_commit test-reader test/read.sh
repo_git push -q origin main
repo_git checkout -q task/R1
repo_git rebase -q main
repo_write docs/input.md fixture
repo_commit input docs/input.md
run_skip_case "Markdown read by the repo tests counts as code" "$T/skipmdinput.out" "$T/skip-mdinput.count" "0|0|1"

setup_clean skipignored "echo run >> $T/skip-ignored.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md", "docs/tasks/*"]'
repo_write docs/STATUS.md updated
repo_commit status docs/STATUS.md
run_skip_case "ignored-path-only diff skips repo.check" "$T/skipignored.out" "$T/skip-ignored.count" "0|1|0"

setup_clean skipparent "echo run >> $T/skip-parent.count; echo CHECK-OK"
repo_write file.txt parent-code
repo_commit parent-code file.txt
repo_git checkout -q -b task/R2
repo_write docs/tasks/R2.md $'# R2 — Fix\nParent: R1\n\n## Goal\nG\n\n## Acceptance\nA'
repo_write docs/guide.md guide
repo_commit docs-only docs/tasks/R2.md docs/guide.md
run_task check R2 >"$T/skipparent.out" 2>&1; status=$?
counters=$(skip_counts "$T/skipparent.out" "$T/skip-parent.count")
result "Parent sub-task with code parent and docs-only round runs repo.check" test "$status|$counters" = "0|0|1"

exit $FAIL
