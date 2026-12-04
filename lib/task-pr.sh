# Task pr functions.
workspace_pr_task() {
    local check_cmd check_file check_status body_file pr_state title_text title url ahead i
    local push_output participant_count=0
    local pr_repos=() pr_worktrees=() pr_states=() pr_urls=() check_files=() check_statuses=() body_files=()
    trap 'rm -f ${check_files[@]+"${check_files[@]}"} ${body_files[@]+"${body_files[@]}"}' EXIT
    workspace_load_state || return $?
    [[ -f $brief_path ]] || { echo "missing brief: $brief_path" >&2; return 1; }
    [[ -f $root/build/logs/$id.chain.md ]] || echo "agent-task: warning: build/logs/$id.chain.md missing (task not run through agent-chain)" >&2
    brief=$(cat "$brief_path")
    load_forge || return $?
    # Nothing may be pushed until every repository passes the shared preflight.
    for ((i=0; i<${#ws_repos[@]}; i++)); do
        workspace_worktree_matches "${ws_repo_abss[i]}" "${ws_worktrees[i]}" "$ws_branch" || { echo "missing worktree for ${ws_repos[i]}: ${ws_worktrees[i]}" >&2; return 1; }
        check_tracked_clean "${ws_worktrees[i]}" all || { echo "refusing: working tree is dirty: ${ws_repos[i]}" >&2; return 1; }
        pr_state=$(cd "${ws_worktrees[i]}" && forge_pr_state "$ws_branch" || true)
        [[ $pr_state != MERGED && $pr_state != CLOSED ]] || { echo "refusing: MR for ${ws_repos[i]} is $pr_state" >&2; return 1; }
        pr_states+=("$pr_state")
    done
    workspace_select_participants || return $?
    pr_repos=("${ws_participant_repos[@]}"); pr_worktrees=("${ws_participant_worktrees[@]}")
    participant_count=${#pr_repos[@]}

    check_cmd=$(config repo.check)
    heading=${brief%%$'\n'*}; title_text=${heading#* — }; [[ $title_text != "$heading" ]] || title_text=${heading#* - }
    title="$id — $title_text"
    for ((i=0; i<participant_count; i++)); do
        check_file=$(mktemp); check_status=0
        if [[ -n $check_cmd ]]; then
            local stamp_name reuse_info reuse_sha reuse_skipped
            stamp_name="$id.${pr_repos[i]//\//__}.check.json"
            if reuse_info=$(check_stamp_reuse "${pr_worktrees[i]}" "$stamp_name" "$check_cmd" "${pr_repos[i]}") &&
                python3 "$safe_file" --root "$root" read "$id.${pr_repos[i]//\//__}.check.txt" >"$check_file" 2>/dev/null; then
                reuse_sha=${reuse_info%%$'\t'*}
                reuse_skipped=""
                if [[ $reuse_info == *$'\t'* ]]; then reuse_skipped=${reuse_info#*$'\t'}; fi
                if [[ -n $reuse_skipped ]]; then
                    echo "agent-task: reusing check for ${pr_repos[i]} from $reuse_sha (ignored: $reuse_skipped)" >&2
                else
                    echo "agent-task: reusing check for ${pr_repos[i]} from $reuse_sha" >&2
                fi
            else
                run_check_log "${pr_worktrees[i]}" "$ws_base" "$check_cmd" "$id.${pr_repos[i]//\//__}.check.txt" "$stamp_name" "${pr_repos[i]}" "$id" >/dev/null || check_status=$?
                python3 "$safe_file" --root "$root" read "$id.${pr_repos[i]//\//__}.check.txt" >"$check_file" 2>/dev/null || true
            fi
        fi
        body_file=$(mktemp)
        check_files+=("$check_file"); check_statuses+=("$check_status"); body_files+=("$body_file")
        workspace_body_write "$body_file" "$check_file" "$check_status" no "${pr_repos[i]}" "${pr_worktrees[i]}"
        if ! push_output=$(git -C "${pr_worktrees[i]}" push --quiet -u origin "$ws_branch" 2>&1); then printf '%s\n' "$push_output" >&2; return 1; fi
        if (cd "${pr_worktrees[i]}" && forge_pr_url "$ws_branch" >/dev/null 2>&1); then
            url=$(cd "${pr_worktrees[i]}" && forge_pr_edit "$ws_branch" "$title" "$body_file")
        else
            url=$(cd "${pr_worktrees[i]}" && forge_pr_create "$ws_base" "$ws_branch" "$title" "$body_file")
        fi
        pr_urls+=("$url")
    done
    if ((participant_count >= 2)); then
        for ((i=0; i<participant_count; i++)); do
            workspace_body_write "${body_files[i]}" "${check_files[i]}" "${check_statuses[i]}" yes "${pr_repos[i]}" "${pr_worktrees[i]}"
            (cd "${pr_worktrees[i]}" && forge_pr_edit "$ws_branch" "$title" "${body_files[i]}") >/dev/null
        done
    fi
    "$script_root/bin/agent-notify" "PR ready for review: $id" "${pr_urls[0]}" --url "${pr_urls[0]}" --level ok >/dev/null 2>&1 || true
    printf '%s\n' "${pr_urls[@]}"
    rm -f "${check_files[@]}" "${body_files[@]}"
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

pr_task() {
    [[ $(git branch --show-current) == "$branch" ]] || { echo "refusing: must be on $branch" >&2; exit 1; }
    check_tracked_clean "$root" || { echo "refusing: working tree is dirty" >&2; exit 1; }
    [[ -f $root/build/logs/$id.chain.md ]] || echo "agent-task: warning: build/logs/$id.chain.md missing (task not run through agent-chain)" >&2

    local in_repo rel brief_commit pr_state check_cmd check_file check_status=0
    local code_delta delta_status=0 delta_out body_file report title_text title url
    local report_file report_error report_status
    local pr_body brief_tmp chain_file brief_display report_arg chain_arg
    local path allowed found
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

    load_forge || return $?
    pr_state=$(forge_pr_state "$branch" || true)
    [[ $pr_state != MERGED && $pr_state != CLOSED ]] || { echo "refusing: PR for $branch is $pr_state" >&2; exit 1; }

    regen_paths=(); while IFS= read -r path; do [[ -n $path ]] && regen_paths+=("$path"); done < <(config repo.regen_paths)

    # Snapshot paths that are already dirty before the check runs. An untracked
    # build/ from an earlier `pr`, or a future brief in briefs_dir, must not be
    # mistaken for output of this check.
    baseline=()
    while IFS= read -r -d '' entry; do
        path=${entry:3}
        case ${entry:0:2} in
            *R*|*C*) IFS= read -r -d '' original || true; [[ -n $original ]] && baseline+=("$original") ;;
        esac
        if [[ -n $path ]]; then baseline+=("$path"); fi
    done < <(git status --porcelain -z -uall)

    check_cmd=$(config repo.check)
    check_file=$(mktemp); trap "rm -f '$check_file'" EXIT
    if [[ -n $check_cmd ]]; then
        local reuse_info reuse_sha reuse_skipped
        if ((${#regen_paths[@]} == 0)) &&
            reuse_info=$(check_stamp_reuse "$root" "$id.check.json" "$check_cmd" "") &&
            python3 "$safe_file" --root "$root" read "$id.check.txt" >"$check_file" 2>/dev/null; then
            reuse_sha=${reuse_info%%$'\t'*}
            reuse_skipped=""
            if [[ $reuse_info == *$'\t'* ]]; then reuse_skipped=${reuse_info#*$'\t'}; fi
            if [[ -n $reuse_skipped ]]; then
                echo "agent-task: reusing check from $reuse_sha (ignored: $reuse_skipped)" >&2
            else
                echo "agent-task: reusing check from $reuse_sha" >&2
            fi
        else
            run_repo_check "$root" "$base" "$check_cmd" "$id" >"$check_file" 2>&1 || check_status=$?
        fi
    fi

    # NUL-delimited and -uall: keep non-ASCII/space paths intact and expand a
    # wholly untracked directory into its files so regen_paths can match.
    changed=()
    while IFS= read -r -d '' entry; do
        path=${entry:3}
        case ${entry:0:2} in
            R*|C*) IFS= read -r -d '' _ || true ;;
        esac
        if [[ -n $path ]]; then changed+=("$path"); fi
    done < <(git status --porcelain -z -uall)
    if ((${#changed[@]})); then
        generated=()
        for path in "${changed[@]}"; do
            seen=false
            if ((${#baseline[@]})); then
                for prior in "${baseline[@]}"; do
                    if [[ $path == "$prior" ]]; then seen=true; break; fi
                done
            fi
            if [[ $seen == false ]]; then generated+=("$path"); fi
        done
        if ((${#generated[@]})); then
            ((${#regen_paths[@]})) || { echo "refusing: check changed paths but repo.regen_paths is empty" >&2; exit 1; }
            for path in "${generated[@]}"; do
                found=false
                for allowed in "${regen_paths[@]}"; do [[ $path == "$allowed" ]] && found=true; done
                [[ $found == true ]] || { echo "refusing: check changed non-regen path: $path" >&2; exit 1; }
            done
            git add -- "${generated[@]}"
            commit_with_attribution "$id: regenerate configured paths" -- "${generated[@]}"
        fi
    fi

    # Build the complete body before anything irreversible (brief removal, push):
    # check and code_delta failures are captured and shown in the body, never abort.
    pr_body=$(config pr.body)
    body_file=$(mktemp)
    report_file=$(mktemp)
    report_error=$(mktemp)
    brief_tmp=$(mktemp)
    chain_file=$(mktemp)
    trap "rm -f '$check_file' '$body_file' '$report_file' '$report_error' '$brief_tmp' '$chain_file'" EXIT
    if [[ $pr_body == full ]]; then
        {
            echo "## Goal"; section Goal
            echo "## Acceptance"; section Acceptance
            echo "## Worker report"; echo
            report=$(ls -t "build/logs/$id.out" "build/logs/$id"-fix*.out 2>/dev/null | head -1 || true)
            if [[ -n $report ]]; then
                report_status=0
                python3 "$safe_file" --root "$root" read "${report##*/}" >"$report_file" 2>"$report_error" || report_status=$?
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
            if [[ -n $check_cmd ]]; then
                echo; echo "## Check"; echo; echo '```'; check_body "$check_file" "$check_status"
                if ((check_status != 0)); then echo; echo "(check failed: exit $check_status)"; fi
                echo '```'
            fi
            if [[ $attribution == default ]]; then echo; echo '🤖 Generated with [Claude Code](https://claude.com/claude-code)'; fi
        } >"$body_file"
    else
        printf '%s\n' "$brief" >"$brief_tmp"
        brief_display=$brief_path
        if [[ $in_repo == yes ]]; then brief_display=$rel; fi
        report_arg=""
        report=$(ls -t "build/logs/$id.out" "build/logs/$id"-fix*.out 2>/dev/null | head -1 || true)
        if [[ -n $report ]] && python3 "$safe_file" --root "$root" read "${report##*/}" >"$report_file" 2>/dev/null; then
            report_arg=$report_file
        fi
        chain_arg=""
        if python3 "$safe_file" --root "$root" read "$id.chain.md" >"$chain_file" 2>/dev/null; then
            chain_arg=$chain_file
        fi
        pr_short_body "$brief_tmp" "$brief_display" "$id" "$root" "$base" repo \
            "$report_arg" "$chain_arg" "$check_cmd" "$check_file" "$check_status" "$attribution" >"$body_file"
    fi
    forge_body_cap body "$body_file"
    # Keep the historical, inspectable PR body in build/logs when it is safe;
    # the private file remains the forge input if a worker planted a link.
    python3 "$safe_file" --root "$root" write "$id.pr.md" <"$body_file" >/dev/null 2>&1 || true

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

    heading=${brief%%$'\n'*}
    title_text=${heading#* — }; [[ $title_text != "$heading" ]] || title_text=${heading#* - }
    title="$id — $title_text"
    if forge_pr_url "$branch" >/dev/null 2>&1; then
        url=$(forge_pr_edit "$branch" "$title" "$body_file")
    else
        url=$(forge_pr_create "$base" "$branch" "$title" "$body_file")
    fi
    "$script_root/bin/agent-notify" "PR ready for review: $id" "$url" --url "$url" --level ok >/dev/null 2>&1 || true
    printf '%s\n' "$url"
}

