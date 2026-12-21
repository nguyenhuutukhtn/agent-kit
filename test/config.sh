#!/usr/bin/env bash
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
check_all_commands "repo unknown key" "$REPO" "$REPO_REAL/.agent-kit.toml" "$REPO_REAL/.agent-kit.toml:2: unknown key pm.bogus_key"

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
check_all_commands "workspace unknown key" "$WS" "$WS_REAL/.agent-kit.toml" "$WS_REAL/.agent-kit.toml:4: unknown key pm.bogus_key"

# ---- 4. chain.max_fix_rounds defaults, valid values (1..2), and rejections ----
RCHAIN=$(new_repo chain-cfg)
RCHAIN_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$RCHAIN")
ok "chain.max_fix_rounds default is 1" "$(cd "$RCHAIN" && agent-kit config chain.max_fix_rounds)" "1"

printf '[chain]\nmax_fix_rounds = 1\n' >"$RCHAIN/.agent-kit.toml"
ok "chain.max_fix_rounds = 1 valid" "$(cd "$RCHAIN" && agent-kit config chain.max_fix_rounds)" "1"

printf '[chain]\nmax_fix_rounds = 2\n' >"$RCHAIN/.agent-kit.toml"
ok "chain.max_fix_rounds = 2 valid" "$(cd "$RCHAIN" && agent-kit config chain.max_fix_rounds)" "2"

for bad in '0' '3' '"x"' 'x'; do
    printf '[chain]\nmax_fix_rounds = %s\n' "$bad" >"$RCHAIN/.agent-kit.toml"
    (cd "$RCHAIN" && agent-kit config chain.max_fix_rounds >"$T/cm.out" 2>"$T/cm.err"); rc=$?
    check_contains "chain.max_fix_rounds = $bad rejected" "$rc" "$T/cm.err" "$RCHAIN_REAL/.agent-kit.toml:2: chain.max_fix_rounds: expected 1..2"
done

exit "$FAIL"
