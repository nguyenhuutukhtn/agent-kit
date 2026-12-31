# Task ws functions.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
state_field() {
    "$AGENT_KIT_PYTHON" - "$1" "$2" <<'PY'
import json, sys
try:
    value = json.load(open(sys.argv[1], encoding="utf-8"))[sys.argv[2]]
except (OSError, ValueError, KeyError, TypeError):
    sys.exit(1)
if not isinstance(value, (str, bool)) or isinstance(value, str) and ("\n" in value or "\r" in value):
    sys.exit(1)
if isinstance(value, bool):
    print("yes" if value else "no")
else:
    print(value)
PY
}

workspace_repo_listed() {
    local wanted=$1 listed
    while IFS= read -r listed; do
        [[ $listed == "$wanted" ]] && return 0
    done < <("$AGENT_KIT_PYTHON" "$lib/config.py" --workspace-repos)
    return 1
}

workspace_state_write() {
    local state=$1 task_base=$2 task_hotfix=$3 task_version=$4 task_branch=$5
    shift 5
    "$AGENT_KIT_PYTHON" - "$state" "$id" "$task_base" "$task_hotfix" "$task_version" "$task_branch" "$@" <<'PY'
import datetime, json, os, sys
path = sys.argv[1]
os.makedirs(os.path.dirname(path), exist_ok=True)
entries = sys.argv[7:]
if len(entries) % 2:
    raise SystemExit(2)
repos = [{"repo": entries[i], "worktree": entries[i + 1]} for i in range(0, len(entries), 2)]
created = datetime.datetime.now(datetime.timezone.utc).isoformat()
try:
    previous_created = json.load(open(path, encoding="utf-8")).get("created")
    if isinstance(previous_created, str):
        created = previous_created
except (OSError, ValueError, TypeError):
    pass
value = {
    "id": sys.argv[2], "base": sys.argv[3],
    "hotfix": sys.argv[4] == "yes", "version": sys.argv[5],
    "branch": sys.argv[6], "repos": repos,
    "created": created,
}
temporary = path + ".tmp." + str(os.getpid())
with open(temporary, "w", encoding="utf-8") as handle:
    json.dump(value, handle, indent=2, sort_keys=True)
    handle.write("\n")
os.replace(temporary, path)
PY
}

workspace_expected_worktree() {
    local repo_rel=$1 task_branch=$2 worktrees_dir repo_slug branch_slug
    worktrees_dir=$(config workspace.worktrees_dir)
    case $worktrees_dir in
        ""|.|/*|..|../*|*/../*|*/..) echo "agent-task: invalid workspace.worktrees_dir: $worktrees_dir" >&2; return 2 ;;
    esac
    repo_slug=${repo_rel//\//.}
    branch_slug=${task_branch//\//-}
    printf '%s/%s/%s@%s\n' "$root" "$worktrees_dir" "$repo_slug" "$branch_slug"
}

workspace_safe_dirs() {
    local worktrees_dir path
    worktrees_dir=$(config workspace.worktrees_dir)
    for path in "$root/$worktrees_dir" "$root/build" "$root/build/tasks"; do
        [[ ! -L $path ]] || { echo "refusing: workspace path is a symlink: $path" >&2; return 1; }
    done
}

workspace_worktree_matches() {
    local repo_abs=$1 worktree=$2 task_branch=$3 seen
    [[ -d $worktree ]] || return 1
    seen=$(git -C "$repo_abs" worktree list --porcelain | awk -v target="$worktree" -v branch="refs/heads/$task_branch" '
        /^worktree / { path=substr($0, 10); good=(path == target); next }
        /^branch / && good { if (substr($0, 8) == branch) found=1 }
        END { if (!found) exit 1 }
    ') || return 1
    [[ $(git -C "$worktree" branch --show-current 2>/dev/null) == "$task_branch" ]]
}

workspace_headers() {
    [[ -f $brief_path ]] || { echo "agent-task: workspace mode needs a brief Repo: header (AK-base)" >&2; return 2; }
    ws_repos=()
    while IFS= read -r value; do [[ -n $value ]] && ws_repos+=("$value"); done < <(brief_value "$brief_path" Repo)
    ws_base=$(brief_value "$brief_path" Base)
    ws_hotfix=$(brief_value "$brief_path" Hotfix)
    ws_version=$(brief_value "$brief_path" Version)
}

# Setup output goes to build/logs/<ID>.setup.log instead of the PM's terminal: start prints
# one line per repository, and a failure shows only the tail of that log.
workspace_setup_repo() {
    local repo_rel=$1 worktree=$2 capture setup_status=0 log_status=0
    capture=$(mktemp) || return 1
    (cd "$worktree" && AGENT_TASK_ID="$id" AGENT_TASK_REPO="$repo_rel" AGENT_TASK_BASE="$ws_base" bash -c "$setup_cmd") >"$capture" 2>&1 || setup_status=$?
    {
        printf '== %s ==\n' "$repo_rel"
        if [[ -s $capture ]]; then
            cat "$capture"
            # A capture that ends mid-line would glue the next repo's == header onto its last line.
            [[ $(tail -c 1 "$capture" | od -An -tx1 | tr -d ' \n') == 0a ]] || printf '\n'
        fi
    } | "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" append "$setup_log" || log_status=$?
    if ((log_status != 0)); then
        rm -f "$capture"
        echo "agent-task: cannot write $setup_log_rel" >&2
        return 1
    fi
    if ((setup_status == 0)); then
        rm -f "$capture"
        echo "setup ok: $repo_rel (log $setup_log_rel)" >&2
        return 0
    fi
    echo "setup failed: $repo_rel (exit $setup_status)" >&2
    "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" read "$setup_log" 2>/dev/null | tail -n 20 >&2 || true
    rm -f "$capture"
    echo "agent-task: setup failed in $worktree (exit $setup_status); fix and rerun agent-task start $id" >&2
    return 1
}

workspace_state_base() {
    local new_base=$1
    "$AGENT_KIT_PYTHON" - "$ws_state" "$new_base" <<'PY'
import json, os, sys
path, new_base = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as handle:
        value = json.load(handle)
except (OSError, ValueError):
    raise SystemExit(2)
if not isinstance(value, dict):
    raise SystemExit(2)
value["base"] = new_base
temporary = path + ".tmp." + str(os.getpid())
with open(temporary, "w", encoding="utf-8") as handle:
    json.dump(value, handle, indent=2, sort_keys=True)
    handle.write("\n")
os.replace(temporary, path)
PY
}

workspace_load_state() {
    local rows row repo_rel worktree expected_worktree
    workspace_safe_dirs || return $?
    ws_state="$root/build/tasks/$id.json"
    [[ -f $ws_state ]] || { echo "missing task state: run agent-task start $id" >&2; return 1; }
    ws_id=$(state_field "$ws_state" id) && ws_base=$(state_field "$ws_state" base) &&
        ws_hotfix=$(state_field "$ws_state" hotfix) && ws_version=$(state_field "$ws_state" version) &&
        ws_branch=$(state_field "$ws_state" branch) || { echo "invalid task state: $ws_state" >&2; return 1; }
    [[ $ws_id == "$id" && $ws_branch == "$branch" ]] || { echo "invalid task state: $ws_state" >&2; return 1; }
    # --base overrides the stored base and is recorded, so a retry and a later done agree with this call.
    if [[ -n $base_override && $base_override != "$ws_base" ]]; then
        workspace_state_base "$base_override" || { echo "invalid task state: $ws_state" >&2; return 1; }
    fi
    if [[ -n $base_override ]]; then ws_base=$base_override; fi
    rows=$("$AGENT_KIT_PYTHON" - "$ws_state" <<'PY'
import json, sys
try:
    value = json.load(open(sys.argv[1], encoding="utf-8"))
    if not isinstance(value, dict):
        raise ValueError()
    if "repos" in value:
        repos = value["repos"]
    else:
        repos = [{"repo": value["repo"], "worktree": value["worktree"]}]
    if not isinstance(repos, list) or not repos:
        raise ValueError()
    for item in repos:
        if not isinstance(item, dict):
            raise ValueError()
        repo, worktree = item["repo"], item["worktree"]
        if not isinstance(repo, str) or not isinstance(worktree, str) or any(c in repo + worktree for c in "\r\n\t"):
            raise ValueError()
        print(repo + "\t" + worktree)
except (OSError, ValueError, KeyError, TypeError):
    raise SystemExit(1)
PY
    ) || { echo "invalid task state: $ws_state" >&2; return 1; }
    ws_repos=(); ws_worktrees=(); ws_repo_abss=()
    while IFS=$'\t' read -r repo_rel worktree; do
        workspace_repo_listed "$repo_rel" || { echo "invalid task state repo: $repo_rel" >&2; return 1; }
        expected_worktree=$(workspace_expected_worktree "$repo_rel" "$ws_branch") || return $?
        [[ $worktree == "$expected_worktree" ]] || { echo "invalid task state worktree: $worktree" >&2; return 1; }
        ws_repos+=("$repo_rel"); ws_worktrees+=("$worktree"); ws_repo_abss+=("$root/$repo_rel")
    done <<<"$rows"
}

workspace_select_participants() {
    local i ahead
    ws_participant_repos=(); ws_participant_worktrees=()
    for ((i=0; i<${#ws_repos[@]}; i++)); do
        workspace_worktree_matches "${ws_repo_abss[i]}" "${ws_worktrees[i]}" "$ws_branch" || { echo "missing worktree for ${ws_repos[i]}: ${ws_worktrees[i]}" >&2; return 1; }
    done
    if [[ $ws_base == task/* ]]; then
        for ((i=0; i<${#ws_repos[@]}; i++)); do
            if ! git -C "${ws_worktrees[i]}" fetch --quiet origin "$ws_base"; then
                echo "refusing: cannot fetch ${ws_repos[i]} origin/$ws_base$(merged_base_hint "$ws_base")" >&2
                return 1
            fi
        done
    fi
    for ((i=0; i<${#ws_repos[@]}; i++)); do
        if ! git -C "${ws_worktrees[i]}" rev-parse --verify --quiet "origin/$ws_base^{commit}" >/dev/null; then
            echo "refusing: missing origin/$ws_base for ${ws_repos[i]}$(merged_base_hint "$ws_base")" >&2
            return 1
        fi
        ahead=$(git -C "${ws_worktrees[i]}" rev-list --count "origin/$ws_base..HEAD")
        if ((ahead == 0)); then echo "skip ${ws_repos[i]}: no commits ahead of origin/$ws_base" >&2; continue; fi
        ws_participant_repos+=("${ws_repos[i]}"); ws_participant_worktrees+=("${ws_worktrees[i]}")
    done
    ((${#ws_participant_repos[@]} > 0)) || { echo "refusing: no repositories have commits ahead of origin/$ws_base" >&2; return 1; }
}

workspace_section() {
    local name=$1
    printf '%s\n' "$brief" | awk -v heading="## $name" '
        index($0, heading) == 1 { inside=1; next }
        inside && /^## / { exit }
        inside { print }
    '
}

workspace_body_write() {
    local body_file=$1 linked=$2 current=$3 worktree=${4:-$root}
    local pr_body report report_file report_error report_status i brief_tmp chain_file brief_display report_arg chain_arg
    local linked_args=()
    pr_body=$(config pr.body)
    report_file=$(mktemp); report_error=$(mktemp); brief_tmp=$(mktemp); chain_file=$(mktemp)
    if [[ $pr_body == full ]]; then
        {
            echo "## Goal"; workspace_section Goal
            echo "## Acceptance"; workspace_section Acceptance
            if [[ -n $ws_version ]]; then echo; echo "## Version"; echo; echo "$ws_version"; fi
            if [[ $ws_hotfix == yes ]]; then echo; echo "## Hotfix"; echo; echo "Back-merge/cherry-pick is the user's call."; fi
            echo "## Worker report"; echo
            report=$(ls -t "$root/build/logs/$id.out" "$root/build/logs/$id"-fix*.out 2>/dev/null | head -1 || true)
            if [[ -n $report ]]; then
                report_status=0
                "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" read "${report##*/}" >"$report_file" 2>"$report_error" || report_status=$?
                if ((report_status == 0)); then echo "From \`$report\` (latest run):"; echo; forge_body_cap report "$report_file" "$report"; echo
                elif ((report_status == 3)); then echo "Worker report: refused ($(tr '\n' ' ' <"$report_error"))"
                else echo "(no report file)"; fi
            else echo "(no report file)"; fi
            if "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" read "$id.chain.md" >"$chain_file" 2>/dev/null; then
                followups=$(chain_followups "$chain_file")
                if [[ -n $followups ]]; then echo; echo "## Follow-ups (not blocking)"; echo; printf '%s\n' "$followups"; fi
            fi
            if [[ $linked == yes ]]; then
                echo; echo "## Linked MRs"; echo
                for ((i=0; i<${#pr_repos[@]}; i++)); do
                    echo "- ${pr_repos[i]}: ${pr_urls[i]}"
                    [[ ${pr_repos[i]} == "$current" ]] && echo "  (this MR)"
                done
            fi
            if [[ $attribution == default ]]; then echo; echo '🤖 Generated with [Claude Code](https://claude.com/claude-code)'; fi
        } >"$body_file"
    else
        printf '%s\n' "$brief" >"$brief_tmp"
        brief_display="$id (${brief_path##*/})"
        if [[ $(inside_repo "$brief_path") == yes ]]; then brief_display=${brief_path#"$root"/}; fi
        report_arg=""
        report=$(ls -t "$root/build/logs/$id.out" "$root/build/logs/$id"-fix*.out 2>/dev/null | head -1 || true)
        if [[ -n $report ]] && "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" read "${report##*/}" >"$report_file" 2>/dev/null; then
            report_arg=$report_file
        fi
        chain_arg=""
        if "$AGENT_KIT_PYTHON" "$safe_file" --root "$root" read "$id.chain.md" >"$chain_file" 2>/dev/null; then
            chain_arg=$chain_file
        fi
        if [[ $linked == yes ]]; then
            for ((i=0; i<${#pr_repos[@]}; i++)); do
                linked_args+=("${pr_repos[i]}" "${pr_urls[i]}")
            done
        fi
        pr_short_body "$brief_tmp" "$brief_display" "$id" "$worktree" "$ws_base" workspace \
            "$report_arg" "$chain_arg" "$attribution" \
            "$ws_version" "$ws_hotfix" "$linked" "$current" ${linked_args[@]+"${linked_args[@]}"} >"$body_file"
    fi
    forge_body_cap body "$body_file"
    rm -f "$report_file" "$report_error" "$brief_tmp" "$chain_file"
}

