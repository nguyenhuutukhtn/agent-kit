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

exit $FAIL
