# Task ci functions.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
run_ci() {
    local ci_cwd=$1 slug=${2:-} forge head
    forge=$(cd "$ci_cwd" && config repo.forge) || return $?
    case $forge in github|gitlab) ;; *) echo "agent-task: unsupported forge: $forge" >&2; return 2 ;; esac
    head=$(git -C "$ci_cwd" rev-parse HEAD) || return $?
    local args=(summary --forge "$forge" --branch "$branch" --id "$id" --logs-dir "$root/build/logs" --head "$head")
    [[ -z $slug ]] || args+=(--repo-slug "$slug")
    [[ $verbose == no ]] || args+=(--verbose)
    [[ $ci_route == no ]] || args+=(--route)
    [[ -z $comments_run ]] || args+=(--run "$comments_run")
    (cd "$ci_cwd" && "$AGENT_KIT_PYTHON" "$lib/ci.py" "${args[@]}")
}

workspace_ci_task() {
    local i status rank best=0 best_rank=0 slug
    workspace_load_state || return $?
    workspace_select_participants || return $?
    for ((i=0; i<${#ws_participant_repos[@]}; i++)); do
        slug=${ws_participant_repos[i]//\//__}
        status=0
        run_ci "${ws_participant_worktrees[i]}" "$slug" || status=$?
        case $status in 1) rank=6 ;; 6) rank=5 ;; 5) rank=3 ;; 3) rank=2 ;; 4) rank=1 ;; 0) rank=0 ;; *) rank=4 ;; esac
        if ((rank > best_rank)); then best=$status; best_rank=$rank; fi
    done
    return "$best"
}

