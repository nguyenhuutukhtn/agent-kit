#!/usr/bin/env bash
# Shell tests for agent-run and agent-kit init (no paid agents). Usage: bash test/run.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export AGENT_RUNS_DIR="$T/runs"
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
field() { python3 -c "import json,sys;print(json.load(open('$AGENT_RUNS_DIR/$1.run.json'))['$2'])"; }

REPO="$(cd "$T" && mkdir repo && cd repo && git init -q && pwd -P)"
mkdir "$REPO/sub"
mkdir -p "$REPO/docs/tasks"
printf '# T9\n\n## Goal\nTest brief\n' > "$REPO/docs/tasks/T9.md"
cd "$REPO/sub" || exit 1
agent-run T -- bash -c 'echo hi' >/dev/null
ok "exit 0 status" "$(field T status)" "exit 0"
ok "cwd = git toplevel" "$(field T cwd)" "$REPO"
ok "log in toplevel" "$(cat "$REPO/build/logs/T.log")" "hi"
agent-run T9 -- bash -c 'true' >/dev/null
ok "brief registry" "$(field T9 brief)" "$REPO/build/logs/T9.brief.md"
ok "brief copy" "$(test -f "$REPO/build/logs/T9.brief.md" && echo yes)" "yes"
agent-run T9-R -- bash -c 'true' >/dev/null
ok "review brief registry" "$(field T9-R brief)" "$REPO/build/logs/T9-R.brief.md"
agent-run NO-BRIEF -- bash -c 'true' >/dev/null
ok "no brief key" "$(python3 -c "import json;print('brief' in json.load(open('$AGENT_RUNS_DIR/NO-BRIEF.run.json')))" )" "False"
agent-run T3 -- bash -c 'exit 3' >/dev/null
ok "exit 3 status" "$(field T3 status)" "exit 3"
agent-run TK --minutes 0 -- bash -c 'sleep 30' >/dev/null
ok "cap kills" "$(field TK status | cut -c1-7)" "killed:"

cd "$REPO" || exit 1
agent-kit init >/dev/null; agent-kit init >/dev/null
ok "one AGENTS.md block" "$(grep -c '<!-- agent-kit -->' AGENTS.md)" "1"
ok "one gitignore line" "$(grep -cx 'build/logs/' .gitignore)" "1"
agent-tell X hello >/dev/null
ok "inbox read once" "$(agent-ask X --inbox)|$(agent-ask X --inbox)" "hello|(no new notes)"

# ---- install-user: creates, backs up and includes USER.md exactly once ----
CLAUDE_MD="$T/claude config/CLAUDE.md"
agent-kit install-user --claude-md "$CLAUDE_MD" >/dev/null
agent-kit install-user --claude-md "$CLAUDE_MD" >/dev/null
ok "install-user one include" "$(grep -cFx "@$HERE/USER.md" "$CLAUDE_MD")" "1"
ok "install-user backup exists" "$([[ -f "$CLAUDE_MD.bak-agent-kit" ]] && echo yes || echo no)" "yes"

# ---- agent-stop (Python 3.9-style env: other TZ, PYTHONOPTIMIZE) ----
STOP() { env TZ=America/New_York PYTHONOPTIMIZE=1 PATH="/usr/bin:/bin:$PATH" "$HERE/bin/agent-stop" "$@"; }
alive() { kill -0 "$1" 2>/dev/null && echo alive || echo dead; }
rm -rf "$AGENT_RUNS_DIR"; mkdir -p "$AGENT_RUNS_DIR"
agent-run SB -- bash -c 'sleep 60' >/dev/null 2>&1 &
agent-run SP -- python3 -c 'import time; time.sleep(60)' >/dev/null 2>&1 &
sleep 2
PB="$(field SB pid)"; PP="$(field SP pid)"
sleep 60 & REUSED=$!
printf '{"id":"RU","pid":%s,"started":"2000-01-01T00:00:00+0000","status":"running"}\n' "$REUSED" >"$AGENT_RUNS_DIR/RU.run.json"
printf '{"id":"NEG","pid":-1,"started":"2000-01-01T00:00:00+0000","status":"running"}\n' >"$AGENT_RUNS_DIR/NEG.run.json"
echo 'junk' >"$AGENT_RUNS_DIR/JUNK.run.json"
OUT="$(STOP 2>&1)"
sleep 1
ok "stop: bash worker dead" "$(alive "$PB")" "dead"
ok "stop: python3 worker dead" "$(alive "$PP")" "dead"
ok "stop: reused pid untouched" "$(alive "$REUSED")" "alive"
ok "stop: reused skip reason" "$(grep -c 'skip RU.run.json: pid reused' <<<"$OUT")" "1"
ok "stop: pid -1 skip reason" "$(grep -c 'skip NEG.run.json: bad pid' <<<"$OUT")" "1"
ok "stop: junk skip reason" "$(grep -c 'skip JUNK.run.json: unreadable' <<<"$OUT")" "1"
STOP RU >/dev/null 2>&1; ok "stop ID skipped -> exit 1" "$?" "1"
STOP NOPE >/dev/null 2>&1; ok "stop ID missing -> exit 1" "$?" "1"
STOP ../x >/dev/null 2>&1; ok "stop bad ID -> exit 2" "$?" "2"
agent-run ../x -- true >/dev/null 2>&1; ok "run bad ID -> exit 2" "$?" "2"
kill "$REUSED" 2>/dev/null; wait 2>/dev/null

# ---- install.sh: share layout and Remote-SSH extension destination ----
INST="$T/install-home"; mkdir -p "$INST/.vscode-server/extensions/local.agent-monitor-0.1.0"
EXT_VER="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$HERE/extension/package.json")"
env HOME="$INST" bash "$HERE/install.sh" >/dev/null 2>&1
ok "install.sh exits 0" "$?" "0"
ok "install leaves no ~/.local/test" "$([[ -e "$INST/.local/test" ]] && echo yes || echo no)" "no"
ok "install puts fake_agent in share/test" "$([[ -f "$INST/.local/share/agent-kit/test/fake_agent.sh" ]] && echo yes || echo no)" "yes"
ok "install puts USER.md in share" "$([[ -f "$INST/.local/share/agent-kit/USER.md" ]] && echo yes || echo no)" "yes"
ok "install links pm-core skill" "$([[ -L "$INST/.claude/skills/pm-core" ]] && echo yes || echo no)" "yes"
ok "install puts extension in vscode-server" "$([[ -f "$INST/.vscode-server/extensions/local.agent-monitor-$EXT_VER/package.json" ]] && echo yes || echo no)" "yes"
ok "install removes old vscode-server extension" "$([[ -e "$INST/.vscode-server/extensions/local.agent-monitor-0.1.0" ]] && echo yes || echo no)" "no"

# ---- doctor: probes allowed CLIs, reports a missing one, and treats claude as optional ----
DOCTOR_HOME="$T/doctor-home"; DOCTOR_BIN="$T/doctor-bin"
mkdir -p "$DOCTOR_HOME/.local/bin" "$DOCTOR_HOME/.vscode/extensions/local.agent-monitor-test" \
    "$DOCTOR_HOME/.claude/skills" "$DOCTOR_BIN"
ln -s "$HERE/skill/agent-orchestration" "$DOCTOR_HOME/.claude/skills/agent-orchestration"
printf '[agents]\nallowed = ["codex", "deepseek", "qwen", "claude"]\n' >"$REPO/.agent-kit.toml"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$DOCTOR_LOG"\n' >"$DOCTOR_BIN/codex"
printf '#!/usr/bin/env bash\nexit 7\n' >"$DOCTOR_BIN/qwen"
printf '#!/usr/bin/env bash\nexit 0\n' >"$DOCTOR_BIN/gh"
chmod +x "$DOCTOR_BIN/codex" "$DOCTOR_BIN/qwen" "$DOCTOR_BIN/gh"
DOCTOR_LOG="$T/doctor.log"; export DOCTOR_LOG
(cd "$REPO" && env HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor.out" 2>&1); doctor_status=$?
ok "doctor missing CLI exits 1" "$doctor_status" "1"
ok "doctor deepseek MISSING line" "$(grep -Ec '^MISSING agent deepseek ' "$T/doctor.out")" "1"
ok "doctor failing probe is MISSING" "$(grep -Ec '^MISSING agent qwen ' "$T/doctor.out")" "1"
ok "doctor claude is WARN, never MISSING" "$(grep -Ec '^WARN agent claude ' "$T/doctor.out")|$(grep -Ec '^MISSING agent claude ' "$T/doctor.out")" "1|0"
ok "doctor runs --version probe" "$(cat "$DOCTOR_LOG")" "--version"

# ---- launchers: agents.allowed enforcement and Codex fresh/resume registry ----
printf '[agents]\nallowed = ["codex"]\n' >"$REPO/.agent-kit.toml"
rm -rf "$AGENT_RUNS_DIR"; mkdir -p "$AGENT_RUNS_DIR"
(cd "$REPO" && /bin/bash "$HERE/bin/agent-deepseek" DISALLOWED "prompt" >"$T/disallowed.out" 2>&1); disallowed_status=$?
ok "agents.allowed rejects deepseek" "$disallowed_status" "3"
ok "agents.allowed rejection creates no registry" "$([[ -e "$AGENT_RUNS_DIR/DISALLOWED.run.json" ]] && echo yes || echo no)" "no"

CODEX_BIN="$T/codex-bin"; mkdir -p "$CODEX_BIN"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$CODEX_ARGV_LOG"\n' >"$CODEX_BIN/codex"
chmod +x "$CODEX_BIN/codex"
CODEX_ARGV_LOG="$T/codex-argv.log"; export CODEX_ARGV_LOG
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" FRESH --model test-model --effort medium --sandbox read-only "fresh prompt" >/dev/null)
ok "fresh Codex launcher exits 0 under /bin/bash" "$?" "0"
ok "fresh Codex registry written" "$([[ -f "$AGENT_RUNS_DIR/FRESH.run.json" ]] && echo yes || echo no)" "yes"
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" AK-remote-fix --resume session-123 --model test-model --effort high --sandbox read-only "resume prompt" >/dev/null)
ok "resume Codex launcher exits 0 under /bin/bash" "$?" "0"
ok "resume keeps task ID registry" "$([[ -f "$AGENT_RUNS_DIR/AK-remote-fix.run.json" && ! -e "$AGENT_RUNS_DIR/session-123.run.json" ]] && echo yes || echo no)" "yes"
resume_argv="$(grep ' resume session-123 ' "$CODEX_ARGV_LOG")"
ok "resume argv has -s before resume session id" "$([[ "$resume_argv" == *" -s read-only "*" resume session-123 "* ]] && echo yes || echo no)" "yes"

exit $FAIL
