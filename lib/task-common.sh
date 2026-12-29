# Task common functions.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
config() { "$AGENT_KIT_PYTHON" "$lib/config.py" "$1"; }

main_root() {
    local common_dir
    common_dir=$(git rev-parse --git-common-dir)
    case $common_dir in /*) ;; *) common_dir="$PWD/$common_dir" ;; esac
    (cd "$(dirname "$common_dir")" && pwd -P)
}

# True when an installed skill link resolves into the main checkout, so switching it off main breaks the skills.
skills_linked_from_main() {
    local checkout_root skill target
    checkout_root=$(main_root) || return 1
    for skill in "$HOME/.claude/skills/agent-orchestration" "$HOME/.claude/skills/pm-core" \
        "${CODEX_HOME:-$HOME/.codex}/skills/agent-orchestration" "${CODEX_HOME:-$HOME/.codex}/skills/pm-core"; do
        [[ -L $skill ]] || continue
        target=$("$AGENT_KIT_PYTHON" -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$skill") || continue
        case $target in "$checkout_root"/*) return 0 ;; esac
    done
    return 1
}

task_worktree_path() {
    local task_id=$1 checkout_root
    checkout_root=$(main_root)
    printf '%s/%s-%s\n' "$(dirname "$checkout_root")" "$(basename "$checkout_root")" "$task_id"
}

clear_review_notice() {
    "$AGENT_KIT_PYTHON" - "$id" <<'PY' || true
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
        "$AGENT_KIT_PYTHON" "$lib/tracker.py" done --id "$id" --root "$tracker_root" --base "$tracker_base" --brief "$tracker_brief_file" || true
    elif [[ -n $tracker_brief_text ]]; then
        printf '%s\n' "$tracker_brief_text" | "$AGENT_KIT_PYTHON" "$lib/tracker.py" done --id "$id" --root "$tracker_root" --base "$tracker_base" --brief-stdin || true
    fi
}

# Run a repo check with its hostlock class; a test/all.sh check self-locks per suite batch so it can yield.
run_repo_check() {
    local check_cwd=$1 check_base=$2 check_cmd=$3 label=${4:-} task_base_sha
    local kit_python=${AGENT_KIT_PYTHON:-}
    [[ -n $kit_python ]] || kit_python=$(. "$(dirname "${BASH_SOURCE[0]}")/python.sh"; printf '%s' "$AGENT_KIT_PYTHON")
    local -a command=(bash -c "$check_cmd")
    local lock_class=other self_yield=no
    if [[ -n $label && $(cd "$check_cwd" && AGENT_KIT_PYTHON=$kit_python config hostlock.selftest 2>/dev/null) == true ]]; then lock_class=selftest; fi
    # test/all.sh holds heavy only for each suite batch and yields between batches; other checks hold it whole.
    if [[ $check_cmd =~ (^|[[:space:];&|])(bash[[:space:]]+)?(\./)?test/all\.sh([[:space:]]|$) ]]; then self_yield=yes; fi
    if [[ -n $label && $self_yield != yes ]]; then command=("$kit_python" "$lib/hostlock.py" run heavy -- bash -c "$check_cmd"); fi
    local tc_reused=
    if [[ -n $label ]] && "$kit_python" "$lib/pipeline.py" verify-reused "$check_cwd" "$(cd "$check_cwd" && AGENT_KIT_PYTHON=$kit_python config repo.typecheck 2>/dev/null)" 2>/dev/null; then
        tc_reused=1
        # fd 4 is the caller's real stdout (run_check_log), so the line shows without --verbose.
        if { true >&4; } 2>/dev/null; then echo "typecheck ok (reused)" >&4; else echo "typecheck ok (reused)"; fi
    fi
    export AGENT_TYPECHECK_REUSED=$tc_reused
    task_base_sha=${check_scope_sha:-}
    [[ -n $task_base_sha ]] || task_base_sha=$(git -C "$check_cwd" merge-base HEAD "origin/$check_base" 2>/dev/null) || task_base_sha=
    if [[ -n $task_base_sha ]]; then
        (cd "$check_cwd" && AGENT_NOTIFY=0 AGENT_TASK_BASE="$task_base_sha" AGENT_HOSTLOCK_LABEL="$label" AGENT_HOSTLOCK_CLASS="$lock_class" "${command[@]}")
    else
        (cd "$check_cwd" && unset AGENT_TASK_BASE && AGENT_NOTIFY=0 AGENT_HOSTLOCK_LABEL="$label" AGENT_HOSTLOCK_CLASS="$lock_class" "${command[@]}")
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

brief_value() { "$AGENT_KIT_PYTHON" "$brief_parser" "$1" "$2"; }

repo_brief_value() { "$AGENT_KIT_PYTHON" "$brief_parser" "$1" --repo-mode "$2"; }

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
    "$AGENT_KIT_PYTHON" - "$@" <<'PYCODE'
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
        tail = b""
        linked_start = content.find(b"\n## Linked MRs\n")
        if linked_start >= 0 and len(content) - linked_start + len(suffix) + 100 <= 60000:
            tail = content[linked_start:]
            content = content[:linked_start]
        notice = b"\n(PR body truncated: byte limit)\n"
        data = head_lines(content, 60000 - len(tail) - len(suffix) - len(notice)) + notice + tail + suffix
        with open(path, "wb") as out:
            out.write(data)
PYCODE
}

chain_followups() { # $1 = chain.md; prints the reviewer follow-up bullets
    awk '$0 == "Follow-ups (not blocking):" { f = 1; next } f && /^- / { print; next } f { exit }' "$1"
}

pr_short_body() {
    AK_LIB_DIR=${BASH_SOURCE[0]%/*} "$AGENT_KIT_PYTHON" - "$@" <<'PYCODE'
import os, re, shlex, subprocess, sys

sys.path.insert(0, os.environ["AK_LIB_DIR"])
import quality

(
    brief_file,
    brief_display,
    task_id,
    repo_dir,
    base_ref,
    body_mode,
    report_file,
    chain_file,
    attribution,
) = sys.argv[1:10]
ws_version = sys.argv[10] if len(sys.argv) > 10 else ""
ws_hotfix = sys.argv[11] if len(sys.argv) > 11 else "no"
linked = sys.argv[12] if len(sys.argv) > 12 else "no"
current_repo = sys.argv[13] if len(sys.argv) > 13 else ""
linked_flat = sys.argv[14:] if len(sys.argv) > 14 else []

CTRL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
FIELD_RE = re.compile(
    r"^\s*(?:[-*]\s+)?(?:\*\*)?(Result|Verified|Changed|Deviations|Needs user|Biggest consumer)(?:\*\*)?\s*:\s*(?:\*\*)?\s*(.*?)\s*$",
    re.IGNORECASE,
)
CHAIN_FOOTER_HEADERS = {"Findings:", "Follow-ups (not blocking):", "Reviewer output:", "Fix round diff stat:"}


def clean_worker_text(text: str, limit: int = 200) -> str:
    text = CTRL_RE.sub("", text)
    # Report links point at local files (file:///home/...): keep only the label.
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"\s+", " ", text).strip()
    if len(text) > limit:
        text = text[: limit - 1].rstrip() + "…"
    return text


def is_none_val(text: str) -> bool:
    return text.strip().rstrip(".").lower() in ("", "none", "n/a", "-")


def read_text(path: str) -> str:
    if not path or not os.path.isfile(path):
        return ""
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        return ""


def extract_section(text: str, name: str) -> str:
    heading = f"## {name}"
    lines = []
    inside = False
    for line in text.splitlines():
        if not inside:
            if line.startswith(heading) and (len(line) == len(heading) or line[len(heading)].isspace()):
                inside = True
            continue
        if line.startswith("## "):
            break
        lines.append(line)
    return "\n".join(lines)


def first_sentence(section_text: str) -> str:
    para = []
    for line in section_text.splitlines():
        stripped = line.strip()
        if not stripped:
            if para:
                break
            continue
        para.append(stripped)
    if not para:
        return ""
    text = re.sub(r"\s+", " ", " ".join(para)).strip()
    in_code = False
    for idx, ch in enumerate(text):
        if ch == "`":
            in_code = not in_code
            continue
        if in_code:
            continue
        if ch in ".!?":
            nxt = text[idx + 1] if idx + 1 < len(text) else ""
            if nxt == "" or nxt.isspace():
                prefix = text[: idx + 1].lower()
                if prefix.endswith(("e.g.", "i.e.")):
                    continue
                return text[: idx + 1].strip()
    return text


def brief_device_check(text: str) -> str:
    for line in text.splitlines():
        if line.startswith("## "):
            break
        if line.startswith("<!--"):
            continue
        for segment in line.rstrip("\r\n").split(" · "):
            if ":" not in segment:
                continue
            key, value = segment.split(":", 1)
            if key.strip() == "Device check":
                val = value.strip()
                if len(val) >= 2 and val.startswith("`") and val.endswith("`"):
                    val = val[1:-1].strip()
                val = re.sub(r"\s+", " ", val).strip()
                return val or "none"
    return "none"


def parse_report(text: str) -> tuple[list[str], str, str]:
    changed_items: list[str] = []
    needs_user = ""
    deviations = ""
    lines = text.splitlines()
    idx = 0
    while idx < len(lines):
        raw = lines[idx]
        m = FIELD_RE.match(raw)
        if not m:
            idx += 1
            continue
        key = m.group(1).lower()
        val = m.group(2).strip()
        if val.endswith("**") and not val.startswith("**"):
            val = val[:-2].strip()
        idx += 1
        if key == "changed":
            items: list[str] = []
            if val:
                for part in re.split(r"[,;]", val):
                    part = re.sub(r"^\s*[-*]\s+", "", part).strip()
                    cleaned = clean_worker_text(part, 200)
                    if cleaned:
                        items.append(cleaned)
            else:
                while idx < len(lines):
                    nxt = lines[idx]
                    if not nxt.strip() or FIELD_RE.match(nxt) or nxt.lstrip().lower().startswith("usage:"):
                        break
                    bm = re.match(r"^\s*[-*]\s+(.+)$", nxt)
                    if not bm:
                        break
                    cleaned = clean_worker_text(bm.group(1), 200)
                    if cleaned:
                        items.append(cleaned)
                    idx += 1
            if len(items) == 1 and is_none_val(items[0]):
                items = []
            changed_items = items
        elif key == "needs user":
            needs_user = clean_worker_text(val, 200)
        elif key == "deviations":
            deviations = clean_worker_text(val, 200)
    return changed_items, needs_user, deviations


def git_diff_changes(repo: str, base: str, mode: str) -> list[str]:
    if not repo or not base:
        return []
    specs = [f"origin/{base}...HEAD", f"{base}...HEAD"] if mode == "workspace" else [f"{base}...HEAD", f"origin/{base}...HEAD"]
    for spec in specs:
        res = subprocess.run(
            ["git", "-C", repo, "diff", "--name-only", spec],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        if res.returncode == 0:
            items = []
            for line in res.stdout.splitlines():
                cleaned = clean_worker_text(line, 200)
                if cleaned:
                    items.append(cleaned)
            return items
    return []


def parse_chain_log(text: str) -> tuple[str, str, int, int]:
    verdict = ""
    reviewer_raw = ""
    blocks: list[list[str]] = []
    current: list[str] = []
    seen_cmds: set[str] = set()
    in_flaky_tail = False
    flaky_tail_lines = 0

    def close_block() -> None:
        nonlocal current, seen_cmds, in_flaky_tail, flaky_tail_lines
        if current:
            blocks.append(current)
            current = []
            seen_cmds = set()
        in_flaky_tail = False
        flaky_tail_lines = 0

    for raw in text.splitlines():
        line = raw.rstrip("\r\n")
        if line in CHAIN_FOOTER_HEADERS:
            break
        if not verdict and line.startswith("Verdict:"):
            v = line[len("Verdict:") :].strip()
            if v in ("PASS", "FIX"):
                verdict = v
            close_block()
        elif not reviewer_raw and line.startswith("Reviewer:"):
            reviewer_raw = line[len("Reviewer:") :].strip()
            close_block()
        elif line.startswith("Verify PASS:"):
            cmd = line[len("Verify PASS:") :].strip()
            if in_flaky_tail and cmd and cmd in seen_cmds:
                close_block()
            current.append("PASS")
            if cmd:
                seen_cmds.add(cmd)
            in_flaky_tail = False
            flaky_tail_lines = 0
        elif line.startswith("Verify FLAKY:"):
            cmd = line[len("Verify FLAKY:") :].strip()
            if in_flaky_tail and cmd and cmd in seen_cmds:
                close_block()
            current.append("PASS")
            if cmd:
                seen_cmds.add(cmd)
            in_flaky_tail = True
            flaky_tail_lines = 0
        elif line.startswith("Verify FAIL:"):
            cmd = line[len("Verify FAIL:") :].strip()
            if in_flaky_tail and cmd and cmd in seen_cmds:
                close_block()
            current.append("FAIL")
            close_block()
        elif in_flaky_tail:
            flaky_tail_lines += 1
            if line.startswith("Replacement:") or flaky_tail_lines > 20:
                close_block()
        else:
            close_block()
    close_block()

    model = ""
    if reviewer_raw:
        r = reviewer_raw.strip()
        if len(r) >= 2 and r.startswith("`") and r.endswith("`"):
            r = r[1:-1].strip()
        try:
            tokens = shlex.split(r)
        except ValueError:
            tokens = r.split()
        for idx, tok in enumerate(tokens):
            if tok == "--model" and idx + 1 < len(tokens):
                model = tokens[idx + 1]
                break
            if tok.startswith("--model=") and len(tok) > len("--model="):
                model = tok[len("--model=") :]
                break
        if not model and tokens and tokens[0].lower() != "none":
            model = os.path.basename(tokens[0])
        model = clean_worker_text(model, 200)

    v_pass = 0
    v_fail = 0
    if blocks:
        last = blocks[-1]
        v_pass = sum(1 for item in last if item == "PASS")
        v_fail = sum(1 for item in last if item == "FAIL")
    return model, verdict, v_pass, v_fail


brief_text = read_text(brief_file)
report_text = read_text(report_file)
chain_text = read_text(chain_file)
should_lines = [clean_worker_text(CTRL_RE.sub("", line).strip(), 200) for line in quality.finding_lines(chain_text.split("\nFindings:\n", 1)[0], "SHOULD")]

goal = first_sentence(extract_section(brief_text, "Goal"))
owner_check = brief_device_check(brief_text)
changes, needs_user, deviations = parse_report(report_text) if report_text else ([], "", "")
if not changes:
    changes = git_diff_changes(repo_dir, base_ref, body_mode)

check_parts: list[str] = []
if chain_text:
    model, verdict, v_pass, v_fail = parse_chain_log(chain_text)
    if verdict:
        check_parts.append(f"review {model} {verdict}" if model else f"review {verdict}")
    if v_pass and v_fail:
        check_parts.append(f"Verify {v_pass} PASS, {v_fail} FAIL")
    elif v_fail:
        check_parts.append(f"Verify {v_fail} FAIL")
    elif v_pass:
        check_parts.append(f"Verify {v_pass} PASS")

risks: list[str] = []
if not is_none_val(needs_user):
    risks.append(f"Needs user: {needs_user}")
if not is_none_val(deviations):
    risks.append(f"Deviations: {deviations}")

blocks: list[list[str]] = []
if goal:
    blocks.append([goal])

if changes:
    change_lines = ["**Changes**"] + [f"- {item}" for item in changes[:5]]
    if len(changes) > 5:
        change_lines.append(f"- and {len(changes) - 5} more")
    blocks.append(change_lines)

meta: list[str] = []
if check_parts:
    meta.append("**Checks:** " + " · ".join(check_parts))
meta.append(f"**Owner check:** {owner_check}")
if risks:
    meta.append("**Risks / follow-ups:** " + "; ".join(risks))
if should_lines:
    shown = should_lines[:5]
    text = "**Quality (SHOULD):** " + " · ".join(shown)
    if len(should_lines) > len(shown):
        text += f" (+{len(should_lines) - len(shown)} more)"
    meta.append(text)
if body_mode == "workspace":
    ws_ver = re.sub(r"\s+", " ", ws_version).strip()
    if ws_ver:
        meta.append(f"**Version:** {ws_ver}")
    if ws_hotfix == "yes":
        meta.append("**Hotfix:** Back-merge/cherry-pick is the user's call.")
if meta:
    blocks.append(meta)

blocks.append([f"Brief: {brief_display} · logs: build/logs/{task_id}.*"])

followups: list[str] = []
in_followups = False
for raw in chain_text.splitlines():
    if raw == "Follow-ups (not blocking):":
        in_followups = True
    elif in_followups and raw.startswith("- "):
        followups.append(clean_worker_text(raw[2:], 300))
    elif in_followups:
        break
if followups:
    blocks.append(["## Follow-ups (not blocking)", ""] + [f"- {item}" for item in followups])

if body_mode == "workspace" and linked == "yes" and len(linked_flat) >= 2:
    linked_lines = ["## Linked MRs", ""]
    for idx in range(0, len(linked_flat) - 1, 2):
        repo_name, url = linked_flat[idx], linked_flat[idx + 1]
        linked_lines.append(f"- {repo_name}: {url}")
        if repo_name == current_repo:
            linked_lines.append("  (this MR)")
    blocks.append(linked_lines)

if attribution == "default":
    blocks.append(["🤖 Generated with [Claude Code](https://claude.com/claude-code)"])

sys.stdout.write("\n\n".join("\n".join(block) for block in blocks) + "\n")
PYCODE
}

inside_repo() {
    "$AGENT_KIT_PYTHON" - "$root" "$1" <<'PY'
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

