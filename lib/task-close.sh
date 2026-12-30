# Task close functions.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
close_task() {
    local close_root=$root close_pm_dir
    if [[ $mode == repo ]]; then
        local close_common
        close_root=$(main_root)
    fi
    # PM state belongs to the main checkout, while the ledger root stays with the task.
    close_pm_dir=$(cd "$close_root" && config pm.pm_dir)
    local close_args=(--root "$root" --pm-dir "$close_pm_dir" --pm-cwd "$close_root" --id "$id" --result "${close_result:-pass}")
    # Before done the worker's report and ledgers are still in the task worktree; after done, in the main checkout.
    local task_tree
    task_tree=$(git -C "$close_root" worktree list --porcelain 2>/dev/null | awk -v b="refs/heads/$branch" '/^worktree /{w=substr($0,10)} $1=="branch" && $2==b && !found {print w; found=1}') || task_tree=
    [[ -z $task_tree ]] || close_args+=(--task-tree "$task_tree")
    close_args+=(--task-tree "$close_root")
    [[ -z $close_size ]] || close_args+=(--size "$close_size")
    [[ -z $close_note ]] || close_args+=(--note "$close_note")
    [[ -z $close_runs ]] || close_args+=(--runs "$close_runs")
    [[ -z $close_force ]] || close_args+=(--force)
    [[ -z $close_pm_since ]] || close_args+=(--pm-since "$close_pm_since")
    "$AGENT_KIT_PYTHON" "$lib/close.py" "${close_args[@]}"
}

