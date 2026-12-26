#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Offline GitLab adapter and workspace lifecycle acceptance tests.
export AGENT_NOTIFY=0
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; T="$(cd "$T" && pwd -P)"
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
export GLAB_LOG="$T/glab.log" GLAB_BODY_LOG="$T/glab-body.log" GLAB_NOTE_LOG="$T/glab-note.log"
export GLAB_MR_FILE="$T/glab-mr" GLAB_SHA_FILE="$T/glab-sha"
export GLAB_BODY_DIR="$T/glab-bodies"; mkdir -p "$GLAB_BODY_DIR"
: >"$GLAB_LOG"; : >"$GLAB_BODY_LOG"; : >"$GLAB_NOTE_LOG"
cat >"$FAKEBIN/glab" <<'GLAB'
#!/usr/bin/env bash
printf '%s\t%s\n' "$PWD" "$*" >>"$GLAB_LOG"
key=${PWD//\//_}
mr_file=$GLAB_MR_FILE; sha_file=$GLAB_SHA_FILE
if [[ ${GLAB_DISTINCT:-0} == 1 ]]; then mr_file="$GLAB_MR_FILE.$key"; sha_file="$GLAB_SHA_FILE.$key"; fi
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    if [[ ${args[i]} == --description-file ]]; then
        if [[ ${args[i+1]} == - ]]; then tee "$GLAB_BODY_DIR/$key" >>"$GLAB_BODY_LOG"
        else cat "${args[i+1]}" | tee "$GLAB_BODY_DIR/$key" >>"$GLAB_BODY_LOG"; fi
    fi
    if [[ ${args[i]} == -m ]]; then printf '%s\n' "${args[i+1]}" >>"$GLAB_NOTE_LOG"; fi
done
if [[ $1 == auth && $2 == status ]]; then exit 0; fi
if [[ $1 == mr && $2 == create ]]; then
    if [[ ${GLAB_FAIL:-0} == 1 ]]; then exit 1; fi
    if [[ ${GLAB_REJECT_FENCE:-0} == 1 && -f "$GLAB_BODY_DIR/$key" ]] && grep -q '```' "$GLAB_BODY_DIR/$key"; then exit 1; fi
    printf 'opened\n' >"$mr_file"; exit 0
fi
if [[ $1 == mr && $2 == update ]]; then
    if [[ ${GLAB_FAIL:-0} == 1 ]]; then exit 1; fi
    if [[ ${GLAB_REJECT_FENCE:-0} == 1 && -f "$GLAB_BODY_DIR/$key" ]] && grep -q '```' "$GLAB_BODY_DIR/$key"; then exit 1; fi
    exit 0
fi
if [[ $1 == mr && $2 == note ]]; then exit 0; fi
if [[ $1 == mr && $2 == view ]]; then
    state=${GLAB_STATE:-}; [[ -n $state ]] || state=$(cat "$mr_file" 2>/dev/null) || exit 1
    sha=${GLAB_SHA:-}; [[ -n $sha ]] || sha=$(cat "$sha_file" 2>/dev/null || true)
    url=https://git.example.org/group/project/-/merge_requests/7
    [[ ${GLAB_DISTINCT:-0} != 1 ]] || url="https://git.example.org/$key/-/merge_requests/7"
    printf '{"state":"%s","web_url":"%s","sha":"%s","iid":7,"draft":true}\n' "$state" "$url" "$sha"
    exit 0
fi
exit 2
GLAB
chmod +x "$FAKEBIN/glab"
export PATH="$FAKEBIN:$HERE/bin:$PATH"

WS="$T/workspace"; REPO="$WS/apps/a"; REPO_B="$WS/apps/b"; BARE="$WS/origins/a.git"; BARE_B="$WS/origins/b.git"; SEED="$T/seed"
mkdir -p "$WS/docs/tasks" "$WS/origins" "$WS/apps"
git init -q --bare "$BARE"
git init -q -b main "$SEED"
git -C "$SEED" config user.email test@example.com; git -C "$SEED" config user.name Test
printf 'main\n' >"$SEED/file.txt"; git -C "$SEED" add file.txt; git -C "$SEED" commit -qm main
git -C "$SEED" switch -qc dev; printf 'dev\n' >>"$SEED/file.txt"; git -C "$SEED" commit -qam dev
git -C "$SEED" remote add origin "$BARE"; git -C "$SEED" push -q origin main dev
git init -q --bare "$BARE_B"; git -C "$SEED" push -q "$BARE_B" main dev
git clone -q -b dev "$BARE" "$REPO"
git clone -q -b dev "$BARE_B" "$REPO_B"
git -C "$REPO" config user.email test@example.com; git -C "$REPO" config user.name Test
git -C "$REPO_B" config user.email test@example.com; git -C "$REPO_B" config user.name Test
export GITLAB_CHECK_MARKER="$T/gitlab-check-ran"
cat >"$WS/.agent-kit.toml" <<'CFG'
[workspace]
repos = ["apps/*", "wt/*"]
worktrees_dir = "wt"
[repo]
forge = "gitlab"
base_branch = "main"
branch_prefix = "task/"
check = "touch $GITLAB_CHECK_MARKER; printf GITLAB-CHECK"
[pm]
briefs_dir = "docs/tasks"
attribution = "none"
[review]
post = "summary"
label = "AI review"
[pr]
body = "full"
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
    [[ $pr1 == 0 && $pr2 == 0 && ! -e $GITLAB_CHECK_MARKER ]] &&
    [[ $(grep -c $'\tmr create ' "$GLAB_LOG") == 1 ]] && [[ $(grep -c $'\tmr update ' "$GLAB_LOG") == 1 ]] &&
    grep -q -- 'mr create --draft --source-branch task/T1 --target-branch dev' "$GLAB_LOG" &&
    grep -q -- '--remove-source-branch --yes' "$GLAB_LOG" &&
    grep -q -- 'mr update task/T1 --title Draft: T1 — GitLab lifecycle --description-file' "$GLAB_LOG" &&
    ! grep -Eq -- '--ready|mr update .*--draft' "$GLAB_LOG" &&
    ! grep -q 'retried as plain text' "$T/pr1.err" &&
    ! grep -q 'retried as plain text' "$T/pr2.err" &&
    ! grep -q GITLAB-CHECK "$GLAB_BODY_LOG" &&
    ! grep -q '^## Check$' "$GLAB_BODY_LOG" &&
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

# WAF retry: GitLab WAF rejecting fenced code blocks retries with sanitized plain-text body.
rm -f "$GLAB_MR_FILE" "$GLAB_SHA_FILE"
printf '%s\n' '# W1 — WAF retry' 'Repo: apps/a · Base: dev · Hotfix: no' '' '## Goal' 'Verify WAF plain-text retry with `inline code`.' '' '## Acceptance' 'MR retry succeeds without fences or backticks.' '```sh' 'echo fenced' '```' >"$WS/docs/tasks/W1.md"
(cd "$WS" && agent-task start W1 >/dev/null)
WWT="$WS/wt/apps.a@task-W1"
printf 'waf-one\n' >"$WWT/waf.txt"; git -C "$WWT" add waf.txt; git -C "$WWT" commit -qm waf-one
: >"$GLAB_LOG"
(cd "$WS" && GLAB_REJECT_FENCE=1 agent-task pr W1 >"$T/w1-pr1.out" 2>"$T/w1-pr1.err"); w1_pr1=$?
w1_body="$GLAB_BODY_DIR/${WWT//\//_}"

waf_create_ok() {
    [[ $w1_pr1 == 0 && ! -e $GITLAB_CHECK_MARKER ]] &&
    [[ $(grep -c $'\tmr create ' "$GLAB_LOG") == 2 ]] &&
    grep -q '^forge: GitLab rejected the MR body (.*); retried as plain text$' "$T/w1-pr1.err" &&
    ! grep -q '```' "$w1_body" &&
    ! grep -q '`' "$w1_body" &&
    grep -q '(code block omitted)' "$w1_body" &&
    grep -q 'Verify WAF plain-text retry with inline code' "$w1_body" &&
    ! grep -q '^## Check$' "$w1_body" &&
    grep -q 'https://git.example.org/group/project/-/merge_requests/7' "$T/w1-pr1.out"
}
result "workspace pr creates Draft MR retrying with fence-free and backtick-free plain text" waf_create_ok

printf 'waf-two\n' >>"$WWT/waf.txt"; git -C "$WWT" commit -qam waf-two
: >"$GLAB_LOG"
(cd "$WS" && GLAB_REJECT_FENCE=1 agent-task pr W1 >"$T/w1-pr2.out" 2>"$T/w1-pr2.err"); w1_pr2=$?

waf_edit_ok() {
    [[ $w1_pr2 == 0 ]] &&
    [[ $(grep -c $'\tmr update ' "$GLAB_LOG") == 2 ]] &&
    grep -q '^forge: GitLab rejected the MR body (.*); retried as plain text$' "$T/w1-pr2.err" &&
    ! grep -q '```' "$w1_body" &&
    ! grep -q '`' "$w1_body" &&
    grep -q '(code block omitted)' "$w1_body"
}
result "workspace pr updates MR retrying with fence-free and backtick-free plain text" waf_edit_ok

# Persistent failure on body without fences retries once and returns non-zero after two attempts.
plain_body_file="$T/plain-body.txt"
printf '%s\n' 'Plain text body without fences or backticks' >"$plain_body_file"
: >"$GLAB_LOG"
(cd "$WWT" && GLAB_FAIL=1 forge_pr_create dev task/W1 "Title" "$plain_body_file" >"$T/fail-create.out" 2>"$T/fail-create.err"); fail_create_status=$?

persistent_fail_ok() {
    [[ $fail_create_status != 0 ]] &&
    [[ $(grep -c $'\tmr create ' "$GLAB_LOG") == 2 ]] &&
    grep -q '^forge: GitLab rejected the MR body (.*); retried as plain text$' "$T/fail-create.err"
}
(cd "$WWT" && GLAB_FAIL=1 forge_pr_edit task/W1 "Title" "$plain_body_file" >/dev/null 2>"$T/fail-edit.err"); fail_edit_status=$?
persistent_edit_fail_ok() {
    [[ $fail_edit_status != 0 ]] && [[ $(grep -c $'\tmr update ' "$GLAB_LOG") == 2 ]]
}
result "persistent failure on edit fails after two attempts" persistent_edit_fail_ok
result "persistent failure on body without fences retries once and fails after two attempts" persistent_fail_ok

# Success path calls glab exactly once without retry warning.
: >"$GLAB_LOG"
(cd "$WWT" && forge_pr_edit task/W1 "Title" "$plain_body_file" >"$T/succ-edit.out" 2>"$T/succ-edit.err"); succ_edit_status=$?

success_path_ok() {
    [[ $succ_edit_status == 0 ]] &&
    [[ $(grep -c $'\tmr update ' "$GLAB_LOG") == 1 ]] &&
    ! grep -q 'retried as plain text' "$T/succ-edit.err"
}
result "success path calls glab exactly once without retry warning" success_path_ok

w_tip=$(git -C "$WWT" rev-parse HEAD); printf 'merged\n' >"$GLAB_MR_FILE"; printf '%s\n' "$w_tip" >"$GLAB_SHA_FILE"
(cd "$WS" && agent-task done W1 >/dev/null 2>&1)

# Multi-repo MRs use each worktree's project, then receive cross-links in a second edit pass.
export GLAB_DISTINCT=1
printf '%s\n' '# M1 — Multi lifecycle' 'Repo: apps/a, apps/b · Base: dev · Hotfix: no' '' '## Goal' 'Open linked draft MRs.' '' '## Acceptance' 'Both MRs link each other.' >"$WS/docs/tasks/M1.md"
(cd "$WS" && agent-task start M1 >"$T/m-start.out" 2>"$T/m-start.err"); m_start=$?
MWA="$WS/wt/apps.a@task-M1"; MWB="$WS/wt/apps.b@task-M1"
printf 'a\n' >"$MWA/a.txt"; git -C "$MWA" add a.txt; git -C "$MWA" commit -qm a
printf 'b\n' >"$MWB/b.txt"; git -C "$MWB" add b.txt; git -C "$MWB" commit -qm b
: >"$GLAB_LOG"
(cd "$WS" && agent-task pr M1 >"$T/m-pr1.out" 2>"$T/m-pr1.err"); m_pr1=$?
m_creates=$(grep -c $'\tmr create ' "$GLAB_LOG" || true); m_updates=$(grep -c $'\tmr update ' "$GLAB_LOG" || true)
(cd "$WS" && agent-task pr M1 >"$T/m-pr2.out" 2>"$T/m-pr2.err"); m_pr2=$?
multi_pr_ok() {
    [[ $m_start == 0 && $m_pr1 == 0 && $m_pr2 == 0 && $m_creates == 2 && $m_updates == 2 ]] &&
    [[ $(grep -c $'\tmr create ' "$GLAB_LOG") == 2 ]] && [[ $(grep -c $'\tmr update ' "$GLAB_LOG") == 6 ]] &&
    [[ $(wc -l <"$T/m-pr1.out") == 2 ]] &&
    for body in "$GLAB_BODY_DIR/${MWA//\//_}" "$GLAB_BODY_DIR/${MWB//\//_}"; do
        grep -q '^## Linked MRs$' "$body" && grep -q -- '- apps/a: https://' "$body" &&
        grep -q -- '- apps/b: https://' "$body" && grep -q '^  (this MR)$' "$body" || return 1
    done
}
result "multi-repo pr creates then links distinct MRs and reruns as edits" multi_pr_ok

# A dirty later worktree blocks all pushes; a no-ahead repo is skipped without links.
printf '%s\n' '# D2 — Dirty preflight' 'Repo: apps/a, apps/b · Base: dev' '' '## Goal' 'G' '' '## Acceptance' 'A' >"$WS/docs/tasks/D2.md"
(cd "$WS" && agent-task start D2 >/dev/null)
DWA="$WS/wt/apps.a@task-D2"; DWB="$WS/wt/apps.b@task-D2"
printf 'a\n' >"$DWA/a.txt"; git -C "$DWA" add a.txt; git -C "$DWA" commit -qm a
printf 'dirty\n' >"$DWB/dirty.txt"
dirty_multi=$(status_of bash -c 'cd "$1" && agent-task pr D2' sh "$WS")
result "multi-repo pr dirty preflight pushes nothing" sh -c 'test "$1" = 1 && ! git --git-dir="$2" show-ref --verify --quiet refs/heads/task/D2' sh "$dirty_multi" "$BARE"
rm "$DWB/dirty.txt"
(cd "$WS" && agent-task pr D2 >"$T/skip.out" 2>"$T/skip.err"); skip_pr=$?
skip_body="$GLAB_BODY_DIR/${DWA//\//_}"
result "multi-repo pr skips no-ahead repo and omits links" sh -c 'test "$1" = 0 && grep -q "skip apps/b: no commits ahead of origin/dev" "$2" && ! grep -q "Linked MRs" "$3"' sh "$skip_pr" "$T/skip.err" "$skip_body"

# Cleanup is all-or-nothing across repos, including squash evidence from the forge.
git -C "$MWA" push -q origin task/M1:dev
printf 'merged\n' >"$GLAB_MR_FILE.${MWA//\//_}"
printf 'opened\n' >"$GLAB_MR_FILE.${MWB//\//_}"
(cd "$WS" && agent-task done M1 >"$T/m-done-open.out" 2>"$T/m-done-open.err"); m_done_open=$?
m_kept=$([[ -d $MWA && -d $MWB && -f $WS/build/tasks/M1.json ]] && echo yes || echo no)
b_tip=$(git -C "$MWB" rev-parse HEAD); printf 'merged\n' >"$GLAB_MR_FILE.${MWB//\//_}"; printf '%s\n' "$b_tip" >"$GLAB_SHA_FILE.${MWB//\//_}"
(cd "$WS" && agent-task done M1 >"$T/m-done.out" 2>"$T/m-done.err"); m_done=$?
result "multi-repo done keeps all while one is open then removes all" sh -c 'test "$1,$2,$3" = 1,yes,0 && test ! -e "$4" && test ! -e "$5" && test ! -e "$6"' sh "$m_done_open" "$m_kept" "$m_done" "$MWA" "$MWB" "$WS/build/tasks/M1.json"

printf '%s\n' '# P2 — Partial cleanup' 'Repo: apps/a, apps/b · Base: dev' '' '## Goal' 'G' >"$WS/docs/tasks/P2.md"
(cd "$WS" && agent-task start P2 >/dev/null)
PWA="$WS/wt/apps.a@task-P2"; PWB="$WS/wt/apps.b@task-P2"
git -C "$REPO" worktree remove "$PWA"; git -C "$REPO" update-ref -d refs/heads/task/P2
(cd "$WS" && agent-task done P2 >/dev/null 2>"$T/p2-done.err"); partial_done=$?
result "multi-repo done resumes after one entry was already cleaned" sh -c 'test "$1" = 0 && test ! -e "$2" && test ! -e "$3"' sh "$partial_done" "$PWB" "$WS/build/tasks/P2.json"
unset GLAB_DISTINCT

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
(cd "$R" && AGENT_KIT_DOCTOR_FETCH=0 agent-kit doctor >"$T/doctor.out" 2>"$T/doctor.err") || true
doctor_ok() { grep -q $'^.*\tauth status --hostname git.example.org$' "$GLAB_LOG" && grep -q 'forge glab auth status --hostname git.example.org' "$T/doctor.out"; }
result "doctor probes configured GitLab hostname" doctor_ok

all_cwds_ok() { awk -F '\t' -v a="$REPO" -v b="$REPO_B" -v review="$R" -v wt="$WS/wt/" '$1 != a && $1 != b && $1 != review && index($1, wt) != 1 { exit 1 }' "$GLAB_LOG"; }
result "every fake glab call records a repository or worktree cwd" all_cwds_ok

exit "$FAIL"
