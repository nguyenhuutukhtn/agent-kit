#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Offline acceptance tests for `lib/tracker.py` and `agent-task done` Meegle tracker sync.
export AGENT_NOTIFY=0
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIX="$HERE/test/fixtures/meegle"
T="$(mktemp -d "${TMPDIR:-/tmp}/tracker-test.XXXXXX")"
T="$(cd "$T" && pwd -P)"
export AGENT_RUNS_DIR="$T/runs"
trap 'rm -rf "$T"' EXIT
FAIL=0

ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
has() { if printf '%s\n' "$1" | grep -Fq -- "$2"; then echo yes; else echo no; fi; }
file_has() { if grep -Fq -- "$2" "$1" 2>/dev/null; then echo yes; else echo no; fi; }
line_count() { if [[ -f $1 ]]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }

FAKEBIN="$T/fakebin"
mkdir -p "$FAKEBIN"
export FAKE_MEEGLE_FIXTURES="$FIX"

cat >"$FAKEBIN/meegle" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
FIX_DIR="${FAKE_MEEGLE_FIXTURES:?}"
if [[ -n ${FAKE_MEEGLE_LOG:-} ]]; then
    python3 - "$FAKE_MEEGLE_LOG" "$@" <<'PY'
import json, sys
with open(sys.argv[1], "a", encoding="utf-8") as handle:
    handle.write(json.dumps(sys.argv[2:], ensure_ascii=False) + "\n")
PY
fi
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
if [[ -n ${FAKE_MEEGLE_FAIL_CMD:-} && ( $FAKE_MEEGLE_FAIL_CMD == "$sub1" || $FAKE_MEEGLE_FAIL_CMD == "$sub1 $sub2" ) ]]; then
    echo "${FAKE_MEEGLE_FAIL_MSG:-simulated meegle failure}" >&2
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
        cat "$FIX_DIR/url-decode.json"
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
        cat "$FIX_DIR/project-search.json"
        ;;
    "comment add")
        pkey= wid= content=
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --project-key) pkey=$2; shift 2 ;;
                --work-item-id) wid=$2; shift 2 ;;
                --content) content=$2; shift 2 ;;
                *) echo "unexpected comment add arg: $1" >&2; exit 2 ;;
            esac
        done
        [[ -n $pkey && -n $wid && -n $content ]] || { echo "missing comment add args" >&2; exit 2; }
        printf '{}\n'
        ;;
    "workflow transition-state")
        pkey= wid= tid=
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --project-key) pkey=$2; shift 2 ;;
                --work-item-id) wid=$2; shift 2 ;;
                --transition-id) tid=$2; shift 2 ;;
                *) echo "unexpected transition-state arg: $1" >&2; exit 2 ;;
            esac
        done
        [[ -n $pkey && -n $wid && -n $tid ]] || { echo "missing transition-state args" >&2; exit 2; }
        printf '{}\n'
        ;;
    *)
        echo "unexpected meegle command: $sub1 $sub2" >&2
        exit 2
        ;;
esac
SH
chmod +x "$FAKEBIN/meegle"

# Fake gh copied from test/forge.sh for end-to-end agent-task pr/done wiring tests.
export GH_LOG="$T/gh.log" GH_BODY_LOG="$T/gh-body.log" GH_INPUT_LOG="$T/gh-input.log"
: >"$GH_LOG"; : >"$GH_BODY_LOG"; : >"$GH_INPUT_LOG"
cat >"$FAKEBIN/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    if [[ ${args[i]} == --body-file ]]; then
        cat "${args[i+1]}" >>"$GH_BODY_LOG"
    fi
done
if [[ $1 == pr && $2 == view ]]; then
    if [[ "$*" == *"headRefOid"* ]]; then
        [[ -n ${GH_STATE:-} ]] || exit 1
        echo "${GH_STATE} ${GH_HEAD:-}"
    elif [[ "$*" == *"state"* ]]; then
        [[ -n ${GH_STATE:-} ]] || exit 1
        echo "$GH_STATE"
    elif [[ "$*" == *"url"* ]]; then
        [[ -n ${GH_URL:-} ]] || exit 1
        echo "$GH_URL"
    fi
elif [[ $1 == pr && $2 == create ]]; then
    echo "https://example.test/pr/1"
elif [[ $1 == pr && $2 == edit ]]; then
    :
elif [[ $1 == pr && $2 == comment ]]; then
    echo "https://example.test/comment/1"
elif [[ $1 == repo && $2 == view ]]; then
    echo "owner/repo"
elif [[ $1 == api ]]; then
    cat >>"$GH_INPUT_LOG"
    echo '{"html_url":"https://example.test/review/1"}'
fi
GH
chmod +x "$FAKEBIN/gh"

BASE_PATH="$PATH"
export PATH="$FAKEBIN:$HERE/bin:$BASE_PATH"
URL="https://project.larksuite.com/demo01/bug/detail/10000001"
PKEY="proj000000000000000000001"

new_repo() {
    local name=$1 base=${2:-main} repo bare
    repo="$T/$name"
    bare="$T/$name.git"
    git init -q --bare "$bare"
    git init -q -b "$base" "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf 'initial\n' >"$repo/file.txt"
    printf 'build/\n' >"$repo/.gitignore"
    git -C "$repo" add file.txt .gitignore
    git -C "$repo" commit -qm initial
    git -C "$repo" remote add origin "$bare"
    git -C "$repo" push -q -u origin "$base"
    printf '%s\n' "$repo"
}

write_bug_brief() {
    local path=$1 task_id=$2 cause=$3 fix=$4 retest=$5 evidence=${6:-}
    mkdir -p "$(dirname "$path")"
    cat >"$path" <<EOF
# $task_id — Null date crash in review list
Suggested agent: codex · Session: new · Size: S · Lane: quick · Bug: $URL
Wave: none · Owns: \`file.txt\` · Depends on: none

## Bug

- Title: Null date crash in review list

## Repro

Open Content Review with an item without a date.

## Cause

$cause

## Fix

$fix

## Verify

\`\`\`sh
bash test/review.sh
\`\`\`
EOF
    if [[ -n $evidence ]]; then
        printf '\n## Evidence\n\n%s\n' "$evidence" >>"$path"
    fi
    cat >>"$path" <<EOF

## Retest

$retest

## Out of scope

EOF
}

# ---- 1. Config defaults and validation ----
RCFG=$(new_repo cfg)
cfg_defaults=$(cd "$RCFG" && {
    printf 'kind=%s|post=%s|trans=%s|chk=%s|env=%s\n' \
        "$(agent-kit config tracker.kind)" \
        "$(agent-kit config tracker.post)" \
        "$(agent-kit config tracker.retest_transition)" \
        "$(agent-kit config tracker.deploy_check)" \
        "$(agent-kit config tracker.deploy_env)"
})
ok "tracker config defaults" "$cfg_defaults" "kind=|post=false|trans=|chk=|env="

printf '[tracker]\nkind = "jira"\n' >"$RCFG/.agent-kit.toml"
st=0; (cd "$RCFG" && agent-kit config tracker.kind >/dev/null 2>&1) || st=$?
ok "invalid tracker.kind exits 2" "$st" "2"

printf '[tracker]\npost = "yes"\n' >"$RCFG/.agent-kit.toml"
st=0; (cd "$RCFG" && agent-kit config tracker.post >/dev/null 2>&1) || st=$?
ok "non-bool tracker.post exits 2" "$st" "2"

# ---- 2. Dry-run with tracker.kind=meegle, post=false ----
RDRY="$T/unit-dry"
mkdir -p "$RDRY/build/logs" "$RDRY/docs/tasks"
cat >"$RDRY/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = false
retest_transition = "9000001"
TOML
write_bug_brief "$RDRY/docs/tasks/BUG-DRY.md" "BUG-DRY" \
    "Null date in the review list crashed the screen." \
    'Treat a missing date as "No date" in the list mapper.' \
    "Open Content Review with an item without a date."
cat >"$RDRY/build/logs/BUG-DRY.chain.md" <<'EOF'
# Chain BUG-DRY

Verify PASS: bash test/review.sh
EOF
MLOG="$T/meegle-dry.log"; : >"$MLOG"
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-DRY --root "$RDRY" --brief "$RDRY/docs/tasks/BUG-DRY.md" >"$T/dry.out" 2>"$T/dry.err" || st=$?
dry_out=$(cat "$T/dry.out")
ok "dry-run exits 0 and prints preview" \
    "$st|$(has "$dry_out" "tracker (dry-run): comment on 10000001:")|$(has "$dry_out" "**Fixed on main (not deployed yet)**")|$(has "$dry_out" "**Root cause:** Null date")|$(has "$dry_out" "**Solution:** Treat a missing date")|$(has "$dry_out" "- passed: bash test/review.sh")|$(has "$dry_out" "**Please retest:**")|$(has "$dry_out" "tracker (dry-run): transition-state 9000001")" \
    "0|yes|yes|yes|yes|yes|yes|yes"
ok "dry-run comment has no http, task/ branch, or task ID" \
    "$(has "$dry_out" "http")|$(has "$dry_out" "task/")|$(has "$dry_out" "BUG-DRY")" \
    "no|no|no"
ok "dry-run runs read calls only, no write call, no tracker state file" \
    "$(file_has "$MLOG" '"url", "decode"')|$(file_has "$MLOG" '"project", "search"')|$(file_has "$MLOG" '"comment", "add"')|$(file_has "$MLOG" '"transition-state"')|$([[ -e $RDRY/build/logs/BUG-DRY.tracker ]] && echo yes || echo no)" \
    "yes|yes|no|no|no"

# ---- 3. Brief with ## Evidence and multi-round chain log (last block only) ----
REVID="$T/unit-evid"
mkdir -p "$REVID/build/logs" "$REVID/docs/tasks"
cat >"$REVID/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = false
TOML
write_bug_brief "$REVID/docs/tasks/BUG-EV.md" "BUG-EV" \
    "Null date in the review list crashed the screen." \
    'Treat a missing date as "No date" in the list mapper.' \
    "Open Content Review with an item without a date." \
    'Checked on device: list shows "No date".'
cat >"$REVID/build/logs/BUG-EV.chain.md" <<'EOF'
# Chain BUG-EV

Verify PASS: bash test/old-round.sh
Verify FAIL: bash test/review.sh
some failure output
fix round coder output
Verify PASS: bash test/review.sh
Verify PASS: bash test/extra.sh

Findings:
Verify PASS: bash test/quoted-in-review.sh
EOF
MLOG="$T/meegle-ev.log"; : >"$MLOG"
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-EV --root "$REVID" --brief "$REVID/docs/tasks/BUG-EV.md" >"$T/ev.out" 2>"$T/ev.err" || st=$?
ev_out=$(cat "$T/ev.out")
ok "evidence section and last chain block only" \
    "$st|$(has "$ev_out" 'Checked on device: list shows "No date".')|$(has "$ev_out" "- passed: bash test/review.sh")|$(has "$ev_out" "- passed: bash test/extra.sh")|$(has "$ev_out" "old-round.sh")|$(has "$ev_out" "quoted-in-review.sh")" \
    "0|yes|yes|yes|no|no"

# Missing chain log -> automated checks: not recorded
rm -f "$REVID/build/logs/BUG-EV.chain.md"
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-EV --root "$REVID" --brief "$REVID/docs/tasks/BUG-EV.md" >"$T/nochain.out" 2>"$T/nochain.err" || st=$?
ok "missing chain log prints not recorded" \
    "$st|$(has "$(cat "$T/nochain.out")" "- automated checks: not recorded")|$(has "$(cat "$T/nochain.out")" 'Checked on device: list shows "No date".')" \
    "0|yes|yes"

# Flaky-then-pass inside final round keeps earlier PASS lines and counts FLAKY as passed
cat >"$REVID/build/logs/BUG-EV.chain.md" <<'EOF'
# Chain BUG-EV

Verify PASS: bash test/old-round.sh
Verify FAIL: bash test/broken.sh
first round error
fix round coder output
Verify PASS: bash test/first.sh
Verify FLAKY: bash test/flaky.sh
FAIL transient network glitch
retrying once
Verify PASS: bash test/after.sh
EOF
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-EV --root "$REVID" --brief "$REVID/docs/tasks/BUG-EV.md" >"$T/flaky.out" 2>"$T/flaky.err" || st=$?
flaky_out=$(cat "$T/flaky.out")
ok "flaky-then-pass keeps earlier PASS and counts FLAKY as passed" \
    "$st|$(has "$flaky_out" "- passed: bash test/first.sh")|$(has "$flaky_out" "- passed: bash test/flaky.sh")|$(has "$flaky_out" "- passed: bash test/after.sh")|$(has "$flaky_out" "old-round.sh")|$(has "$flaky_out" "broken.sh")" \
    "0|yes|yes|yes|no|no"

# --brief-stdin decodes invalid UTF-8 bytes with replacement and never crashes
st=0
python3 - "$URL" <<'PY' | FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-EV --root "$REVID" --brief-stdin >"$T/bin.out" 2>"$T/bin.err" || st=$?
import sys
url = sys.argv[1].encode("utf-8")
sys.stdout.buffer.write(
    b"# BUG-EV\nBug: " + url + b"\n\n## Cause\nBad bytes \xff\xfe in input.\n\n## Fix\nHandled.\n\n## Retest\nCheck.\n"
)
PY
ok "brief-stdin handles non-UTF-8 bytes with replacement" \
    "$st|$(has "$(cat "$T/bin.out")" "**Root cause:** Bad bytes")|$(line_count "$T/bin.err")" \
    "0|yes|0"

# ---- 4. Real post with deploy_env=UAT, retest_transition=9000001 + idempotent rerun ----
RPOST="$T/unit-post"
mkdir -p "$RPOST/build/logs" "$RPOST/docs/tasks"
cat >"$RPOST/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = true
deploy_env = "UAT"
retest_transition = "9000001"
TOML
write_bug_brief "$RPOST/docs/tasks/BUG-POST.md" "BUG-POST" \
    "Null date in the review list crashed the screen." \
    'Treat a missing date as "No date" in the list mapper.' \
    "Open Content Review with an item without a date."
printf 'Verify PASS: bash test/review.sh\n' >"$RPOST/build/logs/BUG-POST.chain.md"
MLOG="$T/meegle-post.log"; : >"$MLOG"
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-POST --root "$RPOST" --brief "$RPOST/docs/tasks/BUG-POST.md" >"$T/post1.out" 2>"$T/post1.err" || st=$?
post_check=$(python3 - "$MLOG" "$PKEY" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
pkey = sys.argv[2]
comments = [c for c in calls if c[:2] == ["comment", "add"]]
trans = [c for c in calls if c[:2] == ["workflow", "transition-state"]]
ok_comment = (
    len(comments) == 1
    and comments[0][:6] == ["comment", "add", "--project-key", pkey, "--work-item-id", "10000001"]
    and comments[0][6] == "--content"
    and comments[0][7].startswith("**Fixed on UAT**")
    and "http" not in comments[0][7]
    and "task/" not in comments[0][7]
    and "BUG-POST" not in comments[0][7]
)
ok_trans = (
    len(trans) == 1
    and trans[0] == ["workflow", "transition-state", "--project-key", pkey, "--work-item-id", "10000001", "--transition-id", "9000001"]
)
order_ok = calls.index(comments[0]) < calls.index(trans[0]) if (comments and trans) else False
print(f"{ok_comment}|{ok_trans}|{order_ok}")
PY
)
ok "post=true posts comment then transition with exact args" "$st|$post_check" "0|True|True|True"
ok "tracker state records comment and transition" \
    "$(file_has "$RPOST/build/logs/BUG-POST.tracker" "done comment")|$(file_has "$RPOST/build/logs/BUG-POST.tracker" "done transition 9000001")" \
    "yes|yes"

calls_before=$(line_count "$MLOG")
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-POST --root "$RPOST" --brief "$RPOST/docs/tasks/BUG-POST.md" >"$T/post2.out" 2>"$T/post2.err" || st=$?
calls_after=$(line_count "$MLOG")
post2_out=$(cat "$T/post2.out")
ok "rerun adds no meegle call and prints already posted" \
    "$st|$((calls_after - calls_before))|$(has "$post2_out" "already posted done comment")|$(has "$post2_out" "already posted done transition 9000001")" \
    "0|0|yes|yes"

# ---- 5. Empty retest_transition -> comment only + notice ----
RNOTR="$T/unit-notrans"
mkdir -p "$RNOTR/docs/tasks"
cat >"$RNOTR/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = true
retest_transition = ""
TOML
write_bug_brief "$RNOTR/docs/tasks/BUG-NT.md" "BUG-NT" "Cause text." "Fix text." "Retest text."
MLOG="$T/meegle-nt.log"; : >"$MLOG"
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-NT --root "$RNOTR" --brief "$RNOTR/docs/tasks/BUG-NT.md" >"$T/nt.out" 2>"$T/nt.err" || st=$?
ok "empty retest_transition posts comment only with notice" \
    "$st|$(file_has "$MLOG" '"comment", "add"')|$(file_has "$MLOG" '"transition-state"')|$(has "$(cat "$T/nt.out")" "agent-task: tracker: no retest_transition set; comment only")" \
    "0|yes|no|yes"

# ---- 6. deploy_check failure -> stderr message, no call, exit 0 ----
RDEP="$T/unit-deploy"
mkdir -p "$RDEP/docs/tasks"
cat >"$RDEP/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = true
deploy_check = "exit 3"
retest_transition = "9000001"
TOML
write_bug_brief "$RDEP/docs/tasks/BUG-DEP.md" "BUG-DEP" "Cause." "Fix." "Retest."
MLOG="$T/meegle-dep.log"; : >"$MLOG"
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-DEP --root "$RDEP" --brief "$RDEP/docs/tasks/BUG-DEP.md" >"$T/dep.out" 2>"$T/dep.err" || st=$?
ok "deploy_check exit 3 warns on stderr with rerun hint, makes no call, exits 0" \
    "$st|$(has "$(cat "$T/dep.err")" "agent-task: tracker: deploy check failed (exit 3); not reporting fix; rerun: agent-task report BUG-DEP")|$(line_count "$MLOG")|$([[ -e $RDEP/build/logs/BUG-DEP.tracker ]] && echo yes || echo no)" \
    "0|yes|0|no"

# deploy_check runs from repo root when passing
touch "$RDEP/deployed.ok"
cat >"$RDEP/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = true
deploy_check = "test -f deployed.ok"
TOML
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-DEP --root "$RDEP" --brief "$RDEP/docs/tasks/BUG-DEP.md" >"$T/dep2.out" 2>"$T/dep2.err" || st=$?
ok "deploy_check passing from root proceeds to comment" "$st|$(file_has "$MLOG" '"comment", "add"')" "0|yes"

# ---- 7. Brief without Bug: or tracker.kind="" -> silent, no meegle call ----
RNOBUG="$T/unit-nobug"
mkdir -p "$RNOBUG/docs/tasks"
cat >"$RNOBUG/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = true
TOML
cat >"$RNOBUG/docs/tasks/FEAT-1.md" <<'EOF'
# FEAT-1 — Regular feature
Suggested agent: codex · Size: S

## Goal

Feature work.
EOF
MLOG="$T/meegle-silent.log"; : >"$MLOG"
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id FEAT-1 --root "$RNOBUG" --brief "$RNOBUG/docs/tasks/FEAT-1.md" >"$T/nb.out" 2>"$T/nb.err" || st=$?
ok "brief without Bug: is silent with no meegle call" \
    "$st|$(line_count "$MLOG")|$(wc -c <"$T/nb.out" | tr -d ' ')|$(wc -c <"$T/nb.err" | tr -d ' ')" \
    "0|0|0|0"

cat >"$RNOBUG/.agent-kit.toml" <<'TOML'
[tracker]
kind = ""
post = true
TOML
write_bug_brief "$RNOBUG/docs/tasks/BUG-OFF.md" "BUG-OFF" "Cause." "Fix." "Retest."
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-OFF --root "$RNOBUG" --brief "$RNOBUG/docs/tasks/BUG-OFF.md" >"$T/off.out" 2>"$T/off.err" || st=$?
ok "tracker.kind empty is silent with no meegle call" \
    "$st|$(line_count "$MLOG")|$(wc -c <"$T/off.out" | tr -d ' ')|$(wc -c <"$T/off.err" | tr -d ' ')" \
    "0|0|0|0"

# ---- 8. comment add failure -> one warning, no transition, exit 0 ----
RFAIL="$T/unit-fail"
mkdir -p "$RFAIL/docs/tasks"
cat >"$RFAIL/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = true
retest_transition = "9000001"
TOML
write_bug_brief "$RFAIL/docs/tasks/BUG-FAIL.md" "BUG-FAIL" "Cause." "Fix." "Retest."
MLOG="$T/meegle-fail.log"; : >"$MLOG"
st=0
FAKE_MEEGLE_LOG="$MLOG" FAKE_MEEGLE_FAIL_CMD="comment add" FAKE_MEEGLE_FAIL_MSG="boom api_token: sk-live-abc123" \
    python3 "$HERE/lib/tracker.py" done --id BUG-FAIL --root "$RFAIL" --brief "$RFAIL/docs/tasks/BUG-FAIL.md" >"$T/fail.out" 2>"$T/fail.err" || st=$?
fail_err=$(cat "$T/fail.err")
ok "comment add failure warns once masked, skips transition, exits 0" \
    "$st|$(line_count "$T/fail.err")|$(has "$fail_err" "agent-task: tracker:")|$(has "$fail_err" "api_token: ***")|$(has "$fail_err" "sk-live-abc123")|$(file_has "$MLOG" '"transition-state"')|$([[ -e $RFAIL/build/logs/BUG-FAIL.tracker ]] && echo yes || echo no)" \
    "0|1|yes|yes|no|no|no"

# Missing meegle on PATH -> one warning, exit 0
py=$(command -v python3)
mkdir -p "$T/empty-bin"
st=0
PATH="$T/empty-bin" "$py" "$HERE/lib/tracker.py" done --id BUG-FAIL --root "$RFAIL" --brief "$RFAIL/docs/tasks/BUG-FAIL.md" >"$T/nom.out" 2>"$T/nom.err" || st=$?
ok "missing meegle warns once and exits 0" \
    "$st|$(line_count "$T/nom.err")|$(has "$(cat "$T/nom.err")" "agent-task: tracker:")|$(has "$(cat "$T/nom.err")" "meegle CLI not found")" \
    "0|1|yes|yes"

# ---- 9. Secret masking in Cause reaches stdout (dry-run) and meegle (post) masked ----
RSEC="$T/unit-secret"
mkdir -p "$RSEC/docs/tasks"
write_bug_brief "$RSEC/docs/tasks/BUG-SEC.md" "BUG-SEC" \
    "api_token: sk-live-abc123" \
    "Strip token from logs." \
    "Verify logs stay clean."
cat >"$RSEC/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = false
TOML
MLOG="$T/meegle-sec-dry.log"; : >"$MLOG"
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-SEC --root "$RSEC" --brief "$RSEC/docs/tasks/BUG-SEC.md" >"$T/secdry.out" 2>"$T/secdry.err" || st=$?
ok "secret in Cause masked in dry-run stdout" \
    "$st|$(has "$(cat "$T/secdry.out")" "api_token: ***")|$(has "$(cat "$T/secdry.out")" "sk-live-abc123")" \
    "0|yes|no"

cat >"$RSEC/.agent-kit.toml" <<'TOML'
[tracker]
kind = "meegle"
post = true
TOML
MLOG="$T/meegle-sec-post.log"; : >"$MLOG"
st=0
FAKE_MEEGLE_LOG="$MLOG" python3 "$HERE/lib/tracker.py" done --id BUG-SEC --root "$RSEC" --brief "$RSEC/docs/tasks/BUG-SEC.md" >"$T/secpost.out" 2>"$T/secpost.err" || st=$?
ok "secret in Cause masked in meegle payload" \
    "$st|$(file_has "$MLOG" "api_token: ***")|$(file_has "$MLOG" "sk-live-abc123")" \
    "0|yes|no"

# ---- 10. End-to-end wiring: agent-task pr (no tracker) + unmerged done (no tracker) + merged done ----
RWIRE=$(new_repo wire)
cat >"$RWIRE/.agent-kit.toml" <<'TOML'
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"

[tracker]
kind = "meegle"
post = true
deploy_env = "UAT"
retest_transition = "9000001"
TOML
git -C "$RWIRE" add .agent-kit.toml
git -C "$RWIRE" commit -qm config
git -C "$RWIRE" push -q

write_bug_brief "$RWIRE/docs/tasks/WIRE-1.md" "WIRE-1" \
    "Null date in the review list crashed the screen." \
    'Treat a missing date as "No date" in the list mapper.' \
    "Open Content Review with an item without a date." \
    'Checked on device: list shows "No date".'
(cd "$RWIRE" && agent-task start WIRE-1 >/dev/null 2>&1)
printf 'fix\n' >>"$RWIRE/file.txt"
git -C "$RWIRE" add file.txt
git -C "$RWIRE" commit -qm "fix null date"
mkdir -p "$RWIRE/build/logs"
printf 'Verify PASS: bash test/review.sh\n' >"$RWIRE/build/logs/WIRE-1.chain.md"

MLOG="$T/meegle-wire.log"; : >"$MLOG"
st_pr=0
(cd "$RWIRE" && FAKE_MEEGLE_LOG="$MLOG" agent-task pr WIRE-1 >"$T/wpr.out" 2>"$T/wpr.err") || st_pr=$?
ok "agent-task pr makes no meegle call" "$st_pr|$(line_count "$MLOG")" "0|0"

st_unmerged=0
(cd "$RWIRE" && GH_STATE=OPEN FAKE_MEEGLE_LOG="$MLOG" agent-task done WIRE-1 >"$T/wunm.out" 2>"$T/wunm.err") || st_unmerged=$?
ok "unmerged agent-task done refuses and makes no meegle call" "$st_unmerged|$(line_count "$MLOG")" "1|0"

git -C "$RWIRE" push -q origin task/WIRE-1:main
st_done=0
(cd "$RWIRE" && FAKE_MEEGLE_LOG="$MLOG" agent-task done WIRE-1 >"$T/wdone.out" 2>"$T/wdone.err") || st_done=$?
wire_check=$(python3 - "$MLOG" "$PKEY" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
pkey = sys.argv[2]
comments = [c for c in calls if c[:2] == ["comment", "add"]]
trans = [c for c in calls if c[:2] == ["workflow", "transition-state"]]
ok_c = (
    len(comments) == 1
    and comments[0][:6] == ["comment", "add", "--project-key", pkey, "--work-item-id", "10000001"]
    and comments[0][7].startswith("**Fixed on UAT**")
    and 'Checked on device: list shows "No date".' in comments[0][7]
    and "- passed: bash test/review.sh" in comments[0][7]
    and "http" not in comments[0][7]
    and "task/" not in comments[0][7]
    and "WIRE-1" not in comments[0][7]
)
ok_t = len(trans) == 1 and trans[0][-1] == "9000001"
print(f"{ok_c}|{ok_t}")
PY
)
ok "merged agent-task done posts comment and transition" \
    "$st_done|$wire_check|$(git -C "$RWIRE" show-ref --verify --quiet refs/heads/task/WIRE-1 && echo kept || echo deleted)" \
    "0|True|True|deleted"

# ---- 11. Workspace mode multi-repo done: tracker runs once per task, not per repo ----
WS="$T/ws"
mkdir -p "$WS/apps" "$WS/docs/tasks" "$WS/build/logs"
for sub in a b; do
    bare="$T/ws-$sub.git"
    repo="$WS/apps/$sub"
    git init -q --bare "$bare"
    git init -q -b main "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf 'base\n' >"$repo/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm base
    git -C "$repo" remote add origin "$bare"
    git -C "$repo" push -q -u origin main
done
cat >"$WS/.agent-kit.toml" <<'TOML'
[workspace]
repos = ["apps/*"]
worktrees_dir = "wt"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"

[tracker]
kind = "meegle"
post = true
deploy_env = "STG"
retest_transition = "9000001"
TOML
cat >"$WS/docs/tasks/WS-1.md" <<EOF
# WS-1 — Multi-repo bug
Suggested agent: codex · Size: S · Bug: $URL
Repo: apps/a, apps/b · Base: main · Hotfix: no

## Cause

Shared schema mismatch.

## Fix

Aligned parser across apps.

## Verify

\`\`\`sh
true
\`\`\`

## Retest

Retest both screens.
EOF
(cd "$WS" && agent-task start WS-1 >/dev/null 2>&1)
for sub in a b; do
    wt="$WS/wt/apps.$sub@task-WS-1"
    printf 'change\n' >>"$wt/file.txt"
    git -C "$wt" add file.txt
    git -C "$wt" commit -qm "fix $sub"
    git -C "$WS/apps/$sub" push -q origin task/WS-1:main
done
MLOG="$T/meegle-ws.log"; : >"$MLOG"
st_ws=0
(cd "$WS" && FAKE_MEEGLE_LOG="$MLOG" agent-task done WS-1 >"$T/wsdone.out" 2>"$T/wsdone.err") || st_ws=$?
ws_counts=$(python3 - "$MLOG" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
c = sum(1 for x in calls if x[:2] == ["comment", "add"])
t = sum(1 for x in calls if x[:2] == ["workflow", "transition-state"])
print(f"{c}|{t}")
PY
)
ok "workspace done posts once per task across two repos" "$st_ws|$ws_counts" "0|1|1"

# ---- 12. Installed-style layout: copied bin/ without sibling lib/, AGENT_KIT_LIB set ----
mkdir -p "$T/inst-bin" "$T/inst-lib"
cp "$HERE/bin/agent-task" "$HERE/bin/agent-kit" "$T/inst-bin/"
cp "$HERE"/lib/task-*.sh "$T/inst-lib/"
cp "$HERE"/lib/*.py "$HERE"/lib/forge-*.sh "$T/inst-lib/"
mkdir -p "$T/agentkit" && cp "$HERE"/agentkit/*.py "$T/agentkit/"
RINST=$(new_repo inst)
cat >"$RINST/.agent-kit.toml" <<'TOML'
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"

[tracker]
kind = "meegle"
post = false
TOML
git -C "$RINST" add .agent-kit.toml && git -C "$RINST" commit -qm cfg && git -C "$RINST" push -q
write_bug_brief "$RINST/docs/tasks/INST-1.md" "INST-1" "Cause." "Fix." "Retest."
(cd "$RINST" && AGENT_KIT_LIB="$T/inst-lib" PATH="$FAKEBIN:$T/inst-bin:$BASE_PATH" "$T/inst-bin/agent-task" start INST-1 >/dev/null 2>&1)
git -C "$RINST" push -q origin task/INST-1:main
MLOG="$T/meegle-inst.log"; : >"$MLOG"
st_inst=0
(cd "$RINST" && AGENT_KIT_LIB="$T/inst-lib" FAKE_MEEGLE_LOG="$MLOG" PATH="$FAKEBIN:$T/inst-bin:$BASE_PATH" "$T/inst-bin/agent-task" done INST-1 >"$T/inst.out" 2>"$T/inst.err") || st_inst=$?
ok "installed layout runs tracker via AGENT_KIT_LIB" \
    "$st_inst|$(has "$(cat "$T/inst.out")" "tracker (dry-run): comment on 10000001:")" \
    "0|yes"

mv "$T/inst-lib/task-ci.sh" "$T/inst-lib/task-ci.saved"
st_missing=0
(cd "$RINST" && AGENT_KIT_LIB="$T/inst-lib" PATH="$FAKEBIN:$T/inst-bin:$BASE_PATH" "$T/inst-bin/agent-task" check INST-1 >"$T/missing.out" 2>"$T/missing.err") || st_missing=$?
ok "installed layout reports missing task module" \
    "$([[ $st_missing -ne 0 ]] && echo nonzero || echo zero)|$(has "$(cat "$T/missing.err")" "task-ci.sh")" \
    "nonzero|yes"
mv "$T/inst-lib/task-ci.saved" "$T/inst-lib/task-ci.sh"

# ---- 13. Brief edited after start (add ## Evidence), removed by pr, done posts edited Evidence ----
REDIT=$(new_repo edited-brief)
cat >"$REDIT/.agent-kit.toml" <<'TOML'
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"

[tracker]
kind = "meegle"
post = true
deploy_env = "UAT"
retest_transition = "9000001"
TOML
git -C "$REDIT" add .agent-kit.toml && git -C "$REDIT" commit -qm cfg && git -C "$REDIT" push -q
write_bug_brief "$REDIT/docs/tasks/EDIT-1.md" "EDIT-1" \
    "Initial cause." \
    "Initial fix." \
    "Retest screen."
(cd "$REDIT" && agent-task start EDIT-1 >/dev/null 2>&1)
# Edit brief on branch after start (add ## Evidence and refine Fix), commit, then run pr (which removes brief).
write_bug_brief "$REDIT/docs/tasks/EDIT-1.md" "EDIT-1" \
    "Initial cause." \
    "Updated fix wording after review." \
    "Retest screen." \
    "PM device check: verified on staging build 42."
git -C "$REDIT" add docs/tasks/EDIT-1.md && git -C "$REDIT" commit -qm "add evidence to brief"
printf 'fix code\n' >>"$REDIT/file.txt"
git -C "$REDIT" add file.txt && git -C "$REDIT" commit -qm "fix"
mkdir -p "$REDIT/build/logs"
printf 'Verify PASS: bash test/review.sh\n' >"$REDIT/build/logs/EDIT-1.chain.md"
MLOG="$T/meegle-edit.log"; : >"$MLOG"
(cd "$REDIT" && FAKE_MEEGLE_LOG="$MLOG" agent-task pr EDIT-1 >/dev/null 2>&1)
brief_removed_by_pr=$([[ ! -e $REDIT/docs/tasks/EDIT-1.md ]] && echo yes || echo no)
git -C "$REDIT" push -q origin task/EDIT-1:main
st_edit=0
(cd "$REDIT" && FAKE_MEEGLE_LOG="$MLOG" agent-task done EDIT-1 >"$T/editdone.out" 2>"$T/editdone.err") || st_edit=$?
edit_check=$(python3 - "$MLOG" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
comments = [c for c in calls if c[:2] == ["comment", "add"]]
body = comments[0][7] if comments else ""
print(f"{len(comments)}|{'PM device check: verified on staging build 42.' in body}|{'Updated fix wording after review.' in body}")
PY
)
ok "done uses last brief revision with PM-added Evidence after pr removes brief" \
    "$st_edit|$brief_removed_by_pr|$edit_check" \
    "0|yes|1|True|True"

# ---- 14. agent-task report after done with failing then passing deploy_check ----
RREP=$(new_repo report-flow)
cat >"$RREP/.agent-kit.toml" <<'TOML'
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"

[tracker]
kind = "meegle"
post = true
deploy_env = "UAT"
deploy_check = "test -f deployed.ok"
retest_transition = "9000001"
TOML
git -C "$RREP" add .agent-kit.toml && git -C "$RREP" commit -qm cfg && git -C "$RREP" push -q
write_bug_brief "$RREP/docs/tasks/REP-1.md" "REP-1" \
    "Null date crash." \
    "Handle null date." \
    "Retest review list."
(cd "$RREP" && agent-task start REP-1 >/dev/null 2>&1)
write_bug_brief "$RREP/docs/tasks/REP-1.md" "REP-1" \
    "Null date crash." \
    "Handle null date cleanly." \
    "Retest review list." \
    "Checked after build."
git -C "$RREP" add docs/tasks/REP-1.md && git -C "$RREP" commit -qm "update brief with evidence"
printf 'fix\n' >>"$RREP/file.txt"
git -C "$RREP" add file.txt && git -C "$RREP" commit -qm "apply fix"
mkdir -p "$RREP/build/logs"
printf 'Verify PASS: bash test/review.sh\n' >"$RREP/build/logs/REP-1.chain.md"
MLOG="$T/meegle-rep.log"; : >"$MLOG"
(cd "$RREP" && FAKE_MEEGLE_LOG="$MLOG" agent-task pr REP-1 >/dev/null 2>&1)
git -C "$RREP" push -q origin task/REP-1:main

# done runs while deploy_check fails: cleans branch, warns with rerun hint, posts nothing
st_rep_done=0
(cd "$RREP" && FAKE_MEEGLE_LOG="$MLOG" agent-task done REP-1 >"$T/repdone.out" 2>"$T/repdone.err") || st_rep_done=$?
ok "done with failing deploy_check deletes branch, prints rerun hint, makes no meegle call" \
    "$st_rep_done|$(git -C "$RREP" show-ref --verify --quiet refs/heads/task/REP-1 && echo kept || echo deleted)|$([[ ! -e $RREP/docs/tasks/REP-1.md ]] && echo gone || echo present)|$(has "$(cat "$T/repdone.err")" "; rerun: agent-task report REP-1")|$(line_count "$MLOG")" \
    "0|deleted|gone|yes|0"

# Now deploy finishes -> agent-task report REP-1 (no branch, brief from base history) posts once
touch "$RREP/deployed.ok"
st_rep1=0
(cd "$RREP" && FAKE_MEEGLE_LOG="$MLOG" agent-task report REP-1 >"$T/rep1.out" 2>"$T/rep1.err") || st_rep1=$?
rep1_check=$(python3 - "$MLOG" "$PKEY" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
pkey = sys.argv[2]
comments = [c for c in calls if c[:2] == ["comment", "add"]]
trans = [c for c in calls if c[:2] == ["workflow", "transition-state"]]
body = comments[0][7] if comments else ""
ok_c = (
    len(comments) == 1
    and comments[0][:6] == ["comment", "add", "--project-key", pkey, "--work-item-id", "10000001"]
    and "Checked after build." in body
    and "- passed: bash test/review.sh" in body
)
ok_t = len(trans) == 1 and trans[0][-1] == "9000001"
print(f"{ok_c}|{ok_t}")
PY
)
ok "agent-task report posts comment and transition after deploy_check passes" "$st_rep1|$rep1_check" "0|True|True"

# Rerun agent-task report REP-1 -> idempotent, zero new calls
calls_before_rep2=$(line_count "$MLOG")
st_rep2=0
(cd "$RREP" && FAKE_MEEGLE_LOG="$MLOG" agent-task report REP-1 >"$T/rep2.out" 2>"$T/rep2.err") || st_rep2=$?
calls_after_rep2=$(line_count "$MLOG")
ok "second agent-task report adds no calls and prints already posted" \
    "$st_rep2|$((calls_after_rep2 - calls_before_rep2))|$(has "$(cat "$T/rep2.out")" "already posted done comment")" \
    "0|0|yes"

# agent-task report on a task without Bug: is silent with zero meegle calls
mkdir -p "$RREP/docs/tasks"
cat >"$RREP/docs/tasks/NOBUG-1.md" <<'EOF'
# NOBUG-1 — Non-bug task
Suggested agent: codex · Size: S

## Goal

Regular task.
EOF
MLOG_NB="$T/meegle-rep-nobug.log"; : >"$MLOG_NB"
# Never-started ID with an on-disk brief and no done record -> refused, no meegle call
st_rep_nodone=0
(cd "$RREP" && FAKE_MEEGLE_LOG="$MLOG_NB" agent-task report NOBUG-1 >"$T/repnd.out" 2>"$T/repnd.err") || st_rep_nodone=$?
ok "agent-task report without a done record is refused" \
    "$st_rep_nodone|$(has "$(cat "$T/repnd.err")" "refusing: NOBUG-1 has no done record; run agent-task done NOBUG-1")|$(line_count "$MLOG_NB")" \
    "1|yes|0"
mkdir -p "$RREP/build/logs" && : >"$RREP/build/logs/NOBUG-1.done"
st_rep_nb=0
(cd "$RREP" && FAKE_MEEGLE_LOG="$MLOG_NB" agent-task report NOBUG-1 >"$T/repnb.out" 2>"$T/repnb.err") || st_rep_nb=$?
ok "agent-task report on task without Bug: is silent" \
    "$([[ -f $RREP/docs/tasks/NOBUG-1.md ]] && echo exists || echo missing)|$st_rep_nb|$(line_count "$MLOG_NB")|$(wc -c <"$T/repnb.out" | tr -d ' ')|$(wc -c <"$T/repnb.err" | tr -d ' ')" \
    "exists|0|0|0|0"

# Workspace mode: deploy_check runs once at workspace root + workspace agent-task report
cat >"$WS/.agent-kit.toml" <<'TOML'
[workspace]
repos = ["apps/*"]
worktrees_dir = "wt"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"

[tracker]
kind = "meegle"
post = true
deploy_env = "STG"
deploy_check = "test -f ws-deployed.ok"
retest_transition = "9000001"
TOML
cat >"$WS/docs/tasks/WS-2.md" <<EOF
# WS-2 — Workspace report bug
Suggested agent: codex · Size: S · Bug: $URL
Repo: apps/a, apps/b · Base: main · Hotfix: no

## Cause

Schema drift.

## Fix

Synced schema.

## Verify

\`\`\`sh
true
\`\`\`

## Retest

Retest both apps.
EOF
MLOG_WS2="$T/meegle-ws2.log"; : >"$MLOG_WS2"
st_wsnd=0
(cd "$WS" && FAKE_MEEGLE_LOG="$MLOG_WS2" agent-task report WS-2 >"$T/wsnd.out" 2>"$T/wsnd.err") || st_wsnd=$?
ok "workspace report without a done record is refused" \
    "$st_wsnd|$(has "$(cat "$T/wsnd.err")" "refusing: WS-2 has no done record")|$(line_count "$MLOG_WS2")" \
    "1|yes|0"
mkdir -p "$WS/build/logs" && : >"$WS/build/logs/WS-2.done" && : >"$WS/build/logs/WS-MISSING.done"
st_wsrep0=0
(cd "$WS" && FAKE_MEEGLE_LOG="$MLOG_WS2" agent-task report WS-2 >"$T/wsr0.out" 2>"$T/wsr0.err") || st_wsrep0=$?
touch "$WS/ws-deployed.ok"
st_wsrep1=0
(cd "$WS" && FAKE_MEEGLE_LOG="$MLOG_WS2" agent-task report WS-2 >"$T/wsr1.out" 2>"$T/wsr1.err") || st_wsrep1=$?
wsr_counts=$(python3 - "$MLOG_WS2" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
c = sum(1 for x in calls if x[:2] == ["comment", "add"])
t = sum(1 for x in calls if x[:2] == ["workflow", "transition-state"])
print(f"{c}|{t}")
PY
)
ok "workspace report checks deploy_check at workspace root and posts once" \
    "$st_wsrep0|$(has "$(cat "$T/wsr0.err")" "; rerun: agent-task report WS-2")|$st_wsrep1|$wsr_counts" \
    "0|yes|0|1|1"

# Workspace report on missing brief -> stderr notice, exit 0, zero meegle calls
MLOG_WSM="$T/meegle-wsm.log"; : >"$MLOG_WSM"
st_wsm=0
(cd "$WS" && FAKE_MEEGLE_LOG="$MLOG_WSM" agent-task report WS-MISSING >"$T/wsm.out" 2>"$T/wsm.err") || st_wsm=$?
ok "workspace report prints brief not found on stderr and exits 0" \
    "$st_wsm|$(has "$(cat "$T/wsm.err")" "agent-task: tracker: brief not found: $WS/docs/tasks/WS-MISSING.md")|$(line_count "$MLOG_WSM")" \
    "0|yes|0"

# ---- 15. --worktree done: Evidence committed in worktree only (untracked brief still on main) ----
RWT=$(new_repo wt-evidence)
cat >"$RWT/.agent-kit.toml" <<'TOML'
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
max_workers = 2

[tracker]
kind = "meegle"
post = true
deploy_env = "UAT"
retest_transition = "9000001"
TOML
git -C "$RWT" add .agent-kit.toml && git -C "$RWT" commit -qm cfg && git -C "$RWT" push -q
# Untracked brief in main checkout has no ## Evidence
write_bug_brief "$RWT/docs/tasks/WT-1.md" "WT-1" \
    "Crash on empty state." \
    "Guard empty state." \
    "Open screen with empty state."
(cd "$RWT" && agent-task start WT-1 --worktree >/dev/null 2>&1)
WT_DIR="$(dirname "$RWT")/$(basename "$RWT")-WT-1"
# Commit ## Evidence inside the worktree only while main checkout keeps the stale untracked file
write_bug_brief "$WT_DIR/docs/tasks/WT-1.md" "WT-1" \
    "Crash on empty state." \
    "Guard empty state." \
    "Open screen with empty state." \
    "Verified in worktree on Android 15."
git -C "$WT_DIR" add docs/tasks/WT-1.md && git -C "$WT_DIR" commit -qm "add worktree evidence"
git -C "$RWT" push -q origin task/WT-1:main
MLOG_WT="$T/meegle-wt.log"; : >"$MLOG_WT"
st_wt=0
(cd "$RWT" && FAKE_MEEGLE_LOG="$MLOG_WT" agent-task done WT-1 >"$T/wtdone.out" 2>"$T/wtdone.err") || st_wt=$?
wt_check=$(python3 - "$MLOG_WT" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
comments = [c for c in calls if c[:2] == ["comment", "add"]]
body = comments[0][7] if comments else ""
print(f"{len(comments)}|{'Verified in worktree on Android 15.' in body}")
PY
)
ok "worktree done posts Evidence committed in worktree over stale untracked main brief" \
    "$st_wt|$wt_check" \
    "0|1|True"

# ---- 16. agent-task report refuses active tasks (single-repo and workspace), zero meegle calls ----
RACT=$(new_repo report-active)
cat >"$RACT/.agent-kit.toml" <<'TOML'
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"

[tracker]
kind = "meegle"
post = true
TOML
git -C "$RACT" add .agent-kit.toml && git -C "$RACT" commit -qm cfg && git -C "$RACT" push -q
write_bug_brief "$RACT/docs/tasks/ACT-1.md" "ACT-1" "Cause." "Fix." "Retest."
(cd "$RACT" && agent-task start ACT-1 >/dev/null 2>&1)
MLOG_ACT="$T/meegle-act.log"; : >"$MLOG_ACT"
st_act=0
(cd "$RACT" && FAKE_MEEGLE_LOG="$MLOG_ACT" agent-task report ACT-1 >"$T/act.out" 2>"$T/act.err") || st_act=$?
ok "single-repo report refuses active task with no meegle call" \
    "$st_act|$(has "$(cat "$T/act.err")" "refusing: ACT-1 is not done; run agent-task done ACT-1")|$(line_count "$MLOG_ACT")" \
    "1|yes|0"

cat >"$WS/docs/tasks/WS-ACT.md" <<EOF
# WS-ACT — Active workspace bug
Suggested agent: codex · Size: S · Bug: $URL
Repo: apps/a · Base: main · Hotfix: no

## Cause

Cause.

## Fix

Fix.

## Verify

\`\`\`sh
true
\`\`\`

## Retest

Retest.
EOF
(cd "$WS" && agent-task start WS-ACT >/dev/null 2>&1)
MLOG_WSACT="$T/meegle-wsact.log"; : >"$MLOG_WSACT"
st_wsact=0
(cd "$WS" && FAKE_MEEGLE_LOG="$MLOG_WSACT" agent-task report WS-ACT >"$T/wsact.out" 2>"$T/wsact.err") || st_wsact=$?
ok "workspace report refuses active task with no meegle call" \
    "$st_wsact|$(has "$(cat "$T/wsact.err")" "refusing: WS-ACT is not done; run agent-task done WS-ACT")|$(line_count "$MLOG_WSACT")" \
    "1|yes|0"

exit "$FAIL"
