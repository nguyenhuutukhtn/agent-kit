#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Offline tests for `agent-task start <ID> --bug <meegle-url>` and `lib/bugbrief.py`.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIX="$HERE/test/fixtures/meegle"
T="$(mktemp -d "${TMPDIR:-/tmp}/bugbrief-test.XXXXXX")"
T="$(cd "$T" && pwd -P)"
export AGENT_NOTIFY=0
export AGENT_RUNS_DIR="$T/runs"
trap 'rm -rf "$T"' EXIT
FAIL=0

ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
has() { if printf '%s\n' "$1" | grep -Fq -- "$2"; then echo yes; else echo no; fi; }
file_has() { if grep -Fq -- "$2" "$1" 2>/dev/null; then echo yes; else echo no; fi; }

mkdir -p "$T/meegle-bin"
cat >"$T/meegle-bin/meegle" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
FIX_DIR="${FAKE_MEEGLE_FIXTURES:?}"
for arg in "$@"; do
    case "$arg" in
        --host|--host=*|--profile|--profile=*)
            echo "unexpected host/profile flag: $arg" >&2
            exit 99 ;;
    esac
done
sub1=${1:-}
sub2=${2:-}
shift 2 || true
if [[ -n ${FAKE_MEEGLE_FAIL_CMD:-} && $FAKE_MEEGLE_FAIL_CMD == "$sub1" ]]; then
    echo "${FAKE_MEEGLE_FAIL_MSG:-simulated failure}" >&2
    exit 1
fi
case "$sub1 $sub2" in
    "url decode")
        url=
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --url) url=$2; shift 2 ;;
                *) echo "unexpected url decode arg: $1" >&2; exit 2 ;;
            esac
        done
        [[ -n $url ]] || { echo "missing --url" >&2; exit 2; }
        if [[ -n ${FAKE_MEEGLE_URL_KIND:-} ]]; then
            python3 - "$FIX_DIR/url-decode.json" "$FAKE_MEEGLE_URL_KIND" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
d["url_kind"] = sys.argv[2]
print(json.dumps(d))
PY
        else
            cat "$FIX_DIR/url-decode.json"
        fi
        ;;
    "project search")
        pkey= fmt=
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --project-key) pkey=$2; shift 2 ;;
                --format) fmt=$2; shift 2 ;;
                *) echo "unexpected project search arg: $1" >&2; exit 2 ;;
            esac
        done
        [[ -n $pkey && $fmt == json ]] || { echo "missing project search args" >&2; exit 2; }
        case "${FAKE_MEEGLE_PROJECTS:-1}" in
            0) printf '{"projects":[]}\n' ;;
            2) printf '{"projects":[{"name":"Alpha Project","project_key":"p1","simple_name":"demo01"},{"name":"Beta Project","project_key":"p2","simple_name":"demo01"}]}\n' ;;
            *) cat "$FIX_DIR/project-search.json" ;;
        esac
        ;;
    "workitem get")
        pkey= wid= params= fmt=
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --project-key) pkey=$2; shift 2 ;;
                --work-item-id) wid=$2; shift 2 ;;
                --params) params=$2; shift 2 ;;
                --format) fmt=$2; shift 2 ;;
                *) echo "unexpected workitem get arg: $1" >&2; exit 2 ;;
            esac
        done
        [[ -n $pkey && -n $wid && -n $params && $fmt == json ]] || { echo "missing workitem get args" >&2; exit 2; }
        if [[ -n ${FAKE_MEEGLE_WORKITEM_FILE:-} ]]; then
            cat "$FAKE_MEEGLE_WORKITEM_FILE"
        else
            cat "$FIX_DIR/workitem-get.json"
        fi
        ;;
    "attachment +download")
        url=${1:-}; shift || true
        pkey= wid= out=
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --project-key) pkey=$2; shift 2 ;;
                --work-item-id) wid=$2; shift 2 ;;
                --output) out=$2; shift 2 ;;
                *) echo "unexpected attachment arg: $1" >&2; exit 2 ;;
            esac
        done
        [[ -n $url && -n $pkey && -n $wid && -n $out ]] || { echo "missing attachment args" >&2; exit 2; }
        if [[ ${FAKE_MEEGLE_DOWNLOAD_FAIL:-0} == 1 ]]; then
            echo "failed to fetch $url (token=FILETOKEN)" >&2
            exit 1
        fi
        if [[ ${FAKE_MEEGLE_DOWNLOAD_MISSING:-0} == 1 ]]; then
            cat "$FIX_DIR/attachment-download.json"
            exit 0
        fi
        mkdir -p "$(dirname "$out")"
        printf 'fake-bytes-for-%s\n' "$(basename "$out")" >"$out"
        cat "$FIX_DIR/attachment-download.json"
        ;;
    *)
        echo "unknown meegle command: $sub1 $sub2" >&2
        exit 2
        ;;
esac
SH
chmod +x "$T/meegle-bin/meegle"
export FAKE_MEEGLE_FIXTURES="$FIX"

git_init() {
    git init -q "$1"
    git -C "$1" config user.email test@example.com
    git -C "$1" config user.name test
}

URL="https://project.larksuite.com/demo01/bug/detail/10000001"
BASE_PATH="$PATH"
export PATH="$T/meegle-bin:$HERE/bin:$BASE_PATH"

# ---- Repo mode fixture ----
R="$T/repo"
git_init "$R"
mkdir -p "$R/src" "$R/docs/tasks"
printf 'export const x = 1\n' >"$R/src/app.ts"
cat >"$R/.agent-kit.toml" <<'TOML'
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
TOML
git -C "$R" add -A && git -C "$R" commit -qm base
git -C "$R" branch -M main
HEAD_BEFORE=$(git -C "$R" rev-parse HEAD)
BRANCHES_BEFORE=$(git -C "$R" branch --list | tr '\n' '|')

# 1. Fixture run in repo mode
st=0
(cd "$R" && agent-task start BUG-1 --bug "$URL" >"$T/bug1.out" 2>"$T/bug1.err") || st=$?
STUB="$R/docs/tasks/BUG-1.md"
out1=$(cat "$T/bug1.out")
err1=$(cat "$T/bug1.err")
ok "fixture run exit 0 and writes stub" "$st|$([[ -f $STUB ]] && echo yes || echo no)" "0|yes"
ok "fixture run prints stub path and next hint" "$(has "$out1" "docs/tasks/BUG-1.md")|$(has "$out1" "next: complete Owns/Cause/Fix/Verify, then agent-task start BUG-1")" "yes|yes"
ok "fixture run header and title without prefixes" "$(file_has "$STUB" "# BUG-1 — Default Content tab is not restored when returning to the page")|$(file_has "$STUB" "Size: S · Lane: quick")|$(file_has "$STUB" "Bug: $URL")|$(file_has "$STUB" "Wave: none · Owns: TODO")" "yes|yes|yes|yes"
ok "fixture run parsed Bug metadata" "$(file_has "$STUB" "- Env: UAT - module-a")|$(file_has "$STUB" "- Screen: Content Review")|$(file_has "$STUB" "- Priority: P2")|$(file_has "$STUB" "- Status: OPEN")|$(file_has "$STUB" "- Reporter: Reporter One")|$(file_has "$STUB" "user@example.com")" "yes|yes|yes|yes|yes|no"
ok "fixture run masked secrets present and keyword intact" "$(file_has "$STUB" "| Password | *** |")|$(file_has "$STUB" "api_token: ***")|$(file_has "$STUB" "search keyword")" "yes|yes|yes"
ok "fixture run sections and default Retest" "$(file_has "$STUB" "## Repro")|$(file_has "$STUB" "## Attachments")|$(file_has "$STUB" "## Cause")|$(file_has "$STUB" "## Fix")|$(file_has "$STUB" "## Verify")|$(file_has "$STUB" "## Retest")|$(file_has "$STUB" "1. Open **Content Review** and select **Default Content**.")|$(file_has "$STUB" "## Out of scope")" "yes|yes|yes|yes|yes|yes|yes|yes"

# Check secrets / tokens / goapi never appear anywhere
leak_check() {
    local word=$1
    if grep -Fq -- "$word" "$STUB" "$T/bug1.out" "$T/bug1.err" 2>/dev/null; then
        echo leaked; return
    fi
    if grep -R -Fq -- "$word" "$R/build" "$R/docs/tasks" 2>/dev/null; then
        echo leaked; return
    fi
    echo clean
}
ok "no secrets or goapi anywhere" "$(leak_check 'Hunter2!x')|$(leak_check 'sk-live-abc123')|$(leak_check 'FILETOKEN')|$(leak_check 'goapi')" "clean|clean|clean|clean"

# Check attachments downloaded and listed
VIDEO="$R/build/scratch/BUG-1/Screen_Recording_2026-11-30_at_11.04.58.mov"
IMG="$R/build/scratch/BUG-1/image-1.png"
ok "attachments downloaded with sanitised names" "$([[ -f $VIDEO ]] && echo yes || echo no)|$([[ -f $IMG ]] && echo yes || echo no)" "yes|yes"
ok "stub lists both local attachment paths and rewrites inline image" "$(file_has "$STUB" "build/scratch/BUG-1/Screen_Recording_2026-11-30_at_11.04.58.mov")|$(file_has "$STUB" "build/scratch/BUG-1/image-1.png")|$(file_has "$STUB" "![](build/scratch/BUG-1/image-1.png)")" "yes|yes|yes"

# Check git HEAD and branches unchanged
HEAD_AFTER=$(git -C "$R" rev-parse HEAD)
BRANCHES_AFTER=$(git -C "$R" branch --list | tr '\n' '|')
ok "no branch created and git HEAD unchanged" "$([[ $HEAD_BEFORE == "$HEAD_AFTER" ]] && echo same || echo diff)|$([[ $BRANCHES_BEFORE == "$BRANCHES_AFTER" ]] && echo same || echo diff)" "same|same"

# Fresh stub fails agent-brief lint
lint_st=0
lint_out=$(cd "$R" && agent-brief lint BUG-1 2>&1) || lint_st=$?
ok "fresh stub fails lint with Cause still TODO" "$lint_st|$(has "$lint_out" "bug brief: Cause still TODO")|$(has "$lint_out" "bug brief: header still TODO")|$(has "$lint_out" "bug brief: Fix still TODO")|$(has "$lint_out" "bug brief: Verify still TODO")" "1|yes|yes|yes|yes"

# 2. Existing brief refuses with exit 1, file unchanged
cp "$STUB" "$T/bug1.orig"
st=0
(cd "$R" && agent-task start BUG-1 --bug "$URL" >"$T/exists.out" 2>"$T/exists.err") || st=$?
ok "existing brief refuses exit 1 and unchanged" "$st|$(cmp -s "$STUB" "$T/bug1.orig" && echo same || echo changed)" "1|same"

# 3. --bug --worktree refuses exit 2
st=0
(cd "$R" && agent-task start BUG-WT --bug "$URL" --worktree >"$T/wt.out" 2>"$T/wt.err") || st=$?
ok "bug with worktree exits 2 and writes nothing" "$st|$([[ -e $R/docs/tasks/BUG-WT.md ]] && echo wrote || echo none)" "2|none"

# 4. --dry-run --bug prints stub and writes nothing
st=0
(cd "$R" && agent-task start BUG-DRY --dry-run --bug "$URL" >"$T/dry.out" 2>"$T/dry.err") || st=$?
dry_out=$(cat "$T/dry.out")
ok "dry-run bug prints stub and writes nothing" "$st|$([[ -e $R/docs/tasks/BUG-DRY.md ]] && echo wrote || echo none)|$([[ -e $R/build/scratch/BUG-DRY ]] && echo wrote || echo none)|$(has "$dry_out" "# BUG-DRY — Default Content tab is not restored")|$(has "$dry_out" "| Password | *** |")" "0|none|none|yes|yes"
ok "dry-run bug leaks no secrets or goapi" "$(has "$dry_out" "Hunter2!x")|$(has "$dry_out" "sk-live-abc123")|$(has "$dry_out" "FILETOKEN")|$(has "$dry_out" "goapi")" "no|no|no|no"

# 5. Failing attachment download -> exit 0, warning, (download failed) entry, no leaks
st=0
(cd "$R" && FAKE_MEEGLE_DOWNLOAD_FAIL=1 agent-task start BUG-DLFAIL --bug "$URL" >"$T/dlf.out" 2>"$T/dlf.err") || st=$?
DLSTUB="$R/docs/tasks/BUG-DLFAIL.md"
dl_err=$(cat "$T/dlf.err")
ok "failing download exits 0 with warning and entry" "$st|$(has "$dl_err" "warning:")|$(file_has "$DLSTUB" "(download failed)")" "0|yes|yes"
ok "failing download leaks no goapi or FILETOKEN" "$(has "$dl_err" "goapi")|$(has "$dl_err" "FILETOKEN")|$(file_has "$DLSTUB" "goapi")|$(file_has "$DLSTUB" "FILETOKEN")" "no|no|no|no"

# 6. Non-detail URL -> exit 2, nothing written
st=0
(cd "$R" && FAKE_MEEGLE_URL_KIND=project_home agent-task start BUG-KIND --bug "$URL" >"$T/kind.out" 2>"$T/kind.err") || st=$?
ok "non-detail URL exits 2 and writes nothing" "$st|$([[ -e $R/docs/tasks/BUG-KIND.md ]] && echo wrote || echo none)" "2|none"

# 7. Zero projects -> exit 1, nothing written
st=0
(cd "$R" && FAKE_MEEGLE_PROJECTS=0 agent-task start BUG-P0 --bug "$URL" >"$T/p0.out" 2>"$T/p0.err") || st=$?
ok "zero projects exits 1 and writes nothing" "$st|$([[ -e $R/docs/tasks/BUG-P0.md ]] && echo wrote || echo none)" "1|none"

# 8. Two projects -> exit 1 listing names, nothing written
st=0
(cd "$R" && FAKE_MEEGLE_PROJECTS=2 agent-task start BUG-P2 --bug "$URL" >"$T/p2.out" 2>"$T/p2.err") || st=$?
p2_err=$(cat "$T/p2.err")
ok "two projects exits 1 listing names and writes nothing" "$st|$(has "$p2_err" "Alpha Project")|$(has "$p2_err" "Beta Project")|$([[ -e $R/docs/tasks/BUG-P2.md ]] && echo wrote || echo none)" "1|yes|yes|none"

# 9. Missing meegle on PATH -> exit 1, nothing written (isolated PATH without host meegle)
st=0
(cd "$R" && PATH="$HERE/bin:/usr/bin:/bin" agent-task start BUG-NOMEEGLE --bug "$URL" >"$T/nm.out" 2>"$T/nm.err") || st=$?
ok "missing meegle exits 1 and writes nothing" "$st|$([[ -e $R/docs/tasks/BUG-NOMEEGLE.md ]] && echo wrote || echo none)" "1|none"

# 9b. GFM tables without outer pipes mask secrets too
python3 - "$FIX/workitem-get.json" "$T/workitem-pipeless.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
for f in data.get("work_item_fields", []):
    if f.get("key") == "description":
        f["value"] = (
            "Field | Value\n"
            "---|---\n"
            "User | qa.tester\n"
            "Password | Hunter2!x\n\n"
            "User | Password\n"
            "---|---\n"
            "qa.tester | TopSecret99\n\n"
            "api_secret | BarePipeSecret\n"
        )
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    json.dump(data, handle)
PY
st=0
(cd "$R" && FAKE_MEEGLE_WORKITEM_FILE="$T/workitem-pipeless.json" agent-task start BUG-PIPE --dry-run --bug "$URL" >"$T/pipe.out" 2>"$T/pipe.err") || st=$?
pipe_out=$(cat "$T/pipe.out")
ok "pipe-less GFM tables mask secrets" "$st|$(has "$pipe_out" "Password | ***")|$(has "$pipe_out" "qa.tester | ***")|$(has "$pipe_out" "api_secret | ***")|$(has "$pipe_out" "Hunter2!x")|$(has "$pipe_out" "TopSecret99")|$(has "$pipe_out" "BarePipeSecret")" "0|yes|yes|yes|no|no|no"

# 9c. Exit-0 download that writes no file is reported as (download failed)
st=0
(cd "$R" && FAKE_MEEGLE_DOWNLOAD_MISSING=1 agent-task start BUG-DLMISS --bug "$URL" >"$T/dlm.out" 2>"$T/dlm.err") || st=$?
DLMSTUB="$R/docs/tasks/BUG-DLMISS.md"
dlm_err=$(cat "$T/dlm.err")
ok "exit-0 missing download file warns and marks download failed" "$st|$(has "$dlm_err" "warning:")|$(file_has "$DLMSTUB" "(download failed)")|$(file_has "$DLMSTUB" "build/scratch/BUG-DLMISS/image-1.png")" "0|yes|yes|no"

# 10. CLI error masks secrets -> exit 1, masked stderr, nothing written
st=0
(cd "$R" && FAKE_MEEGLE_FAIL_CMD=workitem FAKE_MEEGLE_FAIL_MSG="auth failed api_token: sk-live-abc123" agent-task start BUG-CLIERR --bug "$URL" >"$T/ce.out" 2>"$T/ce.err") || st=$?
ce_err=$(cat "$T/ce.err")
ok "CLI error exits 1 with masked error line" "$st|$(has "$ce_err" "api_token: ***")|$(has "$ce_err" "sk-live-abc123")|$([[ -e $R/docs/tasks/BUG-CLIERR.md ]] && echo wrote || echo none)" "1|yes|no|none"

# ---- Workspace mode fixture ----
W="$T/workspace"
mkdir -p "$W/app/a" "$W/docs/tasks"
git_init "$W/app/a"
printf 'x\n' >"$W/app/a/file.txt"
git -C "$W/app/a" add -A && git -C "$W/app/a" commit -qm base
cat >"$W/.agent-kit.toml" <<'TOML'
[workspace]
repos = ["app/*"]
worktrees_dir = "wt"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
TOML

st=0
(cd "$W" && agent-task start WBUG-1 --bug "$URL" >"$T/wbug.out" 2>"$T/wbug.err") || st=$?
WSTUB="$W/docs/tasks/WBUG-1.md"
ok "workspace mode bug start writes stub and downloads" "$st|$([[ -f $WSTUB ]] && echo yes || echo no)|$([[ -f $W/build/scratch/WBUG-1/image-1.png ]] && echo yes || echo no)|$([[ -d $W/wt ]] && echo wt || echo nowt)" "0|yes|yes|nowt"

st=0
(cd "$W" && agent-task start WBUG-DRY --dry-run --bug "$URL" >"$T/wdry.out" 2>"$T/wdry.err") || st=$?
ok "workspace mode dry-run bug prints stub and writes nothing" "$st|$([[ -e $W/docs/tasks/WBUG-DRY.md ]] && echo wrote || echo none)|$(has "$(cat "$T/wdry.out")" "# WBUG-DRY — ")" "0|none|yes"

# ---- Installed-style layout: bin copied without sibling lib/ ----
mkdir -p "$T/inst-bin" "$T/inst-lib"
cp "$HERE/bin/agent-task" "$HERE/bin/agent-kit" "$T/inst-bin/"
cp "$HERE"/lib/task-*.sh "$T/inst-lib/"
cp "$HERE"/lib/*.py "$T/inst-lib/"
mkdir -p "$T/agentkit" && cp "$HERE"/agentkit/*.py "$T/agentkit/"
st=0
(cd "$R" && AGENT_KIT_LIB="$T/inst-lib" PATH="$T/meegle-bin:$T/inst-bin:$BASE_PATH" "$T/inst-bin/agent-task" start BUG-INST --dry-run --bug "$URL" >"$T/inst.out" 2>"$T/inst.err") || st=$?
ok "installed layout runs --bug via AGENT_KIT_LIB" "$st|$(has "$(cat "$T/inst.out")" "# BUG-INST — ")" "0|yes"

exit "$FAIL"
