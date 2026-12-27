#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Offline acceptance tests for brief headers and workspace task worktrees.
export AGENT_NOTIFY=0
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"
T="$(cd "$T" && pwd -P)"
export AGENT_RUNS_DIR="$T/runs"
trap 'rm -rf "$T"' EXIT
FAIL=0

result() {
    local label=$1
    shift
    if "$@"; then echo "ok   $label"; else echo "FAIL $label"; FAIL=1; fi
}

status_of() {
    local status=0
    "$@" >/dev/null 2>&1 || status=$?
    printf '%s\n' "$status"
}

FAKEBIN="$T/fakebin"; mkdir -p "$FAKEBIN"
export GH_LOG="$T/gh.log" GH_BODY_LOG="$T/gh-body.log"
: >"$GH_LOG"; : >"$GH_BODY_LOG"
export PATH="$FAKEBIN:$PATH"
cat >"$FAKEBIN/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    if [[ ${args[i]} == --body-file ]]; then cat "${args[i+1]}" >>"$GH_BODY_LOG"; fi
done
if [[ $1 == pr && $2 == view ]]; then
    if [[ "$*" == *headRefOid* ]]; then [[ -n ${GH_STATE:-} ]] || exit 1; echo "$GH_STATE ${GH_HEAD:-}"
    elif [[ "$*" == *state* ]]; then [[ -n ${GH_STATE:-} ]] || exit 1; echo "$GH_STATE"
    elif [[ "$*" == *url* ]]; then [[ -n ${GH_URL:-} ]] || exit 1; echo "$GH_URL"
    fi
elif [[ $1 == pr && $2 == create ]]; then echo "https://example.test/pr/1"
elif [[ $1 == pr && $2 == edit ]]; then :
fi
GH
chmod +x "$FAKEBIN/gh"

WS="$T/workspace"; mkdir -p "$WS/docs/tasks" "$WS/origins"
write_workspace_config() {
    local forge=$1 check=${2:-'echo WORKSPACE-CHECK BASE=$AGENT_TASK_BASE'}
    printf '%s\n' \
        '[workspace]' \
        'repos = ["apps/*", "old/*", "new/*", "wt/*"]' \
        'worktrees_dir = "wt"' \
        '[repo]' \
        "forge = \"$forge\"" \
        'base_branch = "main"' \
        'branch_prefix = "task/"' \
        "check = \"$check\"" \
        '[pm]' \
        'briefs_dir = "docs/tasks"' \
        'attribution = "none"' \
        '[pr]' \
        'body = "full"' >"$WS/.agent-kit.toml"
}
write_workspace_config gitlab

new_workspace_repo() {
    local rel=$1 slug bare seed
    slug=${rel//\//-}; bare="$WS/origins/$slug.git"; seed="$T/seed-$slug"
    mkdir -p "$(dirname "$WS/$rel")"
    git init -q --bare "$bare"
    git init -q -b main "$seed"
    git -C "$seed" config user.email test@example.com
    git -C "$seed" config user.name Test
    printf 'initial\n' >"$seed/file.txt"
    git -C "$seed" add file.txt; git -C "$seed" commit -qm initial
    git -C "$seed" branch dev
    git -C "$seed" switch -q dev
    printf 'dev-only\n' >>"$seed/file.txt"
    git -C "$seed" commit -qam 'dev tip'
    git -C "$seed" switch -q main
    git -C "$seed" remote add origin "$bare"
    git -C "$seed" push -q origin main dev
    git clone -q -b main "$bare" "$WS/$rel"
    git -C "$WS/$rel" config user.email test@example.com
    git -C "$WS/$rel" config user.name Test
}

new_workspace_repo apps/a
new_workspace_repo old/appconfigs
new_workspace_repo new/appconfigs

# Header parser: mixed segments, normalization, list values, and invalid Hotfix.
printf '%s\n' \
    '# T011 — Header' \
    'Version: Reverse proxy re-release (fix) · System: old · Repo: a/b, c/d' \
    'Budget: x · Base: `origin/release-x@5bfd40b5` · Hotfix: no' \
    '' '## Goal' 'Header goal' >"$T/T011.md"
header_json=$(python3 "$HERE/lib/brief.py" "$T/T011.md" --json)
header_default=$(python3 "$HERE/lib/brief.py" "$T/T011.md")
ln -s "$T/T011.md" "$T/T011-link.md"
header_link=$(python3 "$HERE/lib/brief.py" "$T/T011-link.md")
result "brief parser returns normalized T011-style fields" python3 - "$header_json" <<'PY'
import json, sys
value=json.loads(sys.argv[1])
assert value == {"repo":["a/b","c/d"], "base":"release-x", "hotfix":"no", "version":"Reverse proxy re-release (fix)"}
PY
result "brief parser defaults to JSON and follows brief symlinks" test "$header_default,$header_link" = "$header_json,$header_json"
printf '%s\n' 'Hotfix: maybe' '## Goal' >"$T/bad-hotfix.md"
bad_hotfix=$(status_of python3 "$HERE/lib/brief.py" "$T/bad-hotfix.md" --json)
result "brief parser rejects invalid Hotfix" test "$bad_hotfix" = 2
printf '%s\n' 'Base: main' '## Goal' >"$T/no-version.md"
missing_version=$(python3 "$HERE/lib/brief.py" "$T/no-version.md" Version)
bad_file=$(status_of python3 "$HERE/lib/brief.py" "$T/no-such-brief.md" --json)
result "brief parser returns empty missing keys and rejects bad files" test "$missing_version,$bad_file" = ,2
printf '%s\n' 'Repo: ./a/b/, c/d/ · Base: origin/release@row-7' '## Goal' >"$T/normalized.md"
normalized=$(python3 "$HERE/lib/brief.py" "$T/normalized.md")
result "brief parser normalizes Repo paths and arbitrary Base suffixes" python3 - "$normalized" <<'PY'
import json, sys
value=json.loads(sys.argv[1]); assert value["repo"] == ["a/b", "c/d"] and value["base"] == "release"
PY
printf '%s\n' 'Repo: /absolute' '## Goal' >"$T/absolute.md"
printf '%s\n' 'Repo: a/../b' '## Goal' >"$T/parent.md"
absolute_repo=$(status_of python3 "$HERE/lib/brief.py" "$T/absolute.md")
parent_repo=$(status_of python3 "$HERE/lib/brief.py" "$T/parent.md")
template_repo=$(python3 "$HERE/lib/brief.py" "$HERE/skill/pm-core/templates/brief.md" Repo)
result "brief parser rejects unsafe Repo paths and ignores commented template metadata" test "$absolute_repo,$parent_repo,$template_repo" = 2,2,

dev_sha=$(git --git-dir="$WS/origins/apps-a.git" rev-parse refs/heads/dev)
printf '%s\n' \
    '# T1 — Workspace lifecycle' \
    "Version: Row 7 · Repo: apps/a · Base: \`origin/dev@$dev_sha\` · Hotfix: no" \
    '' '## Goal' 'Ship workspace support.' '' '## Acceptance' 'The worktree lifecycle is isolated.' >"$WS/docs/tasks/T1.md"

# Workspace-owned task directories must never be followed through symlinks.
mkdir -p "$T/outside-wt" "$T/outside-tasks"
ln -s "$T/outside-wt" "$WS/wt"
wt_symlink=$(status_of bash -c 'cd "$1" && agent-task start T1' sh "$WS")
rm "$WS/wt"
mkdir -p "$WS/build"
ln -s "$T/outside-tasks" "$WS/build/tasks"
tasks_symlink=$(status_of bash -c 'cd "$1" && agent-task start T1' sh "$WS")
rm "$WS/build/tasks"
result "workspace start refuses worktree and task-state symlink roots" test "$wt_symlink,$tasks_symlink" = 1,1

printf 'dirty main checkout\n' >>"$WS/apps/a/file.txt"
main_head_before=$(git -C "$WS/apps/a" rev-parse HEAD)
main_status_before=$(git -C "$WS/apps/a" status --porcelain)
(cd "$WS" && agent-task start T1 >"$T/start-1.out" 2>"$T/start-1.err"); start1=$?
write_workspace_config github
worktree="$WS/wt/apps.a@task-T1"
fork_point=$(git -C "$worktree" rev-parse HEAD)
git -C "$WS/apps/a" worktree add -q "$T/workspace-base" dev
printf 'advanced\n' >"$T/workspace-base/base-advance.txt"
git -C "$T/workspace-base" add base-advance.txt; git -C "$T/workspace-base" commit -qm 'advance base'; git -C "$T/workspace-base" push -q origin dev
git -C "$WS/apps/a" worktree remove "$T/workspace-base"; git -C "$worktree" fetch -q origin dev
origin_tip=$(git -C "$worktree" rev-parse origin/dev)
main_head_after=$(git -C "$WS/apps/a" rev-parse HEAD)
main_status_after=$(git -C "$WS/apps/a" status --porcelain)
start_ok() {
    [[ $start1 == 0 && -d $worktree && $(git -C "$worktree" branch --show-current) == task/T1 ]] &&
    [[ $(git -C "$worktree" rev-parse HEAD) == "$dev_sha" && $dev_sha != "$main_head_before" ]] &&
    [[ $main_head_before == "$main_head_after" && $main_status_before == "$main_status_after" ]]
}
result "workspace start lazily skips gitlab forge and uses distinct origin/dev" start_ok
result "workspace state records all lifecycle fields" python3 - "$WS/build/tasks/T1.json" "$worktree" <<'PY'
import json, sys
value=json.load(open(sys.argv[1]))
assert value["id"] == "T1" and value["repos"] == [{"repo":"apps/a", "worktree":sys.argv[2]}] and value["base"] == "dev"
assert value["hotfix"] is False and value["version"] == "Row 7"
assert value["branch"] == "task/T1" and value["created"]
PY
(cd "$WS" && agent-task start T1 >"$T/start-2.out" 2>"$T/start-2.err"); start2=$?
result "workspace start is idempotent" sh -c 'test "$1" = 0 && test "$(tail -n 1 "$2")" = "$3"' sh "$start2" "$T/start-2.out" "$worktree"

write_brief() {
    local task=$1 repo=$2 extra=$3 hotfix=${4:-no}
    printf '# %s — Fixture\nRepo: %s · Base: dev · Hotfix: %s%s\n\n## Goal\nG\n\n## Acceptance\nA\n' "$task" "$repo" "$hotfix" "$extra" >"$WS/docs/tasks/$task.md"
}
write_brief O1 old/appconfigs ''
write_brief N1 new/appconfigs ''
(cd "$WS" && agent-task start O1 >/dev/null 2>"$T/o1.err"); o1=$?
(cd "$WS" && agent-task start N1 >/dev/null 2>"$T/n1.err"); n1=$?
result "same-basename repositories get distinct worktree directories" sh -c 'test "$1" = 0 && test "$2" = 0 && test -d "$3" && test -d "$4"' sh "$o1" "$n1" "$WS/wt/old.appconfigs@task-O1" "$WS/wt/new.appconfigs@task-N1"

printf '%s\n' '# M1' 'Repo: apps/a, old/appconfigs · Base: dev' '## Goal' >"$WS/docs/tasks/M1.md"
printf '%s\n' '# X1' 'Repo: apps/a, apps/a · Base: dev' '## Goal' >"$WS/docs/tasks/X1.md"
printf '%s\n' '# U1' 'Repo: unlisted/repo · Base: dev' '## Goal' >"$WS/docs/tasks/U1.md"
printf '%s\n' '# B1' 'Repo: apps/a' '## Goal' >"$WS/docs/tasks/B1.md"
duplicate_repo=$(status_of bash -c 'cd "$1" && agent-task start X1' sh "$WS")
unlisted=$(status_of bash -c 'cd "$1" && agent-task start U1' sh "$WS")
missing_base=$(status_of bash -c 'cd "$1" && agent-task start B1' sh "$WS")
result "workspace start rejects duplicate repos, unlisted repo, and missing Base" test "$duplicate_repo,$unlisted,$missing_base" = 2,2,2
(cd "$WS" && agent-task start M1 >"$T/multi-start-1.out" 2>"$T/multi-start-1.err"); multi_start=$?
cp "$WS/build/tasks/M1.json" "$T/multi-state-before.json"
(cd "$WS" && agent-task start M1 >"$T/multi-start-2.out" 2>"$T/multi-start-2.err"); multi_rerun=$?
multi_start_ok() {
    [[ $multi_start == 0 && $multi_rerun == 0 ]] && cmp -s "$T/multi-start-1.out" "$T/multi-start-2.out" &&
    cmp -s "$T/multi-state-before.json" "$WS/build/tasks/M1.json" &&
    python3 - "$WS/build/tasks/M1.json" "$WS/wt/apps.a@task-M1" "$WS/wt/old.appconfigs@task-M1" <<'PY'
import json, sys
value=json.load(open(sys.argv[1]))
assert value["repos"] == [{"repo":"apps/a","worktree":sys.argv[2]}, {"repo":"old/appconfigs","worktree":sys.argv[3]}]
PY
}
result "multi-repo start creates ordered worktrees and is unchanged on rerun" multi_start_ok

# Host-side workspace setup runs after state creation and is resumable per worktree.
write_setup_config() {
    local setup=$1
    printf '%s\n' \
        '[workspace]' \
        'repos = ["apps/*", "old/*", "new/*", "wt/*"]' \
        'worktrees_dir = "wt"' \
        "setup = \"$setup\"" \
        '[repo]' \
        'forge = "github"' \
        'base_branch = "main"' \
        'branch_prefix = "task/"' \
        '[pm]' \
        'briefs_dir = "docs/tasks"' \
        'attribution = "none"' \
        '[pr]' \
        'body = "full"' >"$WS/.agent-kit.toml"
}
setup_log="$T/setup.log"
setup_cmd='echo $PWD $AGENT_TASK_ID $AGENT_TASK_REPO $AGENT_TASK_BASE >> $SETUP_LOG; echo setup-noise'
result "setup unset" sh -c 'test ! -e "$1" && cmp -s "$2" "$3"' sh "$WS/build/tasks/T1.setup" "$T/start-1.out" "$T/start-2.out"

: >"$setup_log"; export SETUP_LOG="$setup_log"
write_setup_config "$setup_cmd"
write_brief S1 'apps/a, old/appconfigs' ''
(cd "$WS" && agent-task start S1 >"$T/s1.out" 2>"$T/s1.err"); s1=$?
s1a="$WS/wt/apps.a@task-S1"; s1b="$WS/wt/old.appconfigs@task-S1"
setup_runs_ok() {
    [[ $s1 == 0 ]] && test "$(wc -l <"$setup_log")" -eq 2 &&
    grep -Fxq "$s1a S1 apps/a dev" "$setup_log" && grep -Fxq "$s1b S1 old/appconfigs dev" "$setup_log" &&
    grep -Fxq "$s1a" "$WS/build/tasks/S1.setup" && grep -Fxq "$s1b" "$WS/build/tasks/S1.setup" &&
    test "$(cat "$T/s1.out")" = "$s1a"$'\n'"$s1b" && ! grep -q setup-noise "$T/s1.err" &&
    test -f "$WS/build/logs/S1.setup.log" && test "$(grep -c setup-noise "$WS/build/logs/S1.setup.log")" -eq 2 &&
    grep -Fxq "== apps/a ==" "$WS/build/logs/S1.setup.log" &&
    grep -Fxq "== old/appconfigs ==" "$WS/build/logs/S1.setup.log" &&
    grep -Fxq "setup ok: apps/a (log build/logs/S1.setup.log)" "$T/s1.err" &&
    grep -Fxq "setup ok: old/appconfigs (log build/logs/S1.setup.log)" "$T/s1.err"
}
result "setup runs per worktree" setup_runs_ok
(cd "$WS" && agent-task start S1 >"$T/s1-rerun.out" 2>"$T/s1-rerun.err"); s1_rerun=$?
result "setup rerun idempotent" sh -c 'test "$1" = 0 && test "$(wc -l <"$2")" -eq 2' sh "$s1_rerun" "$setup_log"

write_setup_config 'echo $PWD $AGENT_TASK_ID $AGENT_TASK_REPO $AGENT_TASK_BASE >> $SETUP_LOG; case $AGENT_TASK_REPO in apps/a) exit 3;; esac'
write_brief S2 'apps/a, old/appconfigs' ''
(cd "$WS" && agent-task start S2 >"$T/s2.out" 2>"$T/s2.err"); s2=$?
s2a="$WS/wt/apps.a@task-S2"; s2b="$WS/wt/old.appconfigs@task-S2"
setup_failure_ok() {
    [[ $s2 == 1 ]] && grep -q "setup failed in $s2a (exit 3)" "$T/s2.err" &&
    grep -Fxq "setup failed: apps/a (exit 3)" "$T/s2.err" &&
    test "$(tail -n 20 "$WS/build/logs/S2.setup.log" | tail -n 1)" = "== apps/a ==" &&
    test "$(wc -l <"$setup_log")" -eq 3 && test -f "$WS/build/tasks/S2.json" &&
    test -d "$s2a" && test -d "$s2b" && ! grep -Fq "$s2b S2" "$setup_log"
}
result "setup failure stops" setup_failure_ok
write_setup_config "$setup_cmd"
(cd "$WS" && agent-task start S2 >"$T/s2-retry.out" 2>"$T/s2-retry.err"); s2_retry=$?
setup_retry_ok() {
    [[ $s2_retry == 0 ]] && test "$(wc -l <"$setup_log")" -eq 5 &&
    test "$(grep -Fc "$s2a S2" "$setup_log")" -eq 2 && test "$(grep -Fc "$s2b S2" "$setup_log")" -eq 1 &&
    test "$(grep -Fc "$s2a" "$WS/build/tasks/S2.setup")" -eq 1 &&
    test "$(grep -Fc "$s2b" "$WS/build/tasks/S2.setup")" -eq 1
}
result "setup retry" setup_retry_ok

git -C "$s2a" push -q origin task/S2:dev
git -C "$s2b" push -q origin task/S2:dev
(cd "$WS" && agent-task done S2 >/dev/null 2>"$T/s2-done.err"); s2_done=$?
result "done removes setup marker" sh -c 'test "$1" = 0 && test ! -e "$2"' sh "$s2_done" "$WS/build/tasks/S2.setup"

write_workspace_config github
printf '%s\n' '[workspace]' 'repos = ["apps/*"]' 'setup = true' >"$WS/.agent-kit.toml"
bad_setup=$(status_of bash -c 'cd "$1" && python3 "$2/lib/config.py" workspace.setup' sh "$WS" "$HERE")
result "lib/config.py rejects a non-string workspace.setup" test "$bad_setup" = 2
write_workspace_config github

# A later preflight failure must leave every repository untouched.
old_dev=$(git --git-dir="$WS/origins/old-appconfigs.git" rev-parse refs/heads/dev)
git --git-dir="$WS/origins/old-appconfigs.git" update-ref -d refs/heads/dev
git -C "$WS/old/appconfigs" update-ref -d refs/remotes/origin/dev
printf '%s\n' '# P1' 'Repo: apps/a, old/appconfigs · Base: dev' '## Goal' >"$WS/docs/tasks/P1.md"
preflight=$(status_of bash -c 'cd "$1" && agent-task start P1' sh "$WS")
result "multi-repo start preflights all repos before creating any" sh -c 'test "$1" = 1 && test ! -e "$2" && ! git -C "$3" show-ref --verify --quiet refs/heads/task/P1 && test ! -e "$4"' sh "$preflight" "$WS/wt/apps.a@task-P1" "$WS/apps/a" "$WS/build/tasks/P1.json"
git --git-dir="$WS/origins/old-appconfigs.git" update-ref refs/heads/dev "$old_dev"
git -C "$WS/old/appconfigs" fetch -q origin dev
write_brief H1 old/appconfigs ' · Version: Patch' yes
(cd "$WS" && agent-task start H1 >"$T/hotfix.out" 2>"$T/hotfix.err"); hotfix_start=$?
result "workspace hotfix start prints the back-merge choice" sh -c 'test "$1" = 0 && grep -q "hotfix: back-merge/cherry-pick is the user.s call" "$2"' sh "$hotfix_start" "$T/hotfix.out"

# PR refuses dirty/no-ahead worktrees, skips repo.check, and pushes targeting the brief Base; check sets AGENT_TASK_BASE.
write_workspace_config github "touch $T/ws-t1-check-ran; echo WORKSPACE-CHECK BASE=\$AGENT_TASK_BASE"
printf 'dirty\n' >"$worktree/untracked.txt"
dirty_pr=$(status_of bash -c 'cd "$1" && agent-task pr T1' sh "$WS")
rm "$worktree/untracked.txt"
no_ahead=$(status_of bash -c 'cd "$1" && agent-task pr T1' sh "$WS")
printf 'task change\n' >"$worktree/change.txt"
git -C "$worktree" add change.txt; git -C "$worktree" commit -qm change
: >"$GH_LOG"; : >"$GH_BODY_LOG"; unset GH_STATE GH_URL GH_HEAD
(cd "$WS" && agent-task pr T1 >"$T/pr.out" 2>"$T/pr.err"); pr_status=$?
ws_pr_ran_check=no; [[ -e "$T/ws-t1-check-ran" ]] && ws_pr_ran_check=yes
(cd "$WS" && agent-task check T1 >"$T/t1-check.out" 2>"$T/t1-check.err"); t1_check_status=$?
pr_ok() {
    [[ $dirty_pr == 1 && $no_ahead == 1 && $pr_status == 0 && $ws_pr_ran_check == no && $t1_check_status == 0 && -e "$T/ws-t1-check-ran" ]] &&
    grep -q -- '--base dev --head task/T1' "$GH_LOG" && grep -q 'Ship workspace support' "$GH_BODY_LOG" &&
    grep -q 'Row 7' "$GH_BODY_LOG" && ! grep -q WORKSPACE-CHECK "$GH_BODY_LOG" && ! grep -q '^## Check$' "$GH_BODY_LOG" &&
    grep -q WORKSPACE-CHECK "$WS/build/logs/T1.apps__a.check.txt" &&
    grep -q "BASE=$fork_point" "$WS/build/logs/T1.apps__a.check.txt" && ! grep -q "BASE=$origin_tip" "$WS/build/logs/T1.apps__a.check.txt" &&
    git --git-dir="$WS/origins/apps-a.git" show-ref --verify --quiet refs/heads/task/T1
}
result "workspace pr enforces clean/ahead, skips check, and check sets AGENT_TASK_BASE" pr_ok

# Workspace pr skips repo.check even when the configured check would fail.
write_workspace_config github "touch $T/ws-fail-ran; echo ws-fail-line; exit 1"
: >"$GH_BODY_LOG"
(cd "$WS" && agent-task pr T1 >"$T/ws-fail-pr.out" 2>"$T/ws-fail-pr.err"); ws_fail_status=$?
ws_fail_ok() { [[ $ws_fail_status == 0 && ! -e $T/ws-fail-ran ]] && ! grep -q 'ws-fail-line' "$GH_BODY_LOG" && ! grep -q '^## Check$' "$GH_BODY_LOG"; }
result "workspace pr skips failing repo.check and omits Check section" ws_fail_ok

# Restore the shared check command: the L1/D1 cases below expect the plain one.
write_workspace_config github
restored_check=$(cd "$WS" && python3 "$HERE/lib/config.py" repo.check); restored_status=$?
result "workspace check command restored after the skip-check case" test "$restored_status|$restored_check" = "0|echo WORKSPACE-CHECK BASE=\$AGENT_TASK_BASE"

# Workspace check runs manually; pr always skips check, failure, stale heads, selection, and dirty trees.
export GH_STATE=OPEN GH_URL=https://example.test/pr/1
export WS_CHECK_COUNTER="$T/ws-check-counter"
ws_check_cmd='echo run >> $WS_CHECK_COUNTER; echo CHECK-OUTPUT; if test -f fail-marker; then exit 3; fi'
write_workspace_config github "$ws_check_cmd"
ws_fixture() {
    local task=$1
    write_brief "$task" 'apps/a, old/appconfigs' ''
    (cd "$WS" && agent-task start "$task" >/dev/null 2>"$T/$task.start.err") || return
    local wt
    for wt in "$WS/wt/apps.a@task-$task" "$WS/wt/old.appconfigs@task-$task"; do
        printf '%s\n' change >"$wt/task-change"
        git -C "$wt" add task-change && git -C "$wt" commit -qm change || return
    done
}
ws_fixture C1
: >"$WS_CHECK_COUNTER"; : >"$GH_BODY_LOG"
(cd "$WS" && agent-task check C1 >"$T/C1.check" 2>"$T/C1.check.err"); c1check=$?
(cd "$WS" && agent-task pr C1 >"$T/C1.pr" 2>"$T/C1.pr.err"); c1pr=$?
c1_ok() {
    [[ $c1check == 0 && $c1pr == 0 ]] &&
    grep -q '^CHECK PASS C1 apps/a ' "$T/C1.check" && grep -q '^CHECK PASS C1 old/appconfigs ' "$T/C1.check" &&
    [[ ! -e $WS/build/logs/C1.apps__a.check.json && ! -e $WS/build/logs/C1.old__appconfigs.check.json ]] &&
    [[ $(grep -c 'reusing check' "$T/C1.pr.err") == 0 && $(wc -l <"$WS_CHECK_COUNTER" | tr -d ' ') == 2 ]] &&
    ! grep -q CHECK-OUTPUT "$GH_BODY_LOG" && ! grep -q '^## Check$' "$GH_BODY_LOG"
}
result "workspace check prints one verdict per repo and pr skips check" c1_ok

ws_fixture C2
c2a="$WS/wt/apps.a@task-C2"
touch "$c2a/fail-marker"; git -C "$c2a" add fail-marker; git -C "$c2a" commit -qm marker
: >"$WS_CHECK_COUNTER"
(cd "$WS" && agent-task check C2 >"$T/C2.check" 2>"$T/C2.check.err"); c2check=$?
(cd "$WS" && agent-task pr C2 >"$T/C2.pr" 2>"$T/C2.pr.err"); c2pr=$?
c2_ok() {
    [[ $c2check != 0 && $c2pr == 0 ]] &&
    grep -q '^CHECK FAIL C2 apps/a exit 3 ' "$T/C2.check" && grep -q '^CHECK PASS C2 old/appconfigs ' "$T/C2.check" &&
    [[ $(wc -l <"$WS_CHECK_COUNTER" | tr -d ' ') == 2 && $(grep -c 'reusing check' "$T/C2.pr.err") == 0 ]]
}
result "workspace check failure in one repo exits non-zero and pr skips check" c2_ok

ws_fixture C3
: >"$WS_CHECK_COUNTER"
(cd "$WS" && agent-task check C3 >"$T/C3.check" 2>"$T/C3.check.err"); c3check=$?
printf 'new\n' >>"$WS/wt/apps.a@task-C3/task-change"
git -C "$WS/wt/apps.a@task-C3" commit -qam newer
(cd "$WS" && agent-task pr C3 >"$T/C3.pr" 2>"$T/C3.pr.err"); c3pr=$?
c3_ok() { [[ $c3check == 0 && $c3pr == 0 && $(wc -l <"$WS_CHECK_COUNTER" | tr -d ' ') == 2 && $(grep -c 'reusing check' "$T/C3.pr.err") == 0 ]]; }
result "workspace pr skips check even after a new commit" c3_ok

write_brief C4 'apps/a, old/appconfigs' ''
(cd "$WS" && agent-task start C4 >/dev/null 2>"$T/C4.start.err")
printf 'change\n' >"$WS/wt/apps.a@task-C4/task-change"
git -C "$WS/wt/apps.a@task-C4" add task-change; git -C "$WS/wt/apps.a@task-C4" commit -qm change
(cd "$WS" && agent-task check C4 >"$T/C4.check" 2>"$T/C4.check.err"); c4check=$?
write_brief C5 'apps/a, old/appconfigs' ''
(cd "$WS" && agent-task start C5 >/dev/null 2>"$T/C5.start.err")
(cd "$WS" && agent-task check C5 >"$T/C5.check" 2>"$T/C5.check.err"); c5check=$?
c4_ok() { [[ $c4check == 0 && $c5check == 1 ]] && grep -q '^CHECK PASS C4 apps/a ' "$T/C4.check" && grep -q 'skip old/appconfigs: no commits ahead of origin/dev' "$T/C4.check.err" && ! grep -q '^CHECK .* C4 old/appconfigs ' "$T/C4.check" && grep -q 'refusing: no repositories have commits ahead of origin/dev' "$T/C5.check.err"; }
result "workspace check skips repos without commits and refuses when none" c4_ok

ws_fixture C6
printf 'dirty\n' >>"$WS/wt/apps.a@task-C6/task-change"
(cd "$WS" && agent-task check C6 >"$T/C6.check" 2>"$T/C6.check.err"); c6check=$?
c6_ok() { [[ $c6check == 0 && ! -e $WS/build/logs/C6.apps__a.check.json && ! -e $WS/build/logs/C6.old__appconfigs.check.json ]] && grep -q '^CHECK PASS C6 apps/a ' "$T/C6.check" && grep -q '^CHECK PASS C6 old/appconfigs ' "$T/C6.check" && ! grep -q 'not reusable' "$T/C6.check.err"; }
result "workspace check runs on a dirty worktree without reuse warning or stamp" c6_ok
unset GH_STATE GH_URL
write_workspace_config github

# Done preserves unmerged state, then removes only the merged worktree/local branch.
mkdir -p "$AGENT_RUNS_DIR"
printf '[{"title":"PR ready for review: T1"},{"title":"PR ready for review: T10"},{"title":"other"}]\n' >"$AGENT_RUNS_DIR/user-turn.json"
(cd "$WS" && agent-task done T1 >"$T/done-unmerged.out" 2>"$T/done-unmerged.err"); unmerged=$?
unmerged_kept=$([[ -d $worktree && -f $WS/build/tasks/T1.json ]] && echo yes || echo no)
unmerged_notice=$(python3 -c "import json; print(len(json.load(open('$AGENT_RUNS_DIR/user-turn.json'))))")
git -C "$worktree" push -q --force origin task/T1:dev
(cd "$WS" && agent-task done T1 >"$T/done-merged.out" 2>"$T/done-merged.err"); merged=$?
done_ok() {
    [[ $unmerged == 1 && $unmerged_kept == yes && $merged == 0 && ! -e $worktree && ! -e $WS/build/tasks/T1.json ]] &&
    ! git -C "$WS/apps/a" show-ref --verify --quiet refs/heads/task/T1 &&
    git --git-dir="$WS/origins/apps-a.git" show-ref --verify --quiet refs/heads/task/T1
}
result "workspace done proves merge and preserves the remote branch" done_ok
workspace_notice_ok() {
    [[ $unmerged_notice == 3 && $(python3 -c "import json; print([x['title'] for x in json.load(open('$AGENT_RUNS_DIR/user-turn.json'))])") == "['PR ready for review: T10', 'other']" ]]
}
result "workspace done T1 clears its review notice but keeps T10 and other" workspace_notice_ok

# Read-only installed-fixture caches inside workspace worktrees do not block removal.
write_brief C8 'apps/a, old/appconfigs' ''; C8A="$WS/wt/apps.a@task-C8"; C8B="$WS/wt/old.appconfigs@task-C8"
(cd "$WS" && agent-task start C8 >/dev/null 2>"$T/C8.start.err"); c8start=$?
for c8wt in "$C8A" "$C8B"; do
    printf 'build/\n' >"$c8wt/.gitignore"
    mkdir -p "$c8wt/build/test-cache/installed/ro"; printf 'ro\n' >"$c8wt/build/test-cache/installed/ro/release.txt"
    chmod a-w "$c8wt/build/test-cache/installed/ro/release.txt" "$c8wt/build/test-cache/installed/ro" "$c8wt/build/test-cache/installed" "$c8wt/build/test-cache"
    printf 'change\n' >"$c8wt/task-change"; git -C "$c8wt" add .gitignore task-change; git -C "$c8wt" commit -qm change
    git -C "$c8wt" push -q origin task/C8:dev
done
(cd "$WS" && agent-task done C8 >"$T/C8.done.out" 2>"$T/C8.done.err"); c8done=$?
c8_ok() { [[ $c8start == 0 && $c8done == 0 && ! -e $C8A && ! -e $C8B && ! -e $WS/build/tasks/C8.json ]] && ! git -C "$WS/apps/a" show-ref --verify --quiet refs/heads/task/C8 && ! git -C "$WS/old/appconfigs" show-ref --verify --quiet refs/heads/task/C8; }
result "workspace done removes worktrees with read-only test-cache" c8_ok

# Readers retain compatibility with the pre-AK-multi one-repository state shape.
write_brief L1 apps/a ' · Version: Legacy state'
(cd "$WS" && agent-task start L1 >/dev/null 2>"$T/l1-start.err")
lwt="$WS/wt/apps.a@task-L1"
python3 - "$WS/build/tasks/L1.json" <<'PY'
import json, sys
path=sys.argv[1]; value=json.load(open(path)); entry=value.pop("repos")[0]
value.update(entry)
with open(path, "w") as handle: json.dump(value, handle)
PY
printf 'legacy\n' >"$lwt/legacy.txt"; git -C "$lwt" add legacy.txt; git -C "$lwt" commit -qm legacy
unset GH_STATE GH_URL GH_HEAD
(cd "$WS" && agent-task pr L1 >/dev/null 2>"$T/l1-pr.err"); legacy_pr=$?
git -C "$lwt" push -q origin task/L1:dev
# A present malformed repos key must not fall back to the valid legacy fields.
python3 - "$WS/build/tasks/L1.json" "$lwt" <<'PY'
import json, sys
path=sys.argv[1]; value=json.load(open(path)); value.update({"repos":None, "repo":"apps/a", "worktree":sys.argv[2]})
with open(path, "w") as handle: json.dump(value, handle)
PY
(cd "$WS" && agent-task pr L1 >/dev/null 2>"$T/l1-invalid.err"); invalid_repos=$?
python3 - "$WS/build/tasks/L1.json" <<'PY'
import json, sys
path=sys.argv[1]; value=json.load(open(path)); value.pop("repos")
with open(path, "w") as handle: json.dump(value, handle)
PY
(cd "$WS" && agent-task done L1 >/dev/null 2>"$T/l1-done.err"); legacy_done=$?
result "old-shape workspace state still supports pr and done" test "$legacy_pr,$legacy_done" = 0,0
result "present null repos state is refused instead of using legacy keys" sh -c 'test "$1" = 1 && grep -q "invalid task state" "$2"' sh "$invalid_repos" "$T/l1-invalid.err"

# A dirty merged worktree is retained with its branch and state.
write_brief D1 apps/a ' · Version: Dirty cleanup'
(cd "$WS" && agent-task start D1 >/dev/null 2>"$T/d1-start.err")
dwt="$WS/wt/apps.a@task-D1"
printf 'done change\n' >"$dwt/done.txt"; git -C "$dwt" add done.txt; git -C "$dwt" commit -qm done
git -C "$dwt" push -q origin task/D1 task/D1:dev
main_done_head_before=$(git -C "$WS/apps/a" rev-parse HEAD)
main_done_status_before=$(git -C "$WS/apps/a" status --porcelain)

origin_url=$(git -C "$WS/apps/a" remote get-url origin)
git -C "$WS/apps/a" remote set-url origin "$T/missing-origin.git"
(cd "$WS" && agent-task done D1 >"$T/done-fetch.out" 2>"$T/done-fetch.err"); fetch_done=$?
git -C "$WS/apps/a" remote set-url origin "$origin_url"
fetch_done_ok() { [[ $fetch_done == 1 && -d $dwt && -f $WS/build/tasks/D1.json ]] && grep -q 'refusing: cannot fetch apps/a origin/dev' "$T/done-fetch.err"; }
result "workspace done refuses a failed fetch and keeps state" fetch_done_ok

duplicate="$WS/wt/duplicate-D1"
git -C "$WS/apps/a" worktree add --quiet --force "$duplicate" task/D1
(cd "$WS" && agent-task done D1 >"$T/done-duplicate.out" 2>"$T/done-duplicate.err"); duplicate_done=$?
duplicate_done_ok() {
    [[ $duplicate_done == 1 && -d $dwt && -d $duplicate && -f $WS/build/tasks/D1.json ]] &&
    grep -q 'checked out in another worktree' "$T/done-duplicate.err"
}
result "workspace done refuses the state branch in another worktree" duplicate_done_ok
git -C "$WS/apps/a" worktree remove "$duplicate"

printf 'keep me\n' >"$dwt/dirty.txt"
dirty_done=$(status_of bash -c 'cd "$1" && agent-task done D1' sh "$WS")
main_done_head_after=$(git -C "$WS/apps/a" rev-parse HEAD)
main_done_status_after=$(git -C "$WS/apps/a" status --porcelain)
dirty_done_ok() {
    [[ $dirty_done == 1 && -d $dwt && -f $WS/build/tasks/D1.json && $(cat "$dwt/dirty.txt") == 'keep me' ]] &&
    [[ $main_done_head_before == "$main_done_head_after" && $main_done_status_before == "$main_done_status_after" ]] &&
    git -C "$WS/apps/a" show-ref --verify --quiet refs/heads/task/D1
}
result "workspace done preserves dirty file and shared checkout HEAD/status" dirty_done_ok

# Simulate a clean branch move after done preflight but immediately before removal.
rm "$dwt/dirty.txt"
REAL_GIT=$(command -v git); export REAL_GIT MOVE_WT="$dwt"
cat >"$FAKEBIN/git" <<'GIT'
#!/usr/bin/env bash
if [[ $1 == -C && $2 == "$MOVE_WT" && $3 == rev-parse && $4 == HEAD ]]; then
    "$REAL_GIT" -C "$MOVE_WT" reset --hard HEAD^ >/dev/null || exit $?
fi
exec "$REAL_GIT" "$@"
GIT
chmod +x "$FAKEBIN/git"
(cd "$WS" && agent-task done D1 >"$T/d1-changed.out" 2>"$T/d1-changed.err"); changed_tip=$?
rm "$FAKEBIN/git"
result "workspace done refuses a clean branch moved after preflight" sh -c 'test "$1" = 1 && test -d "$2" && test -f "$3" && grep -q "apps/a worktree HEAD changed after preflight" "$4"' sh "$changed_tip" "$dwt" "$WS/build/tasks/D1.json" "$T/d1-changed.err"

# A stacked task: its base task/<other> exists only until that MR merges, then the branch is deleted on origin.
stacked_task() { # ID -> prints the worktree
    local task=$1 inner="task/STACK-$1"
    git -C "$WS/apps/a" fetch -q origin dev
    git -C "$WS/apps/a" branch -f "$inner" origin/dev >/dev/null 2>&1
    git -C "$WS/apps/a" push -q origin "$inner" >/dev/null 2>&1
    printf '%s\n' "# $task — Stacked" "Repo: apps/a · Base: $inner" '' '## Goal' 'G' '' '## Acceptance' 'A' >"$WS/docs/tasks/$task.md"
    (cd "$WS" && agent-task start "$task" >/dev/null 2>"$T/$task-start.err")
    printf '%s\n' "$WS/wt/apps.a@task-$task"
}
drop_stacked_base() { # ID: the base MR merged into dev and origin deleted the task branch
    local inner="task/STACK-$1"
    git --git-dir="$WS/origins/apps-a.git" update-ref -d "refs/heads/$inner"
    git -C "$WS/apps/a" update-ref -d "refs/remotes/origin/$inner" 2>/dev/null || true
    git -C "$WS/apps/a" branch -D "$inner" >/dev/null 2>&1 || true
}

spwt=$(stacked_task SP)
printf 'stacked change\n' >"$spwt/stacked.txt"; git -C "$spwt" add stacked.txt; git -C "$spwt" commit -qm stacked
drop_stacked_base SP
git -C "$spwt" fetch -q origin dev
: >"$GH_LOG"; unset GH_STATE GH_URL GH_HEAD
(cd "$WS" && agent-task pr SP >"$T/sp-pr-hint.out" 2>"$T/sp-pr-hint.err"); sp_pr_hint=$?
sp_hint_ok() { [[ $sp_pr_hint == 1 ]] && grep -q 'if the base MR was merged and deleted, rerun with --base <branch>' "$T/sp-pr-hint.err"; }
result "stacked pr without --base names the retarget flag" sp_hint_ok
(cd "$WS" && agent-task pr SP --base dev >"$T/sp-pr.out" 2>"$T/sp-pr.err"); sp_pr=$?
sp_base=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["base"])' "$WS/build/tasks/SP.json")
sp_rewrite_ok() { [[ $sp_pr == 0 && $sp_base == dev ]] && grep -q -- '--base dev --head task/SP' "$GH_LOG"; }
result "stacked pr --base retargets and rewrites the recorded base" sp_rewrite_ok
git -C "$spwt" push -q origin task/SP:dev
(cd "$WS" && agent-task done SP >"$T/sp-done.out" 2>"$T/sp-done.err"); sp_done=$?
result "stacked done accepts the retargeted base" sh -c 'test "$1" = 0 && test ! -e "$2" && test ! -e "$3"' sh "$sp_done" "$spwt" "$WS/build/tasks/SP.json"

sdwt=$(stacked_task SD)
printf 'stacked change\n' >"$sdwt/stacked.txt"; git -C "$sdwt" add stacked.txt; git -C "$sdwt" commit -qm stacked
git -C "$sdwt" push -q origin task/SD task/SD:dev
drop_stacked_base SD
git -C "$sdwt" fetch -q origin dev
(cd "$WS" && agent-task done SD >"$T/sd-hint.out" 2>"$T/sd-hint.err"); sd_hint=$?
sd_hint_ok() {
    [[ $sd_hint == 1 && -d $sdwt && -f $WS/build/tasks/SD.json ]] &&
    grep -q 'refusing: cannot fetch apps/a origin/task/STACK-SD; if the base MR was merged and deleted, rerun with --base <branch>' "$T/sd-hint.err"
}
result "done fails with hint without --base" sd_hint_ok
sd_bad_parent=$(status_of bash -c 'cd "$1" && agent-task done SD --base ../bad' sh "$WS")
sd_bad_dash=$(status_of bash -c 'cd "$1" && agent-task done SD --base -x' sh "$WS")
sd_bad_star=$(status_of bash -c 'cd "$1" && agent-task start SD --base dev' sh "$WS")
sd_bad_ok() {
    [[ $sd_bad_parent == 2 && $sd_bad_dash == 2 && $sd_bad_star == 2 && -d $sdwt && -f $WS/build/tasks/SD.json ]] &&
    [[ $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["base"])' "$WS/build/tasks/SD.json") == task/STACK-SD ]]
}
result "base flag rejects bad name" sd_bad_ok
(cd "$WS" && agent-task done SD --base dev >"$T/sd-done.out" 2>"$T/sd-done.err"); sd_done=$?
sd_done_ok() { [[ $sd_done == 0 && ! -e $sdwt && ! -e $WS/build/tasks/SD.json ]]; }
result "done --base overrides deleted stacked base" sd_done_ok

# Repo mode honors Base from the brief for start, PR, and done; Repo is rejected.
R="$T/repo-mode"; RB="$T/repo-mode.git"
git init -q --bare "$RB"; git init -q -b main "$R"
git -C "$R" config user.email test@example.com; git -C "$R" config user.name Test
printf 'initial\n' >"$R/file.txt"; git -C "$R" add file.txt; git -C "$R" commit -qm initial
repo_main_sha=$(git -C "$R" rev-parse HEAD)
git -C "$R" branch dev; git -C "$R" switch -q dev
printf 'repo dev tip\n' >>"$R/file.txt"; git -C "$R" commit -qam 'repo dev tip'
repo_dev_sha=$(git -C "$R" rev-parse HEAD)
git -C "$R" switch -q main
git -C "$R" remote add origin "$RB"; git -C "$R" push -q origin main dev
git -C "$R" fetch -q origin; git -C "$R" branch --set-upstream-to=origin/dev dev >/dev/null
mkdir -p "$R/docs/tasks"
printf '%s\n' '# R1 — Repo Base' 'Base: origin/dev@release-row · Hotfix: maybe · Version: ignored here' '' '## Goal' 'Repo goal' >"$R/docs/tasks/R1.md"
git -C "$R" switch -q dev
(cd "$R" && agent-task start R1 >/dev/null 2>"$T/repo-start.err"); repo_start=$?
repo_start_parent=$(git -C "$R" rev-parse HEAD^)
printf 'repo change\n' >"$R/repo.txt"; git -C "$R" add repo.txt; git -C "$R" commit -qm change
: >"$GH_LOG"; unset GH_STATE GH_URL GH_HEAD
mkdir -p "$T/repo-pr-tmp"
(cd "$R" && TMPDIR="$T/repo-pr-tmp" agent-task pr R1 >/dev/null 2>"$T/repo-pr.err"); repo_pr=$?
git -C "$R" push -q origin task/R1:dev
(cd "$R" && agent-task done R1 >/dev/null 2>"$T/repo-done.err"); repo_done=$?
git -C "$R" switch -q dev
mkdir -p "$R/docs/tasks"

# A repo-mode PR failure from history must still remove its temporary brief file.
git -C "$R" switch -qc task/R3
printf '%s\n' '# R3 — Temp cleanup' 'Repo: apps/a · Base: dev' '## Goal' >"$R/docs/tasks/R3.md"
git -C "$R" add docs/tasks/R3.md; git -C "$R" commit -qm 'R3 brief'
rm "$R/docs/tasks/R3.md"; git -C "$R" add -u; git -C "$R" commit -qm 'R3 remove brief'
mkdir -p "$T/repo-fail-tmp"
repo_temp_failure=0
(cd "$R" && TMPDIR="$T/repo-fail-tmp" agent-task pr R3 >/dev/null 2>"$T/repo-fail.err") || repo_temp_failure=$?
repo_temp_count=$(find "$T/repo-fail-tmp" -mindepth 1 -maxdepth 1 | wc -l)
git -C "$R" switch -q dev
mkdir -p "$R/docs/tasks"
printf '%s\n' '# R2 — Wrong mode' 'Repo: apps/a · Base: dev' '## Goal' >"$R/docs/tasks/R2.md"
repo_header=$(status_of bash -c 'cd "$1" && agent-task start R2' sh "$R")
repo_mode_ok() {
    [[ $repo_start == 0 && $repo_pr == 0 && $repo_done == 0 && $repo_header == 2 ]] &&
    [[ $repo_start_parent == "$repo_dev_sha" && $repo_dev_sha != "$repo_main_sha" ]] &&
    grep -q -- '--base dev --head task/R1' "$GH_LOG"
}
if ! repo_mode_ok; then
    for var in repo_start repo_pr repo_done repo_header; do
        eval "value=\$$var"
        want=0; [[ $var == repo_header ]] && want=2
        [[ $value == "$want" ]] || printf '  %s=%s (want %s)\n' "$var" "$value" "$want"
    done
    [[ $repo_start_parent == "$repo_dev_sha" ]] || printf '  repo_start_parent=%s (want %s)\n' "$repo_start_parent" "$repo_dev_sha"
    [[ $repo_dev_sha != "$repo_main_sha" ]] || printf '  repo_dev_sha=%s (want distinct from %s)\n' "$repo_dev_sha" "$repo_main_sha"
    grep -q -- '--base dev --head task/R1' "$GH_LOG" || printf '  GH_LOG missing --base dev --head task/R1\n'
    tail -10 "$T/repo-done.err" 2>/dev/null || true
fi
result "repo mode reads only Base, starts at distinct dev, and rejects Repo" repo_mode_ok
if [[ $repo_temp_failure,$repo_temp_count != 2,0 ]]; then
    printf '  repo_temp_failure=%s (want 2)\n  repo_temp_count=%s (want 0)\n' "$repo_temp_failure" "$repo_temp_count"
    tail -10 "$T/repo-fail.err" 2>/dev/null || true
    find "$T/repo-fail-tmp" -mindepth 1 -maxdepth 1 -print
fi
result "repo-mode temporary brief is removed after metadata failure" test "$repo_temp_failure,$repo_temp_count" = 2,0

# Repo mode: --base wins over the brief's Base for that call and is not persisted anywhere.
printf '%s\n' '# R4 — Override' 'Base: dev' '## Goal' >"$R/docs/tasks/R4.md"
(cd "$R" && agent-task start R4 >/dev/null 2>"$T/repo-override-start.err"); repo_override_start=$?
printf 'override change\n' >"$R/override.txt"; git -C "$R" add override.txt; git -C "$R" commit -qm override
: >"$GH_LOG"; unset GH_STATE GH_URL GH_HEAD
(cd "$R" && agent-task pr R4 --base main >/dev/null 2>"$T/repo-override-pr.err"); repo_override_pr=$?
# done switches to the base and pulls it, so main needs an upstream like the fixture's dev.
git -C "$R" branch --set-upstream-to=origin/main main >/dev/null 2>&1
git -C "$R" push -q origin task/R4:main
(cd "$R" && agent-task done R4 --base main >/dev/null 2>"$T/repo-override-done.err"); repo_override_done=$?
repo_override_ok() {
    [[ $repo_override_start == 0 && $repo_override_pr == 0 && $repo_override_done == 0 ]] &&
    grep -q -- '--base main --head task/R4' "$GH_LOG" && ! grep -q -- '--base dev --head task/R4' "$GH_LOG" &&
    ! git -C "$R" show-ref --verify --quiet refs/heads/task/R4
}
if ! repo_override_ok; then
    for var in repo_override_start repo_override_pr repo_override_done; do
        eval "value=\$$var"
        printf '  %s=%s (want 0)\n' "$var" "$value"
    done
    grep -q -- '--base main --head task/R4' "$GH_LOG" || printf '  GH_LOG missing --base main --head task/R4\n'
    ! grep -q -- '--base dev --head task/R4' "$GH_LOG" || printf '  GH_LOG contains unexpected --base dev --head task/R4\n'
    ! git -C "$R" show-ref --verify --quiet refs/heads/task/R4 || printf '  task/R4 branch still exists\n'
    for err in "$T"/repo-override-*.err; do printf '  %s:\n' "$err"; tail -10 "$err" 2>/dev/null || true; done
fi
result "repo-mode --base overrides the brief base for pr and done" repo_override_ok
git -C "$R" switch -q dev

# Single-repo worktrees sync .venv with uv when pyproject.toml and uv.lock are present.
new_venv_repo() {
    local name=$1 task_id=$2 dir="$T/$1" bare="$T/$1.git"
    git init -q --bare "$bare"
    git init -q -b main "$dir"
    git -C "$dir" config user.email test@example.com
    git -C "$dir" config user.name Test
    printf 'initial\n' >"$dir/file.txt"
    printf '[project]\nname = "fixture"\n' >"$dir/pyproject.toml"
    printf 'version = 1\n' >"$dir/uv.lock"
    mkdir -p "$dir/docs/tasks"
    printf '# %s — Venv\n\n## Goal\nG\n' "$task_id" >"$dir/docs/tasks/$task_id.md"
    git -C "$dir" add .
    git -C "$dir" commit -qm initial
    git -C "$dir" remote add origin "$bare"
    git -C "$dir" push -q origin main
    git -C "$dir" fetch -q origin main
}
UVBIN="$T/uvbin"; mkdir -p "$UVBIN"
export UV_LOG="$T/uv.log"
cat >"$UVBIN/uv" <<'UV'
#!/usr/bin/env bash
printf '%s|%s\n' "$*" "$PWD" >>"$UV_LOG"
[[ -n ${UV_FAIL:-} ]] && exit "$UV_FAIL"
mkdir -p .venv; printf 'ok\n' >.venv/marker
UV
chmod +x "$UVBIN/uv"

new_venv_repo venv-synced V1
: >"$UV_LOG"
(cd "$T/venv-synced" && PATH="$UVBIN:$PATH" agent-task start V1 --worktree >"$T/venv-synced.out" 2>"$T/venv-synced.err"); vs_status=$?
vs_wt="$T/venv-synced-V1"
venv_synced_ok() {
    [[ $vs_status == 0 && -d $vs_wt && -f $vs_wt/.venv/marker ]] &&
    grep -Fq 'venv: synced' "$T/venv-synced.err" &&
    test "$(wc -l <"$UV_LOG")" -eq 1 &&
    grep -Fxq "sync --frozen|$vs_wt" "$UV_LOG"
}
result "worktree start syncs venv with uv" venv_synced_ok

new_venv_repo venv-missing V2
nouv_path=""
OLDIFS=$IFS; IFS=:
for d in $PATH; do
    [[ -x $d/uv ]] && continue
    nouv_path="${nouv_path:+$nouv_path:}$d"
done
IFS=$OLDIFS
mkdir -p "$T/home-nouv"
(cd "$T/venv-missing" && HOME="$T/home-nouv" PATH="$nouv_path" agent-task start V2 --worktree >"$T/venv-missing.out" 2>"$T/venv-missing.err"); vm_status=$?
vm_wt="$T/venv-missing-V2"
venv_missing_ok() {
    [[ $vm_status == 0 && -d $vm_wt && ! -e $vm_wt/.venv ]] &&
    grep -Fq 'venv: skipped (uv not found)' "$T/venv-missing.err"
}
result "worktree start skips venv when uv is missing" venv_missing_ok

new_venv_repo venv-nopy V3
git -C "$T/venv-nopy" rm -q pyproject.toml uv.lock
git -C "$T/venv-nopy" commit -qm 'drop uv files'
git -C "$T/venv-nopy" push -q origin main
: >"$UV_LOG"
(cd "$T/venv-nopy" && PATH="$UVBIN:$PATH" agent-task start V3 --worktree >"$T/venv-nopy.out" 2>"$T/venv-nopy.err"); vn_status=$?
vn_wt="$T/venv-nopy-V3"
venv_nopy_ok() {
    [[ $vn_status == 0 && -d $vn_wt && ! -e $vn_wt/.venv ]] &&
    test ! -s "$UV_LOG" && ! grep -Fq 'venv:' "$T/venv-nopy.err"
}
result "worktree start without pyproject/uv.lock is unchanged" venv_nopy_ok

new_venv_repo venv-fail V4
: >"$UV_LOG"
(cd "$T/venv-fail" && PATH="$UVBIN:$PATH" UV_FAIL=7 agent-task start V4 --worktree >"$T/venv-fail.out" 2>"$T/venv-fail.err"); vf_status=$?
vf_wt="$T/venv-fail-V4"
venv_fail_ok() {
    [[ $vf_status == 0 && -d $vf_wt ]] &&
    grep -Fq 'venv: skipped (uv sync failed: exit 7)' "$T/venv-fail.err"
}
result "failed uv sync does not fail worktree start" venv_fail_ok

# Workspace short body (default pr.body=short) keeps Version, Hotfix, Linked MRs, and omits Check/Acceptance.
printf '%s\n' \
    '[workspace]' \
    'repos = ["apps/*", "old/*", "new/*", "wt/*"]' \
    'worktrees_dir = "wt"' \
    '[repo]' \
    'forge = "github"' \
    'base_branch = "main"' \
    'branch_prefix = "task/"' \
    "check = \"touch $T/ws-short-check-ran; echo WS-SHORT-NOISY\"" \
    '[pm]' \
    'briefs_dir = "docs/tasks"' \
    'attribution = "none"' >"$WS/.agent-kit.toml"
printf '%s\n' \
    '# WS1 — Short workspace body' \
    'Repo: apps/a, old/appconfigs · Base: dev · Hotfix: yes · Version: Release 9 · Device check: user' \
    '' \
    '## Goal' \
    'Deliver concise workspace MR descriptions. Second sentence omitted.' \
    '' \
    '## Acceptance' \
    'Long acceptance omitted from short body.' >"$WS/docs/tasks/WS1.md"
(cd "$WS" && agent-task start WS1 >/dev/null 2>"$T/ws1-start.err"); ws1_start=$?
WSA="$WS/wt/apps.a@task-WS1"; WSB="$WS/wt/old.appconfigs@task-WS1"
printf 'a\n' >"$WSA/a-short.txt"; git -C "$WSA" add a-short.txt; git -C "$WSA" commit -qm a-short
printf 'b\n' >"$WSB/b-short.txt"; git -C "$WSB" add b-short.txt; git -C "$WSB" commit -qm b-short
mkdir -p "$WS/build/logs"
cat >"$WS/build/logs/WS1.chain.md" <<'CHAIN'
# Chain WS1
Reviewer: `agent-deepseek WS1-review`
Verdict: PASS
Verify PASS: bash test/task-ws.sh
CHAIN
: >"$GH_BODY_LOG"; export GH_STATE=OPEN GH_URL=https://example.test/pr/1; unset GH_HEAD
(cd "$WS" && agent-task pr WS1 >"$T/ws1-pr.out" 2>"$T/ws1-pr.err"); ws1_pr=$?
unset GH_STATE GH_URL
ws_short_ok() {
    [[ $ws1_start == 0 && $ws1_pr == 0 && ! -e $T/ws-short-check-ran ]] &&
    grep -Fq 'Deliver concise workspace MR descriptions.' "$GH_BODY_LOG" &&
    ! grep -Fq 'Second sentence omitted.' "$GH_BODY_LOG" &&
    grep -Fq '**Checks:** review agent-deepseek PASS · Verify 1 PASS' "$GH_BODY_LOG" &&
    ! grep -Fq 'check PASS' "$GH_BODY_LOG" &&
    grep -Fq '**Owner check:** user' "$GH_BODY_LOG" &&
    grep -Fq '**Version:** Release 9' "$GH_BODY_LOG" &&
    grep -Fq '**Hotfix:** Back-merge/cherry-pick is the user'\''s call.' "$GH_BODY_LOG" &&
    grep -Fq 'Brief: docs/tasks/WS1.md · logs: build/logs/WS1.*' "$GH_BODY_LOG" &&
    grep -Fq '## Linked MRs' "$GH_BODY_LOG" &&
    grep -Fq -- '- apps/a: https://' "$GH_BODY_LOG" &&
    grep -Fq -- '- old/appconfigs: https://' "$GH_BODY_LOG" &&
    grep -Fxq '  (this MR)' "$GH_BODY_LOG" &&
    ! grep -Fq 'WS-SHORT-NOISY' "$GH_BODY_LOG" &&
    ! grep -Fq '## Check' "$GH_BODY_LOG" &&
    ! grep -Fq '## Acceptance' "$GH_BODY_LOG"
}
result "workspace short PR body keeps Version, Hotfix, Linked MRs and omits Check/Acceptance" ws_short_ok

exit "$FAIL"
