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
check_record_path() { # $1 cwd $2 base $3 check_cmd [$4 commit]; the key includes the merge-base with origin/<base> (AGENT_TASK_BASE)
    local common key base_sha commit=${4:-}
    if [[ -n ${check_scope_sha:-} ]]; then base_sha=$check_scope_sha
    elif [[ -n $commit ]]; then base_sha=$(git -C "$1" merge-base "$commit" "origin/$2" 2>/dev/null) || base_sha=none
    else base_sha=$(git -C "$1" merge-base HEAD "origin/$2" 2>/dev/null) || base_sha=none
    fi
    common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
    key=$("$AGENT_KIT_PYTHON" "$lib/pipeline.py" check-key "$1" "$3" "$(config repo.check_ignore_paths)" "$base_sha" "$commit" 2>/dev/null) || return 1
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

# Run one clean-merge reuse policy check from agentkit.chain.check_reuse with kit root first on sys.path.
# Arguments: $1... subcommand and arguments for agentkit.chain.check_reuse
check_reuse_py() {
    "$AGENT_KIT_PYTHON" -c 'import runpy, sys; sys.path[0] = sys.argv.pop(1); runpy.run_module(sys.argv.pop(1), run_name="__main__", alter_sys=True)' \
        "$(dirname "$lib")" "agentkit.chain.check_reuse" "$@"
}

# Run the no-code-change skip decision from agentkit.chain.check_skip with kit root first on sys.path.
# Arguments: $1... subcommand and arguments for agentkit.chain.check_skip
check_skip_py() {
    "$AGENT_KIT_PYTHON" -c 'import runpy, sys; sys.path[0] = sys.argv.pop(1); runpy.run_module(sys.argv.pop(1), run_name="__main__", alter_sys=True)' \
        "$(dirname "$lib")" "agentkit.chain.check_skip" "$@"
}

# Skip repo.check and print the reason line when the task changed no code against origin/<base>.
# Always classifies against origin/<base>, never the Parent: fix scope, so a parent's code change still counts.
# Arguments: $1 cwd, $2 base branch, $3 optional repo label appended to the skip line
# Returns: 0 when skipped (line printed), 1 when the check must run
check_no_code_skip() {
    local check_cwd=$1 check_base=$2 repo_label=${3:-} base_sha ignore_patterns line
    [[ ${check_force:-} != yes && ${check_full:-} != yes ]] || return 1
    base_sha=$(git -C "$check_cwd" merge-base HEAD "origin/$check_base" 2>/dev/null) || base_sha=
    [[ -n $base_sha ]] || return 1
    ignore_patterns=$(config repo.check_ignore_paths) || return 1
    line=$(check_skip_py check "$check_cwd" "$base_sha" "$ignore_patterns") || return 1
    printf '%s%s\n' "$line" "${repo_label:+ $repo_label}"
    return 0
}

# Selects suites for both merge sides in throwaway detached worktrees; returns 0 when disjoint.
# Prints the failed condition (c: ...) and returns 1 otherwise. Always removes both worktrees.
check_merge_suites_disjoint() { # $1 cwd $2 merge-base $3 task commit $4 main commit
    local cwd=$1 merge_base=$2 task_commit=$3 main_commit=$4 merge_directory task_worktree main_worktree
    local task_output main_output
    merge_directory=$(mktemp -d) || return 2
    task_worktree=$merge_directory/task
    main_worktree=$merge_directory/main
    trap "git -C '$cwd' worktree remove --force '$task_worktree' 2>/dev/null || true; git -C '$cwd' worktree remove --force '$main_worktree' 2>/dev/null || true; rm -rf '$merge_directory' 2>/dev/null || true" EXIT
    git -C "$cwd" worktree add --detach "$task_worktree" "$task_commit" >/dev/null 2>&1 || {
        printf 'clean-merge reuse: no (c: cannot create task-side worktree)\n'
        return 1
    }
    git -C "$cwd" worktree add --detach "$main_worktree" "$main_commit" >/dev/null 2>&1 || {
        printf 'clean-merge reuse: no (c: cannot create main-side worktree)\n'
        return 1
    }
    task_output=$(cd "$task_worktree" && unset AGENT_TEST_ALL AGENT_TEST_SUITES && AGENT_TEST_DRY=1 AGENT_TASK_BASE="$merge_base" bash test/all.sh 2>/dev/null) || {
        printf 'clean-merge reuse: no (c: test/all.sh failed on the task side)\n'
        return 1
    }
    main_output=$(cd "$main_worktree" && unset AGENT_TEST_ALL AGENT_TEST_SUITES && AGENT_TEST_DRY=1 AGENT_TASK_BASE="$merge_base" bash test/all.sh 2>/dev/null) || {
        printf 'clean-merge reuse: no (c: test/all.sh failed on the main side)\n'
        return 1
    }
    printf '%s\0%s' "$task_output" "$main_output" | check_reuse_py suites-disjoint
}

# Clean-merge reuse for `agent-task check`: HEAD merges P1 (task side, checked) with P2 on origin/<base>.
# Reuses P1's pass only for a pure auto-merge (a), disjoint changed paths (b), and disjoint suites (c).
check_clean_merge_reuse() { # $1 cwd $2 base $3 check_cmd; prints reuse line or failed condition
    local cwd=$1 base_branch=$2 check_cmd=$3 p1 p2 rec marker day head_record merge_out merge_status merge_tree head_tree side_base task_changed main_changed shared
    [[ ${check_force:-} != yes && ${check_full:-} != yes ]] || return 1
    check_tracked_clean "$cwd" all || return 1
    p1=$(git -C "$cwd" rev-parse -q --verify 'HEAD^1') || return 1
    p2=$(git -C "$cwd" rev-parse -q --verify 'HEAD^2') || return 1
    git -C "$cwd" merge-base --is-ancestor "$p2" "origin/$base_branch" 2>/dev/null || return 1
    rec=$(check_record_path "$cwd" "$base_branch" "$check_cmd" "$p1") || return 1
    [[ -f $rec ]] || return 1
    read -r marker day <"$rec" || true
    [[ $marker == pass && $day =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
    merge_status=0
    merge_out=$(git -C "$cwd" merge-tree --write-tree "$p1" "$p2" 2>/dev/null) || merge_status=$?
    merge_tree=${merge_out%%$'\n'*}
    head_tree=$(git -C "$cwd" rev-parse 'HEAD^{tree}') || return 1
    check_reuse_py merge-tree "$merge_status" "$merge_tree" "$head_tree" || return 1
    side_base=$(git -C "$cwd" merge-base "$p1" "$p2" 2>/dev/null) || {
        printf 'clean-merge reuse: no (b: no merge-base)\n'
        return 1
    }
    task_changed=$(git -C "$cwd" diff --name-only --no-renames "$side_base" "$p1" 2>/dev/null) || {
        printf 'clean-merge reuse: no (b: task diff failed)\n'
        return 1
    }
    main_changed=$(git -C "$cwd" diff --name-only --no-renames "$side_base" "$p2" 2>/dev/null) || {
        printf 'clean-merge reuse: no (b: main diff failed)\n'
        return 1
    }
    printf '%s\0%s' "$task_changed" "$main_changed" | check_reuse_py shared-paths || return 1
    ( check_merge_suites_disjoint "$cwd" "$side_base" "$p1" "$p2" ) || return 1
    head_record=$(check_record_path "$cwd" "$base_branch" "$check_cmd") || head_record=
    check_record_store "$head_record" "$cwd" "$base_branch" "$check_cmd" 0
    printf 'check reused after clean merge (%s, %s)\n' "$(git -C "$cwd" rev-parse --short "$p1")" "$day"
    return 0
}

check_run_recorded() { # $1 cwd $2 base $3 check_cmd $4 log name $5 repo label $6 id
    local rec rc=0
    check_no_code_skip "$1" "$2" && return 0
    # An exact pass record for this HEAD wins first (cheap); only then try the clean-merge probe (two worktrees).
    # `--full` on a merge HEAD skips the exact record too: it may come from an earlier clean-merge reuse.
    if [[ ${check_full:-} != yes ]] || ! git -C "$1" rev-parse -q --verify 'HEAD^2' >/dev/null 2>&1; then
        check_reuse_print "$1" "$2" "$3" "$5" && return 0
    fi
    check_clean_merge_reuse "$1" "$2" "$3" && return 0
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
        if check_no_code_skip "${ws_participant_worktrees[i]}" "$ws_base" "${ws_participant_repos[i]}"; then continue; fi
        run_check_log "${ws_participant_worktrees[i]}" "$ws_base" "$check_cmd" "$id.$slug.check.txt" "${ws_participant_repos[i]}" "$id" || status=$?
        ((status == 0 || first_status != 0)) || first_status=$status
    done
    return "$first_status"
}

