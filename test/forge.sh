#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Offline acceptance tests for configuration, task/PR lifecycle, review posting and brief lookup.
export AGENT_NOTIFY=0  # tests never fire real desktop notifications or sounds
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "$T"' EXIT
export AGENT_RUNS_DIR="$T/runs"
real_user_turn_temp_leaks() { python3 - "$HOME/.agent-runs/user-turn.json" "$T" <<'PY'
import json, os, sys
try:
    items = json.load(open(sys.argv[1]))
except Exception: items = []
root = os.path.realpath(sys.argv[2])
print(sum(1 for x in items if isinstance(x, dict) and isinstance(x.get("cwd"), str) and (os.path.realpath(x["cwd"]) == root or os.path.realpath(x["cwd"]).startswith(root + os.sep))))
PY
}
FAIL=0

result() {
    local label=$1
    shift
    if "$@"; then echo "ok   $label"; else echo "FAIL $label"; FAIL=1; fi
}

# Succeed only when the command exits non-zero before the wall-clock cap.
bounded_nonzero() {
    python3 - "$@" <<'PY'
import subprocess, sys
try:
    r = subprocess.run(sys.argv[2:], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=float(sys.argv[1]))
except subprocess.TimeoutExpired:
    sys.exit(1)
sys.exit(0 if r.returncode != 0 else 1)
PY
}

# Build the default main-branch template repo once so every new_repo call copies it.
init_main_template() {
    local template_root=$1
    git init -q --bare "$template_root.git" && git init -q -b main "$template_root"
    git -C "$template_root" config user.email test@example.com && git -C "$template_root" config user.name Test
    printf 'initial\n' >"$template_root/file.txt" && printf 'build/\n' >"$template_root/.gitignore"
    git -C "$template_root" add file.txt .gitignore && git -C "$template_root" commit -qm initial
    git -C "$template_root" remote add origin "$template_root.git" && git -C "$template_root" push -q -u origin main
}

TEMPLATE_MAIN="$T/_template_main"
init_main_template "$TEMPLATE_MAIN"

# Create a fresh fixture repo by copying the pre-built template; rename branch when base != main.
new_repo() {
    local name=$1 base=${2:-main} repo bare
    repo="$T/$name"
    bare="$T/$name.git"
    mkdir -p "$(dirname "$repo")"
    cp -a "$TEMPLATE_MAIN.git" "$bare"
    cp -a "$TEMPLATE_MAIN" "$repo"
    git -C "$repo" remote set-url origin "$bare"
    if [[ $base != main ]]; then
        git -C "$repo" branch -m main "$base"
        git -C "$repo" push -q -u origin "$base"
        git -C "$bare" symbolic-ref HEAD "refs/heads/$base"
        git -C "$repo" push -q origin --delete main
    fi
    printf '%s\n' "$repo"
}

FAKEBIN="$T/fakebin"; mkdir -p "$FAKEBIN"
export GH_LOG="$T/gh.log" GH_BODY_LOG="$T/gh-body.log" GH_INPUT_LOG="$T/gh-input.log"
touch "$GH_LOG" "$GH_BODY_LOG" "$GH_INPUT_LOG"
export PATH="$FAKEBIN:$PATH"
cat >"$FAKEBIN/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    if [[ ${args[i]} == --body-file ]]; then
        cat "${args[i+1]}" >>"$GH_BODY_LOG"
    fi
done
if [[ $1 == pr && $2 == view ]]; then
    if [[ "$*" == *"headRefOid"* ]]; then
        [[ -n ${GH_STATE:-} ]] || exit 1
        echo "${GH_STATE} ${GH_HEAD:-}"
    elif [[ "$*" == *"state"* ]]; then
        [[ -n ${GH_STATE:-} ]] || exit 1
        echo "$GH_STATE"
    elif [[ "$*" == *"url"* ]]; then
        [[ -n ${GH_URL:-} ]] || exit 1
        echo "$GH_URL"
    elif [[ "$*" == *"--json body"* ]]; then
        if [[ -n ${GH_BODY_ERR:-} ]]; then echo "$GH_BODY_ERR" >&2; exit 1; fi
        [[ -n ${GH_BODY+x} ]] || { echo "no pull requests found for branch" >&2; exit 1; }
        python3 -c 'import json,os; print(json.dumps({"body": os.environ["GH_BODY"]}))'
    fi
elif [[ $1 == pr && $2 == create ]]; then
    echo "https://example.test/pr/1"
elif [[ $1 == pr && $2 == edit ]]; then
    :
elif [[ $1 == pr && $2 == comment ]]; then
    echo "https://example.test/comment/1"
elif [[ $1 == repo && $2 == view ]]; then
    echo "owner/repo"
elif [[ $1 == api ]]; then
    cat >>"$GH_INPUT_LOG"
    echo '{"html_url":"https://example.test/review/1"}'
fi
GH
chmod +x "$FAKEBIN/gh"

# Check fixtures: independent repos keep counters outside each working tree.
check_fixture() {
    local name=$1 command=$2 attribution_setting=${3:-none}
    CHECK_REPO=$(new_repo "$name")
    CHECK_PM="$T/$name-pm"; mkdir -p "$CHECK_PM/tasks"
    printf '# C1 — Check\n\n## Goal\nG\n' >"$CHECK_PM/tasks/C1.md"
    printf '[repo]\ncheck = "%s"\n\n[pm]\npm_dir = "%s"\nattribution = "%s"\n\n[pr]\nbody = "full"\n' "$command" "$CHECK_PM" "$attribution_setting" >"$CHECK_REPO/.agent-kit.toml"
    git -C "$CHECK_REPO" add .agent-kit.toml; git -C "$CHECK_REPO" commit -qm config; git -C "$CHECK_REPO" push -q
    git -C "$CHECK_REPO" switch -qc task/C1
    printf 'code change\n' >"$CHECK_REPO/code.txt"; git -C "$CHECK_REPO" add code.txt; git -C "$CHECK_REPO" commit -qm code
}

# Create absolute or relative symlinks for install layout checks.
make_links() {
    local home=$1 mode=$2
    mkdir -p "$home/.local/bin"
    local f rel
    for f in agent-kit agent-task agent-review agent-run; do
        if [[ $mode == absolute ]]; then
            ln -s "$HERE/bin/$f" "$home/.local/bin/$f"
        else
            rel=$(python3 - "$HERE/bin/$f" "$home/.local/bin" <<'PY'
import os, sys
print(os.path.relpath(sys.argv[1], sys.argv[2]))
PY
)
            ln -s "$rel" "$home/.local/bin/$f"
        fi
    done
}

# Launch one isolated forge test group in a background subshell.
run_forge_group() {
    local slot="$T/group-$1" callback=$2
    mkdir -p "$slot/runs" && : >"$slot/gh.log" && : >"$slot/gh-body.log" && : >"$slot/gh-input.log"
    ( T="$slot" AGENT_RUNS_DIR="$slot/runs" GH_LOG="$slot/gh.log" GH_BODY_LOG="$slot/gh-body.log" GH_INPUT_LOG="$slot/gh-input.log" FAIL=0; export AGENT_RUNS_DIR GH_LOG GH_BODY_LOG GH_INPUT_LOG; "$callback"; exit "$FAIL" ) >"$slot.out" 2>&1 &
    GROUP_PIDS+=("$!"); GROUP_NAMES+=("$1")
}

# Group 1: standard worktree start, check, done, read-only cache, dirty and unmerged refusals.
group_worktree_core() {
# Worktree start while main is on another task with a tracked edit.
RWT=$(new_repo wt-start)
mkdir -p "$RWT/docs/tasks"
printf '[pm]\nmax_workers = 2\n\n[repo]\ncheck = "echo fixture-check"\n' >"$RWT/.agent-kit.toml"
printf '# W1 — Worktree\n\n## Goal\nG\n' >"$RWT/docs/tasks/W1.md"
git -C "$RWT" add .agent-kit.toml; git -C "$RWT" commit -qm fixture; git -C "$RWT" push -q
printf '# W2 — Other\n\n## Goal\nG\n' >"$RWT/docs/tasks/W2.md"; git -C "$RWT" add docs/tasks/W2.md; git -C "$RWT" commit -qm second; git -C "$RWT" push -q
git -C "$RWT" switch -qc task/OTHER
printf 'busy main\n' >>"$RWT/file.txt"
(cd "$RWT" && agent-task start W1 --worktree >"$T/wt-start.out" 2>"$T/wt-start.err"); wt_start_status=$?
WT_PATH="$(dirname "$RWT")/$(basename "$RWT")-W1"
wt_start_ok() { [[ $wt_start_status == 0 && $(tail -n 1 "$T/wt-start.out") == "worktree: $WT_PATH" && $(git -C "$RWT" branch --show-current) == task/OTHER && $(git -C "$RWT" rev-parse HEAD) == $(git -C "$RWT" rev-parse task/OTHER) && -n $(git -C "$RWT" status --porcelain) && $(git -C "$WT_PATH" branch --show-current) == task/W1 && $(git -C "$WT_PATH" log -1 --format=%s | grep -F "W1: brief") ]]; }
result "start worktree creates sibling" wt_start_ok
printf 'worktree code\n' >"$WT_PATH/code.txt"; git -C "$WT_PATH" add code.txt; git -C "$WT_PATH" commit -qm code
(cd "$WT_PATH" && agent-task check W1 >"$T/wt-check.out" 2>"$T/wt-check.err"); wt_check_status=$?
result "check runs inside worktree" test "$wt_check_status:$(grep -c '^CHECK PASS W1' "$T/wt-check.out")" = "0:1"


(cd "$RWT" && agent-task start W1 --worktree >"$T/wt-existing.out" 2>"$T/wt-existing.err"); wt_existing=$?
result "start worktree refuses existing path" test "$wt_existing" = 1
grep -q 'refusing: worktree path exists:' "$T/wt-existing.err"
RWP=$(new_repo wt-path-only)
mkdir -p "$RWP/docs/tasks"; printf '[pm]\nmax_workers = 2\n' >"$RWP/.agent-kit.toml"; printf '# Q1\n\n## Goal\nG\n' >"$RWP/docs/tasks/Q1.md"
git -C "$RWP" add .agent-kit.toml docs/tasks/Q1.md; git -C "$RWP" commit -qm setup; git -C "$RWP" push -q
mkdir -p "$(dirname "$RWP")/$(basename "$RWP")-Q1"
(cd "$RWP" && agent-task start Q1 --worktree >"$T/wt-path.out" 2>"$T/wt-path.err"); wt_path=$?
result "start worktree refuses path without branch" test "$wt_path" = 1
grep -q 'refusing: worktree path exists:' "$T/wt-path.err"

# Merged worktree cleanup must preserve the busy main checkout and copy task logs.
printf 'task log\n' >"$WT_PATH/build/logs/W1.check.txt"
printf 'worktree change\n' >"$WT_PATH/work.txt"
git -C "$WT_PATH" add work.txt; git -C "$WT_PATH" commit -qm work
git -C "$RWT" push -q origin task/W1:main
main_head_before=$(git -C "$RWT" rev-parse HEAD); main_branch_before=$(git -C "$RWT" branch --show-current)
(cd "$RWT" && agent-task done W1 >"$T/wt-done.out" 2>"$T/wt-done.err"); wt_done=$?
result "done worktree removes merged" test "$wt_done" = 0
done_merged_ok() { [[ ! -e $WT_PATH && ! -e $RWT/.git/worktrees/"$(basename "$WT_PATH")" && ! -e $RWT/.git/refs/heads/task/W1 && -f $RWT/build/logs/W1.check.txt && $(git -C "$RWT" branch --show-current) == "$main_branch_before" && $(git -C "$RWT" rev-parse HEAD) == "$main_head_before" && -n $(git -C "$RWT" status --porcelain) ]]; }
result "done worktree leaves main checkout unchanged" done_merged_ok

# Read-only installed-fixture cache inside the worktree must not block removal, and only the worktree is unlocked.
RC=$(new_repo wt-cache)
mkdir -p "$RC/docs/tasks"; printf '[pm]\nmax_workers = 2\n' >"$RC/.agent-kit.toml"; printf '# C1\n\n## Goal\nG\n' >"$RC/docs/tasks/C1.md"
git -C "$RC" add .agent-kit.toml docs/tasks/C1.md; git -C "$RC" commit -qm setup; git -C "$RC" push -q
(cd "$RC" && agent-task start C1 --worktree >"$T/cache-start.out" 2>"$T/cache-start.err"); cache_start=$?
WC_PATH="$(dirname "$RC")/$(basename "$RC")-C1"
mkdir -p "$WC_PATH/build/test-cache/installed/ro"
printf 'ro\n' >"$WC_PATH/build/test-cache/installed/ro/release.txt"
printf 'outside\n' >"$RC/build-keep-ro.txt"
chmod a-w "$WC_PATH/build/test-cache/installed/ro/release.txt" "$WC_PATH/build/test-cache/installed/ro" "$WC_PATH/build/test-cache/installed" "$WC_PATH/build/test-cache" "$RC/build-keep-ro.txt"
printf 'task work\n' >>"$WC_PATH/file.txt"
git -C "$WC_PATH" add file.txt; git -C "$WC_PATH" commit -qm work
git -C "$RC" push -q origin task/C1:main
(cd "$RC" && agent-task done C1 >"$T/wt-cache.out" 2>"$T/wt-cache.err"); wt_cache=$?
cache_done_ok() {
    [[ $cache_start == 0 && $wt_cache == 0 && ! -e $WC_PATH && ! -e $RC/.git/worktrees/"$(basename "$WC_PATH")" ]] &&
    ! git -C "$RC" show-ref --verify --quiet refs/heads/task/C1 &&
    ! grep -q 'failed to remove worktree' "$T/wt-cache.err" &&
    python3 -c 'import os,sys; sys.exit(0 if not os.stat(sys.argv[1]).st_mode & 0o222 else 1)' "$RC/build-keep-ro.txt"
}
result "done worktree removes read-only installed-fixture cache" cache_done_ok
chmod u+w "$RC/build-keep-ro.txt"

# Dirty and unmerged worktrees must remain intact.
RWD=$(new_repo wt-dirty)
mkdir -p "$RWD/docs/tasks"; printf '[pm]\nmax_workers = 2\n' >"$RWD/.agent-kit.toml"; printf '# D1\n\n## Goal\nG\n' >"$RWD/docs/tasks/D1.md"
git -C "$RWD" add .agent-kit.toml docs/tasks/D1.md; git -C "$RWD" commit -qm setup; git -C "$RWD" push -q
(cd "$RWD" && agent-task start D1 --worktree >/dev/null 2>&1)
WD_PATH="$(dirname "$RWD")/$(basename "$RWD")-D1"
git -C "$RWD" merge --no-edit task/D1 >/dev/null 2>&1
git -C "$RWD" push -q origin main
echo dirty >"$WD_PATH/loose.txt"
(cd "$RWD" && agent-task done D1 >"$T/wt-dirty.out" 2>"$T/wt-dirty.err"); wt_dirty=$?
result "done worktree refuses dirty" test "$wt_dirty" = 1
dirty_ok() { [[ -d $WD_PATH && -f $WD_PATH/loose.txt ]] && git -C "$RWD" show-ref --verify --quiet refs/heads/task/D1 && grep -q loose.txt "$T/wt-dirty.err"; }
result "dirty worktree and branch remain" dirty_ok

RWN=$(new_repo wt-unmerged)
mkdir -p "$RWN/docs/tasks"; printf '[pm]\nmax_workers = 2\n' >"$RWN/.agent-kit.toml"; printf '# N1\n\n## Goal\nG\n' >"$RWN/docs/tasks/N1.md"
git -C "$RWN" add .agent-kit.toml docs/tasks/N1.md; git -C "$RWN" commit -qm setup; git -C "$RWN" push -q
(cd "$RWN" && agent-task start N1 --worktree >/dev/null 2>&1)
WN_PATH="$(dirname "$RWN")/$(basename "$RWN")-N1"
printf 'task work\n' >>"$WN_PATH/file.txt"
git -C "$WN_PATH" add file.txt; git -C "$WN_PATH" commit -qm work
wt_unmerged=0
(export GH_STATE=OPEN; cd "$RWN" && agent-task done N1 >"$T/wt-unmerged.out" 2>"$T/wt-unmerged.err") || wt_unmerged=$?
unmerged_ok() { [[ $wt_unmerged == 1 && -d $WN_PATH ]] && git -C "$RWN" show-ref --verify --quiet refs/heads/task/N1; }
result "done worktree refuses unmerged" unmerged_ok
}

# Group 2: symlinked parent worktree, non-standard worktrees, and PR chain log warning.
group_worktree_extra() {
# Resolve task worktrees canonically when the main checkout is reached through a symlink.
RSL_REAL="$T/symlinked-parent-real"; RSL_LINK="$T/symlinked-parent-link"
mkdir -p "$RSL_REAL"; ln -s "$RSL_REAL" "$RSL_LINK"
RSL=$(new_repo symlink-done)
mkdir -p "$RSL/docs/tasks"; printf '[pm]\nmax_workers = 2\n' >"$RSL/.agent-kit.toml"; printf '# SLD1\n\n## Goal\nG\n' >"$RSL/docs/tasks/SLD1.md"
git -C "$RSL" add .agent-kit.toml docs/tasks/SLD1.md; git -C "$RSL" commit -qm setup; git -C "$RSL" push -q
mv "$RSL" "$RSL_REAL/repo"
RSL_LINK_REPO="$RSL_LINK/repo"
(cd "$RSL_LINK_REPO" && agent-task start SLD1 --worktree >"$T/symlink-done-start.out" 2>"$T/symlink-done-start.err"); symlink_start=$?
SLD_WT="$(dirname "$RSL_REAL/repo")/repo-SLD1"
git -C "$RSL_LINK_REPO" worktree remove "$SLD_WT"
SLD_WT="$RSL_LINK/repo-SLD1"
git -C "$RSL_LINK_REPO" worktree add -q "$SLD_WT" task/SLD1
git -C "$SLD_WT" switch -q main
git -C "$SLD_WT" merge -q --no-ff task/SLD1 -m merge
git -C "$SLD_WT" push -q origin main
git -C "$SLD_WT" switch -q task/SLD1
symlink_main_branch_before=$(git -C "$RSL_LINK_REPO" branch --show-current)
symlink_main_head_before=$(git -C "$RSL_LINK_REPO" rev-parse HEAD)
(cd "$RSL_LINK_REPO" && agent-task done SLD1 >"$T/symlink-done.out" 2>"$T/symlink-done.err"); symlink_done=$?
symlink_done_ok() {
    [[ $symlink_start == 0 && $symlink_done == 0 && ! -e $SLD_WT && $(git -C "$RSL_LINK_REPO" branch --show-current) == "$symlink_main_branch_before" && $(git -C "$RSL_LINK_REPO" rev-parse HEAD) == "$symlink_main_head_before" ]] &&
    ! git -C "$RSL_LINK_REPO" show-ref --verify --quiet refs/heads/task/SLD1
}
result "done worktree via symlinked parent" symlink_done_ok

# Non-standard worktrees: accept merged branches and refuse dirty or unmerged trees.
REX=$(new_repo unexpected-worktree)
mkdir -p "$REX/docs/tasks"; printf '[pm]\nmax_workers = 2\n' >"$REX/.agent-kit.toml"; printf '# EX1\n\n## Goal\nG\n' >"$REX/docs/tasks/EX1.md"
git -C "$REX" add .agent-kit.toml docs/tasks/EX1.md; git -C "$REX" commit -qm setup; git -C "$REX" push -q
(cd "$REX" && agent-task start EX1 --worktree >/dev/null 2>&1)
REX_EXPECTED="$(dirname "$REX")/$(basename "$REX")-EX1"
git -C "$REX" worktree remove "$REX_EXPECTED"
git -C "$REX" worktree add -q "$T/unexpected-EX1" task/EX1

mkdir -p "$T/unexpected-EX1/build/logs"
printf 'task log\n' >"$T/unexpected-EX1/build/logs/EX1.check.txt"
printf 'ex1 work\n' >>"$T/unexpected-EX1/file.txt"
git -C "$T/unexpected-EX1" add file.txt; git -C "$T/unexpected-EX1" commit -qm ex1-work
git -C "$REX" push -q origin task/EX1:main
unexpected_main_branch_before=$(git -C "$REX" branch --show-current)
unexpected_main_head_before=$(git -C "$REX" rev-parse HEAD)
(cd "$REX" && agent-task done EX1 >"$T/unexpected-done.out" 2>"$T/unexpected-done.err"); unexpected_done=$?
unexpected_merged_ok() {
    [[ $unexpected_done == 0 && ! -e $T/unexpected-EX1 && ! -e $REX/.git/refs/heads/task/EX1 && -f $REX/build/logs/EX1.check.txt ]] &&
    [[ $(git -C "$REX" branch --show-current) == "$unexpected_main_branch_before" && $(git -C "$REX" rev-parse HEAD) == "$unexpected_main_head_before" ]]
}
result "done removes merged branch in non-standard worktree" unexpected_merged_ok
git -C "$REX" pull -q --ff-only

printf '# EX2\n\n## Goal\nG\n' >"$REX/docs/tasks/EX2.md"
git -C "$REX" add docs/tasks/EX2.md; git -C "$REX" commit -qm setup-ex2; git -C "$REX" push -q
(cd "$REX" && agent-task start EX2 --worktree >/dev/null 2>&1)
REX2_EXPECTED="$(dirname "$REX")/$(basename "$REX")-EX2"
git -C "$REX" worktree remove "$REX2_EXPECTED"
git -C "$REX" worktree add -q "$T/unexpected-EX2" task/EX2
printf 'task work\n' >>"$T/unexpected-EX2/file.txt"
git -C "$T/unexpected-EX2" add file.txt; git -C "$T/unexpected-EX2" commit -qm work
unexpected_unmerged=0
(export GH_STATE=OPEN; cd "$REX" && agent-task done EX2 >"$T/unexpected-unmerged.out" 2>"$T/unexpected-unmerged.err") || unexpected_unmerged=$?
unexpected_unmerged_ok() {
    [[ $unexpected_unmerged == 1 && -d $T/unexpected-EX2 ]] &&
    git -C "$REX" show-ref --verify --quiet refs/heads/task/EX2 &&
    grep -q 'not merged' "$T/unexpected-unmerged.err"
}
result "done refuses unmerged branch in non-standard worktree" unexpected_unmerged_ok

# A plain directory at the expected path (branch not checked out anywhere) is still refused.
git -C "$REX" branch task/EX4 main
mkdir -p "$(dirname "$REX")/$(basename "$REX")-EX4"
plain_dir_done=0
(cd "$REX" && agent-task done EX4 >"$T/plain-dir-done.out" 2>"$T/plain-dir-done.err") || plain_dir_done=$?
plain_dir_done_ok() {
    [[ $plain_dir_done == 1 ]] && git -C "$REX" show-ref --verify --quiet refs/heads/task/EX4 &&
    grep -q 'refusing: expected task worktree is not registered' "$T/plain-dir-done.err"
}
result "done refuses plain dir at expected worktree path" plain_dir_done_ok

printf '# EX3\n\n## Goal\nG\n' >"$REX/docs/tasks/EX3.md"
git -C "$REX" add docs/tasks/EX3.md; git -C "$REX" commit -qm setup-ex3; git -C "$REX" push -q
(cd "$REX" && agent-task start EX3 --worktree >/dev/null 2>&1)
REX3_EXPECTED="$(dirname "$REX")/$(basename "$REX")-EX3"
git -C "$REX" worktree remove "$REX3_EXPECTED"
git -C "$REX" worktree add -q "$T/unexpected-EX3" task/EX3
git -C "$REX" push -q origin task/EX3:main
echo dirty >"$T/unexpected-EX3/loose.txt"
(cd "$REX" && agent-task done EX3 >"$T/unexpected-dirty.out" 2>"$T/unexpected-dirty.err"); unexpected_dirty=$?
unexpected_dirty_ok() {
    [[ $unexpected_dirty == 1 && -d $T/unexpected-EX3 ]] &&
    git -C "$REX" show-ref --verify --quiet refs/heads/task/EX3 &&
    grep -q 'worktree is dirty' "$T/unexpected-dirty.err"
}
result "done refuses dirty non-standard worktree" unexpected_dirty_ok

# PR chain log warning and silence when present.
RPR=$(new_repo pr-chain-warning)
mkdir -p "$RPR/docs/tasks"; printf '# P1\n\n## Goal\nG\n' >"$RPR/docs/tasks/P1.md"
git -C "$RPR" add docs/tasks/P1.md; git -C "$RPR" commit -qm brief; git -C "$RPR" push -q
(cd "$RPR" && agent-task start P1 >/dev/null 2>&1)
(cd "$RPR" && agent-task pr P1 >"$T/pr-chain.out" 2>"$T/pr-chain.err"); pr_chain_status=$?
result "pr warns missing chain log" test "$pr_chain_status" = 0
grep -q 'warning: build/logs/P1.chain.md missing' "$T/pr-chain.err"
mkdir -p "$RPR/build/logs"; : >"$RPR/build/logs/P1.chain.md"
(cd "$RPR" && agent-task pr P1 >"$T/pr-chain2.out" 2>"$T/pr-chain2.err"); pr_chain2_status=$?
result "pr no warning with chain log" test "$pr_chain2_status:$(grep -c 'warning: build/logs/P1.chain.md missing' "$T/pr-chain2.err" || true)" = "0:0"
}

# Part 3a: branch/prefix config and start dry-run plans.
part_start_dryrun_plans() {
# 3. Configured base branch and prefix.
R3=$(new_repo branch develop)
printf '[repo]\nbase_branch = "develop"\nbranch_prefix = "feat/"\n' >"$R3/.agent-kit.toml"
mkdir -p "$R3/docs/tasks"; printf '# X1 — Branch\n\n## Goal\nG\n' >"$R3/docs/tasks/X1.md"
git -C "$R3" add .agent-kit.toml; git -C "$R3" commit -qm config; git -C "$R3" push -q
git -C "$R3" branch main; git -C "$R3" switch -q main
(cd "$R3" && agent-task start X1 >"$T/start-main.out" 2>"$T/start-main.err"); main_status=$?
git -C "$R3" switch -q develop
(cd "$R3" && agent-task start X1 >"$T/start-dev.out" 2>"$T/start-dev.err"); dev_status=$?
branch_ok() { [[ $main_status == 1 && $dev_status == 0 && $(git -C "$R3" branch --show-current) == feat/X1 ]]; }
result "start honors base branch and branch prefix" branch_ok

# 3b. Repo-mode Base preserves a legal branch name containing @ after a slash.
R3B=$(new_repo 'feature/@x' 'feature/@x')
mkdir -p "$R3B/docs/tasks"; printf '# X-at — At branch\n\nBase: feature/@x\n\n## Goal\nG\n' >"$R3B/docs/tasks/X-at.md"
git -C "$R3B" switch -q 'feature/@x'
(cd "$R3B" && agent-task start X-at >"$T/start-at.out" 2>"$T/start-at.err"); at_status=$?
at_ok() { [[ $at_status == 0 && $(git -C "$R3B" branch --show-current) == task/X-at ]]; }
result "start and pr accept or clearly reject Base feature/@x" at_ok

# Start dry-run and refusal recovery hints.
RDR=$(new_repo dryrun)
mkdir -p "$RDR/docs/tasks"; printf '# DR1 — Dry Run\n\n## Goal\nG\n' >"$RDR/docs/tasks/DR1.md"
head_before=$(git -C "$RDR" rev-parse HEAD)
status_before=$(git -C "$RDR" status --porcelain)
(cd "$RDR" && agent-task start DR1 --dry-run >"$T/dry-plan.out" 2>"$T/dry-plan.err"); dr_plan_status=$?
expected_plan=$(printf 'preflight: on main (base main): ok\npreflight: git pull --ff-only on main\npreflight: create branch task/DR1 from main\npreflight: commit brief docs/tasks/DR1.md on task/DR1')
dry_plan_ok() {
    [[ $dr_plan_status == 0 && $(cat "$T/dry-plan.out") == "$expected_plan" && $(git -C "$RDR" rev-parse HEAD) == "$head_before" && $(git -C "$RDR" status --porcelain) == "$status_before" ]] &&
    ! git -C "$RDR" show-ref --verify --quiet refs/heads/task/DR1
}
result "start dry-run plan" dry_plan_ok

RDC=$(new_repo dryrun-committed)
mkdir -p "$RDC/docs/tasks"; printf '# DC1 — Committed\n\n## Goal\nG\n' >"$RDC/docs/tasks/DC1.md"
git -C "$RDC" add docs/tasks/DC1.md; git -C "$RDC" commit -qm brief; git -C "$RDC" push -q
expected_dc_plan=$(printf 'preflight: on main (base main): ok\npreflight: git pull --ff-only on main\npreflight: create branch task/DC1 from main\npreflight: brief already committed on local main (before pull): no commit')
(cd "$RDC" && agent-task start DC1 --dry-run >"$T/dry-committed.out" 2>"$T/dry-committed.err"); dr_committed_status=$?
dry_committed_ok() {
    [[ $dr_committed_status == 0 && $(cat "$T/dry-committed.out") == "$expected_dc_plan" ]] &&
    ! git -C "$RDC" show-ref --verify --quiet refs/heads/task/DC1
}
result "start dry-run committed brief" dry_committed_ok

RDW=$(new_repo dryrun-wrong)
mkdir -p "$RDW/docs/tasks"; printf '# DW1 — Wrong\n\n## Goal\nG\n' >"$RDW/docs/tasks/DW1.md"
git -C "$RDW" switch -qc other
head_dw_before=$(git -C "$RDW" rev-parse HEAD)
status_dw_before=$(git -C "$RDW" status --porcelain)
(cd "$RDW" && agent-task start DW1 >"$T/real-wrong.out" 2>"$T/real-wrong.err"); real_wrong_status=$?
(cd "$RDW" && agent-task start DW1 --dry-run >"$T/dry-wrong.out" 2>"$T/dry-wrong.err"); dr_wrong_status=$?
dry_wrong_ok() {
    [[ $dr_wrong_status == 1 && $dr_wrong_status == "$real_wrong_status" && $(cat "$T/dry-wrong.err") == $(cat "$T/real-wrong.err") && $(git -C "$RDW" rev-parse HEAD) == "$head_dw_before" && $(git -C "$RDW" status --porcelain) == "$status_dw_before" && $(git -C "$RDW" branch --show-current) == other ]] &&
    ! git -C "$RDW" show-ref --verify --quiet refs/heads/task/DW1
}
result "start dry-run refuses wrong branch" dry_wrong_ok

# start dry-run usage errors: non-start action exits 2, workspace mode exits 2.
WS_ERR="$T/ws-dryrun-err"
mkdir -p "$WS_ERR/docs/tasks"
printf '[workspace]\nrepos = ["apps/*"]\n' >"$WS_ERR/.agent-kit.toml"
printf '# WE1\n\nRepo: apps/a\nBase: main\n\n## Goal\nG\n' >"$WS_ERR/docs/tasks/WE1.md"
(cd "$RDR" && agent-task check DR1 --dry-run >"$T/dry-nonstart.out" 2>"$T/dry-nonstart.err"); nonstart_status=$?
(cd "$WS_ERR" && agent-task start WE1 --dry-run >"$T/dry-ws.out" 2>"$T/dry-ws.err"); ws_dry_status=$?
dry_usage_ok() {
    [[ $nonstart_status == 2 && $ws_dry_status == 2 ]] &&
    grep -q -- "--dry-run is only valid with start" "$T/dry-nonstart.err" &&
    grep -q "usage: agent-task" "$T/dry-ws.err"
}
result "start dry-run usage errors" dry_usage_ok
}

# Part 3b: worktree dry-run and pre-created branch refusal hints.
part_start_branch_hints() {
RDWT=$(new_repo dryrun-wt)
mkdir -p "$RDWT/docs/tasks"; printf '[pm]\nmax_workers = 2\n' >"$RDWT/.agent-kit.toml"
printf '# DWT1 — WT\n\n## Goal\nG\n' >"$RDWT/docs/tasks/DWT1.md"
git -C "$RDWT" add .agent-kit.toml docs/tasks/DWT1.md; git -C "$RDWT" commit -qm setup; git -C "$RDWT" push -q
DWT_PATH="$(dirname "$RDWT")/$(basename "$RDWT")-DWT1"
(cd "$RDWT" && agent-task start DWT1 --worktree --dry-run >"$T/dry-wt.out" 2>"$T/dry-wt.err"); dr_wt_status=$?
expected_wt_plan=$(printf 'preflight: create worktree %s on task/DWT1 from origin/main (last fetch; start fetches first)\npreflight: brief already committed on main: no commit' "$DWT_PATH")
dry_wt_ok() {
    [[ $dr_wt_status == 0 && $(cat "$T/dry-wt.out") == "$expected_wt_plan" && ! -e $DWT_PATH ]] &&
    ! git -C "$RDWT" show-ref --verify --quiet refs/heads/task/DWT1
}
result "start dry-run worktree" dry_wt_ok

REB=$(new_repo empty-branch)
mkdir -p "$REB/docs/tasks"; printf '# EB1 — Empty\n\n## Goal\nG\n' >"$REB/docs/tasks/EB1.md"
git -C "$REB" branch task/EB1
(cd "$REB" && agent-task start EB1 >"$T/start-eb.out" 2>"$T/start-eb.err"); eb_status=$?
expected_eb_err=$(printf 'refusing: branch exists: task/EB1\nhint: empty branch; run: git switch main && git branch -d task/EB1 && agent-task start EB1 (untracked brief docs/tasks/EB1.md is kept across the switch)')
(cd "$REB" && git switch main && git branch -d task/EB1 && agent-task start EB1 >"$T/start-eb-rec.out" 2>"$T/start-eb-rec.err"); eb_rec_status=$?
eb_ok() {
    [[ $eb_status == 1 && $(cat "$T/start-eb.err") == "$expected_eb_err" && -f "$REB/docs/tasks/EB1.md" && $eb_rec_status == 0 && $(git -C "$REB" branch --show-current) == task/EB1 ]] &&
    git -C "$REB" log -1 --format=%s | grep -Fq "EB1: brief"
}
result "start refuses empty pre-created branch" eb_ok

ROP=$(new_repo on-precreated)
mkdir -p "$ROP/docs/tasks"; printf '# OP1 — On precreated\n\n## Goal\nG\n' >"$ROP/docs/tasks/OP1.md"
git -C "$ROP" switch -qc task/OP1
(cd "$ROP" && agent-task start OP1 >"$T/start-op.out" 2>"$T/start-op.err"); op_status=$?
expected_op_err=$(printf 'refusing: agent-task start must run on main\nhint: empty branch; run: git switch main && git branch -d task/OP1 && agent-task start OP1 (untracked brief docs/tasks/OP1.md is kept across the switch)')
op_ok() {
    [[ $op_status == 1 && $(cat "$T/start-op.err") == "$expected_op_err" && $(git -C "$ROP" branch --show-current) == task/OP1 ]]
}
result "start on pre-created branch hint" op_ok

REC=$(new_repo existing-commits)
mkdir -p "$REC/docs/tasks"; printf '# EC1 — Existing commits\n\n## Goal\nG\n' >"$REC/docs/tasks/EC1.md"
git -C "$REC" switch -qc task/EC1
printf 'commit ahead\n' >>"$REC/file.txt"
git -C "$REC" add file.txt; git -C "$REC" commit -qm ahead
head_ec_before=$(git -C "$REC" rev-parse task/EC1)
(cd "$REC" && agent-task start EC1 >"$T/start-ec-onbranch.out" 2>"$T/start-ec-onbranch.err"); ec_onbranch_status=$?
expected_ec_onbranch_err=$(printf 'refusing: agent-task start must run on main\nhint: task/EC1 has 1 commit(s) ahead of main; start already ran, stay on it')
git -C "$REC" switch -q main
(cd "$REC" && agent-task start EC1 >"$T/start-ec.out" 2>"$T/start-ec.err"); ec_status=$?
expected_ec_err=$(printf 'refusing: branch exists: task/EC1\nhint: task/EC1 has 1 commit(s) ahead of main; keep it: git switch task/EC1 (start already ran)')
ec_ok() {
    [[ $ec_status == 1 && $(cat "$T/start-ec.err") == "$expected_ec_err" && $(git -C "$REC" rev-parse task/EC1) == "$head_ec_before" ]]
}
result "start existing branch with commits hint" ec_ok

ec_onbranch_ok() {
    [[ $ec_onbranch_status == 1 && $(cat "$T/start-ec-onbranch.err") == "$expected_ec_onbranch_err" ]]
}
result "start on branch with commits hint" ec_onbranch_ok
}

# Group 3: run both start/dry-run parts in one worker.
group_start_and_dryrun() { part_start_dryrun_plans; part_start_branch_hints; }

# Group 4: external brief, PR body caps, check formatting and heavy lock gating.
group_check_and_caps() {
# 4/5. External brief, pr skips check, check sets AGENT_TASK_BASE, and attribution none.
R4=$(new_repo external)
PM="$T/external-pm"; mkdir -p "$PM/tasks"
printf '# E1 — External\n\n## Goal\nOutside goal text\n\n## Acceptance\nWorks\n' >"$PM/tasks/E1.md"
printf '[repo]\ncheck = "touch %s/r4-check-ran; echo CHECK-OK; echo BASE=%s"\n\n[pm]\npm_dir = "%s"\nattribution = "none"\n\n[pr]\nbody = "full"\n' "$T" '$AGENT_TASK_BASE' "$PM" >"$R4/.agent-kit.toml"
git -C "$R4" add .agent-kit.toml; git -C "$R4" commit -qm config; git -C "$R4" push -q
before=$(git -C "$R4" rev-parse HEAD)
(cd "$R4" && agent-task start E1 >/dev/null); start_external=$?
fork_point=$(git -C "$R4" rev-parse HEAD)
git -C "$R4" worktree add -q "$T/external-base" main
printf 'advanced\n' >"$T/external-base/base-advance.txt"
git -C "$T/external-base" add base-advance.txt; git -C "$T/external-base" commit -qm 'advance base'; git -C "$T/external-base" push -q origin main
git -C "$R4" worktree remove "$T/external-base"; git -C "$R4" fetch -q origin main
origin_tip=$(git -C "$R4" rev-parse origin/main)
after=$(git -C "$R4" rev-parse HEAD)
printf 'task code\n' >>"$R4/file.txt"; git -C "$R4" add file.txt; git -C "$R4" commit -qm 'task code'
: >"$GH_BODY_LOG"; unset GH_STATE GH_URL
(cd "$R4" && agent-task pr E1 >"$T/external-pr.out"); pr_external=$?
pr_ran_check=no; [[ -e "$T/r4-check-ran" ]] && pr_ran_check=yes
(cd "$R4" && agent-task check E1 >"$T/external-check.out"); check_external=$?
external_ok() { [[ $start_external == 0 && $before == "$after" && $pr_external == 0 && -f "$PM/tasks/E1.md" ]] && grep -q 'Outside goal text' "$GH_BODY_LOG"; }
# True when PR skipped check, attribution is none, and check used the advanced base.
body_ok() { [[ $pr_ran_check == no && $check_external == 0 && -e "$T/r4-check-ran" ]] && ! grep -q CHECK-OK "$GH_BODY_LOG" && ! grep -q '^## Check$' "$GH_BODY_LOG" && ! grep -q 'Claude Code' "$GH_BODY_LOG" && grep -q CHECK-OK "$R4/build/logs/E1.check.txt" && grep -q "BASE=$origin_tip" "$R4/build/logs/E1.check.txt" && ! grep -q "BASE=$fork_point" "$R4/build/logs/E1.check.txt" && git -C "$R4" merge-base --is-ancestor "$origin_tip" HEAD; }
result "outside brief is neither committed nor removed and supplies Goal" external_ok
result "PR skips check and honors attribution none while check sets AGENT_TASK_BASE" body_ok

check_fixture skip-fail "touch $T/skip-fail.ran; echo SHOULD-NOT-RUN; exit 1" default
: >"$GH_BODY_LOG"
(cd "$CHECK_REPO" && agent-task pr C1 >"$T/skip-fail-pr.out" 2>"$T/skip-fail-pr.err"); skip_fail_status=$?
skip_fail_ok() { [[ $skip_fail_status == 0 && ! -e $T/skip-fail.ran ]] && ! grep -q SHOULD-NOT-RUN "$GH_BODY_LOG" && ! grep -q '^## Check$' "$GH_BODY_LOG"; }
result "pr skips repo.check even when check would fail" skip_fail_ok

mkdir -p "$CHECK_REPO/build/logs"
python3 -c 'print("w" * 30000, end="")' >"$CHECK_REPO/build/logs/C1.out"
(cd "$CHECK_REPO" && agent-task pr C1 >"$T/report-cap.out" 2>&1); report_cap_status=$?
result "PR body caps huge worker report" python3 - "$report_cap_status" "$CHECK_REPO/build/logs/C1.pr.md" <<'PYBODY'
import sys
body = open(sys.argv[2], 'rb').read()
assert sys.argv[1] == '0' and b'w' * 20000 in body
assert b'worker report truncated: 20000 of 30000 bytes; full report in ' in body
PYBODY

python3 - "$CHECK_PM/tasks/C1.md" <<'PYBODY'
import sys
with open(sys.argv[1], "w") as f:
    f.write("# C1\n\n## Goal\n" + "long goal line\n" * 6000)
PYBODY
(cd "$CHECK_REPO" && agent-task pr C1 >"$T/total-cap.out" 2>&1); total_cap_status=$?
result "PR body stays under total byte cap" python3 - "$total_cap_status" "$CHECK_REPO/build/logs/C1.pr.md" <<'PYBODY'
import sys
body = open(sys.argv[2], 'rb').read()
assert sys.argv[1] == '0' and len(body) <= 60000
assert b'(PR body truncated: byte limit)' in body
assert b'## Check' not in body
assert body.endswith('🤖 Generated with [Claude Code](https://claude.com/claude-code)\n'.encode())
PYBODY

check_fixture once "echo run >> $T/once.count; echo CHECK-ONCE"
: >"$GH_BODY_LOG"
(cd "$CHECK_REPO" && agent-task check C1 >"$T/once.out" && agent-task pr C1 >"$T/once-pr.out" 2>"$T/once.err"); once_status=$?
once_ok() { [[ $once_status == 0 && $(wc -l <"$T/once.count" | tr -d ' ') == 1 ]] && ! grep -q CHECK-ONCE "$GH_BODY_LOG" && ! grep -q '^## Check$' "$GH_BODY_LOG" && ! grep -q 'reusing check' "$T/once.err"; }
result "check runs once and pr skips check without reuse message" once_ok

check_fixture notify "printf '%s' \\\"\${AGENT_NOTIFY-unset}\\\" > $T/check-notify"
(cd "$CHECK_REPO" && AGENT_NOTIFY=1 agent-task check C1 >"$T/notify-check.out"); notify_check_status=$?
notify_check_ok() { [[ $notify_check_status == 0 && $(cat "$T/check-notify") == 0 ]]; }
result "check disables notifications" notify_check_ok

check_fixture quiet 'i=0; while ((i < 500)); do echo line-$i; i=$((i + 1)); done'
(cd "$CHECK_REPO" && agent-task check C1 >"$T/quiet.out"); quiet_status=$?
quiet_ok() { [[ $quiet_status == 0 && $(wc -l <"$T/quiet.out" | tr -d ' ') == 1 && $(wc -l <"$CHECK_REPO/build/logs/C1.check.txt" | tr -d ' ') == 500 ]] && grep -q '^CHECK PASS C1 (500 lines, log: ' "$T/quiet.out"; }
result "check prints one verdict and retains full log" quiet_ok

# wc -l under-counts a final line without a newline; the verdict must count both lines.
check_fixture no-newline "printf 'a\\nb'"
(cd "$CHECK_REPO" && agent-task check C1 >"$T/no-newline.out"); no_newline_status=$?
no_newline_ok() { [[ $no_newline_status == 0 ]] && grep -q '^CHECK PASS C1 (2 lines, log: ' "$T/no-newline.out"; }
result "check counts a final line without a trailing newline" no_newline_ok

check_fixture red "printf 'FAIL alpha\\nINFO gamma\\nnot ok 3 - beta\\n    not ok 2 - nested\\n  ✖ nested\\n  FAIL hidden\\n'; exit 1"
(cd "$CHECK_REPO" && agent-task check C1 >"$T/red.out"); red_status=$?
result "check shows indented not ok lines" sh -c 'test "$1" = 1 && grep -q "^    not ok 2 - nested$" "$2" && grep -q "^  ✖ nested$" "$2" && ! grep -q "FAIL hidden" "$2"' sh "$red_status" "$T/red.out"
(cd "$CHECK_REPO" && agent-task check C1 --verbose >"$T/red-verbose.out"); verbose_status=$?
red_ok() {
    local alpha beta verdict
    alpha=$(grep -n '^FAIL alpha$' "$T/red.out" | cut -d: -f1)
    beta=$(grep -n '^not ok 3 - beta$' "$T/red.out" | cut -d: -f1)
    verdict=$(grep -n '^CHECK FAIL C1 exit 1 ' "$T/red.out" | cut -d: -f1)
    [[ $red_status == 1 && $verbose_status == 1 ]] \
        && ! grep -q '^INFO gamma$' "$T/red.out" \
        && grep -q '^INFO gamma$' "$T/red-verbose.out" \
        && grep -q '^FAIL alpha$' "$T/red-verbose.out" \
        && grep -q '^not ok 3 - beta$' "$T/red-verbose.out" \
        && [[ -n $alpha && -n $beta && -n $verdict && $alpha -lt $beta && $beta -lt $verdict ]]
}
result "check prints only red names in order and verbose restores all output" red_ok

# Gate-file lock holder avoids a fixed sleep while proving check queues on the heavy lock.
check_fixture heavy "touch $T/check-heavy-started"
python3 "$HERE/lib/hostlock.py" run heavy -- bash -c "touch '$T/heavy-held'; while [[ ! -e '$T/heavy-release' ]]; do sleep 0.05; done" & heavy_holder=$!
heavy_tries=0
while [[ ! -e $T/heavy-held && $heavy_tries -lt 100 ]]; do sleep 0.05; heavy_tries=$((heavy_tries + 1)); done
if [[ ! -e $T/heavy-held ]]; then kill "$heavy_holder" 2>/dev/null || true; wait "$heavy_holder" 2>/dev/null || true; echo 'FAIL check waits for heavy lock (holder did not start)'; FAIL=1; return; fi
(cd "$CHECK_REPO" && agent-task check C1 >"$T/heavy-check.out" 2>&1) & heavy_check=$!
heavy_queue_tries=0
while [[ $heavy_queue_tries -lt 100 ]]; do
    if [[ -d "$AGENT_RUNS_DIR/locks/heavy.queue" ]] && ls "$AGENT_RUNS_DIR/locks/heavy.queue"/* >/dev/null 2>&1; then break; fi
    sleep 0.05; heavy_queue_tries=$((heavy_queue_tries + 1))
done
heavy_waited=0; [[ ! -e $T/check-heavy-started ]] && heavy_waited=1
: >"$T/heavy-release"
wait "$heavy_holder"; heavy_holder_status=$?
wait "$heavy_check"; heavy_status=$?
result "check waits for heavy lock" test "$heavy_waited|$heavy_holder_status|$heavy_status|$([[ -e $T/check-heavy-started ]] && echo yes)" = '1|0|0|yes'
}

# Part 5a: remaining check skip/refusal variants and missing base.
part_check_skip_variants() {
check_fixture newcommit "echo run >> $T/newcommit.count"
(cd "$CHECK_REPO" && agent-task check C1 >/dev/null)
printf 'new\n' >"$CHECK_REPO/new"; git -C "$CHECK_REPO" add new; git -C "$CHECK_REPO" commit -qm new
(cd "$CHECK_REPO" && agent-task pr C1 >/dev/null); commit_status=$?
result "pr skips check after new commit" test "$commit_status|$(wc -l <"$T/newcommit.count" | tr -d ' ')" = '0|1'

check_fixture failed "echo run >> $T/failed.count; exit 1"
(cd "$CHECK_REPO" && agent-task check C1 >/dev/null); failed_status=$?
(cd "$CHECK_REPO" && agent-task pr C1 >/dev/null); failed_pr=$?
result "pr skips check after failed check" test "$failed_status|$failed_pr|$(wc -l <"$T/failed.count" | tr -d ' ')" = '1|0|1'

check_fixture dirty "echo run >> $T/dirty.count"
echo "# dirty" >>"$CHECK_REPO/.agent-kit.toml"
(cd "$CHECK_REPO" && agent-task check C1 >/dev/null 2>"$T/dirty.err"); dirty_status=$?
[[ ! -e $CHECK_REPO/build/logs/C1.check.json ]]; no_stamp=$?
git -C "$CHECK_REPO" checkout -q -- .agent-kit.toml
(cd "$CHECK_REPO" && agent-task pr C1 >/dev/null); dirty_pr=$?
result "check on dirty tree writes no stamp and pr skips check" test "$dirty_status|$no_stamp|$dirty_pr|$(wc -l <"$T/dirty.count" | tr -d ' ')|$(grep -c 'not reusable' "$T/dirty.err")" = '0|0|0|1|0'

check_fixture untracked "echo run >> $T/untracked.count"
touch "$CHECK_REPO/untracked-cache"
(cd "$CHECK_REPO" && agent-task pr C1 >/dev/null 2>"$T/untracked.err"); untracked_status=$?
result "pr skips check with untracked file present" test "$untracked_status|$([[ -e $T/untracked.count ]] && wc -l <"$T/untracked.count" | tr -d ' ' || echo 0)|$(grep -c 'reusing check' "$T/untracked.err")" = '0|0|0'

check_fixture regen "echo run >> $T/regen.count"
python3 - "$CHECK_REPO/.agent-kit.toml" <<'PYREGEN'
import sys
p = sys.argv[1]; t = open(p).read()
open(p, 'w').write(t.replace('[repo]\n', '[repo]\nregen_paths = ["gen.txt"]\n', 1))
PYREGEN
git -C "$CHECK_REPO" commit -qam regen
(cd "$CHECK_REPO" && agent-task check C1 >/dev/null && agent-task pr C1 >/dev/null 2>&1); regen_status=$?
result "pr skips check even when regen_paths is set" test "$regen_status|$([[ -e $CHECK_REPO/build/logs/C1.check.json ]] && echo stamp || echo none)|$(wc -l <"$T/regen.count" | tr -d ' ')" = '0|none|1'

check_fixture changed "echo run >> $T/changed.count"
(cd "$CHECK_REPO" && agent-task check C1 >/dev/null)
git -C "$CHECK_REPO" update-index --assume-unchanged .agent-kit.toml
printf '[repo]\ncheck = "echo run >> %s/changed.count; echo changed"\n\n[pm]\npm_dir = "%s"\nattribution = "none"\n' "$T" "$CHECK_PM" >"$CHECK_REPO/.agent-kit.toml"
(cd "$CHECK_REPO" && agent-task pr C1 >/dev/null); changed_status=$?
result "pr skips check even when command changed" test "$changed_status|$(wc -l <"$T/changed.count" | tr -d ' ')" = '0|1'

check_fixture wrongbranch "echo run >> $T/wrongbranch.count"
git -C "$CHECK_REPO" switch -q main
(cd "$CHECK_REPO" && agent-task check C1 >"$T/wrong.out" 2>"$T/wrong.err"); wrong_status=$?
result "check refuses wrong branch" test "$wrong_status" = 1

R4M=$(new_repo missing-base)
PM4M="$T/missing-base-pm"; mkdir -p "$PM4M/tasks"
printf '# E2 — Missing base\n\n## Goal\nMissing base\n' >"$PM4M/tasks/E2.md"
printf '[repo]\nbase_branch = "absent"\ncheck = "echo BASE=%s"\n\n[pm]\npm_dir = "%s"\nattribution = "none"\n\n[pr]\nbody = "full"\n' '$AGENT_TASK_BASE' "$PM4M" >"$R4M/.agent-kit.toml"
git -C "$R4M" add .agent-kit.toml; git -C "$R4M" commit -qm config; git -C "$R4M" push -q
git -C "$R4M" switch -qc task/E2
unset AGENT_TASK_BASE GH_STATE GH_URL
export AGENT_TASK_BASE=sentinel
(cd "$R4M" && agent-task check E2 >/dev/null); check_missing_base=$?
unset AGENT_TASK_BASE
missing_base_ok() { [[ $check_missing_base == 0 ]] && grep -q '^BASE=$' "$R4M/build/logs/E2.check.txt" && ! grep -q sentinel "$R4M/build/logs/E2.check.txt"; }
result "missing repo base leaves AGENT_TASK_BASE unset" missing_base_ok
}

# Part 5b: done notices, corrupt user-turn, inline review and briefs_dir lookup.
part_done_and_review() {
# 6. Done refuses before merge and removes branch after merge.
R6=$(new_repo done)
mkdir -p "$R6/docs/tasks"; printf '# T1 — Done\n\n## Goal\nG\n' >"$R6/docs/tasks/T1.md"
(cd "$R6" && agent-task start T1 >/dev/null)
unset GH_STATE GH_HEAD
(cd "$R6" && agent-task done T1 >"$T/done-no.out" 2>"$T/done-no.err"); done_no=$?
git -C "$R6" merge -q --no-ff task/T1 -m merge
git -C "$R6" push -q origin main
mkdir -p "$AGENT_RUNS_DIR"
printf '[{"title":"PR ready for review: T1"},{"title":"PR ready for review: T10"},{"title":"other"}]\n' >"$AGENT_RUNS_DIR/user-turn.json"
chmod 640 "$AGENT_RUNS_DIR/user-turn.json"
(cd "$R6" && agent-task done T1 >"$T/done-yes.out" 2>"$T/done-yes.err"); done_yes=$?
done_ok() { [[ $done_no == 1 && $done_yes == 0 ]] && grep -q 'not merged' "$T/done-no.err" && ! git -C "$R6" show-ref --verify --quiet refs/heads/task/T1; }
result "done refuses unmerged branch and deletes it after merge" done_ok
repo_notice_ok() { [[ $(python3 -c "import json, os, stat; p='$AGENT_RUNS_DIR/user-turn.json'; print([x['title'] for x in json.load(open(p))], oct(stat.S_IMODE(os.stat(p).st_mode)))") == "['PR ready for review: T10', 'other'] 0o640" ]]; }
result "repo done T1 clears its review notice but keeps T10 and other" repo_notice_ok

R6C=$(new_repo corruptdone)
mkdir -p "$R6C/docs/tasks"; printf '# C1 — Corrupt notice\n\n## Goal\nG\n' >"$R6C/docs/tasks/C1.md"
(cd "$R6C" && agent-task start C1 >/dev/null)
git -C "$R6C" switch -q main; git -C "$R6C" merge -q --no-ff task/C1 -m merge; git -C "$R6C" push -q origin main
# Write an intentionally malformed JSON object (octal \173 avoids an unmatched brace in shell parsing).
printf '\173corrupt user turn\n' >"$AGENT_RUNS_DIR/user-turn.json"
cp "$AGENT_RUNS_DIR/user-turn.json" "$T/corrupt-before.json"
(cd "$R6C" && agent-task done C1 >"$T/corrupt-done.out" 2>"$T/corrupt-done.err"); corrupt_done=$?
cmp -s "$T/corrupt-before.json" "$AGENT_RUNS_DIR/user-turn.json"; corrupt_same=$?
result "done leaves corrupt user-turn JSON byte-identical" test "$corrupt_done|$corrupt_same" = "0|0"

# 7. Inline review demotion and post=none.
R7=$(new_repo review)
printf '[review]\npost = "inline"\nlabel = "AI review"\n' >"$R7/.agent-kit.toml"
git -C "$R7" add .agent-kit.toml; git -C "$R7" commit -qm config; git -C "$R7" switch -qc review
printf 'initial\nadded\n' >"$R7/file.txt"; git -C "$R7" add file.txt; git -C "$R7" commit -qm change
printf 'file.txt:2 — in diff\nfile.txt:99 — out of diff\n' >"$T/findings.txt"
: >"$GH_LOG"; : >"$GH_INPUT_LOG"
(cd "$R7" && agent-review 12 "$T/findings.txt" --reviewer codex >/dev/null); review_status=$?
review_ok() {
    [[ $review_status == 0 ]] &&
    python3 - "$GH_INPUT_LOG" <<'PY'
import json, sys
p=json.load(open(sys.argv[1]))
assert len(p["comments"]) == 1
assert p["comments"][0]["body"].startswith("[AI review · codex]")
assert p["body"].startswith("[AI review · codex]")
assert "out of diff" in p["body"]
PY
}
result "review posts one prefixed inline and one prefixed body finding" review_ok
printf '[review]\npost = "none"\nlabel = "AI review"\n' >"$R7/.agent-kit.toml"
: >"$GH_LOG"
(cd "$R7" && agent-review 12 "$T/findings.txt" --reviewer codex >"$T/review-none.out"); none_status=$?
none_ok() { [[ $none_status == 0 && ! -s "$GH_LOG" ]] && grep -q '\[AI review · codex\]' "$T/review-none.out"; }
result "review post none prints locally without calling gh" none_ok

# 8. agent-run finds a configured briefs directory.
R8=$(new_repo runbrief)
mkdir -p "$R8/pm/tasks"; printf '# T9\n\n## Goal\nConfigured\n' >"$R8/pm/tasks/T9.md"
printf '[pm]\nbriefs_dir = "pm/tasks"\n' >"$R8/.agent-kit.toml"
mkdir -p "$AGENT_RUNS_DIR"
(cd "$R8" && agent-run T9 -- true >/dev/null)
brief=$(python3 -c "import json; print(json.load(open('$AGENT_RUNS_DIR/T9.run.json'))['brief'])")
result "agent-run registry uses configured briefs_dir" test "$brief" = "$R8/build/logs/T9.brief.md"
}

# Group 5: run check skip variants and done/review checks in one worker.
group_check_done_review() { part_check_skip_variants; part_done_and_review; }

# Part 6a: PR update/retry/body/regen/code_delta and relative findings path.
part_pr_lifecycle() {
# 10. A second `pr` still works after the first one removed the brief from the branch.
R10=$(new_repo prtwice)
mkdir -p "$R10/docs/tasks"; printf '# P1 — Twice\n\n## Goal\nG1\n' >"$R10/docs/tasks/P1.md"
(cd "$R10" && agent-task start P1 >/dev/null 2>"$T/prtwice-start.err"); start10=$?
unset GH_STATE GH_URL
: >"$GH_LOG"
(cd "$R10" && agent-task pr P1 >"$T/prtwice-1.out" 2>"$T/prtwice-1.err"); first10=$?
export GH_STATE=OPEN GH_URL=https://example.test/pr/1
(cd "$R10" && agent-task pr P1 >"$T/prtwice-2.out" 2>"$T/prtwice-2.err"); second10=$?
prtwice_ok() { [[ $start10 == 0 && $first10 == 0 && $second10 == 0 ]] && grep -q '^pr create' "$GH_LOG" && grep -q '^pr edit' "$GH_LOG"; }
result "pr twice updates PR" prtwice_ok

# 11. A transient push failure can be retried (brief comes from history).
R11=$(new_repo pushretry)
mkdir -p "$R11/docs/tasks"; printf '# P2 — Retry\n\n## Goal\nG2\n' >"$R11/docs/tasks/P2.md"
(cd "$R11" && agent-task start P2 >/dev/null 2>"$T/pushretry-start.err"); start11=$?
unset GH_STATE GH_URL
git -C "$R11" remote set-url origin "$T/no-such-origin.git"
(cd "$R11" && agent-task pr P2 >"$T/pushretry-1.out" 2>"$T/pushretry-1.err"); first11=$?
git -C "$R11" remote set-url origin "$T/pushretry.git"
(cd "$R11" && agent-task pr P2 >"$T/pushretry-2.out" 2>"$T/pushretry-2.err"); second11=$?
pushretry_ok() { [[ $start11 == 0 && $first11 != 0 && $second11 == 0 ]] && git -C "$T/pushretry.git" show-ref --verify --quiet refs/heads/task/P2; }
result "pr retry after push failure" pushretry_ok

# 12. The PR body lives under build/logs (never leaves an untracked build/pr).
R12=$(new_repo prbody)
PM12="$T/prbody-pm"; mkdir -p "$PM12/tasks"; printf '# B1 — Body\n\n## Goal\nOutside body\n' >"$PM12/tasks/B1.md"
printf '[pm]\npm_dir = "%s"\n' "$PM12" >"$R12/.agent-kit.toml"
git -C "$R12" add .agent-kit.toml; git -C "$R12" commit -qm config; git -C "$R12" push -q
(cd "$R12" && agent-task start B1 >/dev/null 2>"$T/prbody-start.err"); start12=$?
export GH_STATE=OPEN GH_URL=https://example.test/pr/9
(cd "$R12" && agent-task pr B1 >/dev/null 2>"$T/prbody-1.err"); first12=$?
(cd "$R12" && agent-task pr B1 >/dev/null 2>"$T/prbody-2.err"); second12=$?
prbody_ok() { [[ $start12 == 0 && $first12 == 0 && $second12 == 0 && -f "$R12/build/logs/B1.pr.md" && ! -e "$R12/build/pr" ]]; }
result "pr body file under build/logs" prbody_ok

# 13. `start` with the brief already committed on the base branch: no commit, no error.
R13=$(new_repo committedbrief)
mkdir -p "$R13/docs/tasks"; printf '# C1 — Committed\n\n## Goal\nG\n' >"$R13/docs/tasks/C1.md"
git -C "$R13" add docs/tasks/C1.md; git -C "$R13" commit -qm brief; git -C "$R13" push -q
before13=$(git -C "$R13" rev-parse HEAD)
(cd "$R13" && agent-task start C1 >/dev/null 2>"$T/committedbrief.err"); start13=$?
after13=$(git -C "$R13" rev-parse HEAD)
committed_ok() { [[ $start13 == 0 && $before13 == "$after13" && $(git -C "$R13" branch --show-current) == task/C1 ]]; }
result "start with brief already committed" committed_ok

# 14/15. pr does not run repo.check even when regen_paths are configured.
R14=$(new_repo cafe)
mkdir -p "$R14/docs/tasks"; printf '# R1 — Cafe\n\n## Goal\nG\n' >"$R14/docs/tasks/R1.md"
printf '[repo]\ncheck = "printf x > café.txt"\nregen_paths = ["café.txt"]\n' >"$R14/.agent-kit.toml"
git -C "$R14" add .agent-kit.toml; git -C "$R14" commit -qm config; git -C "$R14" push -q
(cd "$R14" && agent-task start R1 >/dev/null 2>"$T/cafe-start.err"); start14=$?
unset GH_STATE GH_URL
(cd "$R14" && agent-task pr R1 >/dev/null 2>"$T/cafe-pr.err"); pr14=$?
cafe_ok() { [[ $start14 == 0 && $pr14 == 0 && ! -e "$R14/café.txt" ]] && ! git -C "$R14" cat-file -e HEAD:café.txt 2>/dev/null; }
result "pr skips check with café.txt regen_paths configured" cafe_ok

R15=$(new_repo regendir)
mkdir -p "$R15/docs/tasks"; printf '# R2 — Dir\n\n## Goal\nG\n' >"$R15/docs/tasks/R2.md"
printf '[repo]\ncheck = "mkdir -p gen && echo x > gen/a.txt"\nregen_paths = ["gen/a.txt"]\n' >"$R15/.agent-kit.toml"
git -C "$R15" add .agent-kit.toml; git -C "$R15" commit -qm config; git -C "$R15" push -q
(cd "$R15" && agent-task start R2 >/dev/null 2>"$T/regendir-start.err"); start15=$?
unset GH_STATE GH_URL
(cd "$R15" && agent-task pr R2 >/dev/null 2>"$T/regendir-pr.err"); pr15=$?
regendir_ok() { [[ $start15 == 0 && $pr15 == 0 && ! -e "$R15/gen/a.txt" ]] && ! git -C "$R15" cat-file -e HEAD:gen/a.txt 2>/dev/null; }
result "pr skips check with untracked dir regen_paths configured" regendir_ok

# 16. A failing code_delta is captured in the body before push and does not abort.
R16=$(new_repo deltadelta)
mkdir -p "$R16/docs/tasks"; printf '# D2 — Delta\n\n## Goal\nG\n' >"$R16/docs/tasks/D2.md"
printf '[repo]\ncheck = "echo CHECK"\ncode_delta = "echo DELTA; exit 3"\n\n[pm]\nattribution = "none"\n\n[pr]\nbody = "full"\n' >"$R16/.agent-kit.toml"
git -C "$R16" add .agent-kit.toml; git -C "$R16" commit -qm config; git -C "$R16" push -q
(cd "$R16" && agent-task start D2 >/dev/null 2>"$T/deltadelta-start.err"); start16=$?
unset GH_STATE GH_URL
: >"$GH_BODY_LOG"; : >"$GH_LOG"
(cd "$R16" && agent-task pr D2 >/dev/null 2>"$T/deltadelta-pr.err"); pr16=$?
deltadelta_ok() { [[ $start16 == 0 && $pr16 == 0 ]] && grep -q DELTA "$GH_BODY_LOG" && grep -q 'code_delta failed' "$GH_BODY_LOG" && ! grep -q '^## Check$' "$GH_BODY_LOG" && grep -q '^pr create' "$GH_LOG"; }
result "code_delta failure before push" deltadelta_ok

# 18. A relative findings path given from a subdirectory is resolved before cd.
R18=$(new_repo reviewrel)
printf '[review]\npost = "none"\nlabel = "AI review"\n' >"$R18/.agent-kit.toml"
git -C "$R18" add .agent-kit.toml; git -C "$R18" commit -qm config
mkdir -p "$R18/sub"; printf 'file.txt:1 — relative finding\n' >"$R18/sub/findings.txt"
(cd "$R18/sub" && agent-review 12 findings.txt --reviewer codex >"$T/reviewrel.out" 2>"$T/reviewrel.err"); reviewrel=$?
reviewrel_ok() { [[ $reviewrel == 0 ]] && grep -q '^\[AI review · codex\] file.txt:1' "$T/reviewrel.out"; }
result "review relative findings path from subdir" reviewrel_ok
}

# Part 6b: symlink installs, outside-git refusal, unignored build, and cyclic symlink guard.
part_symlinks_and_unignored() {
# 20/21. Copied/absolute-symlink and relative-symlink installs both find lib/.
H20="$T/home-abs"; make_links "$H20" absolute
R20=$(new_repo symlinkabs)
printf '[review]\npost = "none"\n' >"$R20/.agent-kit.toml"
mkdir -p "$R20/docs/tasks" "$R20/sub"
printf '# S1 — Abs\n\n## Goal\nG\n' >"$R20/docs/tasks/S1.md"
printf 'file.txt:1 — symlink review\n' >"$R20/sub/findings.txt"
git -C "$R20" add .agent-kit.toml; git -C "$R20" commit -qm config; git -C "$R20" push -q
(cd "$R20" && env HOME="$H20" "$H20/.local/bin/agent-kit" config repo.base_branch >"$T/symabs-config.out" 2>"$T/symabs-config.err"); symabs_config=$?
(cd "$R20" && env HOME="$H20" "$H20/.local/bin/agent-task" start S1 >/dev/null 2>"$T/symabs-start.err"); symabs_start=$?
(cd "$R20/sub" && env HOME="$H20" "$H20/.local/bin/agent-review" 1 findings.txt --reviewer codex >/dev/null 2>"$T/symabs-review.err"); symabs_review=$?
symabs_ok() { [[ $symabs_config == 0 && $symabs_start == 0 && "$(cat "$T/symabs-config.out")" == main ]]; }
result "absolute symlink install finds lib" symabs_ok
symabs_review_ok() { [[ $symabs_review == 0 ]]; }
result "agent-review absolute symlink finds lib" symabs_review_ok

H21="$T/home-rel"; make_links "$H21" relative
R21=$(new_repo symlinkrel)
printf '[review]\npost = "none"\n' >"$R21/.agent-kit.toml"
mkdir -p "$R21/docs/tasks" "$R21/sub"
printf '# S2 — Rel\n\n## Goal\nG\n' >"$R21/docs/tasks/S2.md"
printf 'file.txt:1 — relative symlink review\n' >"$R21/sub/findings.txt"
git -C "$R21" add .agent-kit.toml; git -C "$R21" commit -qm config; git -C "$R21" push -q
(cd "$R21" && env HOME="$H21" "$H21/.local/bin/agent-kit" config repo.base_branch >"$T/symrel-config.out" 2>"$T/symrel-config.err"); symrel_config=$?
(cd "$R21" && env HOME="$H21" "$H21/.local/bin/agent-task" start S2 >/dev/null 2>"$T/symrel-start.err"); symrel_start=$?
(cd "$R21/sub" && env HOME="$H21" "$H21/.local/bin/agent-review" 1 findings.txt --reviewer codex >/dev/null 2>"$T/symrel-review.err"); symrel_review=$?
(cd "$R21" && env HOME="$H21" AGENT_RUNS_DIR="$T/symrel-runs" "$H21/.local/bin/agent-run" S2R -- true >/dev/null 2>"$T/symrel-run.err"); symrel_run=$?
symrel_ok() { [[ $symrel_config == 0 && $symrel_start == 0 && $symrel_review == 0 && $symrel_run == 0 && "$(cat "$T/symrel-config.out")" == main ]]; }
result "relative symlink install finds lib" symrel_ok

# 22. Outside Git, agent-run keeps the old $CWD/docs/tasks brief fallback.
NG="$T/nogit"; mkdir -p "$NG/docs/tasks"; printf '# N1\n\n## Goal\nOutside\n' >"$NG/docs/tasks/N1.md"
rm -rf "$T/outside-runs"; mkdir -p "$T/outside-runs"
(cd "$NG" && env AGENT_RUNS_DIR="$T/outside-runs" agent-run N1 -- true >"$T/outside.out" 2>"$T/outside.err"); outside=$?
outside_ok() { [[ $outside == 2 && $(cat "$T/outside.err") == "agent-kit: not inside a git repository or workspace" && ! -e "$NG/build" ]]; }
result "agent-run outside git or workspace refused" outside_ok

# 23. Without a build/ ignore, an untracked build/ and a future brief must not
# block a second `pr` (the old pre-check said "working tree is dirty").
R23=$(new_repo unignored)
printf '# deliberately does not ignore build/\n' >"$R23/.gitignore"
git -C "$R23" add .gitignore; git -C "$R23" commit -qm 'no build ignore'; git -C "$R23" push -q
mkdir -p "$R23/docs/tasks"; printf '# U1 — Unignored\n\n## Goal\nG\n' >"$R23/docs/tasks/U1.md"
(cd "$R23" && agent-task start U1 >/dev/null 2>"$T/unignored-start.err"); start23=$?
unset GH_STATE GH_URL
: >"$GH_LOG"
(cd "$R23" && agent-task pr U1 >"$T/unignored-1.out" 2>"$T/unignored-1.err"); first23=$?
mkdir -p "$R23/docs/tasks"
printf '# U2 — Future\n\n## Goal\nFuture\n' >"$R23/docs/tasks/U2.md"
export GH_STATE=OPEN GH_URL=https://example.test/pr/23
(cd "$R23" && agent-task pr U1 >"$T/unignored-2.out" 2>"$T/unignored-2.err"); second23=$?
unignored_ok() {
    [[ $start23 == 0 && $first23 == 0 && $second23 == 0 ]] &&
    [[ -f "$R23/build/logs/U1.pr.md" ]] &&
    grep -q '^?? build/logs/U1.pr.md' <(git -C "$R23" status --porcelain -uall) &&
    grep -q '^?? docs/tasks/U2.md' <(git -C "$R23" status --porcelain -uall) &&
    grep -q '^pr edit' "$GH_LOG"
}
result "untracked build and future brief do not block second pr" unignored_ok

# 24. The resolver idiom is identical in all five bin scripts and a cyclic
# symlink must fail fast instead of looping forever.
CY="$T/cycle-a"; ln -s "$T/cycle-b" "$CY"; ln -s "$CY" "$T/cycle-b"
resolver_block() { sed -n '/^src=\${BASH_SOURCE\[0\]}$/,/^done$/p' "$1"; }
cycle_ok() {
    local f base block
    base=$(resolver_block "$HERE/bin/agent-kit")
    [[ -n $base ]] || return 1
    for f in agent-task agent-review agent-run agent-kit agent-fake; do
        block=$(resolver_block "$HERE/bin/$f")
        [[ $block == "$base" ]] || return 1
    done
    { printf 'src=%q\n' "$CY"; printf '%s\n' "$base" | sed '1d'; } >"$T/cycle-resolver.sh"
    bounded_nonzero 5 bash "$T/cycle-resolver.sh"
}
result "cyclic symlink hop limit" cycle_ok
}

# Part 6c: short PR body pass and fail modes.
part_short_pr_body() {
# Short body skips repo.check, includes worker report (>5 changes, usage line, risks), chain log, default attribution.
RS1=$(new_repo short-pass)
mkdir -p "$RS1/docs/tasks"
cat >"$RS1/.agent-kit.toml" <<TOML
[repo]
check = "touch $T/short-check-ran; echo noisy-pass-line-1; echo noisy-pass-line-2"
code_delta = "touch $T/short-delta-ran; echo DELTA"
TOML
git -C "$RS1" add .agent-kit.toml; git -C "$RS1" commit -qm config; git -C "$RS1" push -q
cat >"$RS1/docs/tasks/SH1.md" <<'MD'
# SH1 — Short body pass
Suggested agent: codex · Size: S · Device check: user

## Goal
Ship short owner PR body by default.
Second sentence should not appear in short mode.

## Acceptance
- Should not be copied into the short PR body.
MD
(cd "$RS1" && agent-task start SH1 >/dev/null 2>"$T/sh1-start.err")
printf 'changed\n' >>"$RS1/file.txt"
git -C "$RS1" commit -qam work
mkdir -p "$RS1/build/logs"
cat >"$RS1/build/logs/SH1.out" <<'OUT'
Result: PASS
Verified: bash test/forge.sh
Changed: [lib/a.sh](file:///home/u/r/lib/a.sh), lib/b.sh; lib/c.sh, lib/d.sh, lib/e.sh; lib/f.sh, lib/g.sh
Deviations: kept fallback helper
Needs user: confirm staging rollout
Biggest consumer: test/forge.sh
usage: 4 req, 1200 prompt, 150 out
OUT
cat >"$RS1/build/logs/SH1.chain.md" <<'CHAIN'
# Chain SH1

State: READY
Coder: `agent-codex SH1 --model gpt-5.4`
Coder exit: 0
Reviewer: `agent-codex SH1-review --model gpt-5.4 --effort high`
Verdict: PASS

Verify PASS: bash -n lib/task-pr.sh
Verify PASS: bash test/forge.sh

Findings:
CHAIN
: >"$GH_BODY_LOG"; unset GH_STATE GH_URL
(cd "$RS1" && agent-task pr SH1 >"$T/sh1-pr.out" 2>"$T/sh1-pr.err"); sh1_pr=$?
short_pass_ok() {
    local body="$RS1/build/logs/SH1.pr.md"
    [[ $sh1_pr == 0 && -f $body && ! -e $T/short-check-ran && ! -e $T/short-delta-ran ]] &&
    cmp -s "$body" "$GH_BODY_LOG" &&
    [[ $(wc -l <"$body" | tr -d ' ') -le 20 ]] &&
    grep -Fq 'Ship short owner PR body by default.' "$body" &&
    ! grep -Fq 'Second sentence should not appear' "$body" &&
    grep -Fq '**Changes**' "$body" &&
    grep -Fxq -- '- lib/a.sh' "$body" && ! grep -Fq 'file://' "$body" &&
    grep -Fxq -- '- lib/e.sh' "$body" &&
    grep -Fxq -- '- and 2 more' "$body" &&
    ! grep -Fq 'lib/f.sh' "$body" &&
    grep -Fq '**Checks:** review gpt-5.4 PASS · Verify 2 PASS' "$body" &&
    ! grep -Fq 'check PASS' "$body" &&
    grep -Fq '**Owner check:** user' "$body" &&
    grep -Fq '**Risks / follow-ups:**' "$body" &&
    grep -Fq 'confirm staging rollout' "$body" &&
    grep -Fq 'kept fallback helper' "$body" &&
    grep -Fq 'Brief: docs/tasks/SH1.md · logs: build/logs/SH1.*' "$body" &&
    grep -Fq 'Claude Code' "$body" &&
    ! grep -Fq 'usage:' "$body" &&
    ! grep -Fq '## Check' "$body" &&
    ! grep -Fq '## Acceptance' "$body" &&
    ! grep -Fq 'noisy-pass-line' "$body"
}
result "short PR body skips repo.check, includes report and chain log <= 20 lines" short_pass_ok

# Short body skips failing repo.check, omits Checks when no chain log, honors attribution=none, omits risks and refused symlink report.
RS2=$(new_repo short-fail)
mkdir -p "$RS2/docs/tasks"
cat >"$RS2/.agent-kit.toml" <<TOML
[repo]
check = "touch $T/sh2-check-ran; printf 'noisy log line\nFAIL suite-alpha\nnot ok 2 - test-beta\n'; exit 1"

[pm]
attribution = "none"
TOML
git -C "$RS2" add .agent-kit.toml; git -C "$RS2" commit -qm config; git -C "$RS2" push -q
cat >"$RS2/docs/tasks/SH2.md" <<'MD'
# SH2 — Short fail

## Goal
Report failing check names cleanly.

## Acceptance
Acceptance text omitted.
MD
(cd "$RS2" && agent-task start SH2 >/dev/null 2>"$T/sh2-start.err")
printf 'changed2\n' >"$RS2/extra.txt"
git -C "$RS2" add extra.txt; git -C "$RS2" commit -qm work2
mkdir -p "$RS2/build/logs"
printf 'Result: PASS\nChanged: extra.txt\nDeviations: none\nNeeds user: none\n' >"$T/secret-out"
ln -s "$T/secret-out" "$RS2/build/logs/SH2.out"
: >"$GH_BODY_LOG"; unset GH_STATE GH_URL
(cd "$RS2" && agent-task pr SH2 >"$T/sh2-pr.out" 2>"$T/sh2-pr.err"); sh2_pr=$?
short_fail_ok() {
    local body="$RS2/build/logs/SH2.pr.md"
    [[ $sh2_pr == 0 && -f $body && ! -e $T/sh2-check-ran ]] &&
    [[ $(wc -l <"$body" | tr -d ' ') -le 20 ]] &&
    ! grep -Fq '**Checks:**' "$body" &&
    ! grep -Fq 'check FAIL' "$body" &&
    grep -Fq '**Owner check:** none' "$body" &&
    grep -Fxq -- '- extra.txt' "$body" &&
    ! grep -Fq 'noisy log line' "$body" &&
    ! grep -Fq 'Risks / follow-ups' "$body" &&
    ! grep -Fq 'refused' "$body" &&
    ! grep -Fq 'Claude Code' "$body"
}
result "short PR body skips failing check, attribution none, symlink report omitted" short_fail_ok
}

# Check the short PR body for a brief outside the repo.
part_short_pr_hub_body() {
RS3=$(new_repo short-hub)
HUB3="$T/hub3/tasks"; mkdir -p "$HUB3"
cat >"$RS3/.agent-kit.toml" <<TOML
[pm]
pm_dir = "$T/hub3"
briefs_dir = "$HUB3"
attribution = "none"
TOML
(cd "$RS3" && git add .agent-kit.toml && git commit -qm config && git push -q)
cat >"$HUB3/SH3.md" <<'MD'
# SH3 — Hub brief short body

## Goal
Short body names a hub brief without a path.
MD
(cd "$RS3" && agent-task start SH3 >/dev/null 2>"$T/sh3-start.err")
printf 'changed3\n' >>"$RS3/file.txt"
git -C "$RS3" commit -qam work3
: >"$GH_BODY_LOG"; unset GH_STATE GH_URL
(cd "$RS3" && agent-task pr SH3 >"$T/sh3-pr.out" 2>"$T/sh3-pr.err"); sh3_pr=$?
# Check that the short body names the hub brief by task ID and file name only, with no path.
short_hub_ok() {
    local body="$RS3/build/logs/SH3.pr.md"
    [[ $sh3_pr == 0 && -f $body ]] &&
    grep -Fq 'Brief: SH3 (SH3.md) · logs: build/logs/SH3.*' "$body" &&
    ! grep -Fq "$T/hub3" "$body" &&
    ! grep -Eq '/[^ ]*/SH3\.md' "$body"
}
result "short PR body names a hub brief by task ID and file name only" short_hub_ok
}

# Part 6d: short PR body trimming on update and forge_pr_body helpers.
part_short_pr_update_and_forge_body() {
# Short body trims long worker text to <= 200 chars, omits none risks, and still skips check on update.
RS2="$T/short-fail"
cat >"$RS2/.agent-kit.toml" <<TOML
[repo]
check = "touch $T/sh2b-check-ran; echo mystery boom; exit 3"

[pm]
attribution = "none"
TOML
git -C "$RS2" commit -qam 'unrecognisable fail'
rm -f "$RS2/build/logs/SH2.out"
python3 - "$RS2/build/logs/SH2.out" <<'PYOUT'
import sys
with open(sys.argv[1], "w") as handle:
    handle.write("Result: PASS\n")
    handle.write("Changed: " + ("x" * 260) + "\n")
    handle.write("Deviations: none\n")
    handle.write("Needs user: None.\n")
PYOUT
export GH_STATE=OPEN GH_URL=https://example.test/pr/2
(cd "$RS2" && agent-task pr SH2 >"$T/sh2b-pr.out" 2>"$T/sh2b-pr.err"); sh2b_pr=$?
short_fail_exit_ok() {
    local body="$RS2/build/logs/SH2.pr.md"
    [[ $sh2b_pr == 0 && ! -e $T/sh2b-check-ran ]] && ! grep -Fq '**Checks:**' "$body" && ! grep -Fq 'mystery boom' "$body" &&
    ! grep -Fq 'Risks / follow-ups' "$body" &&
    python3 - "$body" <<'PYLEN'
import sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
bullets = [line[2:] for line in lines if line.startswith("- ")]
assert len(bullets) == 1 and len(bullets[0]) <= 200 and bullets[0].startswith("xxx")
PYLEN
}
result "short PR body skips check on update and trims long worker values" short_fail_exit_ok
unset GH_STATE GH_URL

# forge_pr_body reads the PR body for the branch.
body_out="$T/forge-body.out"
GH_BODY="body line 1
body line 2" bash -c 'source "$1/lib/forge-github.sh"; forge_pr_body task/T1' _ "$HERE" >"$body_out" 2>"$T/forge-body.err"
body_rc=$?
printf 'body line 1\nbody line 2' >"$T/forge-body.want"
forge_body_ok() { [[ $body_rc == 0 ]] && cmp -s "$body_out" "$T/forge-body.want"; }
result "forge_pr_body prints the PR body" forge_body_ok
GH_BODY="x" GH_BODY_ERR="HTTP 401: Bad credentials" bash -c 'source "$1/lib/forge-github.sh"; forge_pr_body task/T1' _ "$HERE" >"$T/forge-body-err.out" 2>"$T/forge-body-err.err"
body_err_rc=$?
forge_body_err_ok() { [[ $body_err_rc != 0 && $(cat "$T/forge-body-err.err") == "HTTP 401: Bad credentials" ]]; }
result "forge_pr_body propagates forge errors" forge_body_err_ok
unset GH_BODY GH_BODY_ERR
bash -c 'source "$1/lib/forge-github.sh"; forge_pr_body task/T1' _ "$HERE" >"$T/forge-body-none.out" 2>"$T/forge-body-none.err"
body_none_rc=$?
forge_body_none_ok() { [[ $body_none_rc != 0 && $(cat "$T/forge-body-none.err") == "no pull requests found for branch" ]]; }
result "forge_pr_body reports a missing PR" forge_body_none_ok
}

# Group 6: run PR lifecycle, symlink, short PR body and forge_pr_body parts in one worker.
group_pr_and_install() {
    part_pr_lifecycle
    part_symlinks_and_unignored
    part_short_pr_body
    part_short_pr_hub_body
    part_short_pr_update_and_forge_body
}

GROUP_PIDS=()
GROUP_NAMES=()
run_forge_group pr_install group_pr_and_install
run_forge_group check_done group_check_done_review
run_forge_group check_caps group_check_and_caps
run_forge_group start_dry group_start_and_dryrun
run_forge_group wt_extra group_worktree_extra
run_forge_group wt_core group_worktree_core

for ((group_index=0; group_index<${#GROUP_PIDS[@]}; group_index++)); do
    wait "${GROUP_PIDS[group_index]}" || FAIL=1
    cat "$T/group-${GROUP_NAMES[group_index]}.out"
done

result "forge suite does not leak temp user turns" test "$(real_user_turn_temp_leaks)" = "0"

exit "$FAIL"
