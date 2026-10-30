#!/usr/bin/env bash
# Offline GitLab adapter and workspace lifecycle acceptance tests.
export AGENT_NOTIFY=0
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; T="$(cd "$T" && pwd -P)"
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
export GLAB_LOG="$T/glab.log" GLAB_BODY_LOG="$T/glab-body.log" GLAB_NOTE_LOG="$T/glab-note.log"
export GLAB_MR_FILE="$T/glab-mr" GLAB_SHA_FILE="$T/glab-sha"
: >"$GLAB_LOG"; : >"$GLAB_BODY_LOG"; : >"$GLAB_NOTE_LOG"
cat >"$FAKEBIN/glab" <<'GLAB'
#!/usr/bin/env bash
printf '%s\t%s\n' "$PWD" "$*" >>"$GLAB_LOG"
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    if [[ ${args[i]} == --description-file ]]; then cat "${args[i+1]}" >>"$GLAB_BODY_LOG"; fi
    if [[ ${args[i]} == -m ]]; then printf '%s\n' "${args[i+1]}" >>"$GLAB_NOTE_LOG"; fi
done
if [[ $1 == auth && $2 == status ]]; then exit 0; fi
if [[ $1 == mr && $2 == create ]]; then printf 'opened\n' >"$GLAB_MR_FILE"; exit 0; fi
if [[ $1 == mr && $2 == update ]]; then exit 0; fi
if [[ $1 == mr && $2 == note ]]; then exit 0; fi
if [[ $1 == mr && $2 == view ]]; then
    state=${GLAB_STATE:-}; [[ -n $state ]] || state=$(cat "$GLAB_MR_FILE" 2>/dev/null) || exit 1
    sha=${GLAB_SHA:-}; [[ -n $sha ]] || sha=$(cat "$GLAB_SHA_FILE" 2>/dev/null || true)
    printf '{"state":"%s","web_url":"https://git.example.org/group/project/-/merge_requests/7","sha":"%s","iid":7,"draft":true}\n' "$state" "$sha"
    exit 0
fi
exit 2
GLAB
chmod +x "$FAKEBIN/glab"
export PATH="$FAKEBIN:$HERE/bin:$PATH"

WS="$T/workspace"; REPO="$WS/apps/a"; BARE="$WS/origins/a.git"; SEED="$T/seed"
mkdir -p "$WS/docs/tasks" "$WS/origins" "$WS/apps"
git init -q --bare "$BARE"
git init -q -b main "$SEED"
git -C "$SEED" config user.email test@example.com; git -C "$SEED" config user.name Test
printf 'main\n' >"$SEED/file.txt"; git -C "$SEED" add file.txt; git -C "$SEED" commit -qm main
git -C "$SEED" switch -qc dev; printf 'dev\n' >>"$SEED/file.txt"; git -C "$SEED" commit -qam dev
git -C "$SEED" remote add origin "$BARE"; git -C "$SEED" push -q origin main dev
git clone -q -b dev "$BARE" "$REPO"
git -C "$REPO" config user.email test@example.com; git -C "$REPO" config user.name Test
cat >"$WS/.agent-kit.toml" <<'CFG'
[workspace]
repos = ["apps/*", "wt/*"]
worktrees_dir = "wt"
[repo]
forge = "gitlab"
base_branch = "main"
branch_prefix = "task/"
check = "printf GITLAB-CHECK"
[pm]
briefs_dir = "docs/tasks"
attribution = "none"
[review]
post = "summary"
label = "AI review"
CFG
printf '%s\n' '# T1 — GitLab lifecycle' 'Repo: apps/a · Base: dev · Hotfix: no' '' '## Goal' 'Open a draft MR.' '' '## Acceptance' 'GitLab lifecycle works.' >"$WS/docs/tasks/T1.md"
(cd "$WS" && agent-task start T1 >/dev/null)
WT="$WS/wt/apps.a@task-T1"
printf 'one\n' >"$WT/change.txt"; git -C "$WT" add change.txt; git -C "$WT" commit -qm one
: >"$GLAB_LOG"
(cd "$WS" && agent-task pr T1 >"$T/pr1.out" 2>"$T/pr1.err"); pr1=$?
printf 'two\n' >>"$WT/change.txt"; git -C "$WT" commit -qam two
(cd "$WS" && agent-task pr T1 >"$T/pr2.out" 2>"$T/pr2.err"); pr2=$?

create_update_ok() {
    [[ $pr1 == 0 && $pr2 == 0 ]] &&
    [[ $(grep -c $'\tmr create ' "$GLAB_LOG") == 1 ]] && [[ $(grep -c $'\tmr update ' "$GLAB_LOG") == 1 ]] &&
    grep -q -- 'mr create --draft --source-branch task/T1 --target-branch dev' "$GLAB_LOG" &&
    grep -q -- '--remove-source-branch --yes' "$GLAB_LOG" &&
    grep -q -- 'mr update task/T1 --title Draft: T1 — GitLab lifecycle --description-file' "$GLAB_LOG" &&
    ! grep -Eq -- '--ready|mr update .*--draft' "$GLAB_LOG" &&
    grep -q 'https://git.example.org/group/project/-/merge_requests/7' "$T/pr1.out"
}
result "workspace pr creates Draft MR then updates title and description" create_update_ok

cwd_ok() {
    awk -F '\t' -v wt="$WT" '$2 !~ /^auth status/ && $1 != wt { exit 1 }' "$GLAB_LOG"
}
result "all workspace glab calls run from the task worktree" cwd_ok

# Adapter state mapping, missing behavior, and squash head use canned JSON only.
state_mapping_ok() {
    local state actual
    source "$HERE/lib/forge-gitlab.sh"
    for state in opened merged closed locked; do
        actual=$(cd "$WT" && GLAB_STATE=$state forge_pr_state task/T1) || return 1
        case $state:$actual in opened:OPEN|merged:MERGED|closed:CLOSED|locked:CLOSED) ;; *) return 1 ;; esac
    done
    rm -f "$GLAB_MR_FILE"
    (cd "$WT" && unset GLAB_STATE && forge_pr_state missing >/dev/null 2>&1) && return 1
    return 0
}
result "adapter maps opened, merged, closed, locked and fails for missing MR" state_mapping_ok

tip=$(git -C "$WT" rev-parse HEAD); printf 'opened\n' >"$GLAB_MR_FILE"; printf '%s\n' "$tip" >"$GLAB_SHA_FILE"
(cd "$WS" && agent-task done T1 >"$T/done-open.out" 2>"$T/done-open.err"); done_open=$?
kept=$([[ -d $WT && -f $WS/build/tasks/T1.json ]] && echo yes || echo no)
printf 'merged\n' >"$GLAB_MR_FILE"
(cd "$WS" && agent-task done T1 >"$T/done-merged.out" 2>"$T/done-merged.err"); done_merged=$?
done_ok() {
    [[ $done_open == 1 && $kept == yes && $done_merged == 0 && ! -e $WT && ! -e $WS/build/tasks/T1.json ]] &&
    grep -q 'not merged into dev' "$T/done-open.err"
}
result "workspace done keeps opened MR and accepts squash-merged head sha" done_ok

# Review posting is exercised in a repository because the lifecycle worktree is now removed.
R="$T/review-repo"; git clone -q -b dev "$BARE" "$R"
git -C "$R" config user.email test@example.com; git -C "$R" config user.name Test
write_review_config() {
    local post=$1 host=${2:-} host_line=
    if [[ -n $host ]]; then host_line="forge_host = \"$host\""; fi
    cat >"$R/.agent-kit.toml" <<CFG
[repo]
forge = "gitlab"
base_branch = "dev"
$host_line
[review]
post = "$post"
label = "AI review"
CFG
}
write_review_config summary
printf 'file.txt:1 — review finding\n' >"$T/findings.txt"
: >"$GLAB_NOTE_LOG"; printf 'opened\n' >"$GLAB_MR_FILE"
(cd "$R" && agent-review task/T1 "$T/findings.txt" >"$T/summary.out" 2>"$T/summary.err"); summary=$?
write_review_config inline
(cd "$R" && agent-review task/T1 "$T/findings.txt" >"$T/inline.out" 2>"$T/inline.err"); inline=$?
review_ok() {
    [[ $summary == 0 && $inline == 0 && $(grep -c 'review finding' "$GLAB_NOTE_LOG") == 2 ]] &&
    grep -q 'https://git.example.org/group/project/-/merge_requests/7' "$T/summary.out" &&
    grep -q '^agent-review: inline review not supported on gitlab; posted as summary$' "$T/inline.err"
}
result "summary posts a note and inline falls back to summary" review_ok

# Doctor must select the configured GitLab hostname. Other doctor checks may fail in the fixture.
write_review_config inline git.example.org
(cd "$R" && agent-kit doctor >"$T/doctor.out" 2>"$T/doctor.err") || true
doctor_ok() { grep -q $'^.*\tauth status --hostname git.example.org$' "$GLAB_LOG" && grep -q 'forge glab auth status --hostname git.example.org' "$T/doctor.out"; }
result "doctor probes configured GitLab hostname" doctor_ok

all_cwds_ok() { awk -F '\t' -v wt="$WT" -v repo="$R" '$1 != wt && $1 != repo { exit 1 }' "$GLAB_LOG"; }
result "every fake glab call records a repository or worktree cwd" all_cwds_ok

exit "$FAIL"
