#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Offline acceptance tests for the usage ledger, `agent-task close`, and quiet workspace setup.
export AGENT_NOTIFY=0
export AGENT_KIT_NO_ADDENDUM=1  # launchers skip the registry prompt addendum (tested in test/addendum.sh)
export AGENT_AGY_NO_MODEL_CHECK=1
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"
export AGENT_AGY_ACCOUNTS_DIR="$T/no-agy-accounts"  # never see the host's real extra agy accounts
T="$(cd "$T" && pwd -P)"
export AGENT_RUNS_DIR="$T/runs"
export AGENT_CLAUDE_PROJECTS="$T/no-transcripts"
export AGENT_CODEX_SESSIONS="$T/no-codex-sessions"
mkdir -p "$AGENT_CODEX_SESSIONS"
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
assert first["launcher"] is None and first["model"] == "m1" and first["provider"] == "deepseek" and first["role"] == "coding" and first["status"] is None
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
assert {key: entry["totals"][key] for key in ("requests", "prompt", "cached", "output")} == {"requests": 17, "prompt": 17000, "cached": 10000, "output": 900}, entry["totals"]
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

. "$HERE/test/close-copy.inc"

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
. "$HERE/test/lib-installed.sh"
installed_layout_copy "$T/installed"
INST="$T/installed"
installed_status=$(status_of bash -c 'cd "$1" && HOME="$2" AGENT_KIT_LIB= PATH="$2/.local/bin:$PATH" agent-task close T2 --size S --result fix' sh "$REPO" "$INST")
result "installed layout finds close and ledger" bash -c 'test "$1" = 0 && python3 - "$2" <<"PY"
import json, sys
entry = [json.loads(line) for line in open(sys.argv[1])][-1]
assert entry["task"] == "T2" and entry["size"] == "S" and entry["result"] == "fix"
assert {key: entry["totals"][key] for key in ("requests", "prompt", "cached", "output")} == {"requests": 1, "prompt": 100, "cached": 0, "output": 10}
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
    local verify='- [ ] `bash test/close.sh`'
    # Several repos need one Verify group per repo (AK-chain-multirepo): run `true` in the first repo.
    case $2 in *,*) verify=$(printf 'Verify cwd: %s\n\n```sh\ntrue\n```' "${2%%,*}") ;; esac
    printf '# %s — Fixture\nRepo: %s · Base: dev · Hotfix: no\n\n## Goal\nG\n\n## Acceptance\nA\n\n## Verify\n\n%s\n' "$1" "$2" "$verify" >"$WS/docs/tasks/$1.md"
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

# -- AK-close-b2 ledger and close acceptance --------------------------------
ledger_field() {
    python3 - "$1" "$2" <<'PY'
import json, sys
entry = json.loads(open(sys.argv[1]).readline())
print(entry.get(sys.argv[2]) or "")
PY
}
registry_custom() {
    python3 - "$AGENT_RUNS_DIR/$1.run.json" "$1" "${2:-}" "${3:-}" "${4:-deepseek}" <<'PY'
import json, sys
path, run_id, model, role, provider = sys.argv[1:]
entry = {"id": run_id, "launcher": "agent-deepseek", "provider": provider}
if model: entry["model"] = model
if role: entry["role"] = role
json.dump(entry, open(path, "w"))
PY
}
registry_custom M-usage
python3 - "$AGENT_RUNS_DIR/M-usage.run.json" <<'PYREG'
import json,sys
p=sys.argv[1]; r=json.load(open(p)); r.pop("provider",None); json.dump(r,open(p,"w"))
PYREG
python3 "$HERE/lib/ledger.py" append "$LOGS" M-usage 'usage: model=usage-model provider=api.deploy.com requests=1 prompt=10 cached=2 output=3' "$AGENT_RUNS_DIR/M-usage.run.json"
result "ledger fills model from usage line" sh -c 'test "$1" = usage-model && test "$2" = api.deploy.com' sh "$(ledger_field "$LOGS/M-usage.usage.jsonl" model)" "$(ledger_field "$LOGS/M-usage.usage.jsonl" provider)"
registry_custom M-registry X '' deepseek
python3 "$HERE/lib/ledger.py" append "$LOGS" M-registry 'usage: model=Y provider=google requests=1 prompt=10 cached=2 output=3' "$AGENT_RUNS_DIR/M-registry.run.json"
result "ledger keeps registry model" sh -c 'test "$1" = X' sh "$(ledger_field "$LOGS/M-registry.usage.jsonl" model)"
role_ok() {
    local id=$1 want=$2
    registry_custom "$id"
    python3 "$HERE/lib/ledger.py" append "$LOGS" "$id" 'usage: model=m provider=deepseek prompt=1 cached=0 output=1' "$AGENT_RUNS_DIR/$id.run.json"
    test "$(ledger_field "$LOGS/$id.usage.jsonl" role)" = "$want"
}
role_ids_ok() {
    local pair id want
    for pair in T-review:review T-review2:review T-rev2:review T-qc:qc T-fix:coding T:coding AK-revert:coding; do
        id=${pair%:*}; want=${pair#*:}; role_ok "$id" "$want" || return 1
    done
    registry_custom T-review-win '' override
    python3 "$HERE/lib/ledger.py" append "$LOGS" T-review-win 'usage: model=m provider=deepseek prompt=1 cached=0 output=1' "$AGENT_RUNS_DIR/T-review-win.run.json"
    test "$(ledger_field "$LOGS/T-review-win.usage.jsonl" role)" = override
}
result "ledger role from run id" role_ids_ok

old_close_case() {
    registry_custom OLD-CLOSE '' '' api.deploy.com
    python3 - "$LOGS/OLD-CLOSE.usage.jsonl" <<'PY'
import json,sys
json.dump({"id":"OLD-CLOSE","time":"2026-11-10T00:00:00+0000","launcher":"agent-deepseek","model":None,"provider":"api.deploy.com","role":None,"usage":{"model":"old-model","provider":"api.deploy.com","requests":1,"prompt":1000,"cached":900,"output":1}},open(sys.argv[1],"w"))
PY
    (cd "$REPO" && agent-task close OLD-CLOSE --force 2>&1) | grep -Fq 'agent-deepseek/old-model (coding)'
}
result "close fills old ledger lines" old_close_case

cached_close_case() {
    registry_custom AGY-CACHED m '' google
    python3 "$HERE/lib/ledger.py" append "$LOGS" AGY-CACHED 'usage: model=m provider=google requests=1 prompt=100 cached=300 output=1' "$AGENT_RUNS_DIR/AGY-CACHED.run.json"
    (cd "$REPO" && agent-task close AGY-CACHED --force >/dev/null 2>&1)
    grep -Fq '1 req, 400 prompt (75.0% cached), 1 out' "$TOKEN_LOG" || return 1
    seed_run DEEP-CAP 1 100 300 1
    (cd "$REPO" && agent-task close DEEP-CAP --force >/dev/null 2>&1)
    grep -Fq '1 req, 100 prompt (100.0% cached), 1 out' "$TOKEN_LOG"
}
result "close cached never above 100" cached_close_case

provider_close_case() {
    registry_custom PROVIDER-PAIR dm '' api.deploy.com
    python3 "$HERE/lib/ledger.py" append "$LOGS" PROVIDER-PAIR 'usage: model=dm provider=api.deploy.com requests=1 prompt=1000 cached=900 output=1' "$AGENT_RUNS_DIR/PROVIDER-PAIR.run.json"
    registry_custom PROVIDER-PAIR-fix2 gm '' google
    python3 "$HERE/lib/ledger.py" append "$LOGS" PROVIDER-PAIR-fix2 'usage: model=gm provider=google requests=1 prompt=100 cached=300 output=1' "$AGENT_RUNS_DIR/PROVIDER-PAIR-fix2.run.json"
    (cd "$REPO" && agent-task close PROVIDER-PAIR --runs PROVIDER-PAIR,PROVIDER-PAIR-fix2 --force >"$T/provider.out" 2>&1)
    grep -Fq '2 req, 1400 prompt (cached api.deploy.com 90.0%, google 75.0%), 2 out' "$TOKEN_LOG"
}
result "close cached per provider" provider_close_case
scorecard_provider_case() {
    python3 - "$SCORECARD" <<'PY'
import json,sys
e=[v for v in (json.loads(x) for x in open(sys.argv[1])) if v.get("task")=="PROVIDER-PAIR"][-1]
assert e["totals"]["by_provider"]=={"api.deploy.com":{"prompt":1000,"cached":900},"google":{"prompt":400,"cached":300}}
PY
}
result "close scorecard has by_provider" scorecard_provider_case

single_provider_case() {
    seed_run SINGLE-PAIR 1 100 10 1; seed_run SINGLE-PAIR 1 100 20 1
    (cd "$REPO" && agent-task close SINGLE-PAIR --force >/dev/null 2>&1)
    grep -Fq '2 req, 200 prompt (15.0% cached), 2 out' "$TOKEN_LOG"
}
result "close single provider row unchanged" single_provider_case

new_agy_repo() {
    local repo=$1 allowed=$2
    mkdir -p "$repo/build/logs" "$repo/docs/tasks"
    git init -q -b main "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf x >"$repo/x"; git -C "$repo" add x; git -C "$repo" commit -qm init
    printf '[repo]\nbase_branch="main"\n[pm]\npm_dir="docs"\nbriefs_dir="docs/tasks"\n[agents]\nallowed=[%s]\n' "$allowed" >"$repo/.agent-kit.toml"
}

agy_help_case() {
    local fake="$T/help-bin" repo="$T/help-repo" runs="$T/help-runs"
    mkdir -p "$fake" "$runs"; new_agy_repo "$repo" '"codex"'
    printf '#!/bin/sh\nexit 99\n' >"$fake/agy"; chmod +x "$fake/agy"
    (cd "$repo" && AGENT_RUNS_DIR="$runs" PATH="$fake:$PATH" agent-agy --help >"$T/help.out" 2>/dev/null) || return 1
    (cd "$repo" && AGENT_RUNS_DIR="$runs" PATH="$fake:$PATH" agent-agy -h >"$T/help-short.out" 2>/dev/null) || return 1
    grep -q '^usage: agent-agy' "$T/help.out" && grep -q '^usage: agent-agy' "$T/help-short.out" && test ! -e "$runs/--help.run.json" && test ! -e "$runs/-h.run.json"
}
result "agy help prints usage" agy_help_case

agy_resume_case() {
    local id=AGY-RESUME cid=12345678-1234-1234-1234-123456789abc fake="$T/resume-bin"
    mkdir -p "$fake"
    local runs="$T/agy-runs"; mkdir -p "$runs"
    local repo="$T/agy-repo"; new_agy_repo "$repo" '"agy"'
    cat >"$fake/agy" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >"$AGY_ARGV"
printf '{"event":"result","result":{"conversation_id":"12345678-1234-1234-1234-123456789abc","status":"SUCCESS","response":"ok"}}\n'
exit "${AGY_EXIT:-0}"
SH
    chmod +x "$fake/agy"
    printf '{"event":"init"}\n{"event":"step_update","step_update":{"conversation_id":"%s"}}\n' "$cid" >"$repo/build/logs/$id.log"
    python3 - "$runs/$id.run.json" "$repo" <<'PY'
import json,sys
json.dump({"id":"AGY-RESUME","cwd":sys.argv[2],"status":"killed: wall-clock cap 1m","launcher":"agent-agy","model":"gemini-4-argon-medium","role":"coding"},open(sys.argv[1],"w"))
PY
    (cd "$repo" && AGY_ARGV="$T/agy.argv" AGENT_RUNS_DIR="$runs" PATH="$fake:$PATH" agent-agy "$id" --resume last --auto-resume 0 continue >/dev/null 2>&1)
    test $? -eq 0 && grep -Fq -- "--conversation $cid" "$T/agy.argv"
}
result "agy resume last from step events" agy_resume_case

agy_resume_missing_case() {
    local id=AGY-NO-ID fake="$T/noid-bin" repo="$T/noid-repo" runs="$T/noid-runs"
    mkdir -p "$fake" "$runs"; new_agy_repo "$repo" '"agy"'
    printf '#!/bin/sh\nexit 0\n' >"$fake/agy"; chmod +x "$fake/agy"
    printf '{"event":"init"}\n' >"$repo/build/logs/$id.log"
    python3 - "$runs/$id.run.json" "$repo" <<'PY'
import json,sys
json.dump({"id":"AGY-NO-ID","cwd":sys.argv[2],"status":"running","sub_status":"killed: wall-clock cap 1m","launcher":"agent-agy"},open(sys.argv[1],"w"))
PY
    (cd "$repo" && AGENT_RUNS_DIR="$runs" PATH="$fake:$PATH" agent-agy "$id" --resume last continue >"$T/noid.out" 2>&1); local st=$?
    test "$st" = 2 && grep -q 'no conversation recorded for.*run status: killed: wall-clock cap 1m' "$T/noid.out"
}
result "agy resume last without id fails" agy_resume_missing_case

agy_resume_missing_record_case() {
    local repo="$T/noid-repo" runs="$T/noid-runs" fake="$T/noid-bin"
    rm -f "$runs/AGY-NO-ID.run.json"
    (cd "$repo" && AGENT_RUNS_DIR="$runs" PATH="$fake:$PATH" agent-agy AGY-NO-ID --resume last continue >"$T/norecord.out" 2>&1); local st=$?
    test "$st" = 2 && grep -q 'no conversation recorded for AGY-NO-ID (no run record)' "$T/norecord.out"
}
result "agy resume last without record explains why" agy_resume_missing_record_case

agy_preamble_case() {
    local fake="$T/pre-bin" repo="$T/pre-repo" runs="$T/pre-runs"
    mkdir -p "$fake" "$runs"; new_agy_repo "$repo" '"agy"'
    cat >"$fake/agy" <<'SH'
#!/bin/sh
printf '%s\n' "$2" >"$AGY_PREAMBLE"
printf '{"event":"result","result":{"conversation_id":"87654321-4321-4321-4321-cba987654321","status":"SUCCESS","response":"ok"}}\n'
exit 0
SH
    chmod +x "$fake/agy"
    (cd "$repo" && AGY_PREAMBLE="$T/preamble" AGENT_RUNS_DIR="$runs" PATH="$fake:$PATH" agent-agy AGY-PREAMBLE --auto-resume 0 prompt >/dev/null 2>&1)
    grep -q 'Do not probe for tools with which' "$T/preamble"
}
result "agy preamble forbids which" agy_preamble_case

# Close from a linked task worktree reads its ledger there and writes PM data in main.
git -C "$REPO" worktree add -q -b task/CLOSE-WT "$T/close-worktree" main
mkdir -p "$T/close-worktree/build/logs"
printf '{"id":"CLOSE-WT","time":"2026-11-12T00:00:00+0000","usage":{"requests":1,"prompt":2,"cached":0,"output":1}}\n' >"$T/close-worktree/build/logs/CLOSE-WT.usage.jsonl"
token_rows_before=$(wc -l <"$TOKEN_LOG")
(cd "$T/close-worktree" && agent-task close CLOSE-WT --force >"$T/close-wt.out" 2>&1)
result "close worktree writes main pm_dir" test "$(wc -l <"$TOKEN_LOG")" -gt "$token_rows_before"
result "close worktree names main token_log path" grep -qx "token_log path: $TOKEN_LOG" "$T/close-wt.out"
result "close worktree writes main scorecard" grep -q '"task": "CLOSE-WT"' "$SCORECARD"
result "close worktree leaves worktree docs unchanged" test ! -e "$T/close-worktree/docs/token_log.md"
result "close worktree leaves worktree scorecard unchanged" test ! -e "$T/close-worktree/docs/scorecard.jsonl"
# PM transcript accounting uses isolated fixtures and never reads the host transcripts.
export AGENT_CLAUDE_PROJECTS="$T/claude-projects"
mkdir -p "$AGENT_CLAUDE_PROJECTS/project/session/subagents" "$REPO/subdir"
python3 - "$AGENT_CLAUDE_PROJECTS/project/session/subagents/agent.jsonl" "$REPO" "$T" <<'PYPM'
import datetime, json, sys
path, repo, other = sys.argv[1:]
now = datetime.datetime.now(datetime.timezone.utc)
def row(ident, seconds, cwd, model, side=False):
    return {"type":"assistant", "timestamp":(now + datetime.timedelta(seconds=seconds)).isoformat(),
            "cwd":cwd, "isSidechain":side, "message":{"id":ident,"model":model,
            "usage":{"input_tokens":10,"cache_creation_input_tokens":20,"cache_read_input_tokens":30,"output_tokens":4}}}
a = row("a", -10, repo, "opus")
with open(path, "w") as f:
    f.write("invalid json\n")
    for item in (a, a, row("b", -9, repo + "/subdir", "sonnet", True),
                 row("old", -1000, repo, "opus"), row("other", -8, other, "opus")):
        f.write(json.dumps(item) + "\n")
with open(path + ".times", "w") as f:
    json.dump({"since":(now - datetime.timedelta(seconds=20)).isoformat(),
               "override":(now - datetime.timedelta(seconds=9.5)).isoformat()}, f)
PYPM
pm_since=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["since"])' "$AGENT_CLAUDE_PROJECTS/project/session/subagents/agent.jsonl.times")
pm_override=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["override"])' "$AGENT_CLAUDE_PROJECTS/project/session/subagents/agent.jsonl.times")
seed_run PM-ONE 1 1 0 1
PM_SCORECARD="$T/pm-fixture/scorecard.jsonl"
mkdir -p "$T/pm-fixture"
printf '{"task":"previous", "closed_at":"%s"}\n' "$pm_since" >>"$PM_SCORECARD"
pm_out=$(python3 "$HERE/lib/close.py" --root "$REPO" --pm-dir "$T/pm-fixture" --pm-cwd "$REPO" --id PM-ONE 2>"$T/pm.err")
pm_check() {
    python3 - "$PM_SCORECARD" "$1" <<'PYPM'
import json, sys
entry = [x for x in map(json.loads, open(sys.argv[1])) if x.get("task") == "PM-ONE"][-1]
p = entry["pm"]
checks = {
 "usage": p["source"] == "claude-transcript" and p["input"] == 120 and p["cache_read"] == 60 and p["cache_write"] == 40 and p["output"] == 8 and set(p["by_model"]) == {"opus", "sonnet"},
 "dedup": p["requests"] == 2,
 "window": p["since"] == [x for x in map(json.loads, open(sys.argv[1])) if x.get("task") == "previous"][-1]["closed_at"],
 "cwd": p["by_model"]["opus"]["requests"] == 1,
}
assert checks[sys.argv[2]], p
PYPM
}
result "close records pm usage from transcripts" pm_check usage
result "close counts each message id once" pm_check dedup
result "close pm window starts at previous closed_at" pm_check window
result "close pm ignores other cwd" pm_check cwd
result "close status line includes pm usage" sh -c 'printf "%s\n" "$1" | grep -q "PM 2 req, 120 in / 8 out"' sh "$pm_out"
seed_run PM-OVERRIDE 1 1 0 1
python3 "$HERE/lib/close.py" --root "$REPO" --pm-dir "$T/pm-fixture" --pm-cwd "$REPO" --id PM-OVERRIDE --pm-since "$pm_override" >/dev/null 2>&1
result "close pm-since overrides window" python3 - "$PM_SCORECARD" <<'PYPM'
import json, sys
p = [x for x in map(json.loads, open(sys.argv[1])) if x.get("task") == "PM-OVERRIDE"][-1]["pm"]
assert p["requests"] == 1 and list(p["by_model"]) == ["sonnet"]
PYPM
seed_run PM-NULL 1 1 0 1
AGENT_CLAUDE_PROJECTS="$T/missing-transcripts" python3 "$HERE/lib/close.py" --root "$REPO" --pm-dir "$T/pm-fixture" --pm-cwd "$REPO" --id PM-NULL >/dev/null 2>&1
result "close pm null without transcripts" python3 - "$PM_SCORECARD" <<'PYPM'
import json, sys
assert [x for x in map(json.loads, open(sys.argv[1])) if x.get("task") == "PM-NULL"][-1]["pm"] is None
PYPM

# Multi-account PM usage: two config dirs, dedupe with CLAUDE_CONFIG_DIR, weekly summary.
result "close pm reads two accounts, dedupes CLAUDE_CONFIG_DIR, weekly summary" python3 - "$HERE" "$T" "$REPO" <<'PYPM'
import datetime, json, os, subprocess, sys
here, base, repo = sys.argv[1:]
sys.path.insert(0, os.path.join(here, "lib"))
import importlib.util
spec = importlib.util.spec_from_file_location("close_acc", os.path.join(here, "lib", "close.py"))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
home = os.path.join(base, "acc-home"); os.makedirs(home)
now = datetime.datetime.now(datetime.timezone.utc)
for name, ident in ((".claude", "m1"), (".claude-b", "m2")):
    d = os.path.join(home, name, "projects", "p"); os.makedirs(d)
    with open(os.path.join(d, "s.jsonl"), "w") as f:
        f.write(json.dumps({"type": "assistant", "timestamp": (now - datetime.timedelta(seconds=5)).isoformat(), "cwd": repo,
            "message": {"id": ident, "model": "opus", "usage": {"input_tokens": 1, "output_tokens": 7}}}) + "\n")
os.makedirs(os.path.join(home, ".claude-empty"))  # no projects/: ignored
env = {k: v for k, v in os.environ.items() if k != "AGENT_CLAUDE_PROJECTS"}
os.environ.clear(); os.environ.update(env)
os.environ["HOME"] = home
for cfg in ("", os.path.join(home, ".claude-b")):
    os.environ.pop("CLAUDE_CONFIG_DIR", None)
    if cfg: os.environ["CLAUDE_CONFIG_DIR"] = cfg
    names = [a for a, _ in m.claude_roots()]
    assert names == [".claude", ".claude-b"], names
    p = m.pm_usage(os.path.join(base, "none.jsonl"), [], repo, (now - datetime.timedelta(seconds=60)).isoformat(), now.isoformat())
    assert p["requests"] == 2 and p["output"] == 14, p
    assert set(p["by_account"]) == {".claude", ".claude-b"} and p["by_account"][".claude-b"]["output"] == 7, p
sc = os.path.join(base, "week.jsonl")
with open(sc, "w") as f:
    f.write(json.dumps({"task": "a", "closed_at": "2026-12-22T10:00:00+00:00", "pm": {"requests": 3, "input": 100, "cache_read": 5, "cache_write": 5, "output": 40}}) + "\n")
    f.write(json.dumps({"task": "b", "closed_at": "2026-12-23T10:00:00+00:00", "pm": None}) + "\n")
    f.write(json.dumps({"task": "c", "closed_at": "2026-12-15T10:00:00+00:00"}) + "\n")
    f.write(json.dumps({"task": "d", "date": "2026-12-16", "result": "pass"}) + "\n")
    f.write("garbage\n")
out = subprocess.run([sys.executable, "-m", "agentkit.cli.pm_usage", "--scorecard", sc], cwd=here, capture_output=True, text=True, check=True).stdout
rows = {l.split()[0]: l.split() for l in out.splitlines()[1:]}
assert rows["2026-W52"][1:3] == ["2", "1"] and rows["2026-W52"][-1] == "40", out
assert rows["2026-W51"][-1] == "unknown", out
assert rows["2026-W51"][1:3] == ["2", "2"], out  # legacy `date`-only record counted as unknown
one = subprocess.run([sys.executable, "-m", "agentkit.cli.pm_usage", "--scorecard", sc, "--weeks", "1"], cwd=here, capture_output=True, text=True).stdout
assert "W51" not in one and "W52" in one, one
PYPM
result "close pm skips invalid windows and unreadable transcripts" python3 - "$HERE/lib/close.py" "$T" "$REPO" <<'PYPM'
import builtins, datetime, importlib.util, json, os, sys
from unittest.mock import patch
spec = importlib.util.spec_from_file_location("close_test", sys.argv[1])
module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
base, cwd = sys.argv[2:]
root = os.path.join(base, "pm-errors"); os.makedirs(root)
now = datetime.datetime.now(datetime.timezone.utc)
since = now - datetime.timedelta(seconds=30)
score = os.path.join(base, "pm-errors-score.jsonl")
with open(score, "w") as f:
    for value in (since.isoformat(), "2025-01-01T00:00:00", "broken"):
        f.write(json.dumps({"closed_at": value}) + "\n")
entry = {"type": "assistant", "timestamp": (now - datetime.timedelta(seconds=1)).isoformat(),
         "cwd": cwd, "message": {"id": "ok", "model": "m", "usage": {"input_tokens": 1}}}
good = os.path.join(root, "good.jsonl"); bad = os.path.join(root, "bad.jsonl")
with open(good, "w") as f: f.write(json.dumps(entry) + "\n")
with open(bad, "w") as f: f.write("unreadable\n")
real_open = builtins.open
def selective_open(path, *args, **kwargs):
    if path == bad: raise PermissionError("unreadable fixture")
    return real_open(path, *args, **kwargs)
with patch.dict(os.environ, {"AGENT_CLAUDE_PROJECTS": root}), patch("builtins.open", side_effect=selective_open):
    usage = module.pm_usage(score, [], cwd, None, now.isoformat())
    assert usage["requests"] == 1 and usage["since"] == since.isoformat(), usage
    empty = os.path.join(base, "missing-scorecard")
    assert module.pm_usage(empty, [{"started": None}], cwd, None, now.isoformat()) is None
PYPM

result "close combines Codex PM sessions and filters events" python3 - "$HERE/lib/close.py" "$T" "$REPO" <<'PYCODEX'
import datetime, importlib.util, json, os, sys
from unittest.mock import patch
spec = importlib.util.spec_from_file_location("close_codex", sys.argv[1]); module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
base, repo = sys.argv[2:]; root = os.path.join(base, "codex-pm"); os.makedirs(root)
now = datetime.datetime.now(datetime.timezone.utc); since = now - datetime.timedelta(seconds=20)
def stamp(seconds): return (now + datetime.timedelta(seconds=seconds)).isoformat()
def session(name, cwd, source):
    rows = [{"type":"session_meta", "payload":{"cwd":cwd,"source":source}},
            {"type":"turn_context", "payload":{"model":"codex-model"}},
            {"type":"event_msg", "timestamp":stamp(-1), "payload":{"type":"token_count", "info":{"last_token_usage":{"input_tokens":100,"cached_input_tokens":70,"cache_write_input_tokens":3,"output_tokens":12,"reasoning_output_tokens":5}}}},
            {"type":"event_msg", "timestamp":stamp(-1), "payload":{"type":"token_count", "info":None}},
            {"type":"event_msg", "timestamp":stamp(-30), "payload":{"type":"token_count", "info":{"last_token_usage":{"input_tokens":999}}}},
            {"type":"event_msg", "timestamp":stamp(30), "payload":{"type":"token_count", "info":{"last_token_usage":{"input_tokens":999}}}}]
    with open(os.path.join(root,name), "w") as f:
        for row in rows: f.write(json.dumps(row) + "\n")
        f.write("bad json\n")
session("pm.jsonl", repo, "cli"); session("worker.jsonl", repo, "exec"); session("other.jsonl", base, "cli")
with patch.dict(os.environ, {"AGENT_CODEX_SESSIONS":root, "AGENT_CLAUDE_PROJECTS":os.path.join(base,"missing-transcripts")}):
    p = module.pm_usage(os.path.join(base,"none"), [], repo, since.isoformat(), now.isoformat())
    assert (p["source"],p["requests"],p["input"],p["cache_read"],p["cache_write"],p["output"]) == ("codex-session",1,100,70,3,12), p
    os.environ["AGENT_CLAUDE_PROJECTS"] = os.path.join(base,"claude-projects")
    p = module.pm_usage(os.path.join(base,"none"), [], repo, since.isoformat(), now.isoformat())
    assert (p["source"],p["requests"],p["input"],p["cache_read"],p["output"]) == ("claude-transcript+codex-session",3,220,130,20), p
    assert p["by_model"]["codex-model"]["input"] == 100
PYCODEX

printf '%s\n' '{"type":"turn.failed","error":{"message":"max_output_tokens"}}' >"$T/codex-failed.log"
result "codex run without a completed turn reports usage unavailable" \
    test "$(python3 "$HERE/lib/usage.py" codex --log "$T/codex-failed.log" --model m --registry "$T/failed.json")|$([[ -e "$T/failed.json" ]] && echo reg || echo noreg)" \
    = "usage: unavailable (no completed turn)|noreg"


# ---- QC regression: consumers read run.json/usage produced by the refactored worker core ----
QC_REPO="$T/qc-worker-repo"; QC_RUNS="$T/qc-worker-runs"; QC_HOME="$T/qc-worker-home"; QC_BIN="$T/qc-worker-bin"
mkdir -p "$QC_REPO/build/logs" "$QC_REPO/docs/tasks" "$QC_RUNS" "$QC_HOME/.deepcode" "$QC_BIN"
git init -q -b main "$QC_REPO"
git -C "$QC_REPO" config user.email test@example.com
git -C "$QC_REPO" config user.name Test
printf 'build/\n' >"$QC_REPO/.gitignore"
printf 'x\n' >"$QC_REPO/file.txt"
git -C "$QC_REPO" add .gitignore file.txt
git -C "$QC_REPO" commit -qm initial
cat >"$QC_REPO/.agent-kit.toml" <<'TOML'
[repo]
base_branch = "main"
forge = "github"
[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "none"
[agents]
allowed = ["deepseek", "glm", "qwen"]
TOML
printf '# Token log\n\n| Date | Task | Agent/model (effort) | Quota delta | Notes |\n| --- | --- | --- | --- | --- |\n' >"$QC_REPO/docs/token_log.md"
printf '{"env":{"BASE_URL":"https://api.example.test/v1","API_KEY":"sk-secret"}}' >"$QC_HOME/.deepcode/settings.json"
cat >"$QC_BIN/deepcode" <<'EOF'
#!/usr/bin/env bash
dir="$HOME/.deepcode/projects/$(basename "$PWD")-$(python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$PWD")"
mkdir -p "$dir"
printf '%s\n' "$*" > "$dir/fake-session.jsonl"
python3 - "$dir/sessions-index.json" <<'PYQC'
import json, sys
usage = {"prompt_tokens": 1000, "completion_tokens": 50,
         "prompt_tokens_details": {"cached_tokens": 900},
         "completion_tokens_details": {"reasoning_tokens": 20}}
entry = {"id": "fake-session", "usage": usage, "usagePerModel": {"m-qc": {"total_reqs": 3}}}
json.dump({"version": 1, "entries": [entry]}, open(sys.argv[1], "w"))
PYQC
printf 'fake deepcode answer\n'
EOF
printf '#!/usr/bin/env bash\nprintf "fake qwen answer\\n"\n' >"$QC_BIN/qwen"
chmod +x "$QC_BIN/deepcode" "$QC_BIN/qwen"
(cd "$QC_REPO" && env HOME="$QC_HOME" AGENT_RUNS_DIR="$QC_RUNS" AGENT_NOTIFY=0 AGENT_KIT_NO_ADDENDUM=1 AGENT_KIT_JAIL=off PATH="$QC_BIN:$HERE/bin:/usr/bin:/bin" /bin/bash "$HERE/bin/agent-deepseek" QC-T1 "qc regression prompt" >/dev/null 2>&1)
qc_ds_status=$?
result "qc consumer: refactored deepseek creates run.json and ledger usage" python3 - "$QC_RUNS/QC-T1.run.json" "$QC_REPO/build/logs/QC-T1.usage.jsonl" "$QC_REPO/build/logs/QC-T1.out" "$qc_ds_status" <<'PYQC'
import json, sys
record_path, ledger_path, out_path, status = sys.argv[1:]
assert status == "0", status
record = json.load(open(record_path))
assert record["status"] == "exit 0" and record["launcher"] == "agent-deepseek", record
assert record["usage"]["prompt"] == 1000 and record["usage"]["cached"] == 900, record["usage"]
lines = [json.loads(line) for line in open(ledger_path) if line.strip()]
assert len(lines) == 1 and lines[0]["usage"]["prompt"] == 1000, lines
assert any(line.startswith("usage: model=m-qc provider=api.example.test requests=3 prompt=1000 cached=900 hit=90.0% miss=100 output=50 reasoning=20") for line in open(out_path)), open(out_path).read()
PYQC
result "qc consumer: agent-status reads worker run.json" sh -c 'test "$(AGENT_RUNS_DIR="$1" "$2/bin/agent-status" QC-T1 2>&1)" = "QC-T1 exit 0"' sh "$QC_RUNS" "$HERE"
qc_close_out=$(cd "$QC_REPO" && env HOME="$QC_HOME" AGENT_RUNS_DIR="$QC_RUNS" PATH="$HERE/bin:/usr/bin:/bin" agent-task close QC-T1 --size S --result pass --note "qc regression" 2>&1); qc_close_status=$?
result "qc consumer: agent-task close sums worker-core ledger and closes record" python3 - "$QC_REPO/docs/scorecard.jsonl" "$QC_RUNS/QC-T1.run.json" "$qc_close_status" "$qc_close_out" <<'PYQC'
import json, sys
score_path, record_path, status, out = sys.argv[1:]
assert status == "0", (status, out)
entry = json.loads(open(score_path).readline())
assert entry["task"] == "QC-T1" and entry["totals"]["requests"] == 3, entry
assert entry["totals"]["prompt"] == 1000 and entry["totals"]["cached"] == 900 and entry["totals"]["output"] == 50, entry
assert entry["runs"][0]["model"] == "m-qc" and entry["runs"][0]["provider"] == "api.example.test", entry["runs"]
record = json.load(open(record_path))
assert record.get("closed"), record
assert "1 runs, 3 req, 1000 prompt / 50 out." in out, out
PYQC
(cd "$QC_REPO" && env HOME="$QC_HOME" AGENT_RUNS_DIR="$QC_RUNS" AGENT_NOTIFY=0 AGENT_KIT_NO_ADDENDUM=1 AGENT_KIT_JAIL=off PATH="$QC_BIN:$HERE/bin:/usr/bin:/bin" /bin/bash "$HERE/bin/agent-qwen" QC-Q1 --model qm "qc qwen prompt" >/dev/null 2>&1)
result "qc consumer: agent-status reads qwen adapter run.json" sh -c 'test "$(AGENT_RUNS_DIR="$1" "$2/bin/agent-status" QC-Q1 2>&1)" = "QC-Q1 exit 0"' sh "$QC_RUNS" "$HERE"
printf 'bug.py:3 — fix the reported bug\n' > "$T/qc-findings.md"
(cd "$QC_REPO" && env HOME="$QC_HOME" AGENT_RUNS_DIR="$QC_RUNS" AGENT_NOTIFY=0 AGENT_KIT_NO_ADDENDUM=1 AGENT_KIT_JAIL=off PATH="$QC_BIN:$HERE/bin:/usr/bin:/bin" /bin/bash "$HERE/bin/agent-route" QC-T1 "$T/qc-findings.md" --minutes 5 >"$T/qc-route.out" 2>"$T/qc-route.err"); qc_route_status=$?
result "qc consumer: agent-route reads worker run.json and resumes deepseek" python3 - "$QC_RUNS/QC-T1.run.json" "$QC_REPO/build/logs/QC-T1.out" "$QC_HOME" "$QC_REPO" "$T/qc-route.out" "$T/qc-route.err" "$qc_route_status" <<'PYROUTE'
import glob, json, os, sys
record_path, out_path, home, repo, route_out, route_err, status = sys.argv[1:]
assert status == "0", (status, open(route_err).read())
record = json.load(open(record_path))
assert record.get("capMinutes") == 5 and record["status"] == "exit 0", record
assert "--- agent-run resume " in open(out_path).read()
sessions = glob.glob(os.path.join(home, ".deepcode", "projects", "*", "fake-session.jsonl"))
assert any("-r fake-session" in open(path).read() and "Review findings for QC-T1" in open(path).read() for path in sessions), sessions
assert glob.glob(os.path.join(repo, "build", "logs", "QC-T1.route.*.md")), "findings route copy"
PYROUTE

exit "$FAIL"
