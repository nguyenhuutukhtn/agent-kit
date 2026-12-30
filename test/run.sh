#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
unset AGENT_RUN_TOKEN
# Shell tests for agent-run and agent-kit init (no paid agents). Usage: bash test/run.sh
export AGENT_NOTIFY=0  # tests never fire real desktop notifications or sounds
export AGENT_KIT_NO_ADDENDUM=1  # launchers skip the registry prompt addendum (tested in test/addendum.sh)
export AGENT_AGY_NO_MODEL_CHECK=1
export AGENT_NOTIFY_CHILD_TIMEOUT=0.2
export AGENT_RUN_WATCHDOG_INTERVAL=0.05
export AGENT_RUN_NETWATCH_INTERVAL=0.02
# Python's locale coercion injects LC_CTYPE when LANG is unset, which would make the netcheck env test depend on
# the caller's shell; pin a locale so the scrubbed environment is the same everywhere.
export LANG="${LANG:-C.UTF-8}"
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REAL_HOME="$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || true)"
HOST_UV="${AGENT_KIT_UV:-$(command -v uv || true)}"
if [[ -z "$HOST_UV" && -x "$HOME/.local/bin/uv" ]]; then HOST_UV="$HOME/.local/bin/uv"; fi
if [[ -z "$HOST_UV" && -n "$REAL_HOME" && -x "$REAL_HOME/.local/bin/uv" ]]; then HOST_UV="$REAL_HOME/.local/bin/uv"; fi
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/xdg"
export XDG_CONFIG_HOME="$T/xdg"
HOST_UV_CACHE="${UV_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/uv}"
[[ -d "$HOST_UV_CACHE/archive-v0" ]] || HOST_UV_CACHE=""
if [[ -z "$HOST_UV_CACHE" && -n "$REAL_HOME" && -d "$REAL_HOME/.cache/uv/archive-v0" ]]; then HOST_UV_CACHE="$REAL_HOME/.cache/uv"; fi
if [[ -d "$HOST_UV_CACHE" ]] && ! python3 -c 'import os, sys; p = sys.argv[1]; sys.exit(0 if os.access(p, os.W_OK) and not (os.statvfs(p).f_flag & os.ST_RDONLY) else 1)' "$HOST_UV_CACHE"; then
    cp -R "$HOST_UV_CACHE" "$T/uv-cache"; HOST_UV_CACHE="$T/uv-cache"; chmod -R u+w "$HOST_UV_CACHE"
fi
if [[ -n "$HOST_UV_CACHE" && -d "$HOST_UV_CACHE" ]]; then export UV_CACHE_DIR="$HOST_UV_CACHE"; fi
export AGENT_AGY_ACCOUNTS_DIR="$T/no-agy-accounts"  # never see the host's real extra agy accounts
export AGENT_RUNS_DIR="$T/runs"
real_user_turn_temp_leaks() { python3 - "$HOME/.agent-runs/user-turn.json" "$T" <<'PY'
import json, os, sys
try:
    items = json.load(open(sys.argv[1]))
except Exception: items = []
root = os.path.realpath(sys.argv[2])
print(sum(1 for x in items if isinstance(x, dict) and isinstance(x.get("cwd"), str) and (os.path.realpath(x["cwd"]) == root or os.path.realpath(x["cwd"]).startswith(root + os.sep))))
PY
}
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
field() { python3 -c "import json,sys;print(json.load(open('$AGENT_RUNS_DIR/$1.run.json'))['$2'])"; }
digest() { python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }
# Write a registry record for ID whose cwd is another checkout, to prove a resume carries nothing from it.
registry_other_repo() { # ID key=value...
    local id=$1; shift
    python3 - "$AGENT_RUNS_DIR/$id.run.json" "$T/other-repo" "$@" <<'PY'
import json, os, sys
path, cwd = sys.argv[1], sys.argv[2]
os.makedirs(cwd, exist_ok=True)
record = {"id": os.path.basename(path)[:-9], "agent": "deepcode", "pid": 0, "runner": 0, "cwd": cwd,
          "started": "2000-01-01T00:00:00+0000", "log": cwd + "/build/logs/x.log", "status": "exit 0"}
for item in sys.argv[3:]:
    key, _, value = item.partition("=")
    record[key] = int(value) if key == "capMinutes" and value.isdigit() else value
with open(path, "w", encoding="utf-8") as handle:
    handle.write(json.dumps(record) + "\n")
PY
}
registry_key() { python3 -c 'import json,sys; record=json.load(open(sys.argv[1])); print(record.get(sys.argv[2], "absent"))' "$AGENT_RUNS_DIR/$1.run.json" "$2"; }
wait_for_file() {
    local path=$1 tries=0
    while ((tries < 500)) && [[ ! -e "$path" ]]; do
        tries=$((tries + 1)); sleep 0.01
    done
    [[ -e "$path" ]]
}

REPO="$(cd "$T" && mkdir repo && cd repo && git init -q && pwd -P)"
mkdir "$REPO/sub"
mkdir -p "$REPO/docs/tasks"
printf '# T9\n\n## Goal\nTest brief\n' > "$REPO/docs/tasks/T9.md"
cd "$REPO/sub" || exit 1
agent-run T -- bash -c 'echo hi' >/dev/null
ok "exit 0 status" "$(field T status)" "exit 0"
ok "worker exit 0 inbox once" "$(grep -c ' worker exit 0$' "$REPO/build/logs/T.pm")" "1"
agent-run EXIT-FAIL -- bash -c 'exit 3' >/dev/null; exit_fail=$?
ok "worker exit 3 preserves status and inbox" "$exit_fail|$(grep -c ' worker exit 3$' "$REPO/build/logs/EXIT-FAIL.pm")" "3|1"
ok "cwd = git toplevel" "$(field T cwd)" "$REPO"
ok "log in toplevel" "$(cat "$REPO/build/logs/T.log")" "hi"
# ---- derived run status and status waiter ----
mkdir -p "$REPO/build/logs"
(sleep 0) & status_dead_runner=$!; wait "$status_dead_runner"
status_write() {
    python3 - "$1" "$2" "$3" <<'PY'
import json, os, sys
run_id, status, runner = sys.argv[1:]
record = {'id': run_id, 'cwd': os.environ['REPO'], 'status': status}
if runner != 'none': record['runner'] = int(runner)
with open(os.path.join(os.environ['AGENT_RUNS_DIR'], run_id + '.run.json'), 'w') as handle:
    json.dump(record, handle)
PY
}
export REPO
status_write STATUS-LIVE running "$$"
ok "status running with live runner" "$(agent-status STATUS-LIVE)" "STATUS-LIVE running"
status_write STATUS-STALE running "$status_dead_runner"
ok "status stale when runner dead" "$(agent-status STATUS-STALE)" "STATUS-STALE stale"
status_write STATUS-EXIT 'exit 0' none
ok "status exit passes through" "$(agent-status STATUS-EXIT)" "STATUS-EXIT exit 0"
status_write STATUS-ASK running "$$"
printf 'question\n' > "$REPO/build/logs/STATUS-ASK.ask"
python3 - "$REPO/build/logs/STATUS-ASK.ask" <<'PY'
import os, sys, time
now = time.time(); os.utime(sys.argv[1], (now, now))
PY
ok "status asking when ask newer than answer" "$(agent-status STATUS-ASK)" "STATUS-ASK running asking"
agent-run STATUS-WAIT -- bash -c 'sleep 0.2' >/dev/null
ok "status wait returns on exit 0" "$(agent-status STATUS-WAIT --wait)" "STATUS-WAIT exit 0"
status_write STATUS-WAIT-STALE running "$status_dead_runner"
(agent-status STATUS-WAIT-STALE --wait >"$T/status-stale.out" 2>&1); status_wait_stale=$?
ok "status wait exits 1 on stale" "$status_wait_stale|$(cat "$T/status-stale.out")" "1|STATUS-WAIT-STALE stale"
status_write STATUS-WAIT-TIMEOUT running "$$"
(agent-status STATUS-WAIT-TIMEOUT --wait --minutes 0.001 >"$T/status-timeout.out" 2>&1); status_wait_timeout=$?
ok "status wait times out with 3" "$status_wait_timeout|$(cat "$T/status-timeout.out")" "3|"
status_write STATUS-STOP-STALE running 99999999
(agent-stop STATUS-STOP-STALE >"$T/status-stop.out" 2>&1); status_stop=$?
status_stop_seen="$(agent-status STATUS-STOP-STALE)"
ok "agent-stop skips stale run" "$status_stop|$status_stop_seen" "1|STATUS-STOP-STALE stale"
status_write STATUS-RESUME-STALE running "$status_dead_runner"
agent-run STATUS-RESUME-STALE --append -- true >/dev/null
ok "resume allowed on stale run" "$(field STATUS-RESUME-STALE status)" "exit 0"
# Installed launchers have bin/ and lib/ in separate prefixes; verify the local-lib fallback.
. "$HERE/test/lib-installed.sh"
installed_layout_copy "$T/installed-home"
LAYOUT_BIN=$INST_BIN; LAYOUT_LIB=$INST_LIB; INSTALLED_RUNS="$T/installed-runs"; mkdir -p "$INSTALLED_RUNS"
python3 - "$INSTALLED_RUNS" <<'PY'
import json, os, sys
for run_id in ('INSTALLED-STATUS', 'INSTALLED-STOP'):
    json.dump({'id': run_id, 'cwd': os.environ['REPO'], 'status': 'running', 'runner': 99999999, 'pid': 99999},
              open(os.path.join(sys.argv[1], run_id + '.run.json'), 'w'))
PY
installed_status=$(AGENT_RUNS_DIR="$INSTALLED_RUNS" AGENT_KIT_LIB="$LAYOUT_LIB" "$LAYOUT_BIN/agent-status" INSTALLED-STATUS)
(AGENT_RUNS_DIR="$INSTALLED_RUNS" AGENT_KIT_LIB="$LAYOUT_LIB" "$LAYOUT_BIN/agent-stop" INSTALLED-STOP >"$T/installed-stop.out" 2>&1); installed_stop=$?
installed_stop_seen="$(AGENT_RUNS_DIR="$INSTALLED_RUNS" AGENT_KIT_LIB="$LAYOUT_LIB" "$LAYOUT_BIN/agent-status" INSTALLED-STOP)"
cp "$HERE/bin/agent-run" "$LAYOUT_BIN/agent-run"
EXIT_NOTIFY_BIN="$T/exit-notify-bin"; EXIT_NOTIFY_LOG="$T/exit-notify.log"; mkdir -p "$EXIT_NOTIFY_BIN"
printf '#!/usr/bin/env bash\nprintf "%%s|%%s|%%s|%%s\\n" "$1" "$2" "$3" "$4" >>"$EXIT_NOTIFY_LOG"\n' >"$EXIT_NOTIFY_BIN/agent-notify"
chmod +x "$EXIT_NOTIFY_BIN/agent-notify"
cp "$EXIT_NOTIFY_BIN/agent-notify" "$LAYOUT_BIN/agent-notify"  # agent-run prefers the notifier beside it
(cd "$REPO" && AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$LAYOUT_LIB" PATH="$EXIT_NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" "$LAYOUT_BIN/agent-run" EXIT-NOTIFY --launcher agent-codex --model test-model -- true >/dev/null); exit_notify_status=$?
wait_for_file "$EXIT_NOTIFY_LOG" || true
ok "installed worker exit notification" "$exit_notify_status|$(cat "$EXIT_NOTIFY_LOG")|$(grep -c ' worker exit 0$' "$REPO/build/logs/EXIT-NOTIFY.pm")" "0|EXIT-NOTIFY exit 0|agent-codex/test-model|--level|ok|1"
rm -f "$EXIT_NOTIFY_LOG"
(cd "$REPO" && AGENT_RUN_WRAPPER_VERDICT=1 AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$LAYOUT_LIB" PATH="$EXIT_NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" "$LAYOUT_BIN/agent-run" WRAPPER-VERDICT -- true >/dev/null)
wrapper_notes=0
[[ -f "$REPO/build/logs/WRAPPER-VERDICT.pm" ]] && wrapper_notes=$(grep -c 'worker exit' "$REPO/build/logs/WRAPPER-VERDICT.pm" || true)
ok "agent-run wrapper verdict skips exit note" "$(field WRAPPER-VERDICT status)|$wrapper_notes|$([[ -e "$EXIT_NOTIFY_LOG" ]] && echo push || echo no-push)" "exit 0|0|no-push"
ok "installed copy finds runstatus lib" "$installed_status|$installed_stop|$installed_stop_seen" "INSTALLED-STATUS stale|1|INSTALLED-STOP stale"
agent-run ROLE-BAD --role boss -- true >/dev/null 2>&1
ok "agent-run invalid role exits 2" "$?" "2"
agent-run ROLE-BAD-AFTER --minutes 1 --role boss -- true >/dev/null 2>&1
ok "agent-run invalid role after minutes exits 2" "$?" "2"

agent-run BAD-MODEL --model >/dev/null 2>&1
ok "agent-run --model needs a value" "$?" "2"
agent-run BAD-EFFORT --effort >/dev/null 2>&1
ok "agent-run --effort needs a value" "$?" "2"
# ---- OS notifier: best effort, config/env gates, and fake notify-send argv ----
NOTIFY_BIN="$T/notify-bin"; NOTIFY_LOG="$T/notify.log"; mkdir -p "$NOTIFY_BIN" "$T/xdg"
export XDG_CONFIG_HOME="$T/xdg"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$NOTIFY_LOG"\n' >"$NOTIFY_BIN/notify-send"
chmod +x "$NOTIFY_BIN/notify-send"
for c in paplay pw-play canberra-gtk-play osascript; do printf '#!/bin/sh\nexit 0\n' >"$NOTIFY_BIN/$c"; chmod +x "$NOTIFY_BIN/$c"; done # fakes shadow real players
(cd "$REPO" && AGENT_NOTIFY=1 NOTIFY_LOG="$NOTIFY_LOG" DISPLAY=:1 PATH="$NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" agent-notify "PR ready" "body" --url https://example.test >/dev/null)
wait_for_file "$NOTIFY_LOG"
ok "notify-send argv" "$(cat "$NOTIFY_LOG")" "-a agent-kit PR ready body https://example.test"
rm -f "$NOTIFY_LOG"
(cd "$REPO" && AGENT_NOTIFY=0 DISPLAY=:1 PATH="$NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" agent-notify quiet body >/dev/null)
sleep 0.1
ok "AGENT_NOTIFY disables" "$([[ -e "$NOTIFY_LOG" ]] && echo called || echo none)" "none"
USER_CFG="$T/user-cfg"; mkdir -p "$USER_CFG/agent-kit"
printf '  off  \n' >"$USER_CFG/agent-kit/notify"
(cd "$REPO" && XDG_CONFIG_HOME="$USER_CFG" AGENT_NOTIFY=1 NOTIFY_LOG="$NOTIFY_LOG" DISPLAY=:1 PATH="$NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" agent-notify "quiet file" body >/dev/null)
sleep 0.1
ok "notify file off disables" "$([[ -e "$NOTIFY_LOG" ]] && echo called || echo none)" "none"
printf 'on\n' >"$USER_CFG/agent-kit/notify"
(cd "$REPO" && XDG_CONFIG_HOME="$USER_CFG" AGENT_NOTIFY=1 NOTIFY_LOG="$NOTIFY_LOG" DISPLAY=:1 PATH="$NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" agent-notify "active file" body >/dev/null)
wait_for_file "$NOTIFY_LOG"
ok "notify file on allows" "$([[ -e "$NOTIFY_LOG" ]] && echo called || echo none)" "called"
rm -f "$NOTIFY_LOG" "$USER_CFG/agent-kit/notify"
rm -f "$AGENT_RUNS_DIR/user-turn.json"
(cd "$REPO/sub" && AGENT_NOTIFY=0 agent-notify "one" "body" >/dev/null)
ok "agent-notify records repo toplevel" "$(python3 -c "import json; print(json.load(open('$AGENT_RUNS_DIR/user-turn.json'))[0]['cwd'])")" "$REPO"
python3 - "$AGENT_RUNS_DIR/user-turn.json" <<'PY'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump([{"title": f"item {index}"} for index in range(25)], handle)
PY
(cd "$REPO" && AGENT_NOTIFY=0 agent-notify "item 26" body >/dev/null)
ok "agent-notify caps user turns at 20" "$(python3 -c "import json; print(len(json.load(open('$AGENT_RUNS_DIR/user-turn.json'))))")" "20"
printf '[notify]\nos = false\nsound = true\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && AGENT_NOTIFY=1 DISPLAY=:1 PATH="$NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" agent-notify quiet body >/dev/null)
sleep 0.1
ok "notify.os false disables" "$([[ -e "$NOTIFY_LOG" ]] && echo called || echo none)" "none"
rm -f "$REPO/.agent-kit.toml"
(cd "$REPO" && DISPLAY=:1 PATH="/usr/bin:/bin" "$HERE/bin/agent-notify" missing body >/dev/null)
ok "missing notify-send exits 0" "$?" "0"
# A fake paplay records the selected sound argv when the desktop sound file exists;
# missing player/file is intentionally silent.
SOUND_LOG="$T/sound.log"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$SOUND_LOG"\n' >"$NOTIFY_BIN/paplay"; chmod +x "$NOTIFY_BIN/paplay"
(cd "$REPO" && AGENT_NOTIFY=1 NOTIFY_LOG="$NOTIFY_LOG" SOUND_LOG="$SOUND_LOG" DISPLAY=:1 PATH="$NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" agent-notify "Worker failed" "killed: test" --level warn >/dev/null)
sound_expected=no; [[ -f /usr/share/sounds/freedesktop/stereo/dialog-warning.oga ]] && sound_expected=yes
if [[ $sound_expected == yes ]]; then wait_for_file "$SOUND_LOG" || true; else sleep 0.2; fi
sound_seen=no; [[ -s "$SOUND_LOG" ]] && sound_seen=yes
ok "paplay chosen argv when available" "$sound_seen" "$sound_expected"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$OSASCRIPT_LOG"\n' >"$NOTIFY_BIN/osascript"; chmod +x "$NOTIFY_BIN/osascript"
printf '[notify]\nos = true\nsound = false\n' >"$REPO/.agent-kit.toml"
OSASCRIPT_LOG="$T/osascript.log"
(cd "$REPO" && AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=darwin OSASCRIPT_LOG="$OSASCRIPT_LOG" PATH="$NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" "$HERE/bin/agent-notify" $'Title\npart' $'Body\nline' >/dev/null)
wait_for_file "$OSASCRIPT_LOG"
ok "macOS osascript argv" "$(cat "$OSASCRIPT_LOG")" '-e display notification "Body line" with title "Title part"'
ok "macOS sound false" "$(grep -c 'sound name' "$OSASCRIPT_LOG" 2>/dev/null || true)" "0"
rm -f "$REPO/.agent-kit.toml"
agent-run FD-CHECK -- bash -c 'printf "%s|" "${AGENT_RUN_FD9:-unset}"; if [[ -e /proc/self/fd/9 || -e /dev/fd/9 ]]; then echo present; else echo absent; fi' >/dev/null
ok "worker does not inherit logs fd" "$(cat "$REPO/build/logs/FD-CHECK.log")" "unset|absent"
printf 'log target sentinel\n' >"$T/log-target"
ln -s "$T/log-target" "$REPO/build/logs/T-LIVE.log"
(cd "$REPO" && agent-run T-LIVE -- bash -c 'echo first line; for ((i=0; i<500; i++)); do [[ -e "$1" ]] && exit 0; sleep 0.02; done; exit 1' _ "$T/live-release" >/dev/null) &
live_parent=$!
live_seen=no
live_tries=0
while ((live_tries < 500)); do
    if [[ -f "$AGENT_RUNS_DIR/T-LIVE.run.json" ]] && \
       [[ "$(field T-LIVE status 2>/dev/null)" == running ]] && \
       grep -q '^first line$' "$REPO/build/logs/T-LIVE.log" 2>/dev/null; then
        live_seen=yes
        break
    fi
    live_tries=$((live_tries + 1))
    sleep 0.02
done
ok "live log exists with first line while worker runs" "$live_seen" "yes"
ok "pre-planted log symlink target untouched" "$(cat "$T/log-target")" "log target sentinel"
touch "$T/live-release"
wait "$live_parent"

LOG_SYM_REPO="$T/log-sym-repo"; LOG_SYM_OUT="$T/log-sym-out"
mkdir -p "$LOG_SYM_REPO/build" "$LOG_SYM_OUT"
(cd "$LOG_SYM_REPO" && git init -q)
ln -s "$LOG_SYM_OUT" "$LOG_SYM_REPO/build/logs"
(cd "$LOG_SYM_REPO" && "$HERE/bin/agent-run" LOG-SYM -- true >"$T/log-sym.stdout" 2>"$T/log-sym.stderr"); log_sym_status=$?
ok "build/logs symlink refused before outside creation" "$log_sym_status|$(find "$LOG_SYM_OUT" -mindepth 1 -print -quit)|$(grep -c 'refusing unsafe directory' "$T/log-sym.stderr")" "2||1"

agent-run T3 -- bash -c 'exit 3' >/dev/null
ok "exit 3 status" "$(field T3 status)" "exit 3"
printf 'killed sentinel\n' >"$T/killed-target"
ln -s "$T/killed-target" "$REPO/build/logs/TK.killed"
agent-run TK --minutes 0 -- bash -c 'sleep 30' >/dev/null
ok "worker killed inbox once" "$(grep -c ' worker killed: wall-clock cap 0m reached$' "$REPO/build/logs/TK.pm")" "1"
ok "cap kills" "$(field TK status | cut -c1-7)" "killed:"
ok "killed symlink not followed" "$(cat "$T/killed-target")" "killed sentinel"

# A worker can escape the launcher's process tree with setsid; the per-run token
# sweep must still reap it. Linux exposes process environments through /proc.
if [[ -d /proc/$$/environ ]] || [[ -r /proc/$$/environ ]]; then
    TOKEN_WORKER="$T/token-worker.sh"
    apply_token_probe() { python3 - "$1" <<'PY'
import os, sys
needle = b'AGENT_RUN_TOKEN=' + sys.argv[1].encode()
found = []
for name in os.listdir('/proc'):
    if not name.isdigit(): continue
    try:
        if needle in open('/proc/' + name + '/environ', 'rb').read().split(b'\0'): found.append(name)
    except OSError: pass
print(' '.join(found))
PY
    }
    printf '#!/usr/bin/env bash\nprintf "%%s" "$AGENT_RUN_TOKEN" >"$TOKEN_FILE"\nsetsid sleep 300 >/dev/null 2>&1 &\nprintf "%%s" "$!" >"$CHILD_FILE"\nif [[ "${1:-}" == cap ]]; then sleep 300; fi\nexit 0\n' >"$TOKEN_WORKER"
    chmod +x "$TOKEN_WORKER"
    sleep 300 & token_negative=$!
    TOKEN_FILE="$T/token-normal" CHILD_FILE="$T/token-normal-child" agent-run TOKEN-NORMAL -- "$TOKEN_WORKER" >/dev/null
    normal_token=""; [[ -f "$T/token-normal" ]] && normal_token=$(cat "$T/token-normal")
    if [[ $normal_token =~ ^[0-9a-f]{48}$ ]]; then normal_token_state=valid; normal_left=$(apply_token_probe "$normal_token")
    else normal_token_state=invalid; normal_left="invalid token"; fi
    ok "token sweep normal token file contains 48 hex chars" "$normal_token_state" "valid"
    ok "token sweep removes a setsid child after normal exit" "$normal_left" ""
    ok "token sweep normal run records exit 0" "$(field TOKEN-NORMAL status)" "exit 0"
    if kill -0 "$token_negative" 2>/dev/null; then token_negative_state=alive; else token_negative_state=dead; fi
    ok "token sweep leaves a process without the token alive" "$token_negative_state" "alive"
    kill "$token_negative" 2>/dev/null; wait "$token_negative" 2>/dev/null

    TOKEN_FILE="$T/token-cap" CHILD_FILE="$T/token-cap-child" agent-run TOKEN-CAP --minutes 0 -- "$TOKEN_WORKER" cap >/dev/null
    cap_token=""; [[ -f "$T/token-cap" ]] && cap_token=$(cat "$T/token-cap")
    if [[ $cap_token =~ ^[0-9a-f]{48}$ ]]; then cap_token_state=valid; cap_left=$(apply_token_probe "$cap_token")
    else cap_token_state=invalid; cap_left="invalid token"; fi
    ok "token sweep cap token file contains 48 hex chars" "$cap_token_state" "valid"
    ok "token sweep removes a setsid child on the cap path" "$cap_left" ""
else
    echo "SKIP token sweep tests: /proc process environments unavailable"
fi
cd "$REPO" || exit 1
agent-kit init >/dev/null; agent-kit init >/dev/null
ok "one AGENTS.md block" "$(grep -c '<!-- agent-kit -->' AGENTS.md)" "1"
ok "init block tells the worker to keep going after agent-ask" \
    "$(grep -cxF -- '- After `agent-ask`, keep working on other steps; do not end the run because a question is open.' AGENTS.md)" "1"
ok "one gitignore line" "$(grep -cx 'build/logs/' .gitignore)" "1"
agent-tell X hello >/dev/null
ok "inbox read once" "$(agent-ask X --inbox)|$(agent-ask X --inbox)" "hello|(no new notes)"

# ---- AK-logs-safe: PM-side safefile refuses worker-planted links ----
# Covers safefile, agent-tell, agent-answer, agent-asking, pr.md, and .out paths.
printf 'safe sentinel\n' >"$T/safe-target"
ln -s "$T/safe-target" "$REPO/build/logs/SAFE.inbox"
(agent-tell SAFE poisoned >/dev/null 2>&1); safe_tell_sym=$?
ok "agent-tell symlink refused" "$safe_tell_sym|$(cat "$T/safe-target")" "3|safe sentinel"
printf 'safe hardlink\n' >"$T/safe-hard-target"
ln "$T/safe-hard-target" "$REPO/build/logs/SAFE-HARD.inbox"
(agent-tell SAFE-HARD poisoned >/dev/null 2>&1); safe_tell_hard=$?
ok "agent-tell hardlink refused" "$safe_tell_hard|$(cat "$T/safe-hard-target")" "3|safe hardlink"
ln -s "$T/safe-target" "$REPO/build/logs/SAFE.answer"
(agent-answer SAFE poisoned >/dev/null 2>&1); safe_answer_sym=$?
ok "agent-answer symlink refused" "$safe_answer_sym|$(cat "$T/safe-target")" "3|safe sentinel"
ln "$T/safe-hard-target" "$REPO/build/logs/SAFE-HARD.answer"
(agent-answer SAFE-HARD poisoned >/dev/null 2>&1); safe_answer_hard=$?
ok "agent-answer hardlink refused" "$safe_answer_hard|$(cat "$T/safe-hard-target")" "3|safe hardlink"
ln -s "$T/safe-target" "$REPO/build/logs/SAFE.ask"
asking_out=$(agent-asking SAFE 2>/dev/null); asking_status=$?
ok "agent-asking symlink hides secret" "$asking_status|$asking_out" "3|"
asking_missing=$(agent-asking SAFE-MISSING 2>/dev/null); asking_missing_status=$?
ok "agent-asking absent returns not waiting" "$asking_missing_status|$asking_missing" "0|(not waiting)"
printf 'publish fallback\n' >"$T/publish-source"
SAFEFILE_FORCE_COPY=1 python3 "$HERE/lib/safefile.py" --root "$REPO" publish "$T/publish-source" SAFE.publish
ok "safefile publish forced copy" "$(cat "$REPO/build/logs/SAFE.publish")|$([[ -e "$T/publish-source" ]] && echo source-kept || echo source-removed)" "publish fallback|source-removed"
ln -s "$T/safe-target" "$REPO/build/logs/SAFE-MTIME.ask"
python3 "$HERE/lib/safefile.py" --root "$REPO" mtime SAFE-MTIME.ask >/dev/null 2>&1; safe_mtime_sym=$?
ok "safefile mtime refuses a symlink" "$safe_mtime_sym|$(cat "$T/safe-target")" "3|safe sentinel"
ln -s "$T/safe-target" "$REPO/build/logs/SAFE-REMOVE.ask"
python3 "$HERE/lib/safefile.py" --root "$REPO" remove SAFE-REMOVE.ask >/dev/null 2>&1; safe_remove_sym=$?
ok "safefile remove refuses a symlink and keeps the target" "$safe_remove_sym|$(cat "$T/safe-target")|$([[ -L $REPO/build/logs/SAFE-REMOVE.ask ]] && echo kept)" "3|safe sentinel|kept"
python3 "$HERE/lib/safefile.py" --root "$REPO" remove SAFE-ABSENT.ask >/dev/null 2>&1
ok "safefile remove of an absent file -> exit 1" "$?" "1"

# ---- A: a stopped worker's stale ask must not look like a live question ----
# A worker that died before seeing its answer cannot remove the ask; the newer answer proves it was answered.
printf 'old question\n' >"$REPO/build/logs/ASK-OLD.ask"
printf 'its answer\n' >"$REPO/build/logs/ASK-OLD.answer"
python3 - "$REPO/build/logs/ASK-OLD.ask" "$REPO/build/logs/ASK-OLD.answer" <<'PY'
import os, sys
os.utime(sys.argv[1], ns=(1_000_000_000, 1_000_000_000))
os.utime(sys.argv[2], ns=(1_000_000_500, 1_000_000_500))
PY
asking_old=$(agent-asking ASK-OLD 2>/dev/null); asking_old_status=$?
ok "asking ignores ask older than answer" "$asking_old_status|$asking_old" "0|(not waiting)"
printf 'old answer\n' >"$REPO/build/logs/ASK-NEW.answer"
printf 'fresh question\n' >"$REPO/build/logs/ASK-NEW.ask"
python3 - "$REPO/build/logs/ASK-NEW.answer" "$REPO/build/logs/ASK-NEW.ask" <<'PY'
import os, sys
os.utime(sys.argv[1], ns=(1_000_000_000, 1_000_000_000))
os.utime(sys.argv[2], ns=(1_000_000_500, 1_000_000_500))
PY
asking_new=$(agent-asking ASK-NEW 2>/dev/null); asking_new_status=$?
ok "asking reports fresh ask" "$asking_new_status|$asking_new" "0|fresh question"
printf 'question to retire\n' >"$REPO/build/logs/ASK-RM.ask"
status_write ASK-RM running "$$"
answer_rm=$(agent-answer ASK-RM "the reply" 2>/dev/null); answer_rm_status=$?
ok "agent-answer removes ask" "$answer_rm_status|$answer_rm|$(cat "$REPO/build/logs/ASK-RM.answer")|$([[ -e $REPO/build/logs/ASK-RM.ask ]] && echo ask-kept || echo ask-gone)" \
    "0|answered|the reply|ask-gone"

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
for _ in {1..500}; do [[ -f "$AGENT_RUNS_DIR/SB.run.json" && -f "$AGENT_RUNS_DIR/SP.run.json" ]] && break; sleep 0.01; done
PB="$(field SB pid)"; PP="$(field SP pid)"
sleep 60 & REUSED=$!
printf '{"id":"RU","pid":%s,"started":"2000-01-01T00:00:00+0000","status":"running"}\n' "$REUSED" >"$AGENT_RUNS_DIR/RU.run.json"
printf '{"id":"NEG","pid":-1,"started":"2000-01-01T00:00:00+0000","status":"running"}\n' >"$AGENT_RUNS_DIR/NEG.run.json"
echo 'junk' >"$AGENT_RUNS_DIR/JUNK.run.json"
OUT="$(STOP 2>&1)"
for _ in {1..100}; do [[ "$(alive "$PB")" == dead && "$(alive "$PP")" == dead ]] && break; sleep 0.01; done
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

# ---- agent-port-stop: kill a listener, refuse bad ports and our own ancestors ----
PORT_STOP="$HERE/bin/agent-port-stop"
port_file="$T/port-stop-port"; listener_file="$T/port-stop-pid"
rm -f "$port_file" "$listener_file"
python3 - "$port_file" "$listener_file" <<'PY' &
import socket, sys, time
sock = socket.socket()
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.bind(("127.0.0.1", 0)); sock.listen(1)
open(sys.argv[1], "w").write(str(sock.getsockname()[1]))
open(sys.argv[2], "w").write(str(__import__("os").getpid()))
time.sleep(60)
PY
LISTENER_JOB=$!
for _ in {1..200}; do [[ -s $port_file && -s $listener_file ]] && break; sleep 0.01; done
kill_port=$(cat "$port_file"); listener_pid=$(cat "$listener_file")
"$PORT_STOP" "$kill_port" >"$T/port-stop.out" 2>&1; port_stop_status=$?
for _ in {1..100}; do kill -0 "$listener_pid" 2>/dev/null || break; sleep 0.01; done
port_stop_alive=$(alive "$listener_pid")
ok "port-stop kills listener" "$port_stop_status|$port_stop_alive|$(grep -c "stopped pid $listener_pid on port $kill_port" "$T/port-stop.out")" "0|dead|1"
wait "$LISTENER_JOB" 2>/dev/null
"$PORT_STOP" abc >/dev/null 2>&1; bad_alpha=$?
"$PORT_STOP" 123456 >/dev/null 2>&1; bad_long=$?
"$PORT_STOP" '' >/dev/null 2>&1; bad_empty=$?
ok "port-stop rejects bad port" "$bad_alpha|$bad_long|$bad_empty" "2|2|2"
ancestor_file="$T/port-stop-ancestor.port"
python3 - "$ancestor_file" "$PORT_STOP" <<'PY' &
import os, socket, subprocess, sys, time
sock = socket.socket()
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.bind(("127.0.0.1", 0)); sock.listen(1)
open(sys.argv[1], "w").write(str(sock.getsockname()[1]))
result = subprocess.run([sys.argv[2], open(sys.argv[1]).read().strip()], capture_output=True, text=True)
open(sys.argv[1] + ".status", "w").write(str(result.returncode) + "\n" + result.stderr)
time.sleep(30)
PY
ANCESTOR_JOB=$!
for _ in {1..200}; do [[ -s $ancestor_file.status ]] && break; sleep 0.01; done
ancestor_status=$(head -n 1 "$ancestor_file.status")
ancestor_said=$(grep -c 'is this shell or one of its ancestors' "$ancestor_file.status")
kill -0 "$ANCESTOR_JOB" 2>/dev/null && ancestor_alive=alive || ancestor_alive=dead
kill "$ANCESTOR_JOB" 2>/dev/null; wait "$ANCESTOR_JOB" 2>/dev/null
ok "port-stop refuses own ancestor" "$ancestor_status|$ancestor_said|$ancestor_alive" "3|1|alive"

# ---- install.sh: share layout and Remote-SSH extension destination ----
INST="$T/install-home"; mkdir -p "$INST/.vscode-server/extensions/local.agent-monitor-0.1.0"
INST_KIT="$INST/.local/share/agent-kit"
EXT_VER="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$HERE/extension/package.json")"
env HOME="$INST" CODEX_HOME="$INST/.codex" AGENT_KIT_HOME="$INST/.local/share/agent-kit" AGENT_KIT_BIN_DIR="$INST/.local/bin" AGENT_KIT_UV="$HOST_UV" bash "$HERE/install.sh" --venv-from "$HERE/.venv" >/dev/null 2>&1
ok "install.sh exits 0" "$?" "0"
wrapper_count=$(grep -lF 'exec "$root/current/bin/' "$INST/.local/bin"/agent-* 2>/dev/null | wc -l | tr -d ' ')
ok "install writes wrappers" "$wrapper_count|$(ls "$INST/.local/bin"/agent-* 2>/dev/null | wc -l | tr -d ' ')" "$(ls "$HERE"/bin/agent-* | wc -l | tr -d ' ')|$(ls "$HERE"/bin/agent-* | wc -l | tr -d ' ')"
missing_uv=$(env HOME="$INST" AGENT_KIT_UV="$T/no-uv" bash "$HERE/install.sh" 2>&1); missing_status=$?
ok "install missing uv gives one line" "$missing_status|$(printf '%s\n' "$missing_uv" | wc -l | tr -d ' ')|$(printf '%s\n' "$missing_uv" | grep -c 'curl -LsSf https://astral.sh/uv/install.sh | sh')" "1|1|1"
prompts_ok=yes
for prompt in code fix test review; do cmp -s "$HERE/share/prompts/$prompt" "$INST_KIT/share/prompts/$prompt" || prompts_ok=no; done
ok "install copies share prompts" "$prompts_ok" "yes"
ok "install leaves no ~/.local/test" "$([[ -e "$INST/.local/test" ]] && echo yes || echo no)" "no"
ok "install puts fake_agent in share/test" "$([[ -f "$INST_KIT/test/fake_agent.sh" ]] && echo yes || echo no)" "yes"
ok "install puts USER.md in share" "$([[ -f "$INST_KIT/USER.md" ]] && echo yes || echo no)" "yes"
ok "install links pm-core skill" "$([[ -L "$INST/.claude/skills/pm-core" ]] && echo yes || echo no)" "yes"
ok "install links codex skills" "$([[ -L "$INST/.codex/skills/pm-core" && -L "$INST/.codex/skills/agent-orchestration" ]] && echo yes || echo no)" "yes"
ok "install puts extension in vscode-server" "$([[ -f "$INST/.vscode-server/extensions/local.agent-monitor-$EXT_VER/package.json" ]] && echo yes || echo no)" "yes"
ok "install removes old vscode-server extension" "$([[ -e "$INST/.vscode-server/extensions/local.agent-monitor-0.1.0" ]] && echo yes || echo no)" "no"
rollback_out=$(env HOME="$INST" AGENT_KIT_HOME="$INST/.local/share/agent-kit" AGENT_KIT_BIN_DIR="$INST/.local/bin" "$INST/.local/bin/agent-kit" rollback 2>&1); rollback_status=$?
ok "installed rollback without previous fails one line" "$rollback_status|$(printf '%s\n' "$rollback_out" | wc -l | tr -d ' ')|$(printf '%s\n' "$rollback_out" | grep -c '^agent-kit rollback: no previous release$')" "2|1|1"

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
(cd "$REPO" && env AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor.out" 2>&1); doctor_status=$?
ok "doctor missing CLI exits 1" "$doctor_status" "1"
ok "doctor deepseek MISSING line" "$(grep -Ec '^MISSING agent deepseek ' "$T/doctor.out")" "1"
ok "doctor failing probe is MISSING" "$(grep -Ec '^MISSING agent qwen ' "$T/doctor.out")" "1"
ok "doctor claude is info, never WARN or MISSING" "$(grep -Fxc 'info agent claude not found (required for agent-claude)' "$T/doctor.out")|$(grep -Ec '^(WARN|MISSING) agent claude ' "$T/doctor.out")" "1|0"
ok "doctor runs --version probe" "$(cat "$DOCTOR_LOG")" "--version"
ok "doctor claude sessions line" "$(grep -Ec '^(ok|WARN) claude sessions [0-9]+ in this repo' "$T/doctor.out")" "1"

DOCTOR_SHARE_HOME="$T/doctor-share-home"
installed_layout_copy "$DOCTOR_SHARE_HOME"
rm -f "$INST_KIT/share/prompts/test"
printf 'different\n' >>"$INST_KIT/share/prompts/fix"
(cd "$REPO" && env -u AGENT_KIT_BIN_DIR AGENT_KIT_SOURCE="$HERE" AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_SHARE_HOME" PATH="$DOCTOR_SHARE_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-share.out" 2>&1)
ok "doctor reports one WARN line for the drifted share area" "$(grep -Ec '^WARN installed share copies \([0-9]+ files\) differ — re-run install.sh$' "$T/doctor-share.out")|$(grep -c 'share/prompts/' "$T/doctor-share.out")" "1|0"

DOCTOR_PATH_HOME="$T/doctor-path-home"; DOCTOR_PATH_BIN="$T/doctor-path-bin"
mkdir -p "$DOCTOR_PATH_HOME/.local/bin" "$DOCTOR_PATH_BIN"
printf '#!/usr/bin/env bash\nexit 0\n' >"$DOCTOR_PATH_BIN/claude"
chmod +x "$DOCTOR_PATH_BIN/claude"
(cd "$REPO" && env AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_PATH_HOME" PATH="$DOCTOR_PATH_BIN:$DOCTOR_PATH_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-path.out" 2>&1)
ok "doctor finds PATH claude" "$(grep -Fxc "ok agent claude $DOCTOR_PATH_BIN/claude --version" "$T/doctor-path.out")|$(grep -c '^info agent claude ' "$T/doctor-path.out")" "1|0"

DOCTOR_FALL_HOME="$T/doctor-fall-home"; DOCTOR_FALL_BIN="$T/doctor-fall-bin"
mkdir -p "$DOCTOR_FALL_HOME/.local/bin" "$DOCTOR_FALL_HOME/.claude/local" "$DOCTOR_FALL_BIN"
printf '#!/usr/bin/env bash\nexit 1\n' >"$DOCTOR_FALL_BIN/claude"
printf '#!/usr/bin/env bash\nexit 0\n' >"$DOCTOR_FALL_HOME/.claude/local/claude"
chmod +x "$DOCTOR_FALL_BIN/claude" "$DOCTOR_FALL_HOME/.claude/local/claude"
(cd "$REPO" && env AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_FALL_HOME" PATH="$DOCTOR_FALL_BIN:$DOCTOR_FALL_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-fall.out" 2>&1)
ok "doctor falls through failing PATH claude" "$(grep -Fxc "ok agent claude $DOCTOR_FALL_HOME/.claude/local/claude --version" "$T/doctor-fall.out")" "1"

DOCTOR_LOCAL_HOME="$T/doctor-local-home"; mkdir -p "$DOCTOR_LOCAL_HOME/.claude/local" "$DOCTOR_LOCAL_HOME/.local/bin"
printf '#!/usr/bin/env bash\nexit 0\n' >"$DOCTOR_LOCAL_HOME/.claude/local/claude"
chmod +x "$DOCTOR_LOCAL_HOME/.claude/local/claude"
(cd "$REPO" && env AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_LOCAL_HOME" PATH="$DOCTOR_LOCAL_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-local.out" 2>&1)
ok "doctor finds local claude" "$(grep -Fxc "ok agent claude $DOCTOR_LOCAL_HOME/.claude/local/claude --version" "$T/doctor-local.out")" "1"

DOCTOR_OVERRIDE_HOME="$T/doctor-override-home"; mkdir -p "$DOCTOR_OVERRIDE_HOME/.claude/local" "$DOCTOR_OVERRIDE_HOME/.local/bin"
printf '#!/usr/bin/env bash\nexit 0\n' >"$DOCTOR_OVERRIDE_HOME/.claude/local/claude"
printf '#!/usr/bin/env bash\nexit 0\n' >"$T/claude-override"
chmod +x "$DOCTOR_OVERRIDE_HOME/.claude/local/claude" "$T/claude-override"
(cd "$REPO" && env AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN="$T/claude-override" HOME="$DOCTOR_OVERRIDE_HOME" PATH="$DOCTOR_OVERRIDE_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-override.out" 2>&1)
ok "doctor prefers CLAUDE_BIN" "$(grep -Fxc "ok agent claude $T/claude-override --version" "$T/doctor-override.out")" "1"

DOCTOR_FAIL_HOME="$T/doctor-fail-home"; mkdir -p "$DOCTOR_FAIL_HOME/.claude/local" "$DOCTOR_FAIL_HOME/.local/bin"
(cd "$REPO" && env AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_FAIL_HOME" PATH="$DOCTOR_FAIL_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-absent.out" 2>&1); doctor_absent_status=$?
printf '#!/usr/bin/env bash\nexit 1\n' >"$DOCTOR_FAIL_HOME/.claude/local/claude"
chmod +x "$DOCTOR_FAIL_HOME/.claude/local/claude"
(cd "$REPO" && env AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_FAIL_HOME" PATH="$DOCTOR_FAIL_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-fail.out" 2>&1); doctor_fail_status=$?
ok "doctor failing claude is informational and leaves other output unchanged" "$(grep -Fxc 'info agent claude not found (required for agent-claude)' "$T/doctor-fail.out")|$(diff <(grep -v '^[^ ]* agent claude ' "$T/doctor-absent.out") <(grep -v '^[^ ]* agent claude ' "$T/doctor-fail.out") >/dev/null && echo same || echo different)|$doctor_fail_status" "1|same|$doctor_absent_status"

# Source freshness uses only local scratch repositories.
DOCTOR_ORIGIN="$T/doctor-origin.git"; DOCTOR_SRC="$T/doctor source"; DOCTOR_WRITER="$T/doctor-writer"
git init -q --bare "$DOCTOR_ORIGIN"
git clone -q "$DOCTOR_ORIGIN" "$DOCTOR_WRITER" 2>/dev/null
git -C "$DOCTOR_WRITER" checkout -q -b main
printf 'initial\n' >"$DOCTOR_WRITER/file"
git -C "$DOCTOR_WRITER" add file
git -C "$DOCTOR_WRITER" -c user.name=t -c user.email=t@t commit -qm initial
git -C "$DOCTOR_WRITER" push -q -u origin main
git --git-dir="$DOCTOR_ORIGIN" symbolic-ref HEAD refs/heads/main
git clone -q "$DOCTOR_ORIGIN" "$DOCTOR_SRC"
DOCTOR_HEAD=$(git -C "$DOCTOR_SRC" rev-parse --short HEAD)
(cd "$REPO" && env AGENT_KIT_SOURCE="$DOCTOR_SRC" AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-current.out" 2>&1); doctor_current_status=$?
ok "doctor source up to date" "$(grep -Fxc "ok agent-kit source $DOCTOR_HEAD up to date with origin/main" "$T/doctor-current.out")" "1"
printf 'second\n' >>"$DOCTOR_WRITER/file"
git -C "$DOCTOR_WRITER" -c user.name=t -c user.email=t@t commit -qam second
printf 'third\n' >>"$DOCTOR_WRITER/file"
git -C "$DOCTOR_WRITER" -c user.name=t -c user.email=t@t commit -qam third
git -C "$DOCTOR_WRITER" push -q
(cd "$REPO" && env AGENT_KIT_SOURCE="$DOCTOR_SRC" CLAUDE_BIN= HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-behind.out" 2>&1)
ok "doctor branch behind" "$(grep -Fxc "WARN agent-kit source $DOCTOR_HEAD 2 commits behind origin/main — git -C \"$DOCTOR_SRC\" pull --ff-only && bash \"$DOCTOR_SRC/install.sh\"" "$T/doctor-behind.out")" "1"
git -C "$DOCTOR_SRC" checkout -q --detach origin/main~1
DOCTOR_HEAD=$(git -C "$DOCTOR_SRC" rev-parse --short HEAD)
(cd "$REPO" && env AGENT_KIT_SOURCE="$DOCTOR_SRC" AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-detached.out" 2>&1)
ok "doctor detached behind" "$(grep -Fxc "WARN agent-kit source $DOCTOR_HEAD 1 commit behind origin/main — git -C \"$DOCTOR_SRC\" checkout --detach origin/main && bash \"$DOCTOR_SRC/install.sh\"" "$T/doctor-detached.out")" "1"
rm -rf "$DOCTOR_ORIGIN"
(cd "$REPO" && env AGENT_KIT_SOURCE="$DOCTOR_SRC" CLAUDE_BIN= HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-offline.out" 2>&1); doctor_offline_status=$?
ok "doctor failed fetch is informational" "$(grep -Fxc "info agent-kit source $DOCTOR_HEAD (fetch failed; behind not checked)" "$T/doctor-offline.out")|$(grep -c '^WARN agent-kit source ' "$T/doctor-offline.out")|$doctor_offline_status" "1|0|$doctor_current_status"
mkdir "$T/doctor-nongit"
(cd "$REPO" && env AGENT_KIT_SOURCE="$T/doctor-nongit" AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-nongit.out" 2>&1)
ok "doctor non-git source" "$(grep -Fxc "info agent-kit source $T/doctor-nongit (not a git checkout)" "$T/doctor-nongit.out")" "1"
(cd "$REPO" && env AGENT_KIT_SOURCE="$T/doctor-missing" AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-missing.out" 2>&1)
ok "doctor missing source" "$(grep -Fxc "info agent-kit source $T/doctor-missing (source missing; re-run install.sh)" "$T/doctor-missing.out")" "1"
git -C "$DOCTOR_SRC" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/renamed
(cd "$REPO" && env AGENT_KIT_SOURCE="$DOCTOR_SRC" AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-dangling.out" 2>&1)
ok "doctor dangling remote HEAD" "$(grep -Fxc "info agent-kit source $DOCTOR_HEAD (cannot compare with origin/renamed; behind not checked)" "$T/doctor-dangling.out")" "1"

# ---- launchers: agents.allowed enforcement and Codex fresh/resume registry ----
printf '[agents]\nallowed = ["codex"]\n' >"$REPO/.agent-kit.toml"
rm -rf "$AGENT_RUNS_DIR"; mkdir -p "$AGENT_RUNS_DIR"

CODEX_BIN="$T/codex-bin"; mkdir -p "$CODEX_BIN"
cat >"$CODEX_BIN/codex" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CODEX_ARGV_LOG"
printf 'AGENT_KIT_PROVIDER_KEY_LEN=%s\n' "${#AGENT_KIT_PROVIDER_KEY}" >>"$CODEX_ARGV_LOG"
if [[ -n "${CODEX_TURN_LOG:-}" && -f "$CODEX_TURN_LOG" ]]; then cat "$CODEX_TURN_LOG"; fi
if [[ -n "${CODEX_THREAD_ID:-}" ]]; then printf '{"type":"thread.started","thread_id":"%s"}\n' "$CODEX_THREAD_ID"; fi
if [[ -n "${CODEX_FINAL_TEXT:-}" ]]; then # write the final message like codex -o, without a trailing newline
    prev=""; for a in "$@"; do [[ "$prev" == -o ]] && printf '%s' "$CODEX_FINAL_TEXT" >"$a"; prev=$a; done
fi
[[ "${CODEX_KILLED:-}" == 1 ]] && sleep 30 || true
EOF
chmod +x "$CODEX_BIN/codex"
CODEX_ARGV_LOG="$T/codex-argv.log"; export CODEX_ARGV_LOG

# ---- PM-approved netcheck requests: success, refusals, scrubbed env, timeout ----
mkdir -p "$REPO/test"
cat >"$REPO/test/net-live.py" <<'PY'
#!/usr/bin/env python3
import os
print("live output")
print("env=" + ",".join(sorted(os.environ)))
print("home=" + os.environ["HOME"])
raise SystemExit(7)
PY
cat >"$REPO/test/net-slow.py" <<'PY'
#!/usr/bin/env python3
import time
time.sleep(20)
PY
chmod +x "$REPO/test/net-live.py" "$REPO/test/net-slow.py"
printf '[sandbox]\nnet_checks = ["live|test/net-live.py|test/net-live.py|5", "unapproved|test/net-live.py|test/net-live.py", "slow|test/net-slow.py|test/net-slow.py|1"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit approve-check live >"$T/approve.out")
ok "approve-check prints snapshot summary" "$(grep -Ec '^approved live: 1 files, [0-9]+ bytes$' "$T/approve.out")" "1"
(cd "$REPO" && agent-run NET-LIVE -- agent-netcheck NET-LIVE live >"$T/net-live.parent" 2>&1); net_live=$?
ok "approved netcheck returns check exit code" "$net_live" "7"
ok "approved netcheck returns output" "$(grep -c '^live output$' "$REPO/build/logs/NET-LIVE.log")" "1"
ok "netcheck environment scrubbed" "$(grep '^env=' "$REPO/build/logs/NET-LIVE.log")" "env=AGENT_NETCHECK,AGENT_NETCHECK_REPO,HOME,LANG,PATH,TERM"
ok "netcheck HOME is private" "$(grep '^home=' "$REPO/build/logs/NET-LIVE.log")" "home=$AGENT_RUNS_DIR/netcheck-home"
ok "netcheck request and verdict logged" "$(grep -c 'netcheck request 1: live' "$REPO/build/logs/NET-LIVE.pm")|$(grep -c 'netcheck verdict 1: ran exit 7' "$REPO/build/logs/NET-LIVE.pm")" "1|1"
(cd "$REPO" && agent-run NET-UNKNOWN -- agent-netcheck NET-UNKNOWN missing >/dev/null 2>&1); net_unknown=$?
ok "unknown netcheck refused" "$net_unknown|$(tail -1 "$REPO/build/logs/NET-UNKNOWN.log")" "126|refused: unknown name"
(cd "$REPO" && agent-run NET-UNAPPROVED -- agent-netcheck NET-UNAPPROVED unapproved >/dev/null 2>&1); net_unapproved=$?
ok "unapproved netcheck refused" "$net_unapproved|$(tail -1 "$REPO/build/logs/NET-UNAPPROVED.log")" "126|refused: unapproved"



ok "run suite does not leak temp user turns" "$(real_user_turn_temp_leaks)" "0"



# ---- AK-ws: non-git workspace root, nested repos and worktrees ----
WS="$T/workspace"; mkdir -p "$WS/svc/a/sub" "$WS/svc/b" "$WS/svc/notes" "$WS/wt"
printf '[workspace]\nrepos = ["svc/*", "wt/*"]\nworktrees_dir = "wt"\n[agents]\nallowed = ["codex", "deepseek"]\n' >"$WS/.agent-kit.toml"
git -C "$WS/svc/a" init -q
git -C "$WS/svc/a" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m base
git -C "$WS/svc/a" branch feat
git -C "$WS/svc/a" worktree add -q "$WS/wt/a@feat" feat
git -C "$WS/svc/b" init -q
ok "workspace root from root" "$(cd "$WS" && agent-kit root)" "$WS"
ok "workspace root from nested repo" "$(cd "$WS/svc/a/sub" && agent-kit root)" "$WS"
ok "workspace root from worktree" "$(cd "$WS/wt/a@feat" && agent-kit root)" "$WS"
ok "workspace mode" "$(cd "$WS/svc/a" && agent-kit root --mode)" "workspace"
ok "workspace repos sorted" "$(cd "$WS" && agent-kit workspace repos | tr '\n' '|')" "svc/a|svc/b|wt/a@feat|"
ok "workspace config from repo" "$(cd "$WS/svc/a" && agent-kit config agents.allowed | tr '\n' '|')" "codex|deepseek|"
DOCTOR_WS_HOME="$T/doctor-ws-home"; mkdir -p "$DOCTOR_WS_HOME/.local/bin"
(cd "$WS" && AGENT_KIT_DOCTOR_FETCH=0 HOME="$DOCTOR_WS_HOME" PATH="$HERE/bin:/usr/bin:/bin" agent-kit doctor >"$T/doctor-ws.out" 2>&1); doctor_ws=$?
ok "workspace doctor reports repo count" "$(grep -c '^ok mode workspace (3 repos)$' "$T/doctor-ws.out")" "1"
rm -rf "$AGENT_RUNS_DIR"; mkdir -p "$AGENT_RUNS_DIR"
(cd "$WS/svc/b" && agent-run WS-RUN -- sh -c 'pwd' >/dev/null)
ok "workspace run cwd" "$(field WS-RUN cwd)|$(cat "$WS/build/logs/WS-RUN.log")" "$WS|$WS"
ok "workspace run avoids repo build" "$([[ -e "$WS/svc/b/build" ]] && echo yes || echo no)" "no"
(cd "$WS" && agent-run WS-NET -- bash -c 'cd svc/a && agent-netcheck WS-NET missing' >/dev/null 2>&1); ws_net=$?
ok "workspace netcheck reads root config" "$ws_net|$(tail -1 "$WS/build/logs/WS-NET.log")" "126|refused: unknown name"
cp "$AGENT_RUNS_DIR/WS-RUN.run.json" "$AGENT_RUNS_DIR/WS-ASK.run.json"
(cd "$WS" && agent-tell WS-ASK note1 >/dev/null)
ok "workspace inbox follows registered root" "$(cd "$WS/svc/a/sub" && agent-ask WS-ASK --inbox)" "note1"
(cd "$WS/svc/a" && agent-ask WS-ASK q1 >"$T/ws-ask.out") & ws_ask_pid=$!
for _ in {1..100}; do [[ -f "$WS/build/logs/WS-ASK.ask" ]] && break; sleep 0.02; done
ok "workspace asking follows registered root" "$(cd "$WS/wt/a@feat" && agent-asking WS-ASK)" "q1"
(cd "$WS" && agent-answer WS-ASK a1 >/dev/null)
wait "$ws_ask_pid"
ok "workspace answer reaches nested asker" "$(tail -1 "$T/ws-ask.out")|$([[ -e "$WS/svc/a/build" ]] && echo yes || echo no)" "a1|no"
(cd "$WS/wt/a@feat" && agent-watch WS-RUN >"$T/ws-watch.out" 2>/dev/null) & ws_watch_pid=$!
for _ in {1..100}; do [[ -s "$T/ws-watch.out" ]] && break; sleep 0.02; done
kill "$ws_watch_pid" 2>/dev/null; wait "$ws_watch_pid" 2>/dev/null
ok "workspace watch follows registered root" "$(head -1 "$T/ws-watch.out")" "$WS"
(cd "$WS/svc/a" && AGENT_NOTIFY=0 agent-notify workspace body >/dev/null)
ok "workspace notify records root" "$(python3 -c "import json; print(json.load(open('$AGENT_RUNS_DIR/user-turn.json'))[-1]['cwd'])")" "$WS"
(cd "$WS" && agent-task start X >"$T/ws-task.out" 2>"$T/ws-task.err"); ws_task=$?
ok "workspace task asks for Repo header" "$ws_task|$(cat "$T/ws-task.err")" "2|agent-task: workspace mode needs a brief Repo: header (AK-base)"
printf 'file.txt:1 — finding\n' >"$T/ws-findings.txt"
(cd "$WS" && agent-review 1 "$T/ws-findings.txt" >"$T/ws-review.out" 2>"$T/ws-review.err"); ws_review=$?
ok "workspace review waits for GitLab" "$ws_review|$(cat "$T/ws-review.err")" "2|agent-review: workspace mode needs AK-gitlab"
printf '[agents]\nallowed = ["qwen"]\n' >"$WS/svc/a/.agent-kit.toml"
ok "repo config overrides workspace" "$(cd "$WS/svc/a/sub" && agent-kit root --both | tr '\n' '|')" "$WS/svc/a|repo|"
mkdir -p "$WS/svc/a/svc/child"; git -C "$WS/svc/a/svc/child" init -q
printf '[workspace]\nrepos = ["svc/*"]\n' >"$WS/svc/a/.agent-kit.toml"
ok "workspace header wins at git root" "$(cd "$WS/svc/a" && agent-kit root --mode)|$(cd "$WS/svc/a" && agent-kit workspace repos)" "workspace|svc/child"
mkdir -p "$T/stray/child/repo"; printf '[agents]\nallowed = ["codex"]\n' >"$T/stray/.agent-kit.toml"; git -C "$T/stray/child/repo" init -q
ok "stray parent config ignored" "$(cd "$T/stray/child/repo" && agent-kit root)|$(cd "$T/stray/child/repo" && agent-kit root --mode)" "$T/stray/child/repo|repo"
BROKEN="$T/broken"; mkdir -p "$BROKEN/repo"; printf '[agents]\nallowed = ["unterminated]\n' >"$BROKEN/.agent-kit.toml"; git -C "$BROKEN/repo" init -q
ok "broken ancestor config ignored" "$(cd "$BROKEN/repo" && agent-kit root)" "$BROKEN/repo"
HOME_WS="$T/home"; mkdir -p "$HOME_WS/listed/r1" "$HOME_WS/other/r2" "$HOME_WS/notes"
printf '[workspace]\nrepos = ["listed/*"]\n' >"$HOME_WS/.agent-kit.toml"; git -C "$HOME_WS/listed/r1" init -q; git -C "$HOME_WS/other/r2" init -q
ok "listed repo claimed by workspace" "$(cd "$HOME_WS/listed/r1" && agent-kit root --both | tr '\n' '|')" "$HOME_WS|workspace|"
ok "unlisted repo stays repo mode" "$(cd "$HOME_WS/other/r2" && agent-kit root --both | tr '\n' '|')" "$HOME_WS/other/r2|repo|"
ok "non-git workspace descendant claimed" "$(cd "$HOME_WS/notes" && agent-kit root)" "$HOME_WS"
mkdir -p "$T/no-root"; (cd "$T/no-root" && agent-kit root >"$T/no-root.out" 2>"$T/no-root.err"); no_root=$?
ok "non-git root error" "$no_root|$(cat "$T/no-root.err")" "2|agent-kit: not inside a git repository or workspace"
ok "plain-dir callback keeps pwd fallback" "$(cd "$T/no-root" && agent-ask X --inbox)" "(no notes)"
mkdir -p "$T/init-workspace"; (cd "$T/init-workspace" && agent-kit init >"$T/init-plain.out" 2>"$T/init-plain.err"); init_plain=$?
ok "plain init refuses accidental workspace" "$init_plain|$(cat "$T/init-plain.err")|$([[ -e "$T/init-workspace/.agent-kit.toml" ]] && echo yes || echo no)" "2|agent-kit init: not inside a git repository or workspace (use --workspace to make this directory one)|no"
(cd "$T/init-workspace" && agent-kit init --workspace >/dev/null)
ok "explicit workspace init" "$(cat "$T/init-workspace/.agent-kit.toml")|$([[ -e "$T/init-workspace/.gitignore" ]] && echo yes || echo no)" "[workspace]|no"
mkdir -p "$T/init-link"; ln -s "$T/init-link-target" "$T/init-link/.agent-kit.toml"
(cd "$T/init-link" && agent-kit init --workspace >"$T/init-link.out" 2>"$T/init-link.err"); init_link=$?
ok "workspace init refuses dangling config link" "$init_link|$([[ -e "$T/init-link-target" ]] && echo yes || echo no)" "2|no"
repo_before=$(find "$WS/svc/b" -print | sort); repo_status_before=$(git -C "$WS/svc/b" status --porcelain)
(cd "$WS" && agent-kit init --workspace >/dev/null)
repo_after=$(find "$WS/svc/b" -print | sort); repo_status_after=$(git -C "$WS/svc/b" status --porcelain)
ok "workspace init leaves subrepo untouched" "$repo_after|$repo_status_after" "$repo_before|$repo_status_before"
MISSING_HELPER="$T/missing-helper"; mkdir -p "$MISSING_HELPER/bin" "$MISSING_HELPER/lib"; cp "$HERE/bin/agent-ask" "$MISSING_HELPER/bin/agent-ask"
(cd "$T/no-root" && AGENT_KIT_LIB="$MISSING_HELPER/lib" /bin/bash "$MISSING_HELPER/bin/agent-ask" X --inbox >"$T/missing-helper.out" 2>"$T/missing-helper.err"); missing_helper=$?
ok "callback reports missing root helper" "$missing_helper|$(cat "$T/missing-helper.err")" "2|agent-ask: cannot resolve run root"

# ---- AK-route: precise findings route to the recorded worker ----
ROUTE_TOOLS="$T/route-tools"; mkdir -p "$ROUTE_TOOLS"
cat >"$ROUTE_TOOLS/agent-codex" <<'EOF'
#!/usr/bin/env bash
printf 'codex\n' >>"$ROUTE_LOG"
printf 'pwd=%s\n' "$PWD" >>"$ROUTE_LOG"
for arg in "$@"; do printf 'arg=%s\n' "$arg" >>"$ROUTE_LOG"; done
EOF
cat >"$ROUTE_TOOLS/agent-deepseek" <<'EOF'
#!/usr/bin/env bash
printf 'deepseek\n' >>"$ROUTE_LOG"
for arg in "$@"; do printf 'arg=%s\n' "$arg" >>"$ROUTE_LOG"; done
EOF
cat >"$ROUTE_TOOLS/agent-agy" <<'EOF'
#!/usr/bin/env bash
printf 'agy\n' >>"$ROUTE_LOG"
for arg in "$@"; do printf 'arg=%s\n' "$arg" >>"$ROUTE_LOG"; done
EOF
cat >"$ROUTE_TOOLS/agent-tell" <<'EOF'
#!/usr/bin/env bash
printf 'tell\n' >>"$ROUTE_LOG"
printf 'id=%s\nmsg=%s\n' "$1" "$2" >>"$ROUTE_LOG"
EOF
chmod 755 "$ROUTE_TOOLS"/agent-*
ROUTE_ROOT="$T/route-root"; mkdir -p "$ROUTE_ROOT/build/logs"
printf 'src/app.js:7 — use the named fix\n' >"$T/route-findings.md"
route_record() { python3 - "$1" "$2" "$3" "$ROUTE_ROOT" "${4:-99999999}" "${5:-}" <<'PY'
import json, os, sys
run_id, agent, status, root, runner, model = sys.argv[1:]
rec = {'id': run_id, 'agent': agent, 'status': status, 'runner': int(runner), 'cwd': root}
if model:
    rec['model'] = model
json.dump(rec, open(os.path.join(os.environ['AGENT_RUNS_DIR'], run_id + '.run.json'), 'w'))
PY
}
export ROUTE_LOG="$T/route.log"
route_record ROUTE-CODEX codex 'exit 1'
(cd "$ROUTE_ROOT" && PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-review --route ROUTE-CODEX "$T/route-findings.md" --minutes 7 >/dev/null)
ok "route resumes codex with findings" "$(head -1 "$ROUTE_LOG")|$(grep -c 'arg=--resume' "$ROUTE_LOG")|$(grep -c 'src/app.js:7 — use the named fix' "$ROUTE_LOG")" "codex|1|1"
ok "route prompt forbids pm files" "$(grep -c 'never edit STATUS.md or token_log.md in any folder' "$ROUTE_LOG")|$(grep -c 'STATUS and token_log' "$ROUTE_LOG")" "1|0"
printf 'Review context\n- src/a.js:1 — first\n* src/b.js:2 — second\nVerify: run tests\n' >"$T/route-context.md"
route_record ROUTE-CONTEXT codex running $$
(cd "$ROUTE_ROOT" && PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-CONTEXT "$T/route-context.md" >/dev/null); route_context=$?
ok "route skips prose context" "$route_context" "0"
printf 'Context\n- src/a.js:1 — first\n- bad finding\n' >"$T/route-invalid.md"
(cd "$ROUTE_ROOT" && PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-CODEX "$T/route-invalid.md" >/dev/null 2>"$T/route-invalid.err"); route_invalid=$?
ok "route names the bad list item" "$route_invalid|$(grep -c 'line 3: - bad finding' "$T/route-invalid.err")" "3|1"
route_record ROUTE-DEEP deepcode 'exit 1'
(cd "$ROUTE_ROOT" && PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-DEEP "$T/route-findings.md" >/dev/null)
ok "route resumes deepcode via agent-deepseek" "$(grep -c '^deepseek$' "$ROUTE_LOG")" "1"
route_record ROUTE-AGY agy 'exit 1'
AGY_ROUTE_LOG="$T/route-agy.log"
(cd "$ROUTE_ROOT" && ROUTE_LOG="$AGY_ROUTE_LOG" PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-AGY "$T/route-findings.md" --minutes 7 >/dev/null); route_agy=$?
ok "route resumes agy with findings and minutes" "$route_agy|$(head -1 "$AGY_ROUTE_LOG")|$(grep -c '^arg=--resume$' "$AGY_ROUTE_LOG")|$(grep -c '^arg=last$' "$AGY_ROUTE_LOG")|$(grep -c '^arg=--minutes$' "$AGY_ROUTE_LOG")|$(grep -c '^arg=7$' "$AGY_ROUTE_LOG")|$(grep -c '^arg=--pnpm$' "$AGY_ROUTE_LOG")|$(grep -c 'src/app.js:7 — use the named fix' "$AGY_ROUTE_LOG")" "0|agy|1|1|1|1|0|1"
route_record ROUTE-AGY-CLAUDE agy 'exit 1' 99999999 claude-sonnet-5-5-medium
AGY_CLAUDE_LOG="$T/route-agy-claude.log"
(cd "$ROUTE_ROOT" && ROUTE_LOG="$AGY_CLAUDE_LOG" PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-AGY-CLAUDE "$T/route-findings.md" >/dev/null); route_agy_claude=$?
ok "route resumes agy claude with allow-claude" "$route_agy_claude|$(grep -c '^arg=--allow-claude$' "$AGY_CLAUDE_LOG")" "0|1"
route_record ROUTE-AGY-GEMINI agy 'exit 1' 99999999 gemini-4-hydrogen-high
AGY_GEMINI_LOG="$T/route-agy-gemini.log"
(cd "$ROUTE_ROOT" && ROUTE_LOG="$AGY_GEMINI_LOG" PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-AGY-GEMINI "$T/route-findings.md" >/dev/null); route_agy_gemini=$?
ok "route resumes agy gemini without allow-claude" "$route_agy_gemini|$(grep -c '^arg=--allow-claude$' "$AGY_GEMINI_LOG")" "0|0"
route_record ROUTE-AGY-LIVE agy running $$
(cd "$ROUTE_ROOT" && ROUTE_LOG="$AGY_ROUTE_LOG" PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-AGY-LIVE "$T/route-findings.md" >/dev/null)
ok "route running agy goes to inbox" "$(grep -c '^id=ROUTE-AGY-LIVE$' "$AGY_ROUTE_LOG")" "1"
route_record ROUTE-LIVE codex running $$
(cd "$ROUTE_ROOT" && PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-LIVE "$T/route-findings.md" >"$T/route-live.out")
route_live_message=$(awk '/^id=ROUTE-LIVE$/ { found=1; next } found && /^tell$/ { exit } found { print }' "$ROUTE_LOG")
ok "route running run goes to inbox" "$(cat "$T/route-live.out")|$(grep -c '^id=ROUTE-LIVE$' "$ROUTE_LOG")|$(printf '%s\n' "$route_live_message" | grep -c 'token_log.md')|$(printf '%s\n' "$route_live_message" | grep -c 'src/app.js:7 — use the named fix')" "routed to inbox of running ROUTE-LIVE|1|1|1"
route_record ROUTE-STALE codex running
(cd "$ROUTE_ROOT" && PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-STALE "$T/route-findings.md" >/dev/null)
ok "route stale run resumes" "$(grep -c '^codex$' "$ROUTE_LOG")" "2"
printf 'not a finding\n' >"$T/route-bad.md"
(cd "$ROUTE_ROOT" && PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-CODEX "$T/route-bad.md" >/dev/null 2>&1); route_bad_findings=$?
ok "route refuses findings without path:line" "$route_bad_findings" "3"
route_record ROUTE-UNKNOWN qwen 'exit 1'
(cd "$ROUTE_ROOT" && agent-route ROUTE-UNKNOWN "$T/route-findings.md" >/dev/null 2>&1); route_unknown=$?
ok "route refuses unknown agent" "$route_unknown" "4"
(cd "$ROUTE_ROOT" && agent-route 'bad/id' "$T/route-findings.md" >/dev/null 2>&1); route_id=$?
ok "route bad ID refused" "$route_id" "2"
(cd "$ROUTE_ROOT" && agent-route ROUTE-NORUN "$T/route-findings.md" >/dev/null 2>"$T/route-norun.err"); route_norun=$?
ok "route names a missing run" "$route_norun:$(cat "$T/route-norun.err")" "2:agent-route: no recorded run: ROUTE-NORUN"
printf 'src/a.js:1 — $(touch %s) "quoted"\n' "$T/route-pwned" >"$T/route-quoted.md"
route_record ROUTE-QUOTED codex 'exit 1'
(cd "$ROUTE_ROOT" && PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-QUOTED "$T/route-quoted.md" >/dev/null)
ok "route findings stay one argument" "$([[ ! -e "$T/route-pwned" ]] && grep -c '$(touch' "$ROUTE_LOG")" "1"
ok "route saves findings copy" "$(find "$ROUTE_ROOT/build/logs" -name 'ROUTE-CODEX.route.*.md' | wc -l | tr -d ' ')" "1"
installed_layout_use
route_record ROUTE-INSTALLED codex 'exit 1'
(cd "$ROUTE_ROOT" && AGENT_KIT_LIB="$INST_LIB" PATH="$ROUTE_TOOLS:$INST_BIN:$PATH" agent-review --route ROUTE-INSTALLED "$T/route-findings.md" >/dev/null)
ok "route installed copy finds lib" "$(grep -c '^codex$' "$ROUTE_LOG")" "4"

route_record ROUTE-CWD codex 'exit 1'
(cd "$T" && PATH="$ROUTE_TOOLS:$HERE/bin:$PATH" agent-route ROUTE-CWD "$T/route-findings.md" >/dev/null)
ok "route resumes from the recorded directory" "$(tail -n +1 "$ROUTE_LOG" | grep -c "^pwd=$(cd -P "$ROUTE_ROOT" && pwd)\$")" "$(grep -c '^codex$' "$ROUTE_LOG")"
SYM_ROUTE_BIN="$T/sym-route-bin"; mkdir -p "$SYM_ROUTE_BIN"; ln -s "$HERE/bin/agent-review" "$SYM_ROUTE_BIN/agent-review"
route_record ROUTE-SYM codex 'exit 1'
(cd "$ROUTE_ROOT" && PATH="$ROUTE_TOOLS:$SYM_ROUTE_BIN:$PATH" agent-review --route ROUTE-SYM "$T/route-findings.md" >/dev/null)
ok "route works through a symlinked agent-review" "$(grep -c 'Review findings for ROUTE-SYM' "$ROUTE_LOG")" "1"

# ---- AK-agy: Antigravity CLI launcher, SSH unset, allow rules, models, resume, usage ----
chmod +x "$HERE/bin/agent-agy"
AGY_BIN="$T/agy-bin"; mkdir -p "$AGY_BIN"
AGY_STATE="$T/agy-state.json"
export AGY_STATE
cat >"$AGY_BIN/agy" <<'EOF'
#!/usr/bin/env python3
import json, os, sys, time
state_path = os.environ["AGY_STATE"]
records = []
if os.path.exists(state_path):
    try:
        records = json.load(open(state_path, encoding="utf-8"))
    except Exception:
        records = []
records.append({
    "argv": sys.argv[1:],
    "ssh": {k: os.environ.get(k) for k in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "SSH_AUTH_SOCK")},
})
with open(state_path, "w", encoding="utf-8") as handle:
    json.dump(records, handle)
if len(sys.argv) >= 3 and sys.argv[1] == "-p" and sys.argv[2] == "/usage":
    if os.environ.get("AGY_USAGE_EXIT"):
        raise SystemExit(int(os.environ["AGY_USAGE_EXIT"]))
    fixture = os.environ.get("AGY_USAGE_FIXTURE")
    if fixture and os.path.exists(fixture):
        with open(fixture, "r", encoding="utf-8") as handle:
            sys.stdout.write(handle.read())
    raise SystemExit(0)
if os.environ.get("AGY_DENY_DONE") == "1" and "--conversation" not in sys.argv:
    print('{"event":"step_update","step_update":{"conversation_id":"400eacc9-bc1e-4ace-ba40-576f5dcbe252","step_index":89,"state":"ACTIVE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"bash -n bin/agent-agy"}}}}')
    print('{"event":"step_update","step_update":{"conversation_id":"400eacc9-bc1e-4ace-ba40-576f5dcbe252","step_index":89,"state":"DONE","step_type":"tool","tool_name":"run_command","duration_seconds":0.065138266,"tool_info":{"name":"run_command","parameters":{"CommandLine":"bash -n bin/agent-agy"}}}}')
    print('jetski: no output produced — a tool required the "command" permission that headless mode cannot prompt for, so it was auto-denied. Add an allow-rule under permissions.allow in settings.json (e.g. command(<target>)). Alternatively, re-run with --dangerously-skip-permissions to auto-approve all tools.')
    print('{"event":"result","result":{"conversation_id":"400eacc9-bc1e-4ace-ba40-576f5dcbe252","status":"SUCCESS","response":"","duration_seconds":542.874822545,"num_turns":2,"usage":{"input_tokens":244312,"output_tokens":57770,"thinking_tokens":47271,"cache_read_tokens":2533943,"total_tokens":302082},"denied_actions":[{"action":"command","display_name":"RunCommand"}]}}')
    raise SystemExit(0)
if os.environ.get("AGY_FIXTURE_REPLAY"):
    mode = os.environ.get("AGY_FIXTURE_MODE", "")
    with open(os.environ["AGY_FIXTURE_REPLAY"], "r", encoding="utf-8") as handle:
        lines = handle.read().splitlines()
    skip = 0
    if mode == "noask":
        skip = 2
    elif mode == "answered":
        lines = [line.replace("NO ANSWER within 15 minutes", "ANSWER: yes, prefix with cd") for line in lines]
    elif mode == "askcmd":
        sys.stdout.write("\n".join(lines[:2]) + "\n")
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "35d694ae-7e8f-4582-b0b5-53f58429eb75", "step_index": 165, "state": "ERROR", "step_type": "tool", "tool_name": "run_command", "tool_info": {"name": "run_command", "parameters": {"CommandLine": "sed -n 1p README.md"}, "error": {"type": "TOOL_ERROR", "message": 'permission check failed for unsandboxed "sed -n 1p README.md": user denied permission to run command:\nsed -n 1p README.md\nDo not attempt to circumvent this denial by rephrasing the command.'}}}}))
        print('jetski: no output produced')
        print(json.dumps({"event": "result", "result": {"conversation_id": "35d694ae-7e8f-4582-b0b5-53f58429eb75", "status": "SUCCESS", "response": "", "denied_actions": [{"action": "command", "display_name": "RunCommand"}]}}))
        raise SystemExit(0)
    elif mode == "emptystep":
        sys.stdout.write("\n".join(lines[5:7]) + "\n")
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "35d694ae-7e8f-4582-b0b5-53f58429eb75", "step_index": 164, "state": "DONE", "step_type": "tool", "tool_name": "read_file", "tool_info": {"name": "read_file"}}}))
        sys.stdout.write(lines[7] + "\n")
        raise SystemExit(0)
    if not skip:
        sys.stdout.write("\n".join(lines) + "\n")
    else:
        sys.stdout.write("\n".join(lines[skip:]) + "\n")
    raise SystemExit(0)
if os.environ.get("AGY_ASK_STALE") == "1":
    import subprocess
    with open("build/logs/AGY-STALE-ASK.ask", "w", encoding="utf-8") as handle:
        handle.write("old question")
    subprocess.run(["touch", "-t", "200001010000", "build/logs/AGY-STALE-ASK.ask"], check=True)
if os.environ.get("AGY_ASK_SYMLINK") == "1":
    os.symlink(os.environ["AGY_ASK_SYMLINK"], "build/logs/AGY-LINK-ASK.ask")
if os.environ.get("AGY_ASK_NOWAIT") == "1" and "--conversation" not in sys.argv:
    import subprocess
    subprocess.run(["agent-ask", "AGY-NOWAIT", "--no-wait", "q?"], check=True)
    print(json.dumps({"event": "result", "result": {"conversation_id": "4e14eebf-6024-4fed-b2d8-2a7cc0c4a947", "response": ""}}))
    raise SystemExit(0)
if os.environ.get("AGY_UNKNOWN_COMMAND") == "1":
    print(json.dumps({"event": "step_update", "step_update": {"state": "ERROR", "step_type": "tool", "tool_name": "run_command", "tool_info": {"error": {"message": "denied permission to run command:\nfind README.md"}}}}))
    print(json.dumps({"event": "result", "result": {"denied_actions": [{"action": "command"}]}}))
    raise SystemExit(0)
if os.environ.get("AGY_DENY_OTHER") == "1":
    print(json.dumps({"event": "step_update", "step_update": {"step_index": 1, "state": "DONE", "step_type": "tool", "tool_name": "run_command", "tool_info": {"parameters": {"CommandLine": "stale command"}}}}))
    print(json.dumps({"event": "step_update", "step_update": {"step_index": 2, "state": "ACTIVE", "step_type": "tool", "tool_name": "other_tool"}}))
    print('jetski: no output produced')
    print(json.dumps({"event": "result", "result": {"conversation_id": "4e14eebf-6024-4fed-b2d8-2a7cc0c4a947", "denied_actions": [{"action": "other"}]}}))
    raise SystemExit(0)
seq = os.environ.get("AGY_DENY_SEQ", "").split(",") if os.environ.get("AGY_DENY_SEQ") else []
command = seq[len(records)-1] if len(records) <= len(seq) else "sed -n 1p README.md"
if os.environ.get("AGY_DENIED") == "1" or os.environ.get("AGY_DENY_NORESULT") == "1" or (os.environ.get("AGY_DENY_FIRST") == "1" and "--conversation" not in sys.argv) or len(records) <= len(seq):
    if os.environ.get("AGY_DENY_FIRST") == "1":
        print(json.dumps({"event": "step_update", "step_update": {"state": "DONE", "usage": {"input_tokens": 10, "output_tokens": 2, "cache_read_tokens": 3, "thinking_tokens": 1}}}))
    print(json.dumps({"event": "step_update", "step_update": {"state": "ERROR", "step_type": "tool", "tool_name": "run_command", "tool_info": {"error": {"message": 'permission check failed for unsandboxed "' + command + '": user denied permission to run command:\n' + command}}}}))
    print('jetski: no output produced — a tool required the "command" permission that headless mode cannot prompt for, so it was auto-denied. Add an allow-rule under permissions.allow in settings.json (e.g. command(<target>)). Alternatively, re-run with --dangerously-skip-permissions to auto-approve all tools.')
    if os.environ.get("AGY_DENY_NORESULT") == "1":
        raise SystemExit(0)
    print('{"event":"result","result":{"conversation_id":"4e14eebf-6024-4fed-b2d8-2a7cc0c4a947","status":"SUCCESS","response":"","duration_seconds":3.465297764,"num_turns":1,"usage":{"input_tokens":7470,"output_tokens":45,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":7515},"denied_actions":[{"action":"command","display_name":"RunCommand"}]}}')
    if os.environ.get("AGY_HOLD") == "1":
        # Stay alive past the wall-clock cap after the denial was logged, so agent-run kills the run.
        sys.stdout.flush()
        time.sleep(30)
    raise SystemExit(0)
if os.environ.get("AGY_NO_RESULT") == "1":
    print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "x", "step_index": 1, "state": "ACTIVE", "step_type": "agent_response"}}))
    raise SystemExit(int(os.environ.get("AGY_EXIT", "0")))
cid = os.environ.get("AGY_CONV_ID", "11111111-2222-3333-4444-555555555555")
resp = os.environ.get("AGY_RESP", "Final agy answer")
print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "x", "step_index": 2, "state": "ACTIVE", "step_type": "agent_response", "usage": {"input_tokens": 999, "output_tokens": 999, "thinking_tokens": 999, "cache_read_tokens": 999}}}))
print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "x", "step_index": 1, "state": "DONE", "step_type": "agent_response", "usage": {"input_tokens": 100, "output_tokens": 30, "thinking_tokens": 10, "cache_read_tokens": 80}}}))
print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "x", "step_index": 3, "state": "DONE", "step_type": "agent_response", "usage": {"input_tokens": 250, "output_tokens": 70, "thinking_tokens": 25, "cache_read_tokens": 200}}}))
print(json.dumps({"event": "result", "result": {"conversation_id": cid, "status": "SUCCESS", "response": resp}}))
EOF
chmod +x "$AGY_BIN/agy"

AGY_FIXTURE="$T/agy-usage.txt"
printf "Gemini Models\tWeekly Limit Remaining\t99%%\t2026-11-13T05:56:41Z\nGemini Models\tFive Hour Limit Remaining\t96%%\t2026-11-06T10:56:41Z\nClaude and GPT models\tWeekly Limit Remaining\t100%%\t2026-11-13T06:52:21Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%%\t2026-11-06T11:52:21Z\nGemini 4 Argon\tGemini 4 Argon Weekly Limit\t87%%\t2026-11-13T06:00:15Z\n" >"$AGY_FIXTURE"
export AGY_USAGE_FIXTURE="$AGY_FIXTURE"

printf '[agents]\nallowed = ["codex"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-NOALLOW "prompt" >"$T/agy-noallow.out" 2>"$T/agy-noallow.err"); agy_noallow=$?
ok "agy launcher needs agents.allowed" "$agy_noallow|$(grep -c 'agent-agy: not in agents.allowed' "$T/agy-noallow.err")|$([[ -e "$AGY_STATE" ]] && echo ran || echo norun)" "3|1|norun"


printf '[agents]\nallowed = ["codex", "agy"]\n' >"$REPO/.agent-kit.toml"


rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota extra >/dev/null 2>&1); agy_quota_bad1=$?
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota --allow-claude >/dev/null 2>&1); agy_quota_bad2=$?
ok "agy quota rejects extra args" "$agy_quota_bad1|$agy_quota_bad2|$([[ -e "$AGY_STATE" ]] && echo ran || echo norun)" "2|2|norun"



exit $FAIL
