#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Regression: consumers outside the worker core (run.json readers, agent-route, agent-task close) accept the
# run.json and usage ledger written by the shared worker flow and its deepseek/glm/qwen/claude/opencode/codex adapters.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_CACHE="$T/cache" AGENT_KIT_PROVIDERS="$T/providers"
export XDG_CONFIG_HOME="$T/xdg" AGENT_NOTIFY=0 AGENT_NOTIFY_CHILD_TIMEOUT=0.2
export AGENT_KIT_NO_ADDENDUM=1 AGENT_RUN_WATCHDOG_INTERVAL=0.05 AGENT_RUN_NETWATCH_INTERVAL=0.02
REPO="$T/repo"; BIN="$T/bin"
mkdir -p "$HOME/.deepcode" "$AGENT_RUNS_DIR" "$AGENT_KIT_PROVIDERS" "$REPO/build/logs" "$REPO/docs/tasks" "$BIN"
chmod 700 "$AGENT_KIT_PROVIDERS"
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
[agents]
allowed = ["deepseek", "glm", "qwen", "claude", "opencode", "codex"]
TOML
printf '# Token log\n\n| Date | Task | Agent/model (effort) | Quota delta | Notes |\n| --- | --- | --- | --- | --- |\n' >"$REPO/docs/token_log.md"
printf '{"env":{"BASE_URL":"https://api.example.test/v1","API_KEY":"sk-secret"}}' >"$HOME/.deepcode/settings.json"
cat >"$BIN/deepcode" <<'EOF'
#!/usr/bin/env bash
dir="$HOME/.deepcode/projects/$(basename "$PWD")-$(python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$PWD")"
mkdir -p "$dir"
printf '%s\n' "$*" >"$dir/fake-session.jsonl"
python3 - "$dir/sessions-index.json" <<'PY'
import json, sys
usage = {"prompt_tokens": 1000, "completion_tokens": 50,
         "prompt_tokens_details": {"cached_tokens": 900},
         "completion_tokens_details": {"reasoning_tokens": 20}}
entry = {"id": "fake-session", "usage": usage, "usagePerModel": {"m-qc": {"total_reqs": 3}}}
json.dump({"version": 1, "entries": [entry]}, open(sys.argv[1], "w"))
PY
printf 'fake deepcode answer\n'
EOF
printf '#!/usr/bin/env bash\nprintf "fake qwen answer\\n"\n' >"$BIN/qwen"
chmod +x "$BIN/deepcode" "$BIN/qwen"
cat >"$BIN/claude" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} != --version ]] || { echo fake; exit 0; }
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"claude consumer regression","session_id":"qc-claude-session","num_turns":1,"usage":{"input_tokens":12,"cache_read_input_tokens":4,"output_tokens":3},"modelUsage":{"claude-test":{"requests":1}}}'
EOF
chmod +x "$BIN/claude"
cat >"$BIN/opencode" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '{"type":"text","sessionID":"qc-opencode-session","part":{"text":"opencode consumer regression"}}'
printf '%s\n' '{"type":"step_finish","sessionID":"qc-opencode-session","part":{"tokens":{"input":10,"output":5,"reasoning":2,"cache":{"read":3,"write":0}}}}'
EOF
chmod +x "$BIN/opencode"
cat >"$BIN/codex" <<'EOF'
#!/usr/bin/env bash
while (($#)); do
    if [[ $1 == -o && $# -ge 2 ]]; then printf 'codex consumer regression\n' >"$2"; shift 2; else shift; fi
done
printf '%s\n' '{"type":"thread.started","thread_id":"qc-codex-session"}'
EOF
chmod +x "$BIN/codex"
export PATH="$BIN:$HERE/bin:/usr/bin:/bin"
FAIL=0
result() {
    local label=$1; shift
    if "$@"; then echo "ok   $label"; else echo "FAIL $label"; FAIL=1; fi
}

(cd "$REPO" && /bin/bash "$HERE/bin/agent-deepseek" QC-CONS --minutes 5 "consumer regression prompt" >/dev/null 2>&1)
ds_status=$?
result "deepseek worker writes contract run.json and ledger usage" python3 - "$AGENT_RUNS_DIR/QC-CONS.run.json" "$REPO/build/logs/QC-CONS.usage.jsonl" "$REPO/build/logs/QC-CONS.out" "$ds_status" <<'PY'
import json, sys
record_path, ledger_path, out_path, status = sys.argv[1:]
assert status == "0", status
record = json.load(open(record_path))
for key, kind in (("agent", str), ("capMinutes", int), ("cwd", str), ("ended", str), ("id", str),
                  ("log", str), ("pid", int), ("runner", int), ("started", str), ("status", str)):
    assert key in record and isinstance(record[key], kind), (key, record.get(key), kind)
assert record["id"] == "QC-CONS" and record["status"] == "exit 0", record
assert record["launcher"] == "agent-deepseek" and record["capMinutes"] == 5, record
assert record["usage"]["prompt"] == 1000 and record["usage"]["cached"] == 900, record["usage"]
lines = [json.loads(line) for line in open(ledger_path) if line.strip()]
assert len(lines) == 1 and lines[0]["usage"]["requests"] == 3, lines
assert any(line.startswith("usage: model=m-qc provider=api.example.test requests=3 prompt=1000 cached=900 hit=90.0% miss=100 output=50 reasoning=20") for line in open(out_path))
PY

# agent-task close is a named consumer of the usage ledger and run.json (Paseo/status read the same record).
close_out=$(cd "$REPO" && agent-task close QC-CONS --size S --result pass --note "worker consumer regression" 2>&1)
close_status=$?
result "agent-task close sums ledger and closes the run record" python3 - "$REPO/docs/scorecard.jsonl" "$AGENT_RUNS_DIR/QC-CONS.run.json" "$close_status" "$close_out" <<'PY'
import json, sys
score_path, record_path, status, out = sys.argv[1:]
assert status == "0", (status, out)
entry = json.loads(open(score_path).readline())
assert entry["task"] == "QC-CONS" and entry["totals"]["requests"] == 3, entry
assert entry["totals"]["prompt"] == 1000 and entry["totals"]["cached"] == 900 and entry["totals"]["output"] == 50, entry
assert entry["runs"][0]["model"] == "m-qc" and entry["runs"][0]["provider"] == "api.example.test", entry["runs"]
record = json.load(open(record_path))
assert record.get("closed"), record
assert "1 runs, 3 req, 1000 prompt / 50 out." in out, out
PY

printf 'bug.py:3 — fix the reported bug\n' >"$T/findings.md"
(cd "$REPO" && agent-route QC-CONS "$T/findings.md" --minutes 7 >"$T/route.out" 2>"$T/route.err")
route_status=$?
result "agent-route reads worker run.json and resumes deepseek" python3 - "$AGENT_RUNS_DIR/QC-CONS.run.json" "$REPO/build/logs/QC-CONS.out" "$HOME" "$REPO" "$T/route.err" "$route_status" <<'PY'
import glob, json, os, sys
record_path, out_path, home, repo, route_err, status = sys.argv[1:]
assert status == "0", (status, open(route_err).read())
record = json.load(open(record_path))
assert record.get("capMinutes") == 7 and record["status"] == "exit 0", record
assert "--- agent-run resume " in open(out_path).read()
sessions = glob.glob(os.path.join(home, ".deepcode", "projects", "*", "fake-session.jsonl"))
assert any("-r fake-session" in open(p).read() and "Review findings for QC-CONS" in open(p).read() for p in sessions), sessions
assert glob.glob(os.path.join(repo, "build", "logs", "QC-CONS.route.*.md")), "findings route copy"
PY

(cd "$REPO" && /bin/bash "$HERE/bin/agent-qwen" QC-QW --model qm "qwen prompt" >/dev/null 2>&1)
qw_status=$?
result "qwen run.json is readable by agent-status and keeps adapter fields" python3 - "$AGENT_RUNS_DIR/QC-QW.run.json" "$qw_status" <<'PY'
import json, sys
path, status = sys.argv[1:]
assert status == "0", status
record = json.load(open(path))
assert record["id"] == "QC-QW" and record["agent"] == "qwen" and record["launcher"] == "agent-qwen", record
assert record["model"] == "qm" and record["status"] == "exit 0" and record["capMinutes"] == 20, record
PY
result "agent-status renders the qwen and deepseek run.json records" sh -c '
    test "$(AGENT_RUNS_DIR="$1" "$2/bin/agent-status" QC-QW 2>&1)" = "QC-QW exit 0" &&
    test "$(AGENT_RUNS_DIR="$1" "$2/bin/agent-status" QC-CONS 2>&1)" = "QC-CONS exit 0"' sh "$AGENT_RUNS_DIR" "$HERE"

(cd "$REPO" && /bin/bash "$HERE/bin/agent-glm" QC-GLM "glm prompt" >/dev/null 2>&1)
glm_status=$?
result "glm registry row keeps the deepseek record contract" python3 - "$AGENT_RUNS_DIR/QC-GLM.run.json" "$glm_status" <<'PY'
import json, sys
path, status = sys.argv[1:]
assert status == "0", status
record = json.load(open(path))
assert record["id"] == "QC-GLM" and record["agent"] == "glm", record
assert record["launcher"] == "agent-deepseek" and record["model"] == "zai-org/glm-5.3-flash", record
assert record["status"] == "exit 0", record
PY
result "agent-status renders the glm run.json record" sh -c 'test "$(AGENT_RUNS_DIR="$1" "$2/bin/agent-status" QC-GLM 2>&1)" = "QC-GLM exit 0"' sh "$AGENT_RUNS_DIR" "$HERE"

(cd "$REPO" && /bin/bash "$HERE/bin/agent-claude" QC-CLAUDE --minutes 5 "claude consumer prompt" >/dev/null 2>&1)
claude_status=$?
result "claude run.json and ledger remain readable by outside consumers" python3 - "$AGENT_RUNS_DIR/QC-CLAUDE.run.json" "$REPO/build/logs/QC-CLAUDE.usage.jsonl" "$claude_status" <<'PY'
import json, sys
record_path, ledger_path, status = sys.argv[1:]
assert status == "0", status
record = json.load(open(record_path))
assert record["id"] == "QC-CLAUDE" and record["agent"] == "claude", record
assert record["launcher"] == "agent-claude" and record["status"] == "exit 0", record
assert record["usage"]["prompt"] == 16 and record["usage"]["output"] == 3, record["usage"]
lines = [json.loads(line) for line in open(ledger_path) if line.strip()]
assert len(lines) == 1 and lines[0]["usage"]["prompt"] == 16 and lines[0]["usage"]["output"] == 3, lines
PY
result "agent-status renders the claude run.json record" sh -c 'test "$(AGENT_RUNS_DIR="$1" "$2/bin/agent-status" QC-CLAUDE 2>&1)" = "QC-CLAUDE exit 0"' sh "$AGENT_RUNS_DIR" "$HERE"

# PM close must aggregate the claude adapter's ledger and mark its run record closed.
claude_close_out=$(cd "$REPO" && agent-task close QC-CLAUDE --size S --result pass --note "claude consumer regression" 2>&1)
claude_close_status=$?
result "agent-task close consumes claude usage and closes its run record" python3 - "$REPO/docs/scorecard.jsonl" "$AGENT_RUNS_DIR/QC-CLAUDE.run.json" "$claude_close_status" "$claude_close_out" <<'PY'
import json, sys
score_path, record_path, status, out = sys.argv[1:]
assert status == "0", (status, out)
entries = [json.loads(line) for line in open(score_path) if line.strip()]
entry = next(row for row in entries if row["task"] == "QC-CLAUDE")
assert entry["task"] == "QC-CLAUDE" and entry["totals"]["prompt"] == 16 and entry["totals"]["output"] == 3, entry
record = json.load(open(record_path))
assert record.get("closed"), record
assert "1 runs" in out, out
PY

(cd "$REPO" && /bin/bash "$HERE/bin/agent-opencode" QC-OPENCODE --model opencode/deepseek-v4.1-flash-free --minutes 5 "opencode consumer prompt" >/dev/null 2>&1)
oc_status=$?
result "opencode run.json, ledger and .out remain readable by outside consumers" python3 - "$AGENT_RUNS_DIR/QC-OPENCODE.run.json" "$REPO/build/logs/QC-OPENCODE.usage.jsonl" "$REPO/build/logs/QC-OPENCODE.out" "$oc_status" <<'PY'
import json, sys
record_path, ledger_path, out_path, status = sys.argv[1:]
assert status == "0", status
record = json.load(open(record_path))
assert record["id"] == "QC-OPENCODE" and record["agent"] == "env", record
assert record["launcher"] == "agent-opencode" and record["status"] == "exit 0", record
assert record["model"] == "opencode/deepseek-v4.1-flash-free", record
assert record["usage"]["prompt"] == 13 and record["usage"]["output"] == 5, record["usage"]
lines = [json.loads(line) for line in open(ledger_path) if line.strip()]
assert len(lines) == 1 and lines[0]["usage"]["prompt"] == 13, lines
assert "opencode consumer regression" in open(out_path).read()
assert "usage: model=opencode/deepseek-v4.1-flash-free provider=opencode requests=1" in open(out_path).read()
PY
result "agent-status renders the opencode run.json record" sh -c 'test "$(AGENT_RUNS_DIR="$1" "$2/bin/agent-status" QC-OPENCODE 2>&1)" = "QC-OPENCODE exit 0"' sh "$AGENT_RUNS_DIR" "$HERE"

# PM close must aggregate the opencode adapter's ledger and mark its run record closed.
opencode_close_out=$(cd "$REPO" && agent-task close QC-OPENCODE --size S --result pass --note "opencode consumer regression" 2>&1)
opencode_close_status=$?
result "agent-task close consumes opencode usage and closes its run record" python3 - "$REPO/docs/scorecard.jsonl" "$AGENT_RUNS_DIR/QC-OPENCODE.run.json" "$opencode_close_status" "$opencode_close_out" <<'PY'
import json, sys
score_path, record_path, status, out = sys.argv[1:]
assert status == "0", (status, out)
entries = [json.loads(line) for line in open(score_path) if line.strip()]
entry = next(row for row in entries if row["task"] == "QC-OPENCODE")
assert entry["totals"]["prompt"] == 13 and entry["totals"]["output"] == 5, entry
record = json.load(open(record_path))
assert record.get("closed"), record
assert "1 runs" in out, out
PY

(cd "$REPO" && /bin/bash "$HERE/bin/agent-codex" QC-CODEX --minutes 5 "codex consumer prompt" >/dev/null 2>&1)
cx_status=$?
result "codex run.json is readable by agent-status and keeps adapter fields" python3 - "$AGENT_RUNS_DIR/QC-CODEX.run.json" "$REPO/build/logs/QC-CODEX.out" "$cx_status" <<'PY'
import json, sys
record_path, out_path, status = sys.argv[1:]
assert status == "0", status
record = json.load(open(record_path))
assert record["id"] == "QC-CODEX" and record["agent"] == "codex", record
assert record["launcher"] == "agent-codex" and record["status"] == "exit 0", record
assert record["model"] == "gpt-6-luna" and record["capMinutes"] == 5, record
assert "codex consumer regression" in open(out_path).read()
PY
result "agent-status renders the codex run.json record" sh -c 'test "$(AGENT_RUNS_DIR="$1" "$2/bin/agent-status" QC-CODEX 2>&1)" = "QC-CODEX exit 0"' sh "$AGENT_RUNS_DIR" "$HERE"

exit "$FAIL"
