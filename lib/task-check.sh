# Task check functions.
check_tracked_clean() {
    local repo_cwd=$1 untracked=${2:-no} ignore_paths
    ignore_paths=$(config repo.check_ignore_paths) || return 1
    python3 - "$repo_cwd" "$ignore_paths" "$untracked" <<'PYCODE'
import fnmatch, subprocess, sys
cwd, ignore_raw, untracked = sys.argv[1:4]
patterns = [line for line in ignore_raw.splitlines() if line]
res = subprocess.run(
    ["git", "-C", cwd, "status", "--porcelain", "-z", "--untracked-files=" + untracked],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
)
if res.returncode != 0:
    sys.exit(1)
parts = res.stdout.split(b"\0")
paths = []
i = 0
while i < len(parts):
    entry = parts[i]
    i += 1
    if not entry:
        continue
    xy = entry[:2].decode("utf-8", "surrogateescape")
    path = entry[3:].decode("utf-8", "surrogateescape")
    if path:
        paths.append(path)
    if ("R" in xy or "C" in xy) and i < len(parts):
        orig = parts[i].decode("utf-8", "surrogateescape")
        i += 1
        if orig:
            paths.append(orig)
for path in paths:
    if not any(fnmatch.fnmatchcase(path, pat) for pat in patterns):
        sys.exit(1)
sys.exit(0)
PYCODE
}

run_check_log() {
    local check_cwd=$1 check_base=$2 check_cmd=$3 log_name=$4 repo_name=$5 output_id=$6
    local check_status=0 lines log_path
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
    return "$check_status"
}

check_task() {
    [[ $(git branch --show-current) == "$branch" ]] || { echo "refusing: must be on $branch" >&2; return 1; }
    local check_cmd rel brief_commit
    if [[ $(inside_repo "$brief_path") == yes ]]; then
        rel=${brief_path#"$root"/}; brief_commit=$(git log --reverse --format=%H HEAD -- "$rel" | sed -n '1p')
        if [[ -n $brief_commit ]]; then apply_repo_headers_text "$(git show "$brief_commit:$rel")"; fi
    elif [[ -f $brief_path ]]; then apply_repo_headers_file "$brief_path"; fi
    check_cmd=$(config repo.check)
    [[ -n $check_cmd ]] || { echo "agent-task: repo.check is empty"; return 0; }
    run_check_log "$root" "$base" "$check_cmd" "$id.check.txt" "" "$id"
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
        run_check_log "${ws_participant_worktrees[i]}" "$ws_base" "$check_cmd" "$id.$slug.check.txt" "${ws_participant_repos[i]}" "$id" || status=$?
        ((status == 0 || first_status != 0)) || first_status=$status
    done
    return "$first_status"
}

