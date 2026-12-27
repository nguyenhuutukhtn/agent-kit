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
    [[ -z $close_size ]] || close_args+=(--size "$close_size")
    [[ -z $close_note ]] || close_args+=(--note "$close_note")
    [[ -z $close_runs ]] || close_args+=(--runs "$close_runs")
    [[ -z $close_force ]] || close_args+=(--force)
    [[ -z $close_pm_since ]] || close_args+=(--pm-since "$close_pm_since")
    "$AGENT_KIT_PYTHON" "$lib/close.py" "${close_args[@]}"
}

