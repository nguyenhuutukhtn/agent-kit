#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Offline acceptance tests for .agent-kit.toml config validation, pm.max_workers, and workspace root error reporting.
export AGENT_KIT_JAIL=off
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/config-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

export PATH="$HERE/bin:$PATH"
export AGENT_RUNS_DIR="$T/runs"
export AGENT_KIT_MODELS="$T/no-models.toml"
export AGENT_KIT_CACHE="$T/cache"
export AGENT_KIT_NOW=2026-11-26T11:00:00Z
export AGENT_NOTIFY=0
mkdir -p "$AGENT_RUNS_DIR" "$AGENT_KIT_CACHE"

FAIL=0
ok() {
    local label=$1 got=$2 want=$3
    if [[ "$got" == "$want" ]]; then
        echo "ok $label"
    else
        echo "FAIL $label: got '$got', want '$want'"
        FAIL=1
    fi
}

check_contains() {
    local label=$1 rc=$2 file=$3 needle=$4 forbid=${5:-}
    local body
    body=$(cat "$file")
    if [[ $rc -ne 0 && "$body" == *"$needle"* ]] && [[ -z "$forbid" || "$body" != *"$forbid"* ]]; then
        echo "ok $label"
    else
        echo "FAIL $label: rc=$rc body='$body' want='$needle'"
        FAIL=1
    fi
}

# run_err LABEL DIR NEEDLE [FORBID] -- cmd...: run cmd in DIR, then check stderr/rc
run_err() {
    local label=$1 dir=$2 needle=$3 forbid=$4; shift 4
    (cd "$dir" && "$@" >"$T/ev.out" 2>"$T/ev.err"); local rc=$?
    check_contains "$label" "$rc" "$T/ev.err" "$needle" "$forbid"
}

new_repo() {
    local name=$1
    local origin="$T/origins/$name.git"
    local repo="$T/$name"
    mkdir -p "$T/origins"
    git init -q --bare "$origin"
    git init -q "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name test
    printf 'hello\n' >"$repo/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm init
    git -C "$repo" branch -M main
    git -C "$repo" remote add origin "$origin"
    git -C "$repo" push -q -u origin main
    printf '%s\n' "$repo"
}

# ---- 1. pm.max_workers defaults and valid values ----
REPO=$(new_repo mw)
ok "pm.max_workers default is 0" "$(cd "$REPO" && agent-kit config pm.max_workers)" "0"

printf '[pm]\nmax_workers = 0\n' >"$REPO/.agent-kit.toml"
ok "pm.max_workers = 0 valid" "$(cd "$REPO" && agent-kit config pm.max_workers)" "0"

printf '[pm]\nmax_workers = 10\n' >"$REPO/.agent-kit.toml"
ok "pm.max_workers = 10 valid" "$(cd "$REPO" && agent-kit config pm.max_workers)" "10"

# ---- 2. agent-task start X --worktree works with pm.max_workers unset ----
RWT=$(new_repo wt-unset)
mkdir -p "$RWT/docs/tasks"
printf '# W1 — Worktree unset\n\n## Goal\nG\n' >"$RWT/docs/tasks/W1.md"
git -C "$RWT" add docs/tasks/W1.md
git -C "$RWT" commit -qm brief
git -C "$RWT" push -q origin main
git -C "$RWT" switch -qc task/OTHER
(cd "$RWT" && agent-task start W1 --worktree >"$T/wt.out" 2>"$T/wt.err"); wt_rc=$?
WT_PATH="$(dirname "$RWT")/$(basename "$RWT")-W1"
if [[ $wt_rc -eq 0 && -d "$WT_PATH" && $(git -C "$WT_PATH" branch --show-current) == task/W1 ]]; then
    echo "ok agent-task start --worktree works with pm.max_workers unset"
else
    echo "FAIL agent-task start --worktree works with pm.max_workers unset: rc=$wt_rc err=$(cat "$T/wt.err")"
    FAIL=1
fi

# ---- 3. Invalid pm.max_workers and other keys across every command (repo & workspace modes) ----
BRIEF="$T/brief.md"
printf '# T1\nOwns: `file.txt`\nLane: quick\n\n## Verify\n- true\n' >"$BRIEF"

check_all_commands() {
    local label=$1 dir=$2 cfg_file=$3 expected=$4
    local rc
    (cd "$dir" && agent-kit config pm.max_workers >"$T/c1.out" 2>"$T/c1.err"); rc=$?
    check_contains "$label: agent-kit config" "$rc" "$T/c1.err" "$expected" "not inside a git repository"

    (cd "$dir" && agent-chain T1 --brief "$BRIEF" --no-review -- agent-codex T1 prompt >"$T/c2.out" 2>"$T/c2.err"); rc=$?
    check_contains "$label: agent-chain (--no-review)" "$rc" "$T/c2.err" "$expected" "not inside a git repository"

    (cd "$dir" && agent-chain T1 --brief "$BRIEF" --reviewer codex:codex-terra -- agent-codex T1 prompt >"$T/c2b.out" 2>"$T/c2b.err"); rc=$?
    check_contains "$label: agent-chain (--reviewer)" "$rc" "$T/c2b.err" "$expected" "not inside a git repository"

    (cd "$dir" && agent-task start T1 >"$T/c3.out" 2>"$T/c3.err"); rc=$?
    check_contains "$label: agent-task" "$rc" "$T/c3.err" "$expected" "not inside a git repository"

    (cd "$dir" && agent-run T1 -- true >"$T/c4.out" 2>"$T/c4.err"); rc=$?
    check_contains "$label: agent-run" "$rc" "$T/c4.err" "$expected" "not inside a git repository"
}

REPO_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$REPO")
printf '[pm]\nmax_workers = -1\n' >"$REPO/.agent-kit.toml"
check_all_commands "repo max_workers=-1" "$REPO" "$REPO_REAL/.agent-kit.toml" "$REPO_REAL/.agent-kit.toml:2: pm.max_workers: expected an integer >= 0"

printf '[pm]\nmax_workers = "x"\n' >"$REPO/.agent-kit.toml"
check_all_commands "repo max_workers=x" "$REPO" "$REPO_REAL/.agent-kit.toml" "$REPO_REAL/.agent-kit.toml:2: pm.max_workers: expected an integer >= 0"

printf '[pm]\nbogus_key = "nope"\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit config pm.max_workers >"$T/unk.out" 2>"$T/unk.err"); unk_rc=$?
ok "repo unknown key ignored on plain lookup" "$unk_rc|$(cat "$T/unk.out")" "0|0"
ok "repo unknown key warns once with path line key" "$(cat "$T/unk.err")" "config: $REPO_REAL/.agent-kit.toml:2: unknown key pm.bogus_key (ignored; newer agent-kit?)"
(cd "$REPO" && python3 "$HERE/lib/config.py" --check >"$T/ck.out" 2>"$T/ck.err"); ck_rc=$?
check_contains "config.py --check rejects unknown key" "$ck_rc" "$T/ck.err" "$REPO_REAL/.agent-kit.toml:2: unknown key pm.bogus_key"
ok "config.py --check has empty stdout" "$(cat "$T/ck.out")" ""
(cd "$REPO" && agent-kit static --full >"$T/st.out" 2>"$T/st.err"); st_rc=$?
check_contains "agent-kit static --full rejects unknown key" "$st_rc" "$T/st.err" "$REPO_REAL/.agent-kit.toml:2: unknown key pm.bogus_key"

printf '[future]\nthing = "x"\n[pm]\nmax_workers = 2\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit config pm.max_workers >"$T/us.out" 2>"$T/us.err"); us_rc=$?
ok "unknown section ignored on plain lookup" "$us_rc|$(cat "$T/us.out")" "0|2"
ok "unknown section warns once for header only" "$(wc -l <"$T/us.err" | tr -d ' ')|$(cat "$T/us.err")" "1|config: $REPO_REAL/.agent-kit.toml:1: unknown section future (ignored; newer agent-kit?)"
(cd "$REPO" && python3 "$HERE/lib/config.py" --check >"$T/ck2.out" 2>"$T/ck2.err"); ck2_rc=$?
check_contains "config.py --check rejects unknown section" "$ck2_rc" "$T/ck2.err" "$REPO_REAL/.agent-kit.toml:1: unknown section future"

# Workspace mode (non-git workspace root + claimed sub-repo + unclaimed sub-repo)
WS="$T/ws"
mkdir -p "$WS/apps/a" "$WS/other/b"
git init -q "$WS/apps/a"
git init -q "$WS/other/b"
WS_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$WS")

printf '[workspace]\nrepos = ["apps/*"]\n[pm]\nmax_workers = 10\n' >"$WS/.agent-kit.toml"
ok "workspace max_workers = 10 valid" "$(cd "$WS" && agent-kit config pm.max_workers)" "10"

printf '[workspace]\nrepos = ["apps/*"]\n[pm]\nmax_workers = -1\n' >"$WS/.agent-kit.toml"
check_all_commands "workspace max_workers=-1" "$WS" "$WS_REAL/.agent-kit.toml" "$WS_REAL/.agent-kit.toml:4: pm.max_workers: expected an integer >= 0"
check_all_commands "workspace claimed subrepo max_workers=-1" "$WS/apps/a" "$WS_REAL/.agent-kit.toml" "$WS_REAL/.agent-kit.toml:4: pm.max_workers: expected an integer >= 0"

# Unclaimed git repo under broken workspace stays independent repo
ok "unclaimed subrepo unaffected by broken workspace" "$(cd "$WS/other/b" && agent-kit root)" "$WS_REAL/other/b"

printf '[workspace]\nrepos = ["apps/*"]\n[pm]\nmax_workers = "x"\n' >"$WS/.agent-kit.toml"
check_all_commands "workspace max_workers=x" "$WS" "$WS_REAL/.agent-kit.toml" "$WS_REAL/.agent-kit.toml:4: pm.max_workers: expected an integer >= 0"

printf '[workspace]\nrepos = ["apps/*"]\n[pm]\nbogus_key = "nope"\n' >"$WS/.agent-kit.toml"
(cd "$WS" && agent-kit config pm.max_workers >"$T/wsunk.out" 2>"$T/wsunk.err"); wsunk_rc=$?
ok "workspace unknown key ignored on plain lookup" "$wsunk_rc|$(cat "$T/wsunk.out")" "0|0"
ok "workspace unknown key warns once" "$(cat "$T/wsunk.err")" "config: $WS_REAL/.agent-kit.toml:4: unknown key pm.bogus_key (ignored; newer agent-kit?)"

# ---- 4. chain.max_fix_rounds defaults, valid values (1..3), and rejections ----
RCHAIN=$(new_repo chain-cfg)
RCHAIN_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$RCHAIN")
ok "chain.max_fix_rounds default is 1" "$(cd "$RCHAIN" && agent-kit config chain.max_fix_rounds)" "1"

printf '[chain]\nmax_fix_rounds = 1\n' >"$RCHAIN/.agent-kit.toml"
ok "chain.max_fix_rounds = 1 valid" "$(cd "$RCHAIN" && agent-kit config chain.max_fix_rounds)" "1"

printf '[chain]\nmax_fix_rounds = 2\n' >"$RCHAIN/.agent-kit.toml"
ok "chain.max_fix_rounds = 2 valid" "$(cd "$RCHAIN" && agent-kit config chain.max_fix_rounds)" "2"

printf '[chain]\nmax_fix_rounds = 3\n' >"$RCHAIN/.agent-kit.toml"
ok "chain.max_fix_rounds = 3 valid" "$(cd "$RCHAIN" && agent-kit config chain.max_fix_rounds)" "3"

for bad in '0' '4' '"x"' 'x'; do
    printf '[chain]\nmax_fix_rounds = %s\n' "$bad" >"$RCHAIN/.agent-kit.toml"
    (cd "$RCHAIN" && agent-kit config chain.max_fix_rounds >"$T/cm.out" 2>"$T/cm.err"); rc=$?
    check_contains "chain.max_fix_rounds = $bad rejected" "$rc" "$T/cm.err" "$RCHAIN_REAL/.agent-kit.toml:2: chain.max_fix_rounds: expected 1..3"
done

# ---- 5. invalid values name file, key, bad value and allowed values; non-repo keeps old message ----
RV=$(new_repo errval)
RV_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$RV")
printf '[pm]\nmax_workers = -1\n' >"$RV/.agent-kit.toml"
run_err "err: pm.max_workers=-1 names key, value, allowed" "$RV" "$RV_REAL/.agent-kit.toml:2: pm.max_workers: expected an integer >= 0 (got -1)" "not inside a git repository" agent-kit config pm.max_workers
printf '[review]\npost = "zzz"\n' >"$RV/.agent-kit.toml"
run_err "err: review.post=zzz names key, value, allowed" "$RV" "review.post: expected one of inline, none, summary (got \"zzz\")" "not inside a git repository" agent-kit config review.post
printf '[pm]\nmax_workers = 2\n' >"$RV/.agent-kit.toml"
ok "err: valid config unaffected" "$(cd "$RV" && agent-kit config pm.max_workers)" "2"

NG="$T/nogit"; mkdir -p "$NG"
NG_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$NG")
printf '[review]\npost = "zzz"\n' >"$NG/.agent-kit.toml"
run_err "err: non-git dir with invalid config names the config" "$NG" "$NG_REAL/.agent-kit.toml:2: review.post: expected one of" "not inside a git repository" agent-kit config review.post
printf '[pm]\nmax_workers = -1\n' >"$RV/.agent-kit.toml"
run_err "err: warm preserves --root config error" "$RV" "pm.max_workers: expected an integer >= 0 (got -1)" "not inside a git repository" agent-kit warm go "$RV"
rm "$NG/.agent-kit.toml"
run_err "err: non-repo dir keeps old message" "$NG" "not inside a git repository or workspace" "" agent-kit config review.post

printf '[review]\npost = "zzz"\n' >"$NG/.agent-kit.toml"
run_err "err: init keeps config error in non-git dir" "$NG" "review.post: expected one of" "not inside a git repository" agent-kit init
printf '[agy]\nallow = [""]\n' >"$NG/.agent-kit.toml"
run_err "err: agy.allow names value" "$NG" "agy.allow: expected non-empty rules without control characters (got ['']" "" agent-kit config agy.allow
printf '[review]\ntarget_minutes = 20\ncap_minutes = 10\n' >"$NG/.agent-kit.toml"
run_err "err: review minutes names values" "$NG" "(got target 20, cap 10)" "" agent-kit config review.cap_minutes


# review fixes: --root/init validate config; init --workspace propagates errors; unterminated string names key
RR=$(new_repo rootval)
printf '[pm]\nmax_workers = -1\n' >"$RR/.agent-kit.toml"
run_err "err: agent-kit root fails on invalid repo config" "$RR" "pm.max_workers: expected an integer >= 0 (got -1)" "not inside a git repository" agent-kit root
run_err "err: agent-kit init fails on invalid repo config" "$RR" "pm.max_workers: expected an integer >= 0 (got -1)" "not inside a git repository" agent-kit init
printf '[review]\npost = "zzz"\n' >"$NG/.agent-kit.toml"
run_err "err: init --workspace propagates config error" "$NG" "review.post: expected one of" "not inside a git repository" agent-kit init --workspace
printf '[review]\npost = "zzz\n' >"$RR/.agent-kit.toml"
run_err "err: unterminated string names key, value, form" "$RR" "review.post: unterminated string (got post = \"zzz); expected key = \"value\"" "" agent-kit config review.post
ls "${TMPDIR:-/tmp}"/ak-init.* >/dev/null 2>&1 && { echo "FAIL init left predictable temp file"; FAIL=1; } || echo "ok init leaves no predictable temp file"

# chain.catch_up config consumer: .agent-kit.toml default, valid values, and rejection
RCHAIN2=$(new_repo chain-catchup)
ok "chain.catch_up default is auto" "$(cd "$RCHAIN2" && agent-kit config chain.catch_up)" "auto"
for value in auto merge rebase off at-check; do
    printf '[chain]\ncatch_up = "%s"\n' "$value" >"$RCHAIN2/.agent-kit.toml"
    ok "chain.catch_up = $value valid" "$(cd "$RCHAIN2" && agent-kit config chain.catch_up)" "$value"
done
printf '[chain]\ncatch_up = "sideways"\n' >"$RCHAIN2/.agent-kit.toml"
run_err "err: chain.catch_up=sideways names key and allowed values" "$RCHAIN2" "chain.catch_up: expected one of at-check, auto, merge, off, rebase" "not inside a git repository" agent-kit config chain.catch_up
run_err "err: chain.catch_up invalid stops agent-chain" "$RCHAIN2" "chain.catch_up: expected one of at-check, auto, merge, off, rebase" "not inside a git repository" agent-chain T1 --brief "$BRIEF" --no-review -- agent-codex T1 prompt

exit "$FAIL"
