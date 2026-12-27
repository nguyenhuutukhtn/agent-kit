# Task check functions.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
check_tracked_clean() {
    local repo_cwd=$1 untracked=${2:-no} ignore_paths
    ignore_paths=$(config repo.check_ignore_paths) || return 1
    "$AGENT_KIT_PYTHON" - "$repo_cwd" "$ignore_paths" "$untracked" "$lib/pipeline.py" <<'PYCODE'
import subprocess, sys
cwd, ignore_raw, untracked, cli = sys.argv[1:5]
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
if not paths:
    sys.exit(0)
proc = subprocess.run(
    [sys.executable, cli, "path-covers", "--all", "--legacy", "--", *paths],
    input="\n".join(patterns) + ("\n" if patterns else ""), text=True,
)
sys.exit(proc.returncode)
PYCODE
}

run_check_log() {
    local check_cwd=$1 check_base=$2 check_cmd=$3 log_name=$4 repo_name=$5 output_id=$6
    local check_status=0 lines log_path
    log_path="$root/build/logs/$log_name"
    "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" write "$log_name" </dev/null || return 1
    exec 4>&1
    ( unset AGENT_KIT_HOME AGENT_KIT_SOURCE AGENT_KIT_RELEASE AGENT_KIT_BIN_DIR AGENT_KIT_PYTHON AGENT_KIT_LIB AGENT_KIT_LIB_DIR AGENT_KIT_SHARE AGENT_KIT_UV
      run_repo_check "$check_cwd" "$check_base" "$check_cmd" "$output_id" ) 2>&1 | "$AGENT_KIT_PYTHON" -B -c '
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
' "$safe_file" "$root" "$log_name" "$verbose" || { local statuses=("${PIPESTATUS[@]}"); check_status=${statuses[0]}; exec 4>&-; ((check_status != 0)) || return 1; }
    exec 4>&-
    if ((check_status != 0)); then
        local kr_file kr_out
        kr_file=$(config repo.known_reds 2>/dev/null) || kr_file=
        [[ -z $kr_file || $kr_file == /* ]] || kr_file="$check_cwd/$kr_file"
        if [[ -n $kr_file && -s $kr_file ]]; then
            kr_out=$("$AGENT_KIT_PYTHON" "$lib/pipeline.py" known-reds "$kr_file" "$log_path" "$check_status" 2>/dev/null) && {
                printf '%s\n' "$kr_out"
                printf 'CHECK PASS %s%s (known reds only, log: %s)\n' "$output_id" "${repo_name:+ $repo_name}" "$log_path"
                return 0
            }
            printf '%s\n' "$kr_out" | grep '^UNKNOWN-RED ' || true
        fi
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

# A passing check is recorded per repo (git common dir) + content key (check command and the
# non-ignored files the tree would commit; see `check-key` in lib/pipeline.py). It is reused only
# on a clean tree, where the key is the committed HEAD tree; the chain check stage runs on the
# uncommitted tree, so its pass is reused once exactly that tree is committed.
check_record_path() { # $1 cwd $2 base $3 check_cmd; the key includes the merge-base with origin/<base> (AGENT_TASK_BASE)
    local common key base_sha
    base_sha=${check_scope_sha:-}
    [[ -n $base_sha ]] || base_sha=$(git -C "$1" merge-base HEAD "origin/$2" 2>/dev/null) || base_sha=none
    common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
    key=$("$AGENT_KIT_PYTHON" "$lib/pipeline.py" check-key "$1" "$3" "$(config repo.check_ignore_paths)" "$base_sha" 2>/dev/null) || return 1
    [[ $key =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s/agent-kit-check/%s\n' "$common" "$key"
}

check_reuse_print() { # $1 cwd $2 base $3 check_cmd [$4 label]; prints the reuse line and returns 0 when a valid record exists
    local rec head marker day
    [[ ${check_force:-} != yes ]] || return 1
    check_tracked_clean "$1" all || return 1
    rec=$(check_record_path "$1" "$2" "$3") || return 1
    [[ -f $rec ]] || return 1
    read -r marker day <"$rec" || true
    [[ $marker == pass && $day =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
    head=$(git -C "$1" rev-parse --short HEAD) || return 1
    printf 'check reused (%s, %s)%s\n' "$head" "$day" "${4:+ $4}"
}

check_record_store() { # $1 record path taken before the run $2 cwd $3 base $4 check_cmd $5 exit status
    local rec=$1 after
    [[ -n $rec ]] || return 0
    after=$(check_record_path "$2" "$3" "$4") || after=
    # Drop the record on failure, or when the check changed the tree it was keyed on.
    if [[ $5 != 0 || $after != "$rec" ]]; then rm -f "$rec" 2>/dev/null; return 0; fi
    # best-effort: a failed store never changes the check result; temp file + mv keeps the record atomic
    { mkdir -p "${rec%/*}" && printf 'pass %s\n' "$(date +%Y-%m-%d)" >"$rec.$$" && mv -f "$rec.$$" "$rec"; } 2>/dev/null || rm -f "$rec.$$" 2>/dev/null
    return 0
}

check_run_recorded() { # $1 cwd $2 base $3 check_cmd $4 log name $5 repo label $6 id
    local rec rc=0
    check_reuse_print "$1" "$2" "$3" "$5" && return 0
    rec=$(check_record_path "$1" "$2" "$3") || rec=
    run_check_log "$1" "$2" "$3" "$4" "$5" "$6" || rc=$?
    check_record_store "$rec" "$1" "$2" "$3" "$rc"
    # A failed check also drops the chain's cached pass for this ID, so it cannot outlive the failure.
    ((rc == 0)) || "$AGENT_KIT_PYTHON" "$lib/pipeline.py" check-cache-clear "$6" 2>/dev/null || true
    return "$rc"
}

# A `Parent:` sub-task (-fix/-part) scopes changed-test selection to its own diff: the base is the task
# branch HEAD before the sub-task (merge-base with the parent branch, else the commit before its brief).
# `agent-task check <ID> --full` (the check before `agent-task pr`) keeps the origin/<base> merge-base.
check_fix_scope_sha() {
    local parent ref sha rel first
    [[ ${check_full:-} != yes && -f $brief_path ]] || return 0
    parent=$(brief_value "$brief_path" Parent 2>/dev/null) || return 0
    [[ -n $parent ]] || return 0
    case $parent in [Nn][Oo][Nn][Ee]) return 0 ;; esac
    for ref in "$prefix$parent" "origin/$prefix$parent"; do
        sha=$(git merge-base HEAD "$ref" 2>/dev/null) && [[ -n $sha ]] && { printf '%s' "$sha"; return 0; }
    done
    if [[ $(inside_repo "$brief_path") == yes ]]; then
        rel=${brief_path#"$root"/}; first=$(git log --reverse --format=%H HEAD -- "$rel" | sed -n '1p')
        [[ -z $first ]] || git rev-parse --verify -q "$first^" 2>/dev/null || true
    fi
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
    check_scope_sha=$(check_fix_scope_sha)
    check_run_recorded "$root" "$base" "$check_cmd" "$id.check.txt" "" "$id"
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

