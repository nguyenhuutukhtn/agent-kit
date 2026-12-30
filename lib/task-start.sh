# Task start functions.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
workspace_start_task() {
    local repo_rel repo_abs worktrees_dir worktree state setup_state setup_cmd setup_log setup_log_rel fetch_status i j create_status state_check state_status
    local state_args=() expected_repos=() expected_worktrees=()
    workspace_headers || return $?
    workspace_safe_dirs || return $?
    ((${#ws_repos[@]} > 0)) || { echo "agent-task: workspace brief requires Repo:" >&2; return 2; }
    [[ -n $ws_base ]] || { echo "agent-task: workspace brief requires Base:" >&2; return 2; }
    worktrees_dir=$(config workspace.worktrees_dir)
    state="$root/build/tasks/$id.json"

    # Validate and fetch every repository before creating any branch or worktree.
    for ((i=0; i<${#ws_repos[@]}; i++)); do
        repo_rel=${ws_repos[i]}
        for ((j=0; j<i; j++)); do
            [[ ${ws_repos[j]} != "$repo_rel" ]] || { echo "agent-task: duplicate Repo: $repo_rel" >&2; return 2; }
        done
        workspace_repo_listed "$repo_rel" || { echo "agent-task: Repo is not listed in workspace.repos: $repo_rel" >&2; return 2; }
        case $repo_rel in "$worktrees_dir"|"$worktrees_dir"/*) echo "agent-task: Repo must not be under $worktrees_dir" >&2; return 2 ;; esac
        repo_abs="$root/$repo_rel"
        worktree=$(workspace_expected_worktree "$repo_rel" "$branch") || return $?
        expected_repos+=("$repo_rel"); expected_worktrees+=("$worktree")
        if [[ -e $worktree || -L $worktree ]]; then
            workspace_worktree_matches "$repo_abs" "$worktree" "$branch" || { echo "refusing: worktree path already exists: $worktree" >&2; return 1; }
        elif git -C "$repo_abs" show-ref --verify --quiet "refs/heads/$branch"; then
            echo "refusing: branch already exists without its matching worktree: $repo_rel: $branch" >&2
            return 1
        fi
        fetch_status=0
        # --quiet: start's stderr carries one setup line per repo, not git's progress chatter.
        git -C "$repo_abs" fetch --quiet origin "$ws_base" || fetch_status=$?
        ((fetch_status == 0)) || echo "warning: fetch failed for $repo_rel; using the last fetched origin/$ws_base" >&2
        git -C "$repo_abs" show-ref --verify --quiet "refs/remotes/origin/$ws_base" || { echo "missing ref for $repo_rel: origin/$ws_base" >&2; return 1; }
    done
    brief_lint

    if [[ -f $state ]]; then
        state_status=0
        state_check=$("$AGENT_KIT_PYTHON" - "$state" "$id" "$ws_base" "$ws_hotfix" "$ws_version" "$branch" "${expected_repos[@]}" -- "${expected_worktrees[@]}" <<'PY'
import json, sys
path, task_id, base, hotfix, version, branch = sys.argv[1:7]
separator = sys.argv.index("--")
expected_repos, expected_worktrees = sys.argv[7:separator], sys.argv[separator + 1:]
try:
    value = json.load(open(path, encoding="utf-8"))
    if not isinstance(value, dict):
        raise ValueError()
    if "repos" in value:
        entries = value["repos"]
    else:
        entries = [{"repo": value["repo"], "worktree": value["worktree"]}]
    if not isinstance(entries, list) or not entries:
        raise ValueError()
    actual = []
    for entry in entries:
        if not isinstance(entry, dict):
            raise ValueError()
        repo, worktree = entry["repo"], entry["worktree"]
        if not isinstance(repo, str) or not isinstance(worktree, str) or any(c in repo + worktree for c in "\r\n\t"):
            raise ValueError()
        actual.append((repo, worktree))
    expected = list(zip(expected_repos, expected_worktrees))
    fields = (("id", task_id), ("base", base), ("hotfix", hotfix == "yes"),
              ("version", version), ("branch", branch))
    for name, expected_value in fields:
        if value.get(name) != expected_value:
            print(f"{name}: recorded {value.get(name)!r}, expected {expected_value!r}")
            raise SystemExit(1)
    actual_repos = [repo for repo, _ in actual]
    if actual_repos != expected_repos:
        print(f"Repo: recorded {actual_repos!r}, expected {expected_repos!r}")
        raise SystemExit(1)
    actual_worktrees = [worktree for _, worktree in actual]
    if actual_worktrees != expected_worktrees:
        print(f"worktree: recorded {actual_worktrees!r}, expected {expected_worktrees!r}")
        raise SystemExit(1)
except (OSError, ValueError, KeyError, TypeError):
    print("invalid task state")
    raise SystemExit(2)
PY
        ) || state_status=$?
        if ((state_status != 0)); then
            if ((state_status == 2)); then echo "invalid task state: $state" >&2
            else echo "refusing: existing task state does not match brief: $state ($state_check)" >&2; fi
            return 1
        fi
    fi

    for ((i=0; i<${#expected_repos[@]}; i++)); do
        repo_rel=${expected_repos[i]}; repo_abs="$root/$repo_rel"; worktree=${expected_worktrees[i]}
        if [[ ! -e $worktree && ! -L $worktree ]]; then
            mkdir -p "$(dirname "$worktree")"
            create_status=0
            git -C "$repo_abs" worktree add --quiet --no-track -b "$branch" "$worktree" "origin/$ws_base" || create_status=$?
            ((create_status == 0)) || { echo "agent-task: failed to create worktree for $repo_rel" >&2; return "$create_status"; }
        fi
        state_args+=("$repo_rel" "$worktree")
    done
    workspace_state_write "$state" "$ws_base" "$ws_hotfix" "$ws_version" "$branch" "${state_args[@]}"
    printf '%s\n' "${expected_worktrees[@]}"
    [[ $ws_hotfix == yes ]] && echo "hotfix: back-merge/cherry-pick is the user's call"
    setup_cmd=$(config workspace.setup)
    if [[ -n $setup_cmd ]]; then
        setup_state="$root/build/tasks/$id.setup"
        setup_log="$id.setup.log"
        setup_log_rel="build/logs/$id.setup.log"
        for ((i=0; i<${#expected_worktrees[@]}; i++)); do
            worktree=${expected_worktrees[i]}
            if grep -Fqx "$worktree" "$setup_state" 2>/dev/null; then continue; fi
            workspace_setup_repo "${expected_repos[i]}" "$worktree" || return 1
            printf '%s\n' "$worktree" >>"$setup_state"
        done
    fi
    return 0
}

branch_hint() {
    local ahead rel hint cur
    cur=$(git branch --show-current)
    ahead=$(git rev-list --count "$base..$branch" 2>/dev/null || echo 0)
    if ((ahead == 0)); then
        hint="hint: empty branch; run: git switch $base && git branch -d $branch && agent-task start $id"
        if [[ $(inside_repo "$brief_path") == yes ]]; then
            rel=${brief_path#"$root"/}
            if [[ -f $brief_path ]] && ! git ls-files --error-unmatch "$rel" >/dev/null 2>&1; then
                hint="$hint (untracked brief $rel is kept across the switch)"
            fi
        fi
        printf '%s\n' "$hint"
    elif [[ $cur == "$branch" ]]; then
        printf 'hint: %s has %s commit(s) ahead of %s; start already ran, stay on it\n' "$branch" "$ahead" "$base"
    else
        printf 'hint: %s has %s commit(s) ahead of %s; keep it: git switch %s (start already ran)\n' "$branch" "$ahead" "$base" "$branch"
    fi
}

sync_worktree_venv() {
    local worktree=$1 uv_bin status=0
    [[ -f $worktree/pyproject.toml && -f $worktree/uv.lock ]] || return 0
    uv_bin=$(command -v uv 2>/dev/null || true)
    if [[ -z $uv_bin && -n ${HOME:-} && -x $HOME/.local/bin/uv ]]; then
        uv_bin="$HOME/.local/bin/uv"
    fi
    if [[ -z $uv_bin ]]; then
        echo "venv: skipped (uv not found)" >&2
        return 0
    fi
    (cd "$worktree" && "$uv_bin" sync --frozen) >/dev/null 2>&1 || status=$?
    if ((status == 0)); then
        echo "venv: synced" >&2
    else
        echo "venv: skipped (uv sync failed: exit $status)" >&2
    fi
    return 0
}

# External PM hub: the worker's report lives in the tree's build/reports and must not count as a change.
# Globals: id (read)
# Arguments: $1 = task tree
ignore_build_reports() {
    local tree=$1 pm_dir exclude
    pm_dir=$(config pm.pm_dir) || return $?
    [[ $(inside_repo "$pm_dir") == no ]] || return 0
    ! git -C "$tree" check-ignore -q "build/reports/$id.md" || return 0
    exclude=$(git -C "$tree" rev-parse --path-format=absolute --git-path info/exclude) || return $?
    mkdir -p "$(dirname "$exclude")" && printf '\nbuild/reports/\n' >>"$exclude"
}

start_task() {
    local rel current
    if [[ -f $brief_path ]]; then apply_repo_headers_file "$brief_path"; fi
    if [[ $worktree_flag == no && $no_worktree == no && $mode == repo ]] && skills_linked_from_main; then
        worktree_flag=yes
        echo "agent-task: skills are linked from the main checkout; starting in a worktree (--no-worktree to switch this checkout instead)" >&2
    fi
    if [[ $worktree_flag == yes ]]; then
        [[ $mode == repo ]] || { echo "agent-task: --worktree is only valid for single-repo tasks" >&2; exit 2; }
        [[ -f $brief_path ]] || { echo "missing brief: $brief_path" >&2; exit 1; }
        local checkout_root worktree_path origin_ref
        checkout_root=$(main_root)
        worktree_path=$(task_worktree_path "$id")
        [[ ! -e $worktree_path && ! -L $worktree_path ]] || { echo "refusing: worktree path exists: $worktree_path" >&2; exit 1; }
        ! git show-ref --verify --quiet "refs/heads/$branch" || { echo "refusing: branch exists: $branch" >&2; exit 1; }
        origin_ref="origin/$base"
        if [[ $dry_run == no ]]; then
            if ! git fetch origin "$base"; then echo "warning: git fetch skipped (no network or remote)" >&2; fi
            brief_lint
        fi
        git show-ref --verify --quiet "refs/remotes/$origin_ref" || origin_ref=$base
        if [[ $origin_ref == "$base" && $(git -C "$checkout_root" branch --show-current) == "$base" ]]; then
            echo "refusing: local base branch $base is checked out in the main checkout; cannot create the task worktree" >&2
            exit 1
        fi
        if [[ $dry_run == yes ]]; then
            local origin_note
            if [[ $origin_ref == "$base" ]]; then
                origin_note="(local $base; no origin ref yet)"
            else
                origin_note="(last fetch; start fetches first)"
            fi
            echo "preflight: create worktree $worktree_path on $branch from $origin_ref $origin_note"
            if [[ $(inside_repo "$brief_path") == yes ]]; then
                rel=${brief_path#"$root"/}
                if git cat-file -e "$origin_ref:$rel" 2>/dev/null && git diff --quiet "$origin_ref" -- "$rel"; then
                    echo "preflight: brief already committed on $base: no commit"
                else
                    echo "preflight: commit brief $rel on $branch"
                fi
            fi
            return 0
        fi
        git worktree add --no-track -b "$branch" "$worktree_path" "$origin_ref"
        if [[ $(inside_repo "$brief_path") == yes ]]; then
            rel=${brief_path#"$root"/}
            mkdir -p "$worktree_path/$(dirname "$rel")"
            cp "$brief_path" "$worktree_path/$rel"
            git -C "$worktree_path" add -- "$rel"
            if ! git -C "$worktree_path" diff --cached --quiet; then
                (cd "$worktree_path" && commit_with_attribution "$id: brief" -- "$rel")
            fi
        fi
        ignore_build_reports "$worktree_path"
        printf 'worktree: %s\n' "$worktree_path"
        sync_worktree_venv "$worktree_path"
        return
    fi
    current=$(git branch --show-current)
    if [[ $current != "$base" ]]; then
        echo "refusing: agent-task start must run on $base" >&2
        if [[ $current == "$branch" ]]; then
            branch_hint >&2
        fi
        exit 1
    fi
    [[ -z $(git status --porcelain --untracked-files=no) ]] || { echo "refusing: tracked working tree is dirty" >&2; exit 1; }
    [[ -f $brief_path ]] || { echo "missing brief: $brief_path" >&2; exit 1; }
    if git show-ref --verify --quiet "refs/heads/$branch"; then
        echo "refusing: branch exists: $branch" >&2
        branch_hint >&2
        exit 1
    fi
    if [[ $dry_run == yes ]]; then
        echo "preflight: on $current (base $base): ok"
        echo "preflight: git pull --ff-only on $base"
        echo "preflight: create branch $branch from $base"
        if [[ $(inside_repo "$brief_path") == yes ]]; then
            rel=${brief_path#"$root"/}
            if git cat-file -e "$base:$rel" 2>/dev/null && git diff --quiet "$base" -- "$rel"; then
                echo "preflight: brief already committed on local $base (before pull): no commit"
            else
                echo "preflight: commit brief $rel on $branch"
            fi
        fi
        return 0
    fi
    if ! git pull --ff-only; then echo "warning: git pull skipped (no network or remote)" >&2; fi
    brief_lint
    git switch -c "$branch"
    ignore_build_reports "$root"
    if [[ $(inside_repo "$brief_path") == yes ]]; then
        rel=${brief_path#"$root"/}
        git add -- "$rel"
        # Already committed on the base branch: nothing to add, no error.
        if ! git diff --cached --quiet; then
            commit_with_attribution "$id: brief" -- "$rel"
        fi
    fi
}

