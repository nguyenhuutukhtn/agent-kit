#!/usr/bin/env bash
export AGENT_KIT_JAIL=off
# Acceptance tests for repo.check_ignore_paths and pr skipping repo.check in single-repo and workspace modes.
export AGENT_NOTIFY=0
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "$T"' EXIT
export AGENT_RUNS_DIR="$T/runs"
FAIL=0

result() {
    local label=$1
    shift
    if "$@"; then echo "ok   $label"; else echo "FAIL $label"; FAIL=1; fi
}

FAKEBIN="$T/fakebin"; mkdir -p "$FAKEBIN"
export GH_LOG="$T/gh.log" GH_BODY_LOG="$T/gh-body.log"
touch "$GH_LOG" "$GH_BODY_LOG"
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
    if [[ "$*" == *"state"* ]]; then
        [[ -n ${GH_STATE:-} ]] || exit 1
        echo "$GH_STATE"
    elif [[ "$*" == *"url"* ]]; then
        [[ -n ${GH_URL:-} ]] || exit 1
        echo "$GH_URL"
    fi
elif [[ $1 == pr && $2 == create ]]; then
    echo "https://example.test/pr/1"
elif [[ $1 == pr && $2 == edit ]]; then
    :
fi
GH
chmod +x "$FAKEBIN/gh"

new_repo() {
    local name=$1 repo bare
    repo="$T/$name"
    bare="$T/$name.git"
    git init -q --bare "$bare"
    git init -q -b main "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    mkdir -p "$repo/docs/tasks" "$repo/docs/reports"
    printf 'initial\n' >"$repo/file.txt"
    printf 'status\n' >"$repo/docs/STATUS.md"
    printf 'build/\n' >"$repo/.gitignore"
    git -C "$repo" add file.txt docs/STATUS.md .gitignore
    git -C "$repo" commit -qm initial
    git -C "$repo" remote add origin "$bare"
    git -C "$repo" push -q -u origin main
    printf '%s\n' "$repo"
}

setup_check_repo() {
    local name=$1 check_cmd=$2 extra_repo_toml=${3:-}
    REPO=$(new_repo "$name")
    cat >"$REPO/.agent-kit.toml" <<TOML
[repo]
forge = "github"
base_branch = "main"
check = "$check_cmd"
$extra_repo_toml

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "none"
TOML
    git -C "$REPO" add .agent-kit.toml
    git -C "$REPO" commit -qm config
    git -C "$REPO" push -q -u origin main
    printf '# R1 — Reuse test\n\n## Goal\nG\n\n## Acceptance\nA\n' >"$REPO/docs/tasks/R1.md"
    (cd "$REPO" && agent-task start R1 >/dev/null 2>&1)
    printf 'work\n' >>"$REPO/file.txt"
    git -C "$REPO" commit -qam work
    unset GH_STATE GH_URL
}

# 1. Config default and validation for repo.check_ignore_paths.
RCFG=$(new_repo cfg)
cfg_def=$(cd "$RCFG" && agent-kit config repo.check_ignore_paths)
printf '[repo]\ncheck_ignore_paths = "docs/STATUS.md"\n' >"$RCFG/.agent-kit.toml"
(cd "$RCFG" && agent-kit config repo.check_ignore_paths >/dev/null 2>&1); cfg_bad=$?
printf '[repo]\ncheck_ignore_paths = ["docs/STATUS.md", "docs/tasks/*"]\n' >"$RCFG/.agent-kit.toml"
cfg_ok=$(cd "$RCFG" && agent-kit config repo.check_ignore_paths)
cfg_exp=$(printf 'docs/STATUS.md\ndocs/tasks/*')
result "config repo.check_ignore_paths default, validation, and array read" test "$cfg_def|$cfg_bad|$cfg_ok" = "|2|$cfg_exp"

# 2. Dirty ignored path does not block pr, is not committed, and pr skips repo.check.
setup_check_repo dirty-ign "echo run >> $T/dirty-ign.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md", "docs/tasks/*", "docs/reports/*"]'
printf 'pm edit\n' >>"$REPO/docs/STATUS.md"
git -C "$REPO" add docs/STATUS.md
: >"$GH_BODY_LOG"
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/dirty-ign.pr.err"); st_pr=$?
dirty_ign_count=$([[ -e $T/dirty-ign.count ]] && wc -l <"$T/dirty-ign.count" | tr -d ' ' || echo 0)
result "dirty ignored path allows pr without committing it and pr skips check" test "$st_pr|$dirty_ign_count|$(grep -c 'reusing check' "$T/dirty-ign.pr.err")|$(grep -c 'CHECK-OK' "$GH_BODY_LOG")|$(git -C "$REPO" status --porcelain -- docs/STATUS.md)|$(git -C "$REPO" show HEAD:docs/STATUS.md)" = "0|0|0|0|M  docs/STATUS.md|status"

# 3. Dirty non-ignored path still blocks pr without running check.
setup_check_repo dirty-nonign "echo run >> $T/dirty-nonign.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md"]'
printf 'dirty code\n' >>"$REPO/file.txt"
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/dirty-nonign.pr.err"); st_dirty=$?
dirty_nonign_count=$([[ -e $T/dirty-nonign.count ]] && wc -l <"$T/dirty-nonign.count" | tr -d ' ' || echo 0)
result "dirty non-ignored path still blocks pr and never runs check" test "$st_dirty|$dirty_nonign_count|$(grep -c 'working tree is dirty' "$T/dirty-nonign.pr.err")" = "1|0|1"

# 4. Manual check runs repo.check once without writing a stamp; pr skips check even after new commits or with regen_paths.
setup_check_repo check-then-pr "echo run >> $T/check-then-pr.count; echo CHECK-OK" "$(printf 'check_ignore_paths = ["docs/STATUS.md"]\nregen_paths = ["gen.txt"]')"
(cd "$REPO" && agent-task check R1 >/dev/null 2>"$T/check-then-pr.chk.err"); st_chk=$?
printf 'more code\n' >>"$REPO/file.txt"
git -C "$REPO" commit -qam 'more code'
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/check-then-pr.pr.err"); st_pr=$?
result "check runs once without stamp and pr skips check even after new commit" test "$st_chk|$st_pr|$([[ -e "$REPO/build/logs/R1.check.json" ]] && echo stamp || echo none)|$(wc -l <"$T/check-then-pr.count" | tr -d ' ')|$(grep -c 'reusing check' "$T/check-then-pr.pr.err")" = "0|0|none|1|0"

# 5. Workspace mode: pr skips check and allows dirty ignored tracked/untracked files without committing them.
WS="$T/ws"
mkdir -p "$WS/repos" "$WS/docs/tasks"
git init -q --bare "$T/ws-app.git"
git init -q -b main "$WS/repos/app"
git -C "$WS/repos/app" config user.email test@example.com
git -C "$WS/repos/app" config user.name Test
mkdir -p "$WS/repos/app/docs"
printf 'app\n' >"$WS/repos/app/file.txt"
printf 'status\n' >"$WS/repos/app/docs/STATUS.md"
git -C "$WS/repos/app" add file.txt docs/STATUS.md
git -C "$WS/repos/app" commit -qm init
git -C "$WS/repos/app" remote add origin "$T/ws-app.git"
git -C "$WS/repos/app" push -q -u origin main
cat >"$WS/.agent-kit.toml" <<TOML
[workspace]
repos = ["repos/*"]
worktrees_dir = "wt"

[repo]
forge = "github"
base_branch = "main"
check = "echo run >> $T/ws.count; echo WS-OK"
check_ignore_paths = ["docs/STATUS.md", "docs/ignored-*"]

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "none"
TOML
cat >"$WS/docs/tasks/W1.md" <<'MD'
# W1 — Workspace pr skips check
Repo: repos/app · Base: main

## Goal
G

## Acceptance
A
MD
wt=$(cd "$WS" && agent-task start W1 2>/dev/null)
printf 'feature\n' >>"$wt/file.txt"
git -C "$wt" commit -qam feature
printf 'uncommitted workspace edit\n' >>"$wt/docs/STATUS.md"
printf 'untracked\n' >"$wt/docs/ignored-new"
unset GH_STATE GH_URL
(cd "$WS" && agent-task pr W1 >/dev/null 2>"$T/ws.pr.err"); ws_pr=$?
ws_count=$([[ -e $T/ws.count ]] && wc -l <"$T/ws.count" | tr -d ' ' || echo 0)
result "workspace pr skips check and allows dirty ignored files without committing them" test "$ws_pr|$ws_count|$(grep -c 'reusing check' "$T/ws.pr.err")|$(git -C "$wt" status --porcelain -- docs/STATUS.md)|$(git -C "$wt" show HEAD:docs/STATUS.md)" = "0|0|0| M docs/STATUS.md|status"
git -C "$wt" checkout -q -- docs/STATUS.md
rm "$wt/docs/ignored-new"

printf 'dirty code\n' >>"$wt/file.txt"
export GH_STATE=OPEN GH_URL=https://example.test/pr/1
(cd "$WS" && agent-task pr W1 >/dev/null 2>"$T/ws.dirty.err"); ws_dirty=$?
ws_count2=$([[ -e $T/ws.count ]] && wc -l <"$T/ws.count" | tr -d ' ' || echo 0)
result "workspace pr refuses dirty non-ignored file without running check" test "$ws_dirty|$ws_count2|$(grep -c 'working tree is dirty' "$T/ws.dirty.err")" = "1|0|1"

if [[ $FAIL == 0 ]]; then echo "PASS check-reuse"; else exit 1; fi
