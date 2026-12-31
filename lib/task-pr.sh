# Task pr functions.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
workspace_pr_task() {
    local body_file pr_state title url i
    local push_output participant_count=0
    local pr_repos=() pr_worktrees=() pr_states=() pr_urls=() body_files=()
    trap 'rm -f ${body_files[@]+"${body_files[@]}"}' EXIT
    workspace_load_state || return $?
    [[ -f $brief_path ]] || { echo "missing brief: $brief_path" >&2; return 1; }
    [[ -f $root/build/logs/$id.chain.md ]] || echo "agent-task: warning: build/logs/$id.chain.md missing (task not run through agent-chain)" >&2
    brief=$(cat "$brief_path")
    load_forge || return $?
    # Nothing may be queried on the forge or pushed until every repo passes local preflight and public-guard.
    for ((i=0; i<${#ws_repos[@]}; i++)); do
        workspace_worktree_matches "${ws_repo_abss[i]}" "${ws_worktrees[i]}" "$ws_branch" || { echo "missing worktree for ${ws_repos[i]}: ${ws_worktrees[i]}" >&2; return 1; }
        check_tracked_clean "${ws_worktrees[i]}" all || { echo "refusing: working tree is dirty: ${ws_repos[i]}" >&2; return 1; }
    done
    workspace_select_participants || return $?
    pr_repos=("${ws_participant_repos[@]}"); pr_worktrees=("${ws_participant_worktrees[@]}")
    participant_count=${#pr_repos[@]}

    title=$(pr_build_title)
    for ((i=0; i<participant_count; i++)); do
        body_file=$(mktemp)
        body_files+=("$body_file")
        workspace_body_write "$body_file" no "${pr_repos[i]}" "${pr_worktrees[i]}"
        (cd "${pr_worktrees[i]}" && pr_guard_check "$title" "$body_file") || return $?
    done
    for ((i=0; i<${#ws_repos[@]}; i++)); do
        pr_state=$(cd "${ws_worktrees[i]}" && forge_pr_state "$ws_branch" || true)
        [[ $pr_state != MERGED && $pr_state != CLOSED ]] || { echo "refusing: MR for ${ws_repos[i]} is $pr_state" >&2; return 1; }
        pr_states+=("$pr_state")
    done
    for ((i=0; i<participant_count; i++)); do
        if ! push_output=$(git -C "${pr_worktrees[i]}" push --quiet -u origin "$ws_branch" 2>&1); then printf '%s\n' "$push_output" >&2; return 1; fi
        if (cd "${pr_worktrees[i]}" && forge_pr_url "$ws_branch" >/dev/null 2>&1); then
            url=$(cd "${pr_worktrees[i]}" && _FORGE_PR_GUARDED="${body_files[i]}:$title" forge_pr_edit "$ws_branch" "$title" "${body_files[i]}")
        else
            url=$(cd "${pr_worktrees[i]}" && _FORGE_PR_GUARDED="${body_files[i]}:$title" forge_pr_create "$ws_base" "$ws_branch" "$title" "${body_files[i]}")
        fi
        pr_urls+=("$url")
    done
    if ((participant_count >= 2)); then
        for ((i=0; i<participant_count; i++)); do
            workspace_body_write "${body_files[i]}" yes "${pr_repos[i]}" "${pr_worktrees[i]}"
            (cd "${pr_worktrees[i]}" && forge_pr_edit "$ws_branch" "$title" "${body_files[i]}") >/dev/null
        done
    fi
    "$script_root/bin/agent-notify" "PR ready for review: $id" "${pr_urls[0]}" --url "${pr_urls[0]}" --level ok >/dev/null 2>&1 || true
    printf '%s\n' "${pr_urls[@]}"
    rm -f "${body_files[@]}"
    trap - EXIT
}

section() {
    local name=$1
    printf '%s\n' "$brief" | awk -v heading="## $name" '
        index($0, heading) == 1 { inside=1; next }
        inside && /^## / { exit }
        inside { print }
    '
}

# Decide whether pr checks a behind branch: explicit --catch-up and chain.catch_up = at-check merge it,
# a chain-run branch under other values refuses, and a plain branch without a chain log is left as is.
# Arguments: $1 branch, $2 base, $3 task id
pr_behind_gate() { # $1 branch $2 base $3 id
    local mode=
    git remote get-url origin >/dev/null 2>&1 || return 0
    if [[ ${pr_catch_up:-no} == yes ]]; then
        pr_check_behind "$1" "$2" "$3" yes
        return
    fi
    mode=$(config chain.catch_up) || return 1
    if [[ $mode == at-check ]]; then
        pr_check_behind "$1" "$2" "$3" yes
        return
    fi
    [[ -f $root/build/logs/$id.chain.md ]] || return 0
    pr_check_behind "$1" "$2" "$3" no
}

# Checks whether the branch is behind origin/<base>. Plain `pr` refuses, except under at-check;
# `--catch-up` (detached check --pr only) merges origin/<base> and runs the recorded check path before opening the PR.
pr_check_behind() { # $1 branch $2 base $3 id $4 catch_up
    local pr_branch=$1 pr_base=$2 pr_id=$3 pr_catch_up=$4 behind_ref behind_n check_cmd check_status=0
    git fetch -q origin "$pr_base" || { echo "refusing: cannot fetch origin/$pr_base to check whether $pr_branch is behind" >&2; return 1; }
    behind_ref=$(git rev-parse -q --verify FETCH_HEAD) || { echo "refusing: cannot resolve origin/$pr_base after fetch" >&2; return 1; }
    behind_n=$(git rev-list --count "HEAD..$behind_ref") || { echo "refusing: cannot compare $pr_branch with origin/$pr_base" >&2; return 1; }
    (( behind_n > 0 )) || return 0
    if [[ $pr_catch_up != yes ]]; then
        echo "refusing: $pr_branch is behind origin/$pr_base by $behind_n commit(s); run: agent-chain --rerun $pr_id --from rebase (chain.catch_up = off: merge origin/$pr_base into the branch by hand)" >&2
        return 1
    fi
    if ! git merge --no-edit -m "merge origin/$pr_base into $pr_branch" "origin/$pr_base" >/dev/null 2>&1; then
        git merge --abort >/dev/null 2>&1 || true
        echo "refusing: merge conflict with origin/$pr_base on $pr_branch; run: agent-chain --rerun $pr_id --from rebase" >&2
        return 1
    fi
    check_cmd=$(config repo.check)
    if [[ -n $check_cmd ]]; then
        ( check_force=; check_full=; check_scope_sha=; check_run_recorded "$root" "$pr_base" "$check_cmd" "$pr_id.check.txt" "" "$pr_id" ) || check_status=$?
        if (( check_status != 0 )); then
            echo "refusing: check failed after merging origin/$pr_base into $pr_branch; run: agent-task check $pr_id --verbose" >&2
            return 1
        fi
    fi
    return 0
}

# Build the PR title string from the brief heading and task ID.
# Globals: id (read), brief (read)
# Outputs: PR title on stdout
pr_build_title() {
    local heading title_text
    heading=${brief%%$'\n'*}
    title_text=${heading#* — }
    [[ $title_text != "$heading" ]] || title_text=${heading#* - }
    printf '%s — %s' "$id" "$title_text"
}

# Run public-guard on the composed GitHub PR title and body before any forge call or push.
# Arguments: $1 PR title, $2 body file path
pr_guard_check() {
    if declare -F forge_github_guard_text >/dev/null 2>&1; then
        forge_github_guard_text "$_FORGE_PR_SURFACE" "$2" "$1" || return $?
    fi
}

# Create or update the single-repo PR (running public-guard before forge calls on GitHub).
pr_task() {
    [[ $(git branch --show-current) == "$branch" ]] || { echo "refusing: must be on $branch" >&2; exit 1; }
    check_tracked_clean "$root" || { echo "refusing: working tree is dirty" >&2; exit 1; }
    pr_behind_gate "$branch" "$base" "$id" || exit 1
    local pr_check_cmd; pr_check_cmd=$(config repo.check)
    [[ -z $pr_check_cmd ]] || check_reuse_print "$root" "$base" "$pr_check_cmd" >&2 || true
    [[ -f $root/build/logs/$id.chain.md ]] || echo "agent-task: warning: build/logs/$id.chain.md missing (task not run through agent-chain)" >&2

    local in_repo rel brief_commit pr_state
    local code_delta delta_status=0 delta_out body_file report title_text title url
    local report_file report_error report_status
    local pr_body brief_tmp chain_file brief_display report_arg chain_arg
    local path
    in_repo=$(inside_repo "$brief_path")
    if [[ $in_repo == yes ]]; then
        # Never require the brief on disk: it may already be removed from the
        # branch by a first `pr`; history still has what the PR body needs.
        rel=${brief_path#"$root"/}
        brief_commit=$(git log --reverse --format=%H HEAD -- "$rel" | sed -n '1p')
        [[ -n $brief_commit ]] || { echo "missing brief history: $rel" >&2; exit 1; }
        brief=$(git show "$brief_commit:$rel")
    else
        [[ -f $brief_path ]] || { echo "missing brief: $brief_path" >&2; exit 1; }
        brief=$(cat "$brief_path")
    fi
    apply_repo_headers_text "$brief"

    # A `Parent:` sub-task is checked scoped by the chain; its PR needs a passing full (origin/<base>) check on this tree.
    local pr_parent_tmp pr_parent=
    pr_parent_tmp=$(mktemp); printf '%s\n' "$brief" >"$pr_parent_tmp"
    pr_parent=$(brief_value "$pr_parent_tmp" Parent 2>/dev/null) || pr_parent=
    case $pr_parent in [Nn][Oo][Nn][Ee]) pr_parent= ;; esac
    rm -f "$pr_parent_tmp"
    if [[ -n $pr_parent && -n $pr_check_cmd ]]; then
        (check_force=; check_scope_sha=; check_reuse_print "$root" "$base" "$pr_check_cmd" >/dev/null) \
            || { echo "refusing: $id has Parent: $pr_parent and no passing full check for this tree; run: agent-task check $id --full" >&2; exit 1; }
    fi

    load_forge || return $?

    # Snapshot already-dirty paths before building the body or removing the brief,
    # so a brief with uncommitted edits is not removed.
    baseline=()
    while IFS= read -r -d '' entry; do
        path=${entry:3}
        case ${entry:0:2} in
            *R*|*C*) IFS= read -r -d '' original || true; [[ -n $original ]] && baseline+=("$original") ;;
        esac
        if [[ -n $path ]]; then baseline+=("$path"); fi
    done < <(git status --porcelain -z -uall)

    # Build the complete body before anything irreversible (brief removal, push):
    # code_delta failures are captured and shown in the body, never abort.
    pr_body=$(config pr.body)
    body_file=$(mktemp)
    report_file=$(mktemp)
    report_error=$(mktemp)
    brief_tmp=$(mktemp)
    chain_file=$(mktemp)
    trap "rm -f '$body_file' '$report_file' '$report_error' '$brief_tmp' '$chain_file'" EXIT
    if [[ $pr_body == full ]]; then
        {
            echo "## Goal"; section Goal
            echo "## Acceptance"; section Acceptance
            echo "## Worker report"; echo
            report=$(ls -t "build/logs/$id.out" "build/logs/$id"-fix*.out 2>/dev/null | head -1 || true)
            if [[ -n $report ]]; then
                report_status=0
                "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" read "${report##*/}" >"$report_file" 2>"$report_error" || report_status=$?
                if ((report_status == 0)); then
                    echo "From \`$report\` (latest run):"; echo; forge_body_cap report "$report_file" "$report"; echo
                elif ((report_status == 3)); then
                    echo "Worker report: refused ($(tr '\n' ' ' <"$report_error"))"
                else
                    echo "(no report file)"
                fi
            else
                echo "(no report file)"
            fi
            code_delta=$(config repo.code_delta)
            if [[ -n $code_delta ]]; then
                echo; echo "## Code map delta"; echo
                delta_out=$(bash -c "$code_delta" 2>&1) || delta_status=$?
                if [[ -n $delta_out ]]; then printf '%s\n' "$delta_out"; fi
                if ((delta_status != 0)); then echo; echo "(code_delta failed: exit $delta_status)"; fi
            fi
            if "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" read "$id.chain.md" >"$chain_file" 2>/dev/null; then
                quality_should=$(sed '/^Findings:$/,$d' "$chain_file" | "$AGENT_KIT_PYTHON" "${safe_file%/*}/quality.py" findings SHOULD 2>/dev/null || true)
                if [[ -n $quality_should ]]; then echo; echo "## Quality findings (SHOULD)"; echo; printf '%s\n' "$quality_should"; fi
                followups=$(chain_followups "$chain_file")
                if [[ -n $followups ]]; then echo; echo "## Follow-ups (not blocking)"; echo; printf '%s\n' "$followups"; fi
            fi
            if [[ $attribution == default ]]; then echo; echo '🤖 Generated with [Claude Code](https://claude.com/claude-code)'; fi
        } >"$body_file"
    else
        printf '%s\n' "$brief" >"$brief_tmp"
        brief_display="$id (${brief_path##*/})"
        if [[ $in_repo == yes ]]; then brief_display=$rel; fi
        report_arg=""
        report=$(ls -t "build/logs/$id.out" "build/logs/$id"-fix*.out 2>/dev/null | head -1 || true)
        if [[ -n $report ]] && "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" read "${report##*/}" >"$report_file" 2>/dev/null; then
            report_arg=$report_file
        fi
        chain_arg=""
        if "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" read "$id.chain.md" >"$chain_file" 2>/dev/null; then
            chain_arg=$chain_file
        fi
        pr_short_body "$brief_tmp" "$brief_display" "$id" "$root" "$base" repo \
            "$report_arg" "$chain_arg" "$attribution" >"$body_file"
    fi
    forge_body_cap body "$body_file"
    title=$(pr_build_title)
    pr_guard_check "$title" "$body_file" || exit $?
    _FORGE_PR_GUARDED="$body_file:$title"
    pr_state=$(forge_pr_state "$branch" || true)
    [[ $pr_state != MERGED && $pr_state != CLOSED ]] || { echo "refusing: PR for $branch is $pr_state" >&2; exit 1; }
    # Keep the historical, inspectable PR body in build/logs when it is safe;
    # the private file remains the forge input if a worker planted a link.
    "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" write "$id.pr.md" <"$body_file" >/dev/null 2>&1 || true

    if [[ $in_repo == yes ]]; then
        removed=()
        while IFS= read -r path; do
            [[ -n $path ]] || continue
            seen=false
            for prior in ${baseline[@]+"${baseline[@]}"}; do [[ $path == "$prior" ]] && seen=true; done
            if [[ $seen == true ]]; then echo "agent-task: uncommitted changes, brief not removed: $path" >&2
            elif git cat-file -e "HEAD:$path" 2>/dev/null; then git rm --quiet -- "$path"; removed+=("$path"); fi
        done < <(printf '%s\n' "$rel"; git ls-files "${rel%/*}/${id}-fix*.md")
        if ((${#removed[@]})); then commit_with_attribution "$id: remove brief" -- "${removed[@]}"; fi
    fi

    if ! push_output=$(git push --quiet -u origin "$branch" 2>&1); then printf '%s\n' "$push_output" >&2; exit 1; fi

    if forge_pr_url "$branch" >/dev/null 2>&1; then
        url=$(forge_pr_edit "$branch" "$title" "$body_file")
    else
        url=$(forge_pr_create "$base" "$branch" "$title" "$body_file")
    fi
    "$script_root/bin/agent-notify" "PR ready for review: $id" "$url" --url "$url" --level ok >/dev/null 2>&1 || true
    printf '%s\n' "$url"
}

