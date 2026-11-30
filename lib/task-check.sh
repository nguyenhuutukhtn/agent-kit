# Task check functions.
run_check_log() {
    local check_cwd=$1 check_base=$2 check_cmd=$3 log_name=$4 stamp_name=$5 repo_name=$6 output_id=$7
    local check_status=0 clean_before head stamp_tmp lines log_path
    python3 "$safe_file" --root "$root" remove "$stamp_name" 2>/dev/null || true
    clean_before=$(git -C "$check_cwd" status --porcelain --untracked-files=no)
    head=$(git -C "$check_cwd" rev-parse HEAD)
    log_path="$root/build/logs/$log_name"
    python3 "$safe_file" --root "$root" write "$log_name" </dev/null || return 1
    run_repo_check "$check_cwd" "$check_base" "$check_cmd" "$output_id" 2>&1 | python3 -B -c '
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("safefile", sys.argv[1]); safe = importlib.util.module_from_spec(spec); spec.loader.exec_module(safe)
directory = safe.logs_fd(sys.argv[2])
fd = safe.open_file(directory, sys.argv[3], os.O_WRONLY | os.O_TRUNC)
with os.fdopen(fd, "wb") as out:
    while True:
        data = os.read(0, 8192)
        if not data: break
        out.write(data); out.flush()
        if sys.argv[4] == "yes": sys.stdout.buffer.write(data); sys.stdout.buffer.flush()
os.close(directory)
' "$safe_file" "$root" "$log_name" "$verbose" || { local statuses=("${PIPESTATUS[@]}"); check_status=${statuses[0]}; ((check_status != 0)) || return 1; }
    if ((check_status != 0)); then
        grep -E '^(FAIL |[[:space:]]*(not ok |✖ ))' "$log_path" | head -n 40 || true
        if [[ -n $repo_name ]]; then printf 'CHECK FAIL %s %s exit %s (log: %s)\n' "$output_id" "$repo_name" "$check_status" "$log_path"
        else printf 'CHECK FAIL %s exit %s (log: %s)\n' "$output_id" "$check_status" "$log_path"; fi
    else
        lines=$(grep -c '' "$log_path" 2>/dev/null) || lines=0
        if [[ -n $repo_name ]]; then printf 'CHECK PASS %s %s (%s lines, log: %s)\n' "$output_id" "$repo_name" "$lines" "$log_path"
        else printf 'CHECK PASS %s (%s lines, log: %s)\n' "$output_id" "$lines" "$log_path"; fi
    fi
    if [[ ( -z $repo_name || $check_status == 0 ) && -z $clean_before && -z $(git -C "$check_cwd" status --porcelain --untracked-files=no) && $(git -C "$check_cwd" rev-parse HEAD) == "$head" && -z $(config repo.regen_paths) ]]; then
        stamp_tmp=$(mktemp)
        python3 - "$head" "$check_status" "$check_cmd" "$repo_name" >"$stamp_tmp" <<'PYCODE'
import datetime, json, sys
value = dict(head=sys.argv[1], status=int(sys.argv[2]), command=sys.argv[3], finished=datetime.datetime.now(datetime.timezone.utc).isoformat())
if sys.argv[4]: value["repo"] = sys.argv[4]
json.dump(value, sys.stdout)
print()
PYCODE
        python3 "$safe_file" --root "$root" write "$stamp_name" <"$stamp_tmp" || { rm -f "$stamp_tmp"; return 1; }
        rm -f "$stamp_tmp"
    elif [[ -n $clean_before || -n $(git -C "$check_cwd" status --porcelain --untracked-files=no) || $(git -C "$check_cwd" rev-parse HEAD) != "$head" || -n $(config repo.regen_paths) ]]; then
        if [[ -n $repo_name ]]; then echo "agent-task: $repo_name tree not clean; check not reusable" >&2
        else echo "agent-task: tree not clean; check not reusable" >&2; fi
    fi
    return "$check_status"
}

check_task() {
    [[ $(git branch --show-current) == "$branch" ]] || { echo "refusing: must be on $branch" >&2; return 1; }
    local check_cmd rel brief_commit
    if [[ $(inside_repo "$brief_path") == yes ]]; then
        rel=${brief_path#"$root"/}; brief_commit=$(git log --reverse --format=%H HEAD -- "$rel" | sed -n '1p')
        if [[ -n $brief_commit ]]; then apply_repo_headers_text "$(git show "$brief_commit:$rel")"; fi
    elif [[ -f $brief_path ]]; then apply_repo_headers_file "$brief_path"; fi
    python3 "$safe_file" --root "$root" remove "$id.check.json" 2>/dev/null || true
    check_cmd=$(config repo.check)
    [[ -n $check_cmd ]] || { echo "agent-task: repo.check is empty"; return 0; }
    run_check_log "$root" "$base" "$check_cmd" "$id.check.txt" "$id.check.json" "" "$id"
}

workspace_check_task() {
    local check_cmd i status first_status=0 slug
    workspace_load_state || return $?
    check_cmd=$(config repo.check)
    [[ -n $check_cmd ]] || { echo "agent-task: repo.check is empty"; return 0; }
    workspace_select_participants || return $?
    for ((i=0; i<${#ws_participant_repos[@]}; i++)); do
        slug=${ws_participant_repos[i]//\//__}
        status=0
        run_check_log "${ws_participant_worktrees[i]}" "$ws_base" "$check_cmd" "$id.$slug.check.txt" "$id.$slug.check.json" "${ws_participant_repos[i]}" "$id" || status=$?
        ((status == 0 || first_status != 0)) || first_status=$status
    done
    return "$first_status"
}

