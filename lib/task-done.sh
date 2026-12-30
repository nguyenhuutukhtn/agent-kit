# Task done functions.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
make_task_worktree_writable() {
    local worktree=$1 cache
    [[ -d $worktree && ! -L $worktree && ! -L $worktree/build ]] || return 0
    cache="$worktree/build/test-cache"
    [[ -d $cache && ! -L $cache ]] || return 0
    chmod -R u+w "$cache" 2>/dev/null || true
}

# External PM hub layout: the report is ignored by git, so keep it for close before the worktree goes.
# Globals: id (read)
# Arguments: $1 = task tree, $2 = main checkout
keep_task_report() {
    local tree=$1 main_checkout=$2
    [[ -f $tree/build/reports/$id.md && ! -L $tree/build/reports/$id.md && ! -L $tree/build && ! -L $tree/build/reports ]] || return 0
    mkdir -p "$main_checkout/build/reports"
    cp "$tree/build/reports/$id.md" "$main_checkout/build/reports/$id.md"
}

workspace_done_task() {
    local tip merged forge_head other i repo_rel repo_abs worktree branch_exists worktree_exists issue=false
    local tips=() cleaned=()
    workspace_load_state || return $?
    for ((i=0; i<${#ws_repos[@]}; i++)); do
        repo_rel=${ws_repos[i]}; repo_abs=${ws_repo_abss[i]}; worktree=${ws_worktrees[i]}
        branch_exists=false; worktree_exists=false
        git -C "$repo_abs" show-ref --verify --quiet "refs/heads/$ws_branch" && branch_exists=true
        [[ -e $worktree || -L $worktree ]] && worktree_exists=true
        if [[ $branch_exists == false && $worktree_exists == false ]]; then tips+=(""); cleaned+=(yes); continue; fi
        cleaned+=(no)
        if [[ $branch_exists == false ]]; then echo "refusing: $repo_rel has a worktree but no branch $ws_branch" >&2; issue=true; tips+=(""); continue; fi
        tip=$(git -C "$repo_abs" rev-parse "$ws_branch"); tips+=("$tip")
        if [[ $worktree_exists == true ]]; then
            workspace_worktree_matches "$repo_abs" "$worktree" "$ws_branch" || { echo "refusing: invalid worktree for $repo_rel: $worktree" >&2; issue=true; continue; }
            [[ -z $(git -C "$worktree" status --porcelain) ]] || { echo "refusing: working tree is dirty: $repo_rel" >&2; issue=true; }
        fi
        if ! git -C "$repo_abs" fetch origin "$ws_base"; then
            echo "refusing: cannot fetch $repo_rel origin/$ws_base$(merged_base_hint "$ws_base")" >&2
            issue=true; continue
        fi
        merged=false
        git -C "$repo_abs" merge-base --is-ancestor "$tip" "origin/$ws_base" 2>/dev/null && merged=true
        if [[ $merged == false ]]; then
            load_forge || return $?
            if [[ $worktree_exists == true ]]; then forge_head=$(cd "$worktree" && forge_pr_merged_head "$ws_branch" || true)
            else forge_head=$(cd "$repo_abs" && forge_pr_merged_head "$ws_branch" || true); fi
            [[ $forge_head == "MERGED $tip" ]] && merged=true
        fi
        [[ $merged == true ]] || { echo "refusing: $repo_rel $ws_branch is not merged into $ws_base" >&2; issue=true; }
        other=$(git -C "$repo_abs" worktree list --porcelain | awk -v state="$worktree" -v branch="refs/heads/$ws_branch" '
            /^worktree / { path=substr($0, 10); next }
            /^branch / && substr($0, 8) == branch && path != state && !found { first=path; found=1 }
            END { if (found) print first }
        ')
        [[ -z $other ]] || { echo "refusing: $repo_rel $ws_branch is checked out in another worktree: $other" >&2; issue=true; }
    done
    [[ $issue == false ]] || return 1
    for ((i=0; i<${#ws_repos[@]}; i++)); do
        [[ ${cleaned[i]} == no ]] || continue
        repo_rel=${ws_repos[i]}; repo_abs=${ws_repo_abss[i]}; worktree=${ws_worktrees[i]}; tip=${tips[i]}
        if [[ -e $worktree || -L $worktree ]]; then
            [[ $(git -C "$worktree" rev-parse HEAD 2>/dev/null || true) == "$tip" ]] || { echo "refusing: $repo_rel worktree HEAD changed after preflight" >&2; return 1; }
            make_task_worktree_writable "$worktree"
            git -C "$repo_abs" worktree remove "$worktree" || { echo "refusing: failed to remove worktree for $repo_rel" >&2; return 1; }
        fi
        if git -C "$repo_abs" show-ref --verify --quiet "refs/heads/$ws_branch"; then
            git -C "$repo_abs" update-ref -d "refs/heads/$ws_branch" "$tip" || { echo "refusing: failed to remove branch for $repo_rel" >&2; return 1; }
        fi
    done
    rm -f "$ws_state"
    rm -f "$root/build/tasks/$id.setup"
    clear_review_notice
    mark_task_done "$root"
    run_tracker_done "$root" "$ws_base" "$brief_path"
}

workspace_report_task() {
    local report_base=$base repo_rel repo_abs wt
    if [[ -e "$root/build/tasks/$id.json" || -L "$root/build/tasks/$id.json" ]]; then
        echo "refusing: $id is not done; run agent-task done $id" >&2
        return 1
    fi
    while IFS= read -r repo_rel; do
        [[ -n $repo_rel ]] || continue
        repo_abs="$root/$repo_rel"
        wt=$(workspace_expected_worktree "$repo_rel" "$branch") || return $?
        if git -C "$repo_abs" show-ref --verify --quiet "refs/heads/$branch" || [[ -e $wt || -L $wt ]]; then
            echo "refusing: $id is not done; run agent-task done $id" >&2
            return 1
        fi
    done < <("$AGENT_KIT_PYTHON" "$lib/config.py" --workspace-repos)
    require_done_record "$root" || return 1
    if [[ ! -f $brief_path ]]; then
        echo "agent-task: tracker: brief not found: $brief_path" >&2
        return 0
    fi
    if [[ -n $base_override ]]; then
        report_base=$base_override
    else
        report_base=$(brief_value "$brief_path" Base 2>/dev/null || true)
        [[ -n $report_base ]] || report_base=$base
    fi
    run_tracker_done "$root" "$report_base" "$brief_path"
}

done_task() {
    local done_brief= done_rel= done_commit= tracker_brief_text=
    archive_status() {
        local archive_dir archive_days
        archive_dir=$(cd "$main_checkout" && config pm.pm_dir) || { echo "warning: status archive failed" >&2; return 0; }
        [[ -f $archive_dir/STATUS.md ]] || return 0
        archive_days=$(cd "$main_checkout" && config pm.status_keep_days) || { echo "warning: status archive failed" >&2; return 0; }
        "$AGENT_KIT_PYTHON" "$lib/status_archive.py" --pm-dir "$archive_dir" --keep-days "$archive_days" || echo "warning: status archive failed" >&2
        return 0
    }
    # Fail on an unsupported forge before switching or pulling the shared checkout.
    load_forge || exit $?
    git show-ref --verify --quiet "refs/heads/$branch" || { echo "missing branch: $branch" >&2; exit 1; }
    if [[ -f $brief_path ]]; then
        apply_repo_headers_file "$brief_path"
    elif [[ $(inside_repo "$brief_path") == yes ]]; then
        done_rel=${brief_path#"$root"/}
        done_commit=$(git log --reverse --format=%H "$branch" -- "$done_rel" | sed -n '1p')
        if [[ -n $done_commit ]]; then
            done_brief=$(git show "$done_commit:$done_rel")
            apply_repo_headers_text "$done_brief"
        fi
    fi
    local tip merged=false main_checkout worktree_path worktree_status source_file target_dir listed_path canonical_path
    tip=$(git rev-parse "$branch")
    main_checkout=$(main_root)
    worktree_path=$(task_worktree_path "$id")
    listed_path=$(git -C "$main_checkout" worktree list --porcelain | awk -v branch_ref="refs/heads/$branch" '
        /^worktree / { path=substr($0, 10); good=0; next }
        /^branch / && substr($0, 8) == branch_ref && !found { first=path; found=1 }
        END { if (found) print first }
    ')
    canonical_path=
    if [[ -n $listed_path ]]; then
        if [[ -d $listed_path ]]; then
            canonical_path=$(cd "$listed_path" && pwd -P) || canonical_path=$listed_path
        else
            canonical_path=$listed_path
        fi
    fi
    if [[ -n $canonical_path && $canonical_path != "$main_checkout" ]]; then
        worktree_path=$canonical_path
        [[ -d $worktree_path ]] || { echo "refusing: missing worktree: $worktree_path" >&2; exit 1; }
        worktree_status=$(git -C "$worktree_path" status --porcelain)
        [[ -z $worktree_status ]] || { echo "refusing: worktree is dirty:" >&2; printf '%s\n' "$worktree_status" >&2; exit 1; }
        if ! git -C "$main_checkout" fetch origin "$base"; then
            echo "refusing: cannot fetch origin/$base$(merged_base_hint "$base")" >&2; exit 1
        fi
        if git -C "$main_checkout" merge-base --is-ancestor "$branch" "origin/$base" 2>/dev/null; then merged=true
        else
            load_forge || return $?
            [[ $(cd "$worktree_path" && forge_pr_merged_head "$branch" || true) == "MERGED $tip" ]] && merged=true
        fi
        [[ $merged == true ]] || { echo "refusing: $branch is not merged into $base" >&2; exit 1; }
        if [[ $(inside_repo "$brief_path") == yes ]]; then
            done_rel=${brief_path#"$root"/}
            if [[ -f "$main_checkout/$done_rel" && -n $(git -C "$main_checkout" status --porcelain --untracked-files=no -- "$done_rel" 2>/dev/null) ]]; then
                tracker_brief_text=$(cat "$main_checkout/$done_rel")
            elif [[ -f "$worktree_path/$done_rel" ]]; then
                tracker_brief_text=$(cat "$worktree_path/$done_rel")
            else
                tracker_brief_text=$(last_brief_from_git "$main_checkout" "$branch" "$done_rel")
            fi
        elif [[ -f $brief_path ]]; then
            tracker_brief_text=$(cat "$brief_path")
        fi
        mkdir -p "$main_checkout/build/logs"
        for source_file in "$worktree_path"/build/logs/"$id".* "$worktree_path"/build/logs/"$id"-*; do
            [[ -f $source_file && ! -L $source_file ]] || continue
            target_dir="$main_checkout/build/logs/$(basename "$source_file")"
            cp "$source_file" "$target_dir"
        done
        keep_task_report "$worktree_path" "$main_checkout"
        make_task_worktree_writable "$worktree_path"
        git -C "$main_checkout" worktree remove "$worktree_path" || { echo "refusing: failed to remove worktree" >&2; exit 1; }
        git -C "$main_checkout" branch -D "$branch" || { echo "refusing: failed to remove branch $branch after worktree removal" >&2; exit 1; }
        clear_review_notice
        archive_status
        mark_task_done "$main_checkout"
        run_tracker_done "$main_checkout" "$base" "" "$tracker_brief_text"
        return
    fi
    if [[ -e $worktree_path || -L $worktree_path ]]; then
        echo "refusing: expected task worktree is not registered at $worktree_path" >&2
        exit 1
    fi
    git switch "$base" || { echo "refusing: cannot switch to base branch $base$(merged_base_hint "$base")" >&2; exit 1; }
    if ! git pull --ff-only; then
        echo "refusing: cannot fetch origin/$base$(merged_base_hint "$base")" >&2
        exit 1
    fi
    git fetch --prune
    if git merge-base --is-ancestor "$branch" "origin/$base" 2>/dev/null; then
        merged=true
    else
        load_forge || return $?
        if [[ $(forge_pr_merged_head "$branch" || true) == "MERGED $tip" ]]; then merged=true; fi
    fi
    [[ $merged == true ]] || { echo "refusing: $branch is not merged into $base" >&2; exit 1; }
    if [[ $(inside_repo "$brief_path") == yes ]]; then
        done_rel=${brief_path#"$root"/}
        if [[ -f $brief_path && -n $(git -C "$main_checkout" status --porcelain -- "$done_rel" 2>/dev/null) ]]; then
            tracker_brief_text=$(cat "$brief_path")
        else
            tracker_brief_text=$(last_brief_from_git "$main_checkout" "$branch" "$done_rel")
            if [[ -z $tracker_brief_text && -f $brief_path ]]; then
                tracker_brief_text=$(cat "$brief_path")
            fi
        fi
    elif [[ -f $brief_path ]]; then
        tracker_brief_text=$(cat "$brief_path")
    fi
    git branch --unset-upstream "$branch" 2>/dev/null || true
    git branch -D "$branch"
    clear_review_notice
    archive_status
    mark_task_done "$main_checkout"
    run_tracker_done "$main_checkout" "$base" "" "$tracker_brief_text"
}

report_task() {
    local report_root report_rel report_brief_text= report_wt
    report_root=$(main_root)
    report_wt=$(task_worktree_path "$id")
    if git -C "$report_root" show-ref --verify --quiet "refs/heads/$branch" || [[ -e $report_wt || -L $report_wt ]]; then
        echo "refusing: $id is not done; run agent-task done $id" >&2
        return 1
    fi
    require_done_record "$report_root" || return 1
    if [[ -n $base_override ]]; then base=$base_override; fi
    if [[ -f $brief_path ]]; then
        apply_repo_headers_file "$brief_path"
        report_brief_text=$(cat "$brief_path")
    elif [[ $(inside_repo "$brief_path") == yes ]]; then
        report_rel=${brief_path#"$root"/}
        if [[ -f "$report_root/$report_rel" ]]; then
            apply_repo_headers_file "$report_root/$report_rel"
            report_brief_text=$(cat "$report_root/$report_rel")
        else
            report_brief_text=$(last_brief_from_git "$report_root" "$base" "$report_rel")
            if [[ -z $report_brief_text ]] && git -C "$report_root" show-ref --verify --quiet "refs/remotes/origin/$base"; then
                report_brief_text=$(last_brief_from_git "$report_root" "origin/$base" "$report_rel")
            fi
            if [[ -n $report_brief_text ]]; then
                apply_repo_headers_text "$report_brief_text"
            fi
        fi
    fi
    run_tracker_done "$report_root" "$base" "" "$report_brief_text"
}

