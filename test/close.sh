#!/usr/bin/env bash
# Offline acceptance tests for the usage ledger, `agent-task close`, and quiet workspace setup.
export AGENT_NOTIFY=0
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"
T="$(cd "$T" && pwd -P)"
export AGENT_RUNS_DIR="$T/runs"
trap 'rm -rf "$T"' EXIT
FAIL=0

result() {
    local label=$1
    shift
    if "$@"; then echo "ok   $label"; else echo "FAIL $label"; FAIL=1; fi
}

status_of() {
    local status=0
    "$@" >/dev/null 2>&1 || status=$?
    printf '%s\n' "$status"
}

mkdir -p "$T/runs"
REPO="$T/repo"
mkdir -p "$REPO/build/logs" "$REPO/docs/tasks"
git init -q -b main "$REPO"
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name Test
printf 'build/\n' >"$REPO/.gitignore"
printf 'x\n' >"$REPO/file.txt"
git -C "$REPO" add .gitignore file.txt
git -C "$REPO" commit -qm initial
cat >"$REPO/.agent-kit.toml" <<'TOML'
[repo]
base_branch = "main"
forge = "github"
[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "none"
TOML
LOGS="$REPO/build/logs"
TOKEN_LOG="$REPO/docs/token_log.md"
SCORECARD="$REPO/docs/scorecard.jsonl"
printf '# Token log\n\n| Date | Task | Agent/model (effort) | Quota delta | Notes |\n| --- | --- | --- | --- | --- |\n' >"$TOKEN_LOG"

registry() {
    local id=$1 status=${2:-exit 0} launcher=${3:-agent-deepseek}
    python3 - "$AGENT_RUNS_DIR/$id.run.json" "$id" "$status" "$launcher" <<'PY'
import json, sys
path, run_id, status, launcher = sys.argv[1:]
json.dump({"id": run_id, "agent": "deepcode", "pid": 1, "runner": "agent-run", "cwd": "/tmp/repo",
           "started": "2026-11-10T09:00:00+0700", "log": "/tmp/repo/build/logs/%s.log" % run_id,
           "status": status, "launcher": launcher, "role": "coding", "model": "model-" + launcher[6:],
           "effort": "high", "sandbox": "workspace-write", "flags": "", "provider": "deepseek",
           "capMinutes": 60}, open(path, "w"))
PY
}

ledger_line() {
    local requests=$1 prompt=$2 cached=$3 output=$4
    printf 'usage: model=m1 provider=deepseek requests=%s prompt=%s cached=%s hit=0.0%% miss=%s output=%s reasoning=1\n' \
        "$requests" "$prompt" "$cached" "$((prompt - cached))" "$output"
}

seed_run() {
    # Seed one ledger file the way a launcher does, via the real CLI.
    local id=$1 requests=$2 prompt=$3 cached=$4 output=$5 status=${6:-exit 0} launcher=${7:-agent-deepseek}
    registry "$id" "$status" "$launcher"
    python3 "$HERE/lib/ledger.py" append "$LOGS" "$id" "$(ledger_line "$requests" "$prompt" "$cached" "$output")" \
        "$AGENT_RUNS_DIR/$id.run.json" || return 1
}

# -- ledger -----------------------------------------------------------------
python3 "$HERE/lib/ledger.py" append "$LOGS" L1 "usage: model=m1 provider=deepseek requests=3 prompt=300 cached=100 hit=33.3% miss=200 output=40 reasoning=1" "$T/missing.json"
python3 "$HERE/lib/ledger.py" append "$LOGS" L1 "usage: unavailable (no session)" "$T/missing.json"
ledger_ok() {
    python3 - "$LOGS/L1.usage.jsonl" <<'PY'
import json, sys
lines = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
assert len(lines) == 2, lines
first, second = lines
assert first["id"] == "L1" and first["time"]
assert list(first) == ["id", "time", "launcher", "agent", "model", "provider", "role", "effort", "status", "started", "ended", "usage"]
assert first["launcher"] is None and first["model"] is None and first["status"] is None
assert first["usage"] == {"model": "m1", "provider": "deepseek", "requests": 3, "prompt": 300,
                          "cached": 100, "hit": 33.3, "miss": 200, "output": 40, "reasoning": 1}
assert second["usage"] is None
PY
}
result "ledger appends one record per run" ledger_ok
result "ledger unavailable usage is null" python3 - "$LOGS/L1.usage.jsonl" <<'PY'
import json, sys
assert json.loads(open(sys.argv[1]).readlines()[1])["usage"] is None
PY
mkdir -p "$T/logs-symlink"
ln -s "$T/planted" "$T/logs-symlink/L2.usage.jsonl"
python3 "$HERE/lib/ledger.py" append "$T/logs-symlink" L2 "usage: model=m1 provider=deepseek requests=1 prompt=1 cached=0 hit=0.0% miss=1 output=1 reasoning=0" "$T/missing.json" >"$T/symlink.out" 2>"$T/symlink.err"
symlink_status=$?
result "ledger refuses symlinked file" sh -c 'test "$1" = 0 && test ! -s "$2" && test ! -s "$3" && test ! -e "$4"' sh "$symlink_status" "$T/symlink.out" "$T/symlink.err" "$T/planted"

# -- close ------------------------------------------------------------------
seed_run T1 10 10000 9000 500
seed_run T1-review 2 2000 0 100 exit\ 0 agent-codex
seed_run T1-fix2 5 5000 1000 300
seed_run T1x 99 990000 0 9000
seed_run T2 1 100 0 10

close_first="$(cd "$REPO" && agent-task close T1 --size M --result pass --note "fixed a|b" 2>"$T/close.err")"
close_status=$?
result "close sums all runs of the task" python3 - "$SCORECARD" <<'PY'
import json, sys
entry = json.loads(open(sys.argv[1]).readline())
assert entry["task"] == "T1" and entry["size"] == "M" and entry["result"] == "pass"
# The ledger time is second-granular, so assert the set of runs, not the clock-dependent order.
assert sorted(run["id"] for run in entry["runs"]) == ["T1", "T1-fix2", "T1-review"], entry["runs"]
assert entry["totals"] == {"requests": 17, "prompt": 17000, "cached": 10000, "output": 900}, entry["totals"]
assert entry["runs"][0]["usage"]["requests"] == 10
PY
token_rows_ok() {
    python3 - "$TOKEN_LOG" "${1:-1}" <<'PY'
import sys
lines = open(sys.argv[1]).read().split("\n")
assert lines[3] == "| --- | --- | --- | --- | --- |", lines[3]
rows = [line for line in lines if line.startswith("| ") and " | T1 | " in line]
assert len(rows) == int(sys.argv[2]), rows
assert lines.index(rows[0]) == 4, lines.index(rows[0])
for row in rows:
    assert row.startswith("| 2026-"), row
    assert "agent-deepseek/model-deepseek (coding) ×2, agent-codex/model-codex (coding)" in row, row
    assert "| 17 req, 17k prompt (58.8% cached), 900 out |" in row, row
    assert row.endswith("| fixed a\\|b |"), row
PY
}
result "close inserts token_log row under header" token_rows_ok
result "close escapes pipes in note" token_rows_ok
result "close appends scorecard record" sh -c 'test "$(wc -l <"$1")" -eq 1 && python3 -c "import json,sys; e=json.loads(open(sys.argv[1]).readline()); assert e[\"runs\"][0][\"usage\"][\"requests\"]==10 and e[\"note\"]==\"fixed a|b\"" "$1"' sh "$SCORECARD"
closed_ok() {
    python3 - "$AGENT_RUNS_DIR" <<'PY'
import json, os, sys
root = sys.argv[1]
def read(run_id):
    return json.load(open(os.path.join(root, run_id + ".run.json")))
for run_id in ("T1", "T1-review", "T1-fix2"):
    stamp = read(run_id)["closed"]
    assert isinstance(stamp, str) and stamp, (run_id, stamp)
assert "closed" not in read("T1x")
PY
}
result "close marks registry closed" closed_ok
# A record still running is never claimed: close skips it and names it in the output.
seed_run T3 2 200 0 20
seed_run T3-review 1 100 0 10 running
t3_out="$(cd "$REPO" && agent-task close T3 --size S --result fix 2>&1)"; t3_status=$?
result "close leaves a running record untouched" sh -c 'test "$1" = 0 && printf "%s" "$2" | grep -q "skipped running: T3-review" && python3 - "$3" <<"PY"
import json, sys
record = json.load(open(sys.argv[1]))
assert "closed" not in record and record["status"] == "running"
PY' sh "$t3_status" "$t3_out" "$AGENT_RUNS_DIR/T3-review.run.json"
second="$(cd "$REPO" && agent-task close T1 2>&1)"; second_status=$?
result "close refuses second close" sh -c 'test "$1" = 1 && test "$2" = "already closed: T1; use --force"' sh "$second_status" "$second"
before_scorecard=$(wc -l <"$SCORECARD")
(cd "$REPO" && agent-task close T1 --force >/dev/null 2>&1); force_status=$?
force_ok() {
    [[ $force_status == 0 ]] && test "$(wc -l <"$SCORECARD")" -eq "$((before_scorecard + 1))" &&
    test "$(grep -c '^| .* | T1 | ' "$TOKEN_LOG")" -eq 2
}
result "close force writes again" force_ok
result "close prints status line" sh -c 'test "$(printf "%s" "$1" | grep -c "^STATUS: - T1 (")" -eq 1 && printf "%s" "$1" | grep -qx "STATUS: - T1 ($(date +%F), closed): pass; 3 runs, 17 req, 17k prompt / 900 out."' sh "$close_first"
result "close without runs fails" sh -c 'test "$1" = 1 && test "$2" = "no runs recorded for NOPE"' sh \
    "$(cd "$REPO" && agent-task close NOPE >/dev/null 2>&1; echo $?)" \
    "$(cd "$REPO" && agent-task close NOPE 2>&1)"

# -- unsafe ids, write order, symlinked scorecard ---------------------------
new_repo_fixture() {
    local dir=$1
    mkdir -p "$dir/build/logs" "$dir/docs/tasks"
    git init -q -b main "$dir"
    git -C "$dir" config user.email test@example.com
    git -C "$dir" config user.name Test
    printf 'build/\n' >"$dir/.gitignore"
    printf 'x\n' >"$dir/file.txt"
    git -C "$dir" add .gitignore file.txt
    git -C "$dir" commit -qm initial
    cat >"$dir/.agent-kit.toml" <<'TOML'
[repo]
base_branch = "main"
forge = "github"
[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "none"
TOML
}
seed_in() {
    # Seed one run into an arbitrary fixture: registry record + one real ledger line.
    local logs=$1 runs=$2 id=$3 requests=$4 prompt=$5 cached=$6 output=$7 status=${8:-exit 0}
    python3 - "$runs/$id.run.json" "$id" "$status" <<'PY'
import json, sys
path, run_id, status = sys.argv[1:]
json.dump({"id": run_id, "status": status, "launcher": "agent-deepseek", "agent": "deepcode",
           "model": "model-deepseek", "role": "coding", "effort": "high",
           "started": "2026-11-10T09:00:00+0700", "ended": "2026-11-10T09:10:00+0700"},
          open(path, "w"))
PY
    python3 "$HERE/lib/ledger.py" append "$logs" "$id" \
        "$(ledger_line "$requests" "$prompt" "$cached" "$output")" "$runs/$id.run.json" || return 1
}

# A --runs id is used to build file paths, so an id with `..` must never reach the filesystem.
ESC="$T/escape"
new_repo_fixture "$ESC"
esc_runs="$ESC/runs"
mkdir -p "$esc_runs"
unsafe_out="$(cd "$ESC" && AGENT_RUNS_DIR="$esc_runs" agent-task close E1 --runs '../../escape' 2>&1)"; unsafe_status=$?
result "close rejects unsafe run ids" sh -c 'test "$1" = 1 && test "$2" = "bad run id: ../../escape" &&
    test ! -e "$3" && test ! -e "$4" && test ! -e "$5"' sh "$unsafe_status" "$unsafe_out" \
    "$ESC/docs/scorecard.jsonl" "$ESC/escape.usage.jsonl" "$T/escape.run.json"

# The scorecard write comes first, so a failed token_log write cannot leave a row behind unguarded.
ORD="$T/order"
new_repo_fixture "$ORD"
ord_runs="$ORD/runs"; mkdir -p "$ord_runs"
seed_in "$ORD/build/logs" "$ord_runs" F1 2 200 100 20
mkdir "$ORD/docs/token_log.md"   # a directory: the token_log write must fail
(cd "$ORD" && AGENT_RUNS_DIR="$ord_runs" agent-task close F1 >/dev/null 2>&1); order_status=$?
rmdir "$ORD/docs/token_log.md"
printf '# Token log\n\n| Date | Task | Agent/model (effort) | Quota delta | Notes |\n| --- | --- | --- | --- | --- |\n' \
    >"$ORD/docs/token_log.md"
order_retry="$(cd "$ORD" && AGENT_RUNS_DIR="$ord_runs" agent-task close F1 2>&1)"; order_retry_status=$?
result "close scorecard first" sh -c 'test "$1" = 1 && test "$2" = 1 && test "$3" = "already closed: F1; use --force" &&
    test "$(wc -l <"$4")" -eq 1 && ! grep -q "| F1 |" "$5"' sh "$order_status" "$order_retry_status" \
    "$order_retry" "$ORD/docs/scorecard.jsonl" "$ORD/docs/token_log.md"

# The scorecard append must not follow a planted symlink out of pm_dir.
SYMF="$T/scorecard-symlink"
new_repo_fixture "$SYMF"
sym_runs="$SYMF/runs"; mkdir -p "$sym_runs"
seed_in "$SYMF/build/logs" "$sym_runs" G1 1 100 0 10
printf 'keep\n' >"$T/planted-scorecard.jsonl"
ln -s "$T/planted-scorecard.jsonl" "$SYMF/docs/scorecard.jsonl"
sym_out="$(cd "$SYMF" && AGENT_RUNS_DIR="$sym_runs" agent-task close G1 2>&1)"; sym_status=$?
result "close scorecard refuses symlink" sh -c 'test "$1" = 1 && test "$2" = "cannot write $3/docs/scorecard.jsonl" &&
    test "$(cat "$4")" = keep && test ! -e "$3/docs/token_log.md"' sh "$sym_status" "$sym_out" "$SYMF" \
    "$T/planted-scorecard.jsonl"

# -- installed layout -------------------------------------------------------
INST="$T/installed"
mkdir -p "$INST"
cp -R "$HERE/bin" "$HERE/lib" "$INST/"
installed_status=$(status_of bash -c 'cd "$1" && AGENT_KIT_LIB= PATH="$2/bin:$PATH" agent-task close T2 --size S --result fix' sh "$REPO" "$INST")
result "installed layout finds close and ledger" bash -c 'test "$1" = 0 && python3 - "$2" <<"PY"
import json, sys
entry = [json.loads(line) for line in open(sys.argv[1])][-1]
assert entry["task"] == "T2" and entry["size"] == "S" and entry["result"] == "fix"
assert entry["totals"] == {"requests": 1, "prompt": 100, "cached": 0, "output": 10}
PY' bash "$installed_status" "$SCORECARD"

# -- workspace start setup --------------------------------------------------
WS="$T/workspace"
mkdir -p "$WS/origins" "$WS/docs/tasks"
new_workspace_repo() {
    local rel=$1 slug seed bare
    slug=${rel//\//-}; bare="$WS/origins/$slug.git"; seed="$T/seed-$slug"
    mkdir -p "$(dirname "$WS/$rel")"
    git init -q --bare "$bare"
    git init -q -b main "$seed"
    git -C "$seed" config user.email test@example.com
    git -C "$seed" config user.name Test
    printf 'initial\n' >"$seed/file.txt"
    git -C "$seed" add file.txt; git -C "$seed" commit -qm initial
    git -C "$seed" branch dev
    git -C "$seed" switch -q dev
    printf 'dev-only\n' >>"$seed/file.txt"
    git -C "$seed" commit -qam 'dev tip'
    git -C "$seed" switch -q main
    git -C "$seed" remote add origin "$bare"
    git -C "$seed" push -q origin main dev
    git clone -q -b main "$bare" "$WS/$rel"
    git -C "$WS/$rel" config user.email test@example.com
    git -C "$WS/$rel" config user.name Test
}
new_workspace_repo apps/a
new_workspace_repo old/appconfigs
write_workspace_config() {
    local setup=$1
    printf '%s\n' \
        '[workspace]' \
        'repos = ["apps/*", "old/*"]' \
        'worktrees_dir = "wt"' \
        "setup = \"$setup\"" \
        '[repo]' \
        'forge = "github"' \
        'base_branch = "main"' \
        'branch_prefix = "task/"' \
        '[pm]' \
        'briefs_dir = "docs/tasks"' \
        'attribution = "none"' >"$WS/.agent-kit.toml"
}
write_brief() {
    # A lint-clean brief, so start's stderr is one `setup ok:` line per repo and nothing else.
    printf '# %s — Fixture\nRepo: %s · Base: dev · Hotfix: no\n\n## Goal\nG\n\n## Acceptance\nA\n\n## Verify\n\n- [ ] `bash test/close.sh`\n' "$1" "$2" >"$WS/docs/tasks/$1.md"
}

noisy_cmd='i=0; while [ $i -lt 200 ]; do echo noise-$i; i=$((i+1)); done; printf noise-tail'
: >"$T/setup.log"
write_workspace_config "$noisy_cmd"
write_brief S1 'apps/a, old/appconfigs'
(cd "$WS" && agent-task start S1 >"$T/s1.out" 2>"$T/s1.err"); s1=$?
s1a="$WS/wt/apps.a@task-S1"; s1b="$WS/wt/old.appconfigs@task-S1"
setup_log_ok() {
    # Do 5: start is quiet - one worktree path per repo on stdout, one `setup ok:` line per repo on stderr.
    [[ $s1 == 0 ]] && test "$(cat "$T/s1.out")" = "$s1a"$'\n'"$s1b" &&
    test "$(wc -l <"$T/s1.out")" -eq 2 &&
    test "$(( $(wc -l <"$T/s1.out") + $(wc -l <"$T/s1.err") ))" -le 5 &&
    test "$(grep -c '^setup ok: ' "$T/s1.err")" -eq 2 &&
    grep -Fxq "setup ok: apps/a (log build/logs/S1.setup.log)" "$T/s1.err" &&
    grep -Fxq "setup ok: old/appconfigs (log build/logs/S1.setup.log)" "$T/s1.err" &&
    test -f "$WS/build/logs/S1.setup.log" &&
    test "$(grep -c '^noise-[0-9]' "$WS/build/logs/S1.setup.log")" -eq 400 &&
    test "$(grep -c '^noise-tail$' "$WS/build/logs/S1.setup.log")" -eq 2 &&
    test "$(grep -c '^== ' "$WS/build/logs/S1.setup.log")" -eq 2 &&
    grep -Fxq "== apps/a ==" "$WS/build/logs/S1.setup.log" &&
    grep -Fxq "== old/appconfigs ==" "$WS/build/logs/S1.setup.log" &&
    # The setup output ends mid-line, so the next repo's header must still start a fresh line.
    ! grep -q 'noise-tail==' "$WS/build/logs/S1.setup.log" &&
    ! grep -q 'noise-' "$T/s1.err" && ! grep -q 'noise-' "$T/s1.out"
}
result "start setup output goes to log" setup_log_ok

failing_cmd='i=0; while [ $i -lt 50 ]; do echo before-$i; i=$((i+1)); done; echo boom-marker; exit 3'
write_workspace_config "$failing_cmd"
write_brief S2 'apps/a, old/appconfigs'
(cd "$WS" && agent-task start S2 >"$T/s2.out" 2>"$T/s2.err"); s2=$?
s2a="$WS/wt/apps.a@task-S2"
setup_fail_ok() {
    [[ $s2 == 1 ]] && grep -Fxq "setup failed: apps/a (exit 3)" "$T/s2.err" &&
    grep -q "agent-task: setup failed in $s2a (exit 3)" "$T/s2.err" &&
    grep -Fxq "boom-marker" "$T/s2.err" &&
    test "$(sed -n '/^setup failed: apps\/a/,$p' "$T/s2.err" | wc -l)" -eq 22 &&
    test "$(grep -c '^before-' "$T/s2.err")" -eq 19 &&
    grep -Fxq "before-49" "$T/s2.err" && ! grep -Fxq "before-29" "$T/s2.err" &&
    test -f "$WS/build/logs/S2.setup.log" &&
    ! grep -q 'before-' "$T/s2.out"
}
result "start setup failure shows tail" setup_fail_ok

exit "$FAIL"
