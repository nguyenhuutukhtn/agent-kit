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

check_stamp_reuse() {
    local repo_cwd=$1 stamp_name=$2 check_cmd=$3 expected_repo=$4 stamp_json ignore_paths
    [[ -z $(config repo.regen_paths) ]] || return 1
    stamp_json=$(python3 "$safe_file" --root "$root" read "$stamp_name" 2>/dev/null) || return 1
    ignore_paths=$(config repo.check_ignore_paths) || return 1
    python3 - "$repo_cwd" "$check_cmd" "$expected_repo" "$stamp_json" "$ignore_paths" <<'PYCODE'
import fnmatch, json, re, subprocess, sys
cwd, check_cmd, expected_repo, stamp_raw, ignore_raw = sys.argv[1:6]
patterns = [line for line in ignore_raw.splitlines() if line]
try:
    stamp = json.loads(stamp_raw)
except (ValueError, TypeError):
    sys.exit(1)
if not isinstance(stamp, dict):
    sys.exit(1)
if type(stamp.get("status")) is not int or stamp["status"] != 0:
    sys.exit(1)
if stamp.get("command") != check_cmd:
    sys.exit(1)
if expected_repo and stamp.get("repo") != expected_repo:
    sys.exit(1)
stamp_head = stamp.get("head")
if not isinstance(stamp_head, str) or not re.fullmatch(r"[0-9a-fA-F]{40,64}", stamp_head):
    sys.exit(1)

def is_ignored(path):
    return any(fnmatch.fnmatchcase(path, pat) for pat in patterns)

skipped = set()
st = subprocess.run(
    ["git", "-C", cwd, "status", "--porcelain", "-z", "--untracked-files=no"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
)
if st.returncode != 0:
    sys.exit(1)
parts = st.stdout.split(b"\0")
i = 0
while i < len(parts):
    entry = parts[i]
    i += 1
    if not entry:
        continue
    xy = entry[:2].decode("utf-8", "surrogateescape")
    path = entry[3:].decode("utf-8", "surrogateescape")
    dirty = [path] if path else []
    if ("R" in xy or "C" in xy) and i < len(parts):
        orig = parts[i].decode("utf-8", "surrogateescape")
        i += 1
        if orig:
            dirty.append(orig)
    for item in dirty:
        if not is_ignored(item):
            sys.exit(1)
        skipped.add(item)

head_res = subprocess.run(
    ["git", "-C", cwd, "rev-parse", "HEAD"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
)
if head_res.returncode != 0:
    sys.exit(1)
head = head_res.stdout.strip()
if head != stamp_head:
    anc = subprocess.run(
        ["git", "-C", cwd, "merge-base", "--is-ancestor", stamp_head, "HEAD"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    if anc.returncode != 0:
        sys.exit(1)
    diff = subprocess.run(
        ["git", "-C", cwd, "diff", "--name-only", "--no-renames", "-z", stamp_head, "HEAD"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    if diff.returncode != 0:
        sys.exit(1)
    for raw in diff.stdout.split(b"\0"):
        if not raw:
            continue
        path = raw.decode("utf-8", "surrogateescape")
        if not is_ignored(path):
            sys.exit(1)
        skipped.add(path)

short = stamp_head[:7]
if skipped:
    print(short + "\t" + ", ".join(sorted(skipped)))
else:
    print(short)
PYCODE
}

run_check_log() {
    local check_cwd=$1 check_base=$2 check_cmd=$3 log_name=$4 stamp_name=$5 repo_name=$6 output_id=$7
    local check_status=0 clean_before=no clean_after=no head stamp_tmp lines log_path
    python3 "$safe_file" --root "$root" remove "$stamp_name" 2>/dev/null || true
    if check_tracked_clean "$check_cwd"; then clean_before=yes; fi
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
    if check_tracked_clean "$check_cwd"; then clean_after=yes; fi
    if [[ ( -z $repo_name || $check_status == 0 ) && $clean_before == yes && $clean_after == yes && $(git -C "$check_cwd" rev-parse HEAD) == "$head" && -z $(config repo.regen_paths) ]]; then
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
    elif [[ $clean_before != yes || $clean_after != yes || $(git -C "$check_cwd" rev-parse HEAD) != "$head" || -n $(config repo.regen_paths) ]]; then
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

