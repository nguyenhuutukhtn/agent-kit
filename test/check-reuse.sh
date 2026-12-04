#!/usr/bin/env bash
export AGENT_KIT_JAIL=off
# Acceptance tests for repo.check_ignore_paths and check stamp reuse in single-repo and workspace modes.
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

# 2. Dirty docs/STATUS.md with check_ignore_paths still writes stamp and pr reuses it.
setup_check_repo dirty-ign "echo run >> $T/dirty-ign.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md", "docs/tasks/*", "docs/reports/*"]'
printf 'pm edit\n' >>"$REPO/docs/STATUS.md"
(cd "$REPO" && agent-task check R1 >/dev/null 2>"$T/dirty-ign.chk.err"); st_chk=$?
[[ -f "$REPO/build/logs/R1.check.json" ]]; has_stamp=$?
git -C "$REPO" add docs/STATUS.md
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/dirty-ign.pr.err"); st_pr=$?
result "dirty ignored path writes stamp and pr reuses it without committing it" test "$st_chk|$has_stamp|$st_pr|$(wc -l <"$T/dirty-ign.count" | tr -d ' ')|$(grep -c 'reusing check' "$T/dirty-ign.pr.err")|$(git -C "$REPO" status --porcelain -- docs/STATUS.md)|$(git -C "$REPO" show HEAD:docs/STATUS.md)" = "0|0|0|1|1|M  docs/STATUS.md|status"

# A forced rerun may regenerate another path while an ignored staged path stays private.
setup_check_repo dirty-rerun "echo run >> $T/dirty-rerun.count; echo generated > gen.txt" "$(printf 'check_ignore_paths = ["docs/STATUS.md"]\nregen_paths = ["docs/STATUS.md", "gen.txt"]')"
printf 'private edit\n' >>"$REPO/docs/STATUS.md"
git -C "$REPO" add docs/STATUS.md
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/dirty-rerun.pr.err"); rerun_st=$?
result "rerun commits generated paths only and preserves staged ignored changes" test "$rerun_st|$(git -C "$REPO" status --porcelain -- docs/STATUS.md)|$(git -C "$REPO" show HEAD:docs/STATUS.md)|$(git -C "$REPO" show HEAD:gen.txt)" = "0|M  docs/STATUS.md|status|generated"

# 3. Later commit touching only an ignored path is reused and stderr names skipped path.
setup_check_repo commit-ign "echo run >> $T/commit-ign.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md", "docs/tasks/*", "docs/reports/*"]'
(cd "$REPO" && agent-task check R1 >/dev/null 2>"$T/commit-ign.chk.err"); st_chk=$?
printf 'pm note\n' >>"$REPO/docs/STATUS.md"
printf 'report\n' >"$REPO/docs/reports/R1.md"
git -C "$REPO" add docs/STATUS.md docs/reports/R1.md
git -C "$REPO" commit -qm 'pm state'
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/commit-ign.pr.err"); st_pr=$?
commit_ign_ok() {
    [[ "$st_chk|$st_pr|$(wc -l <"$T/commit-ign.count" | tr -d ' ')" == "0|0|1" ]] &&
    grep -q 'reusing check' "$T/commit-ign.pr.err" &&
    grep -q 'docs/STATUS.md' "$T/commit-ign.pr.err" &&
    grep -q 'docs/reports/R1.md' "$T/commit-ign.pr.err"
}
result "later commit touching only ignored paths is reused and reports skipped paths" commit_ign_ok

# 4. Dirty non-ignored path blocks stamp and forces rerun.
setup_check_repo dirty-nonign "echo run >> $T/dirty-nonign.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md"]'
printf 'dirty code\n' >>"$REPO/file.txt"
(cd "$REPO" && agent-task check R1 >/dev/null 2>"$T/dirty-nonign.chk.err"); st_chk=$?
[[ ! -e "$REPO/build/logs/R1.check.json" ]]; no_stamp=$?
git -C "$REPO" checkout -q -- file.txt
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/dirty-nonign.pr.err"); st_pr=$?
result "dirty non-ignored path blocks stamp and forces rerun" test "$st_chk|$no_stamp|$st_pr|$(wc -l <"$T/dirty-nonign.count" | tr -d ' ')" = "0|0|0|2"

# A committed rename from a non-ignored path into an ignored one forces rerun.
setup_check_repo rename-ign "echo run >> $T/rename-ign.count; echo CHECK-OK" 'check_ignore_paths = ["docs/tasks/*"]'
(cd "$REPO" && agent-task check R1 >/dev/null)
mkdir -p "$REPO/docs/tasks"
git -C "$REPO" mv file.txt docs/tasks/moved.txt
git -C "$REPO" commit -qm 'move into ignored path'
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/rename-ign.pr.err"); st_pr=$?
result "committed rename into ignored path forces rerun" test "$st_pr|$(wc -l <"$T/rename-ign.count" | tr -d ' ')|$(grep -c 'reusing check' "$T/rename-ign.pr.err")" = "0|2|0"

# 5. Later commit touching a non-ignored path forces rerun.
setup_check_repo commit-nonign "echo run >> $T/commit-nonign.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md"]'
(cd "$REPO" && agent-task check R1 >/dev/null)
printf 'code change\n' >>"$REPO/file.txt"
git -C "$REPO" commit -qam 'code change'
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/commit-nonign.pr.err"); st_pr=$?
result "committed non-ignored path forces rerun" test "$st_pr|$(wc -l <"$T/commit-nonign.count" | tr -d ' ')|$(grep -c 'reusing check' "$T/commit-nonign.pr.err")" = "0|2|0"

# 6. Non-ancestor stamp head (amended commit) forces rerun even if diff is empty/ignored.
setup_check_repo nonanc "echo run >> $T/nonanc.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md"]'
(cd "$REPO" && agent-task check R1 >/dev/null)
old_head=$(git -C "$REPO" rev-parse HEAD)
git -C "$REPO" commit --amend -m 'amended work' -q
new_head=$(git -C "$REPO" rev-parse HEAD)
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/nonanc.pr.err"); st_pr=$?
result "non-ancestor stamp head forces rerun" test "$st_pr|$([[ $old_head != "$new_head" ]] && echo diff || echo same)|$(wc -l <"$T/nonanc.count" | tr -d ' ')|$(grep -c 'reusing check' "$T/nonanc.pr.err")" = "0|diff|2|0"

# 7. Stamp command mismatch forces rerun.
setup_check_repo cmdmis "echo run >> $T/cmdmis.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md"]'
(cd "$REPO" && agent-task check R1 >/dev/null)
python3 - "$REPO/build/logs/R1.check.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["command"] = "different-cmd"
json.dump(d, open(p, "w"))
PY
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/cmdmis.pr.err"); st_pr=$?
result "stamp command mismatch forces rerun" test "$st_pr|$(wc -l <"$T/cmdmis.count" | tr -d ' ')|$(grep -c 'reusing check' "$T/cmdmis.pr.err")" = "0|2|0"

# 8. repo.regen_paths non-empty still disables reuse.
setup_check_repo regen "echo run >> $T/regen.count; echo CHECK-OK" "$(printf 'check_ignore_paths = ["docs/STATUS.md"]\nregen_paths = ["gen.txt"]')"
(cd "$REPO" && agent-task check R1 >/dev/null && agent-task pr R1 >/dev/null 2>"$T/regen.pr.err"); st_pr=$?
result "regen_paths still disables reuse" test "$st_pr|$([[ -e "$REPO/build/logs/R1.check.json" ]] && echo stamp || echo none)|$(wc -l <"$T/regen.count" | tr -d ' ')" = "0|none|2"

# 9. Empty check_ignore_paths keeps today's behaviour (dirty STATUS blocks stamp, committed STATUS forces rerun).
setup_check_repo empty-dirty "echo run >> $T/empty-dirty.count; echo CHECK-OK" ""
printf 'pm edit\n' >>"$REPO/docs/STATUS.md"
(cd "$REPO" && agent-task check R1 >/dev/null 2>"$T/empty-dirty.chk.err"); st_chk=$?
[[ ! -e "$REPO/build/logs/R1.check.json" ]]; no_stamp=$?
git -C "$REPO" checkout -q -- docs/STATUS.md
(cd "$REPO" && agent-task pr R1 >/dev/null); st_pr=$?
result "empty check_ignore_paths blocks stamp on dirty STATUS.md" test "$st_chk|$no_stamp|$st_pr|$(wc -l <"$T/empty-dirty.count" | tr -d ' ')" = "0|0|0|2"

setup_check_repo empty-commit "echo run >> $T/empty-commit.count; echo CHECK-OK" ""
(cd "$REPO" && agent-task check R1 >/dev/null)
printf 'pm edit\n' >>"$REPO/docs/STATUS.md"
git -C "$REPO" commit -qam 'status commit'
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/empty-commit.pr.err"); st_pr=$?
result "empty check_ignore_paths forces rerun on committed STATUS.md" test "$st_pr|$(wc -l <"$T/empty-commit.count" | tr -d ' ')|$(grep -c 'reusing check' "$T/empty-commit.pr.err")" = "0|2|0"

# 10. Direct helper check for dirty ignored vs dirty non-ignored on pr reuse.
setup_check_repo helper-dirty "echo run >> $T/helper-dirty.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md"]'
(cd "$REPO" && agent-task check R1 >/dev/null)
printf 'dirty status\n' >>"$REPO/docs/STATUS.md"
helper_ign=$(cd "$REPO" && lib="$HERE/lib" safe_file="$HERE/lib/safefile.py" root="$REPO" bash -c 'source "$lib/task-common.sh"; source "$lib/task-check.sh"; check_stamp_reuse "$root" R1.check.json "$(config repo.check)" ""'); helper_ign_st=$?
printf 'dirty file\n' >>"$REPO/file.txt"
(cd "$REPO" && lib="$HERE/lib" safe_file="$HERE/lib/safefile.py" root="$REPO" bash -c 'source "$lib/task-common.sh"; source "$lib/task-check.sh"; check_stamp_reuse "$root" R1.check.json "$(config repo.check)" ""') >/dev/null 2>&1; helper_nonign_st=$?
result "check_stamp_reuse allows dirty ignored path and rejects dirty non-ignored path" test "$helper_ign_st|$helper_nonign_st|$(printf '%s' "$helper_ign" | grep -c 'docs/STATUS.md')" = "0|1|1"

# 11. Workspace mode reuse: ignored commit is reused with skipped path printed; non-ignored forces rerun.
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
# W1 — Workspace reuse
Repo: repos/app · Base: main

## Goal
G

## Acceptance
A
MD
wt=$(cd "$WS" && agent-task start W1 2>/dev/null)
printf 'feature\n' >>"$wt/file.txt"
git -C "$wt" commit -qam feature
(cd "$WS" && agent-task check W1 >/dev/null 2>"$T/ws.chk.err"); ws_chk=$?
printf 'pm update\n' >>"$wt/docs/STATUS.md"
git -C "$wt" commit -qam 'status only'
unset GH_STATE GH_URL
(cd "$WS" && agent-task pr W1 >/dev/null 2>"$T/ws.pr1.err"); ws_pr1=$?
ws_reuse_ok() {
    [[ "$ws_chk|$ws_pr1|$(wc -l <"$T/ws.count" | tr -d ' ')" == "0|0|1" ]] &&
    grep -q 'reusing check for repos/app' "$T/ws.pr1.err" &&
    grep -q 'docs/STATUS.md' "$T/ws.pr1.err"
}
result "workspace pr reuses stamp past ignored commit and reports skipped path" ws_reuse_ok

printf 'uncommitted workspace edit\n' >>"$wt/docs/STATUS.md"
printf 'untracked\n' >"$wt/docs/ignored-new"
(cd "$WS" && agent-task pr W1 >/dev/null 2>"$T/ws.dirty.err"); ws_dirty=$?
result "workspace pr reuses check with dirty ignored file without committing it" test "$ws_dirty|$(wc -l <"$T/ws.count" | tr -d ' ')|$(grep -c 'reusing check for' "$T/ws.dirty.err")|$(git -C "$wt" status --porcelain -- docs/STATUS.md)|$(git -C "$wt" show HEAD:docs/STATUS.md | tail -1)" = "0|1|1| M docs/STATUS.md|pm update"
git -C "$wt" checkout -q -- docs/STATUS.md
rm "$wt/docs/ignored-new"

printf 'more code\n' >>"$wt/file.txt"
git -C "$wt" commit -qam 'code change'
export GH_STATE=OPEN GH_URL=https://example.test/pr/1
(cd "$WS" && agent-task pr W1 >/dev/null 2>"$T/ws.pr2.err"); ws_pr2=$?
result "workspace pr reruns check after non-ignored commit" test "$ws_pr2|$(wc -l <"$T/ws.count" | tr -d ' ')|$(grep -c 'reusing check for' "$T/ws.pr2.err")" = "0|2|0"

if [[ $FAIL == 0 ]]; then echo "PASS check-reuse"; else exit 1; fi
