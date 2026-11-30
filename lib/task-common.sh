# Task common functions.
config() { python3 "$lib/config.py" "$1"; }

main_root() {
    local common_dir
    common_dir=$(git rev-parse --git-common-dir)
    case $common_dir in /*) ;; *) common_dir="$PWD/$common_dir" ;; esac
    (cd "$(dirname "$common_dir")" && pwd -P)
}

task_worktree_path() {
    local task_id=$1 checkout_root
    checkout_root=$(main_root)
    printf '%s/%s-%s\n' "$(dirname "$checkout_root")" "$(basename "$checkout_root")" "$task_id"
}

clear_review_notice() {
    python3 - "$id" <<'PY' || true
import fcntl, json, os, sys, tempfile, time
directory = os.environ.get("AGENT_RUNS_DIR", os.path.expanduser("~/.agent-runs"))
path = os.path.join(directory, "user-turn.json")
if not os.path.exists(path): raise SystemExit(0)
lock = open(os.path.join(directory, "user-turn.lock"), "a+")
try:
    deadline = time.time() + 2
    while True:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB); break
        except BlockingIOError:
            if time.time() >= deadline: raise SystemExit(0)
            time.sleep(.02)
    try:
        with open(path) as handle: items = json.load(handle)
    except Exception: raise SystemExit(0)
    if not isinstance(items, list): raise SystemExit(0)
    mode = os.stat(path).st_mode & 0o7777
    items = [x for x in items if not (isinstance(x, dict) and x.get("title") == "PR ready for review: " + sys.argv[1])]
    fd, tmp = tempfile.mkstemp(prefix=".user-turn.", dir=directory)
    os.fchmod(fd, mode)
    with os.fdopen(fd, "w") as handle: json.dump(items, handle); handle.write("\n")
    os.replace(tmp, path)
finally:
    lock.close()
PY
}

last_brief_from_git() {
    local git_dir=$1 ref=$2 rel=$3 commit
    commit=$(git -C "$git_dir" log --diff-filter=AM -1 --format=%H "$ref" -- "$rel" 2>/dev/null) || return 0
    [[ -n $commit ]] || return 0
    git -C "$git_dir" show "$commit:$rel" 2>/dev/null || true
}

mark_task_done() {
    mkdir -p "$1/build/logs" && : >"$1/build/logs/$id.done" || echo "warning: cannot write $1/build/logs/$id.done" >&2
}

require_done_record() {
    [[ -f $1/build/logs/$id.done ]] && return 0
    echo "refusing: $id has no done record; run agent-task done $id" >&2
    return 1
}

run_tracker_done() {
    local tracker_root=$1 tracker_base=$2 tracker_brief_file=${3:-} tracker_brief_text=${4:-}
    if [[ -n $tracker_brief_file && -f $tracker_brief_file ]]; then
        python3 "$lib/tracker.py" done --id "$id" --root "$tracker_root" --base "$tracker_base" --brief "$tracker_brief_file" || true
    elif [[ -n $tracker_brief_text ]]; then
        printf '%s\n' "$tracker_brief_text" | python3 "$lib/tracker.py" done --id "$id" --root "$tracker_root" --base "$tracker_base" --brief-stdin || true
    fi
}

run_repo_check() {
    local check_cwd=$1 check_base=$2 check_cmd=$3 label=${4:-} task_base_sha
    local -a command=(bash -c "$check_cmd")
    if [[ -n $label ]]; then command=(python3 "$lib/hostlock.py" run heavy -- bash -c "$check_cmd"); fi
    if task_base_sha=$(git -C "$check_cwd" merge-base HEAD "origin/$check_base" 2>/dev/null); then
        (cd "$check_cwd" && AGENT_NOTIFY=0 AGENT_TASK_BASE="$task_base_sha" AGENT_HOSTLOCK_LABEL="$label" "${command[@]}")
    else
        (cd "$check_cwd" && unset AGENT_TASK_BASE && AGENT_NOTIFY=0 AGENT_HOSTLOCK_LABEL="$label" "${command[@]}")
    fi
}

load_forge() {
    local forge
    [[ $forge_loaded == true ]] && return 0
    forge=$(config repo.forge)
    case $forge in
        github) source "$lib/forge-github.sh" ;;
        gitlab) source "$lib/forge-gitlab.sh" ;;
        *) echo "agent-task: unsupported forge: $forge" >&2; return 2 ;;
    esac
    forge_loaded=true
}

# A stacked task's base task/<other> is deleted when its MR merges; without --base that looks like a broken base.
merged_base_hint() {
    local failed_base=$1
    [[ -z $base_override && $failed_base == task/* ]] || return 0
    printf '%s' '; if the base MR was merged and deleted, rerun with --base <branch>'
}

brief_value() { python3 "$brief_parser" "$1" "$2"; }

repo_brief_value() { python3 "$brief_parser" "$1" --repo-mode "$2"; }

# Lint the brief after its base ref is known. Advisory only: never changes start's exit status,
# prints nothing for a clean brief, and stays silent when an older install lacks agent-brief.
brief_lint() {
    local status=0 output lines=0 summary
    [[ -f $brief_path ]] || return 0
    command -v agent-brief >/dev/null 2>&1 || return 0
    output=$(agent-brief lint --brief "$brief_path" 2>&1) || status=$?
    ((status == 0 || status == 1)) || return 0
    summary=$(printf '%s\n' "$output" | tail -n 1)
    [[ $summary == "lint: 0 errors, 0 warnings" ]] && return 0
    while IFS= read -r line; do
        [[ -n $line && $line != lint:* ]] || continue
        ((lines < 10)) || continue
        printf 'lint: %s\n' "$line" >&2
        lines=$((lines + 1))
    done <<<"$output"
    printf '%s\n' "$summary" >&2
    return 0
}

# Apply the same byte limits to both forge body builders.
forge_body_cap() {
    python3 - "$@" <<'PYCODE'
import sys
mode, path = sys.argv[1:3]
def head_lines(data, limit):
    if len(data) <= limit:
        return data
    head = data[:limit]
    boundary = head.rfind(b"\n")
    return head[:boundary + 1] if boundary >= 0 else head
if mode == "report":
    data = open(path, "rb").read()
    shown = head_lines(data, 20000)
    sys.stdout.buffer.write(shown)
    if len(shown) < len(data):
        sys.stdout.buffer.write(("(worker report truncated: %d of %d bytes; full report in %s)\n" % (len(shown), len(data), sys.argv[3])).encode())
else:
    data = open(path, "rb").read()
    if len(data) > 60000:
        footer = b"\n\xf0\x9f\xa4\x96 Generated with [Claude Code](https://claude.com/claude-code)\n"
        suffix = footer if data.endswith(footer) else b""
        content = data[:-len(suffix)] if suffix else data
        check_start = content.find(b"\n## Check\n")
        check = b""
        if check_start >= 0:
            check = content[check_start:]
            content = content[:check_start]
            # Linked MRs may follow Check in workspace bodies; retain them when they fit.
            linked = check.find(b"\n## Linked MRs\n")
            if linked >= 0 and len(check) + len(suffix) + 100 > 60000:
                check = check[:linked]
        notice = b"\n(PR body truncated: byte limit)\n"
        data = head_lines(content, 60000 - len(check) - len(suffix) - len(notice)) + notice + check + suffix
        with open(path, "wb") as out:
            out.write(data)
PYCODE
}

check_body() {
    python3 - "$1" "$2" <<'PY'
import sys
path, status = sys.argv[1], int(sys.argv[2])
data = open(path, 'rb').read()
lines = data.splitlines(keepends=True)
if len(lines) <= 150:
    selected = data
else:
    limit = 200 if status else 60
    selected = (f"(output truncated: showing the last {limit} of {len(lines)} lines)\n".encode()
                + b''.join(lines[-limit:]))
cap = 50000
if len(selected) > cap:
    notice = b"(output truncated by byte limit)\n"
    selected = notice + selected[-(cap-len(notice)):]
sys.stdout.buffer.write(selected)
PY
}

inside_repo() {
    python3 - "$root" "$1" <<'PY'
import os, sys
try:
    print("yes" if os.path.commonpath((os.path.realpath(sys.argv[1]), os.path.realpath(sys.argv[2]))) == os.path.realpath(sys.argv[1]) else "no")
except ValueError:
    print("no")
PY
}

apply_repo_headers_file() {
    local header_file=$1 header_repo header_base
    header_repo=$(repo_brief_value "$header_file" Repo) || return $?
    [[ -z $header_repo ]] || { echo "Repo: is for workspace mode" >&2; return 2; }
    header_base=$(repo_brief_value "$header_file" Base) || return $?
    if [[ -n $header_base ]]; then base=$header_base; fi
    # --base wins over the brief for this call; it is never persisted in repo mode.
    if [[ -n $base_override ]]; then base=$base_override; fi
}

apply_repo_headers_text() {
    local header_temp status=0
    header_temp=$(mktemp)
    printf '%s\n' "$1" >"$header_temp"
    apply_repo_headers_file "$header_temp" || status=$?
    rm -f "$header_temp"
    return $status
}

commit_with_attribution() {
    local message=$1; shift
    if [[ $attribution == default ]]; then
        git commit --quiet -m "$message" -m "Co-Authored-By: Claude <noreply@anthropic.com>" "$@"
    else
        git commit --quiet -m "$message" "$@"
    fi
}

