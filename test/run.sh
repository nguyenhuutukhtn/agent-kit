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
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/xdg"
export XDG_CONFIG_HOME="$T/xdg"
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
INSTALLED_BIN="$T/installed-bin"; INSTALLED_LIB="$T/installed-lib"; INSTALLED_RUNS="$T/installed-runs"
mkdir -p "$INSTALLED_BIN" "$INSTALLED_LIB" "$INSTALLED_RUNS"
cp "$HERE/bin/agent-status" "$HERE/bin/agent-stop" "$INSTALLED_BIN/"
cp "$HERE"/lib/* "$INSTALLED_LIB/"
# install.sh lays agentkit/ beside lib/ (share dir); installed libs here all sit directly under $T.
mkdir -p "$T/agentkit" && (cd "$HERE" && find agentkit -name '*.py' -not -path 'agentkit/tests/*' -exec cp --parents {} "$T/" \;)
python3 - "$INSTALLED_RUNS" <<'PY'
import json, os, sys
for run_id in ('INSTALLED-STATUS', 'INSTALLED-STOP'):
    json.dump({'id': run_id, 'cwd': os.environ['REPO'], 'status': 'running', 'runner': 99999999, 'pid': 99999},
              open(os.path.join(sys.argv[1], run_id + '.run.json'), 'w'))
PY
installed_status=$(AGENT_RUNS_DIR="$INSTALLED_RUNS" AGENT_KIT_LIB="$INSTALLED_LIB" "$INSTALLED_BIN/agent-status" INSTALLED-STATUS)
(AGENT_RUNS_DIR="$INSTALLED_RUNS" AGENT_KIT_LIB="$INSTALLED_LIB" "$INSTALLED_BIN/agent-stop" INSTALLED-STOP >"$T/installed-stop.out" 2>&1); installed_stop=$?
installed_stop_seen="$(AGENT_RUNS_DIR="$INSTALLED_RUNS" AGENT_KIT_LIB="$INSTALLED_LIB" "$INSTALLED_BIN/agent-status" INSTALLED-STOP)"
cp "$HERE/bin/agent-run" "$INSTALLED_BIN/agent-run"
EXIT_NOTIFY_BIN="$T/exit-notify-bin"; EXIT_NOTIFY_LOG="$T/exit-notify.log"; mkdir -p "$EXIT_NOTIFY_BIN"
printf '#!/usr/bin/env bash\nprintf "%%s|%%s|%%s|%%s\\n" "$1" "$2" "$3" "$4" >>"$EXIT_NOTIFY_LOG"\n' >"$EXIT_NOTIFY_BIN/agent-notify"
chmod +x "$EXIT_NOTIFY_BIN/agent-notify"
(cd "$REPO" && AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$EXIT_NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" "$INSTALLED_BIN/agent-run" EXIT-NOTIFY --launcher agent-codex --model test-model -- true >/dev/null); exit_notify_status=$?
wait_for_file "$EXIT_NOTIFY_LOG" || true
ok "installed worker exit notification" "$exit_notify_status|$(cat "$EXIT_NOTIFY_LOG")|$(grep -c ' worker exit 0$' "$REPO/build/logs/EXIT-NOTIFY.pm")" "0|EXIT-NOTIFY exit 0|agent-codex/test-model|--level|ok|1"
rm -f "$EXIT_NOTIFY_LOG"
(cd "$REPO" && AGENT_RUN_WRAPPER_VERDICT=1 AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$EXIT_NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" "$INSTALLED_BIN/agent-run" WRAPPER-VERDICT -- true >/dev/null)
wrapper_notes=0
[[ -f "$REPO/build/logs/WRAPPER-VERDICT.pm" ]] && wrapper_notes=$(grep -c 'worker exit' "$REPO/build/logs/WRAPPER-VERDICT.pm" || true)
ok "agent-run wrapper verdict skips exit note" "$(field WRAPPER-VERDICT status)|$wrapper_notes|$([[ -e "$EXIT_NOTIFY_LOG" ]] && echo push || echo no-push)" "exit 0|0|no-push"
ok "installed copy finds runstatus lib" "$installed_status|$installed_stop|$installed_stop_seen" "INSTALLED-STATUS stale|1|INSTALLED-STOP stale"
agent-run ROLE-QC --role qc -- true >/dev/null
ok "agent-run role qc registry" "$(field ROLE-QC role)" "qc"
agent-run ROLE-REVIEW --role review -- true >/dev/null
ok "agent-run role review registry" "$(field ROLE-REVIEW role)" "review"
agent-run ROLE-QC-AFTER --minutes 1 --role qc -- true >/dev/null
ok "agent-run role after minutes" "$(field ROLE-QC-AFTER role)" "qc"
agent-run ROLE-BAD --role boss -- true >/dev/null 2>&1
ok "agent-run invalid role exits 2" "$?" "2"
agent-run ROLE-BAD-AFTER --minutes 1 --role boss -- true >/dev/null 2>&1
ok "agent-run invalid role after minutes exits 2" "$?" "2"
/bin/bash "$HERE/bin/agent-qwen" QWEN-MISSING --role >/dev/null 2>&1
ok "agent-qwen role needs a value" "$?" "2"
# ---- registry archive: only old ended runs move ----
mkdir -p "$AGENT_RUNS_DIR"
printf '%s\n' '{"status":"exit 0","ended":"2000-01-01T00:00:00+0000"}' > "$AGENT_RUNS_DIR/ARCH-OLD.run.json"
printf '%s\n' '{"status":"running","ended":"2000-01-01T00:00:00+0000"}' > "$AGENT_RUNS_DIR/ARCH-LIVE.run.json"
printf '%s\n' '{"status":"exit 0","ended":"2999-01-01T00:00:00+0000"}' > "$AGENT_RUNS_DIR/ARCH-RECENT.run.json"
touch -t 200001010000 "$AGENT_RUNS_DIR/ARCH-OLD.run.json" "$AGENT_RUNS_DIR/ARCH-LIVE.run.json" "$AGENT_RUNS_DIR/ARCH-RECENT.run.json"
"$HERE/bin/agent-run" ARCH-CHECK -- true > /dev/null; archive_status=$?
ok "registry archive old ended, running and recent" "$([[ $archive_status == 0 && -f "$AGENT_RUNS_DIR/ARCH-CHECK.run.json" && -f "$AGENT_RUNS_DIR/archive/ARCH-OLD.run.json" && ! -e "$AGENT_RUNS_DIR/ARCH-OLD.run.json" && -f "$AGENT_RUNS_DIR/ARCH-LIVE.run.json" && -f "$AGENT_RUNS_DIR/ARCH-RECENT.run.json" ]] && echo yes || echo no)" "yes"
printf '%s\n' '{invalid' > "$AGENT_RUNS_DIR/ARCH-INVALID.run.json"
printf '%s\n' '{"status":"exit 0","ended":"2000-01-01T00:00:00+0000"}' > "$AGENT_RUNS_DIR/ARCH-BLOCKED.run.json"
touch -t 200001010000 "$AGENT_RUNS_DIR/ARCH-INVALID.run.json" "$AGENT_RUNS_DIR/ARCH-BLOCKED.run.json"
chmod a-w "$AGENT_RUNS_DIR/archive"
"$HERE/bin/agent-run" ARCH-ERROR -- true > /dev/null; archive_error_status=$?
chmod u+w "$AGENT_RUNS_DIR/archive"
ok "registry archive failures do not block launch" "$([[ $archive_error_status == 0 && -f "$AGENT_RUNS_DIR/ARCH-ERROR.run.json" ]] && echo yes || echo no)" "yes"
printf '%s\n' '{"status":"exit 1","ended":"2000-01-01T00:00:00+0000"}' > "$AGENT_RUNS_DIR/ARCH-OLD.run.json"
touch -t 200001010000 "$AGENT_RUNS_DIR/ARCH-OLD.run.json"
"$HERE/bin/agent-run" ARCH-COLLISION -- true > /dev/null; archive_collision_status=$?
ok "registry archive preserves previous records" "$([[ $archive_collision_status == 0 && -f "$AGENT_RUNS_DIR/archive/ARCH-OLD.run.json" && -f "$AGENT_RUNS_DIR/archive/ARCH-OLD-20000101T000000+0000.run.json" && ! -e "$AGENT_RUNS_DIR/ARCH-OLD.run.json" ]] && echo yes || echo no)" "yes"

# ---- registry activity: --model/--effort recorded only when passed, --minutes as capMinutes ----
agent-run MODEL-EFFORT --minutes 7 --model review-model --effort high -- true >/dev/null
ok "agent-run registry model" "$(field MODEL-EFFORT model)" "review-model"
ok "agent-run registry effort" "$(field MODEL-EFFORT effort)" "high"
ok "agent-run registry capMinutes" "$(field MODEL-EFFORT capMinutes)" "7"
agent-run PLAIN -- true >/dev/null
ok "agent-run registry omits empty model/effort" "$(python3 - "$AGENT_RUNS_DIR/PLAIN.run.json" <<'PY'
import json, sys
run = json.load(open(sys.argv[1]))
print('|'.join(str(run.get(k, '<absent>')) for k in ('model', 'effort')) + '|' + str(run.get('capMinutes')))
PY
)" "<absent>|<absent>|20"
ok "agent-run registry unchanged without extras" "$(python3 - "$AGENT_RUNS_DIR/PLAIN.run.json" <<'PYKEYS'
import json, sys
with open(sys.argv[1]) as handle:
    record = json.load(handle, object_pairs_hook=list)
print('|'.join(key for key, value in record))
PYKEYS
)" "id|agent|pid|runner|cwd|started|log|status|ended|capMinutes"
AGENT_RUN_RECORD_EXTRA= agent-run EMPTY-EXTRA -- true >/dev/null
ok "agent-run accepts empty extras" "$?" "0"
ok "agent-run registry JSON valid with activity keys" "$(python3 -c 'import json,sys; json.load(open(sys.argv[1])); print("ok")' "$AGENT_RUNS_DIR/MODEL-EFFORT.run.json")" "ok"
agent-run EFFORT-ONLY --effort low -- true >/dev/null
ok "agent-run effort without model keeps model absent" "$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print(r.get("effort"), "model" in r)' "$AGENT_RUNS_DIR/EFFORT-ONLY.run.json")" "low False"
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

agent-run T9 -- bash -c 'true' >/dev/null
ok "brief registry" "$(field T9 brief)" "$REPO/build/logs/T9.brief.md"
ok "brief copy" "$(test -f "$REPO/build/logs/T9.brief.md" && echo yes)" "yes"
agent-run T9-R -- bash -c 'true' >/dev/null
ok "review brief registry" "$(field T9-R brief)" "$REPO/build/logs/T9-R.brief.md"
agent-run NO-BRIEF -- bash -c 'true' >/dev/null
ok "no brief key" "$(python3 -c "import json;print('brief' in json.load(open('$AGENT_RUNS_DIR/NO-BRIEF.run.json')))" )" "False"
agent-run T3 -- bash -c 'exit 3' >/dev/null
ok "exit 3 status" "$(field T3 status)" "exit 3"
CONTROL_BRIEF="$T/brief$(printf '\n')with$(printf '\t')tab$(printf '\001').md"
printf 'control brief\n' >"$CONTROL_BRIEF"
CONTROL_AGENT=$'agent\nwith\ttab\001'
AGENT_RUN_AGENT="$CONTROL_AGENT" agent-run CONTROL-JSON --brief "$CONTROL_BRIEF" --role qc -- true >/dev/null
ok "control characters keep registry JSON valid" "$(python3 - "$AGENT_RUNS_DIR/CONTROL-JSON.run.json" <<'PY'
import json, sys
record = json.load(open(sys.argv[1]))
print(record['agent'] == 'agent\nwith\ttab\x01' and record['role'] == 'qc')
PY
)" "True"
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
EXT_VER="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$HERE/extension/package.json")"
env HOME="$INST" CODEX_HOME="$INST/.codex" bash "$HERE/install.sh" >/dev/null 2>&1
ok "install.sh exits 0" "$?" "0"
prompts_ok=yes
for prompt in code fix test review; do cmp -s "$HERE/share/prompts/$prompt" "$INST/.local/share/agent-kit/share/prompts/$prompt" || prompts_ok=no; done
ok "install copies share prompts" "$prompts_ok" "yes"
ok "install leaves no ~/.local/test" "$([[ -e "$INST/.local/test" ]] && echo yes || echo no)" "no"
ok "install puts fake_agent in share/test" "$([[ -f "$INST/.local/share/agent-kit/test/fake_agent.sh" ]] && echo yes || echo no)" "yes"
ok "install puts USER.md in share" "$([[ -f "$INST/.local/share/agent-kit/USER.md" ]] && echo yes || echo no)" "yes"
ok "install links pm-core skill" "$([[ -L "$INST/.claude/skills/pm-core" ]] && echo yes || echo no)" "yes"
ok "install links codex skills" "$([[ -L "$INST/.codex/skills/pm-core" && -L "$INST/.codex/skills/agent-orchestration" ]] && echo yes || echo no)" "yes"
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
(cd "$REPO" && env AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_HOME" PATH="$DOCTOR_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor.out" 2>&1); doctor_status=$?
ok "doctor missing CLI exits 1" "$doctor_status" "1"
ok "doctor deepseek MISSING line" "$(grep -Ec '^MISSING agent deepseek ' "$T/doctor.out")" "1"
ok "doctor failing probe is MISSING" "$(grep -Ec '^MISSING agent qwen ' "$T/doctor.out")" "1"
ok "doctor claude is info, never WARN or MISSING" "$(grep -Fxc 'info agent claude not found (required for agent-claude)' "$T/doctor.out")|$(grep -Ec '^(WARN|MISSING) agent claude ' "$T/doctor.out")" "1|0"
ok "doctor runs --version probe" "$(cat "$DOCTOR_LOG")" "--version"
ok "doctor claude sessions line" "$(grep -Ec '^(ok|WARN) claude sessions [0-9]+ in this repo' "$T/doctor.out")" "1"

DOCTOR_SHARE_HOME="$T/doctor-share-home"; mkdir -p "$DOCTOR_SHARE_HOME/.local/share/agent-kit/share/prompts"
cp "$HERE/share/models.toml" "$DOCTOR_SHARE_HOME/.local/share/agent-kit/share/models.toml"
cp "$HERE"/share/prompts/* "$DOCTOR_SHARE_HOME/.local/share/agent-kit/share/prompts/"
rm -f "$DOCTOR_SHARE_HOME/.local/share/agent-kit/share/prompts/test"
printf 'different\n' >>"$DOCTOR_SHARE_HOME/.local/share/agent-kit/share/prompts/fix"
(cd "$REPO" && env AGENT_KIT_SOURCE="$HERE" AGENT_KIT_DOCTOR_FETCH=0 CLAUDE_BIN= HOME="$DOCTOR_SHARE_HOME" PATH="$DOCTOR_SHARE_HOME/.local/bin:$DOCTOR_BIN:/usr/bin:/bin" "$HERE/bin/agent-kit" doctor >"$T/doctor-share.out" 2>&1)
ok "doctor reports missing and different share files" "$(grep -Ec '^WARN installed share copy share/prompts/test missing' "$T/doctor-share.out")|$(grep -Ec '^WARN installed share copy share/prompts/fix differs' "$T/doctor-share.out")" "1|1"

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
(cd "$REPO" && /bin/bash "$HERE/bin/agent-deepseek" DISALLOWED "prompt" >"$T/disallowed.out" 2>&1); disallowed_status=$?
ok "agents.allowed rejects deepseek" "$disallowed_status" "3"
ok "agents.allowed rejection creates no registry" "$([[ -e "$AGENT_RUNS_DIR/DISALLOWED.run.json" ]] && echo yes || echo no)" "no"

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
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" FRESH --model test-model --effort medium --sandbox read-only "fresh prompt" >/dev/null)
ok "fresh Codex launcher exits 0 under /bin/bash" "$?" "0"
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" ROLE-RESEARCH --role research --model test-model "role prompt" >/dev/null)
ok "agent-codex role reaches registry" "$(field ROLE-RESEARCH role)" "research"
ok "fresh Codex registry written" "$([[ -f "$AGENT_RUNS_DIR/FRESH.run.json" ]] && echo yes || echo no)" "yes"
ok "codex registry model and effort" "$(field FRESH model)|$(field FRESH effort)" "test-model|medium"
ok "codex registry launcher" "$(field FRESH launcher)" "agent-codex"
ok "codex registry capMinutes from --minutes default" "$(field FRESH capMinutes)" "20"
INSTALLED_LABEL_BIN="$T/installed-label-bin"; INSTALLED_LABEL_LIB="$T/installed-label-lib"; mkdir -p "$INSTALLED_LABEL_BIN" "$INSTALLED_LABEL_LIB"
cp "$HERE/bin/agent-codex" "$HERE/bin/agent-run" "$HERE/bin/agent-kit" "$INSTALLED_LABEL_BIN/"; cp "$HERE"/lib/* "$INSTALLED_LABEL_LIB/"
(cd "$REPO" && AGENT_KIT_LIB="$INSTALLED_LABEL_LIB" PATH="$CODEX_BIN:$INSTALLED_LABEL_BIN:$HERE/bin:$PATH" "$INSTALLED_LABEL_BIN/agent-codex" CX-INSTALLED-LABEL --model test-model "installed label prompt" >/dev/null)
ok "codex launcher installed copy" "$(field CX-INSTALLED-LABEL launcher)|$([[ ! -e "$T/lib" ]] && echo nolib)" "agent-codex|nolib"
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" AK-remote-fix --resume session-123 --model test-model --effort high --sandbox read-only "resume prompt" >/dev/null)
ok "resume Codex launcher exits 0 under /bin/bash" "$?" "0"
ok "resume keeps task ID registry" "$([[ -f "$AGENT_RUNS_DIR/AK-remote-fix.run.json" && ! -e "$AGENT_RUNS_DIR/session-123.run.json" ]] && echo yes || echo no)" "yes"
resume_argv="$(grep ' resume session-123 ' "$CODEX_ARGV_LOG")"
ok "resume argv has -s before resume session id" "$([[ "$resume_argv" == *" -s read-only "*" resume session-123 "* ]] && echo yes || echo no)" "yes"
(cd "$REPO" && env CODEX_KILLED=1 PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" CX-KILLED --minutes 0 "killed prompt" >/dev/null); codex_killed_status=$?
ok "codex killed status" "$codex_killed_status" "124"
ok "codex killed marker" "$(grep -c '^KILLED: wall-clock cap 0m reached$' "$REPO/build/logs/CX-KILLED.out")" "1"
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" CX-KILLED "normal prompt" >/dev/null)
ok "codex stale marker ignored" "$(grep -c '^KILLED: ' "$REPO/build/logs/CX-KILLED.out")" "0"
GRADLE_TEST_HOME="$T/gradle-home"
mkdir -p "$GRADLE_TEST_HOME/.gradle/wrapper/dists/gradle-9.0-bin/hash" "$REPO/gradle/wrapper"
printf 'cached distribution\n' >"$GRADLE_TEST_HOME/.gradle/wrapper/dists/gradle-9.0-bin/hash/dist.txt"
printf 'distributionUrl=https\://services.gradle.org/distributions/gradle-9.0-bin.zip\n' >"$REPO/gradle/wrapper/gradle-wrapper.properties"
(cd "$REPO" && HOME="$GRADLE_TEST_HOME" PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" GRADLE --model test-model --gradle "gradle prompt" >/dev/null)
gradle_argv="$(grep 'gradle prompt' "$CODEX_ARGV_LOG")"
ok "gradle argv has no home writable root" "$([[ "$gradle_argv" != *sandbox_workspace_write.writable_roots* ]] && echo yes || echo no)" "yes"
ok "gradle argv sets local user home" "$([[ "$gradle_argv" == *"shell_environment_policy.set.GRADLE_USER_HOME=\"$REPO/build/gradle-home\""* ]] && echo yes || echo no)" "yes"
ok "gradle argv sets read-only dependency cache" "$([[ "$gradle_argv" == *"shell_environment_policy.set.GRADLE_RO_DEP_CACHE=\"$GRADLE_TEST_HOME/.gradle/caches\""* ]] && echo yes || echo no)" "yes"
ok "gradle seeds wrapper distribution" "$([[ -f "$REPO/build/gradle-home/wrapper/dists/gradle-9.0-bin/hash/dist.txt" ]] && echo yes || echo no)" "yes"
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" GRADLE-RO --sandbox read-only --gradle prompt >/dev/null 2>&1)
ok "gradle with read-only refused" "$?" "2"
rm -rf "$REPO/build/gradle-home"
mkdir -p "$T/gradle-home-target"
ln -s "$T/gradle-home-target" "$REPO/build/gradle-home"
(cd "$REPO" && HOME="$GRADLE_TEST_HOME" PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" GRADLE-SYM --gradle prompt >"$T/gradle-sym.out" 2>"$T/gradle-sym.err"); gradle_sym=$?
ok "build/gradle-home symlink refused" "$gradle_sym|$(find "$T/gradle-home-target" -mindepth 1 -print -quit)|$(grep -c 'refusing build/gradle-home' "$T/gradle-sym.err")" "2||1"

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
printf '[sandbox]\nnet_checks = ["bad|test/net-live.py|test/net-live.py|0"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit config sandbox.net_checks >"$T/bad-net.out" 2>"$T/bad-net.err"); bad_net=$?
ok "bad netcheck config exits 2 naming entry" "$bad_net|$(grep -c 'bad sandbox.net_checks entry.*bad|' "$T/bad-net.err")" "2|1"
printf '[sandbox]\nnet_checks = ["empty|test/net-live.py||5"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit config sandbox.net_checks >"$T/empty-pin.out" 2>"$T/empty-pin.err"); empty_pin=$?
ok "empty pin set config error" "$empty_pin|$(grep -c 'at least one pinned path is required' "$T/empty-pin.err")" "2|1"
printf '[sandbox]\nnet_checks = ["live|test/net-live.py|test/net-live.py|5", "unapproved|test/net-live.py|test/net-live.py", "slow|test/net-slow.py|test/net-slow.py|1"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit approve-check live >"$T/approve.out")
ok "approve-check prints snapshot summary" "$(grep -Ec '^approved live: 1 files, [0-9]+ bytes$' "$T/approve.out")" "1"
mkdir -p "$REPO/repo-bin"
(cd "$REPO" && env PATH="$REPO/repo-bin:$PATH" agent-run NET-PATH -- agent-netcheck NET-PATH live >/dev/null 2>&1); net_path=$?
ok "repository directory in PATH refused" "$net_path|$(tail -1 "$REPO/build/logs/NET-PATH.log")" "126|refused: PATH contains a repository directory"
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
printf '[sandbox]\nnet_checks = ["live|test/net-live.py|test/net-live.py|4"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-run NET-ENTRY -- agent-netcheck NET-ENTRY live >/dev/null 2>&1); net_entry=$?
ok "entry changed since approval refused" "$net_entry|$(tail -1 "$REPO/build/logs/NET-ENTRY.log")" "126|refused: entry changed since approval"
printf '[sandbox]\nnet_checks = ["live|test/net-live.py|test/net-live.py|5", "unapproved|test/net-live.py|test/net-live.py", "slow|test/net-slow.py|test/net-slow.py|1"]\n' >"$REPO/.agent-kit.toml"
printf '\n# edited\n' >>"$REPO/test/net-live.py"
(cd "$REPO" && agent-run NET-CHANGED -- agent-netcheck NET-CHANGED live >/dev/null 2>&1); net_changed=$?
ok "changed since approval refused" "$net_changed|$(tail -1 "$REPO/build/logs/NET-CHANGED.log")" "126|refused: test/net-live.py changed since approval"
(cd "$REPO" && agent-kit approve-check live >/dev/null && agent-run NET-REAPPROVED -- agent-netcheck NET-REAPPROVED live >/dev/null 2>&1); net_reapproved=$?
ok "re-approved changed check runs" "$net_reapproved" "7"
(cd "$REPO" && agent-kit approve-check slow >/dev/null && agent-run NET-TIMEOUT -- agent-netcheck NET-TIMEOUT slow >/dev/null 2>&1); net_timeout=$?
ok "netcheck timeout returns 124" "$net_timeout|$(tail -1 "$REPO/build/logs/NET-TIMEOUT.log")" "124|timeout after 1 s"

# Directory manifests include dependency-style trees and reject any edited member.
mkdir -p "$REPO/test/node_modules/pkg"
printf 'approved dependency\n' >"$REPO/test/node_modules/pkg/value.txt"
printf '[sandbox]\nnet_checks = ["deps|test/net-live.py|test/net-live.py test/node_modules|5"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit approve-check deps >/dev/null)
printf 'poisoned dependency\n' >"$REPO/test/node_modules/pkg/value.txt"
(cd "$REPO" && agent-run NET-DEPS -- agent-netcheck NET-DEPS deps >/dev/null 2>&1); net_deps=$?
ok "edited pinned node_modules directory refused" "$net_deps|$(tail -1 "$REPO/build/logs/NET-DEPS.log")" "126|refused: test/node_modules changed since approval"

# Edit after manifest verification, while the check sleeps; snapshot content must still run.
mkdir -p "$REPO/test/snapshot"
cat >"$REPO/test/snapshot/check.py" <<'PY'
#!/usr/bin/env python3
import os, time
marker = os.path.join(os.environ["AGENT_NETCHECK_REPO"], "build", "logs", "snapshot-started")
open(marker, "w", encoding="utf-8").close()
time.sleep(0.4)
print(open("test/snapshot/data.txt", encoding="utf-8").read().strip())
PY
chmod +x "$REPO/test/snapshot/check.py"
printf 'approved snapshot\n' >"$REPO/test/snapshot/data.txt"
printf '[sandbox]\nnet_checks = ["snapshot|test/snapshot/check.py|test/snapshot|5"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit approve-check snapshot >/dev/null)
(cd "$REPO" && agent-run NET-SNAPSHOT -- bash -c 'agent-netcheck NET-SNAPSHOT snapshot & request=$!; while [[ ! -f build/logs/snapshot-started ]]; do sleep 0.02; done; printf "worker edit\n" >test/snapshot/data.txt; wait "$request"' >/dev/null 2>&1); net_snapshot=$?
ok "check executes only from approval snapshot" "$net_snapshot|$(tail -1 "$REPO/build/logs/NET-SNAPSHOT.log")" "0|approved snapshot"

# Approval rejects a symlink in a pinned directory when it escapes the repository.
mkdir -p "$REPO/test/pindir"; printf 'outside\n' >"$T/outside-pin"
ln -s "$T/outside-pin" "$REPO/test/pindir/escape"
printf '[sandbox]\nnet_checks = ["escape|test/net-live.py|test/pindir|5"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit approve-check escape >"$T/escape.out" 2>"$T/escape.err"); escape_status=$?
ok "outside symlink in pinned dir refused" "$escape_status|$(grep -c 'pinned path refused: test/pindir/escape: symlink' "$T/escape.err")" "2|1"

# Approval reads each pinned entry from one no-follow, nonblocking regular-file descriptor.
mkdir -p "$REPO/test/hardpin" "$REPO/test/fifopin"
printf 'external hardlink source\n' >"$T/hard-source"
ln "$T/hard-source" "$REPO/test/hardpin/value.txt"
printf '[sandbox]\nnet_checks = ["hardpin|test/net-live.py|test/hardpin|5"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit approve-check hardpin >"$T/hardpin.out" 2>"$T/hardpin.err"); hardpin_status=$?
ok "hardlinked pinned file refused" "$hardpin_status|$(grep -c 'hardlinked file' "$T/hardpin.err")" "2|1"
mkfifo "$REPO/test/fifopin/pipe"
printf '[sandbox]\nnet_checks = ["fifopin|test/net-live.py|test/fifopin|5"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit approve-check fifopin >"$T/fifopin.out" 2>"$T/fifopin.err"); fifopin_status=$?
ok "FIFO pinned file refused without hanging" "$fifopin_status|$(grep -c 'special file' "$T/fifopin.err")" "2|1"
printf 'repo=%s\n' "$REPO" >"$REPO/test/absolute-path.txt"
printf '[sandbox]\nnet_checks = ["absolute|test/net-live.py|test/absolute-path.txt|5"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit approve-check absolute >"$T/absolute.out" 2>"$T/absolute.err"); absolute_status=$?
ok "absolute repository path warning printed" "$absolute_status|$(grep -c 'warning: pinned file test/absolute-path.txt contains repository absolute path' "$T/absolute.err")" "0|1"

# PM log appends use O_NOFOLLOW and cannot write through a worker-created symlink.
printf 'sentinel\n' >"$T/pm-target"
ln -s "$T/pm-target" "$REPO/build/logs/NET-PMSYM.pm"
printf '[sandbox]\nnet_checks = ["live|test/net-live.py|test/net-live.py|5"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-run NET-PMSYM -- agent-netcheck NET-PMSYM missing >"$T/pm-sym.out" 2>"$T/pm-sym.err"); pm_sym=$?
ok "pm symlink not followed" "$pm_sym|$(cat "$T/pm-target")|$(grep -c 'refusing append' "$T/pm-sym.err")" "126|sentinel|3"
printf 'hardlink sentinel\n' >"$T/pm-hard-target"
ln "$T/pm-hard-target" "$REPO/build/logs/NET-PMHARD.pm"
printf '[sandbox]\nnet_checks = ["live|test/net-live.py|test/net-live.py|5"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-run NET-PMHARD -- agent-netcheck NET-PMHARD missing >"$T/pm-hard.out" 2>"$T/pm-hard.err"); pm_hard=$?
ok "pm hardlink not written" "$pm_hard|$(cat "$T/pm-hard-target")|$(grep -c 'refusing append' "$T/pm-hard.err")" "126|hardlink sentinel|3"

# ---- DeepSeek flags, session footer, GLM preset, and allowlist ----
DEEP_HOME="$T/deep-home"; DEEP_BIN="$T/deep-bin"; mkdir -p "$DEEP_HOME" "$DEEP_BIN"
printf '[agents]\nallowed = ["deepseek", "glm"]\n' >"$REPO/.agent-kit.toml"
cat >"$DEEP_BIN/deepcode" <<'EOF'
#!/usr/bin/env bash
ARG_LOG="${*//$'\n'/ }"
# DEEPCODE_BASE_URL and the key length (never the key) prove which endpoint and key the worker really saw.
printf 'argv=%s\nDEEPCODE_REASONING_EFFORT=%s\nDEEPCODE_MODEL=%s\nDEEPCODE_BASE_URL=%s\nDEEPCODE_API_KEY_LEN=%s\n' "$ARG_LOG" "${DEEPCODE_REASONING_EFFORT:-}" "${DEEPCODE_MODEL:-}" "${DEEPCODE_BASE_URL:-}" "${#DEEPCODE_API_KEY}" >>"$DEEP_LOG"
if [[ "${FAKE_LEGACY:-}" == 1 ]]; then DIR="$HOME/.deepcode/projects/${PWD//\//-}"; else DIR="$HOME/.deepcode/projects/$(basename "$PWD")-$(python3 -c 'import hashlib,os; print(hashlib.sha256(os.getcwd().encode()).hexdigest()[:16])')"; fi
mkdir -p "$DIR"
# The wrapper records only a session file that carries this run's footer, so the fake writes the
# prompt it received (which contains the footer) into its session file.
if [[ -n "${DEEP_SESSION_SETUP:-}" ]]; then eval "$DEEP_SESSION_SETUP"; else printf '%s\n' "$ARG_LOG" >"$DIR/fake-session.jsonl"; fi
printf 'agent-run=%s\nagent-deepseek=%s\n' "${AGENT_RUN_AGENT:-}" "${AGENT_DEEPSEEK_AGENT:-}" >>"$DEEP_LOG"
[[ -n "${DEEP_STDERR:-}" ]] && printf '%s\n' "$DEEP_STDERR" >&2
printf 'answer %s\n' "$ARG_LOG"
exit "${DEEP_EXIT:-0}"
EOF
chmod +x "$DEEP_BIN/deepcode"
DEEP_LOG="$T/deep.log"; export DEEP_LOG
(cd "$REPO" && env HOME="$DEEP_HOME" REASONING_EFFORT=high MODEL=x DEEPCODE_REASONING_EFFORT=max DEEPCODE_MODEL=y PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-NONE "prompt" >/dev/null)
ok "deepseek no-flags argv and footer" "$(grep -c '^argv=-x -p prompt' "$DEEP_LOG")|$(grep -c '^session: fake-session$' "$REPO/build/logs/DS-NONE.out")" "1|1"
ok "deepseek no-flags effort env" "$(sed -n '2p' "$DEEP_LOG")" "DEEPCODE_REASONING_EFFORT="
ok "deepseek no-flags model env" "$(sed -n '3p' "$DEEP_LOG")" "DEEPCODE_MODEL="
ok "deepseek ambient env cleared" "$(grep -c '^DEEPCODE_REASONING_EFFORT=$' "$DEEP_LOG")|$(grep -c '^DEEPCODE_MODEL=$' "$DEEP_LOG")" "1|1"
ok "deepseek registry agent" "$(field DS-NONE agent)" "deepcode"
ok "deepseek registry launcher" "$(field DS-NONE launcher)" "agent-deepseek"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS --effort high --model review-model "prompt" >/dev/null)
ok "deepseek argv" "$(grep -c '^argv=-x -p prompt' "$DEEP_LOG")" "2"
ok "deepseek effort env" "$(grep -c '^DEEPCODE_REASONING_EFFORT=high$' "$DEEP_LOG")" "1"
ok "deepseek model env" "$(grep -c '^DEEPCODE_MODEL=review-model$' "$DEEP_LOG")" "1"
ok "deepseek registry model and effort" "$(field DS model)|$(field DS effort)" "review-model|high"
ok "deepseek registry capMinutes" "$(field DS capMinutes)" "20"
ok "deepseek new footer" "$(grep -c '^session: fake-session$' "$REPO/build/logs/DS.log")" "1"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-RESUME --resume resume-only "prompt" >/dev/null)
ok "deepseek resume-only argv" "$(grep -c 'argv=-x -r resume-only -p prompt' "$DEEP_LOG")" "1"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-EFFORT --effort low "prompt" >/dev/null)
ok "deepseek effort-only env" "$(grep -c '^DEEPCODE_REASONING_EFFORT=low$' "$DEEP_LOG")" "1"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-MODEL --model model-only "prompt" >/dev/null)
ok "deepseek model-only env" "$(grep -c '^DEEPCODE_MODEL=model-only$' "$DEEP_LOG")" "1"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-R --resume resume-id --effort low "prompt" >/dev/null)
ok "deepseek resume argv" "$(grep -c 'argv=-x -r resume-id -p prompt' "$DEEP_LOG")" "1"
ok "deepseek resume footer" "$(grep -c '^session: resume-id$' "$REPO/build/logs/DS-R.log")" "1"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-glm" GLM "prompt" >/dev/null)
ok "GLM preset" "$(grep -c '^DEEPCODE_MODEL=zai-org/glm-5.3-flash$' "$DEEP_LOG")" "1"
ok "GLM worker env cleared" "$(tail -2 "$DEEP_LOG" | tr '\n' '|')" "agent-run=|agent-deepseek=|"
ok "GLM registry agent" "$(field GLM agent)" "glm"
ok "GLM registry keeps preset model" "$(field GLM model)" "zai-org/glm-5.3-flash"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-glm" GLM-OVERRIDE --model other "prompt" >/dev/null)
ok "GLM model override" "$(grep -c '^DEEPCODE_MODEL=other$' "$DEEP_LOG")" "1"
ok "GLM override reaches registry" "$(field GLM-OVERRIDE model)" "other"
# Qwen records its --model in the registry and omits the key when not given.
QWEN_BIN="$T/qwen-bin"; mkdir -p "$QWEN_BIN"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\n' "$T/qwen-argv.log" >"$QWEN_BIN/qwen"
chmod +x "$QWEN_BIN/qwen"
printf '[agents]\nallowed = ["deepseek", "glm", "qwen"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$QWEN_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-qwen" QWEN-MODEL --model qwen3.8-max "prompt" >/dev/null)
ok "qwen model reaches registry" "$(field QWEN-MODEL model)" "qwen3.8-max"
ok "qwen passes -m to the CLI" "$(grep -c ' -m qwen3.8-max ' "$T/qwen-argv.log")" "1"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$QWEN_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-qwen" QWEN-PLAIN "prompt" >/dev/null)
ok "qwen omits model when not passed" "$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print("model" in r)' "$AGENT_RUNS_DIR/QWEN-PLAIN.run.json")" "False"
printf '[agents]\nallowed = ["deepseek", "glm"]\n' >"$REPO/.agent-kit.toml"
DEEP_EXIT=7; export DEEP_EXIT
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-EXIT "prompt" >/dev/null); exit_status=$?
ok "deepseek preserves exit" "$exit_status" "7"
ok "deepseek exit still footers" "$(grep -c '^session: fake-session$' "$REPO/build/logs/DS-EXIT.out")" "1"
cp "$REPO/build/logs/DS-EXIT.out" "$T/first.out"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-EXIT "second" >/dev/null)
ok "deepseek out overwritten" "$(grep -c '^session: fake-session$' "$REPO/build/logs/DS-EXIT.out")|$(grep -c 'second' "$REPO/build/logs/DS-EXIT.out")" "1|1"
unset DEEP_EXIT
DEEP_SESSION_SETUP='printf "other newer\\n" >"$DIR/other-session.jsonl"; sleep 0.05; printf "agent-ask DS-PICK --inbox\\n" >"$DIR/own-session.jsonl"'
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" DEEP_SESSION_SETUP="$DEEP_SESSION_SETUP" /bin/bash "$HERE/bin/agent-deepseek" DS-PICK "prompt" >/dev/null)
unset DEEP_SESSION_SETUP
ok "deepseek picks footer-matching session" "$(grep '^session:' "$REPO/build/logs/DS-PICK.out")" "session: own-session"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" DEEP_EXIT=124 DEEP_SESSION_SETUP='printf "deep\\n"; sleep 30' /bin/bash "$HERE/bin/agent-deepseek" DS-KILLED --minutes 0 "prompt" >/dev/null); deep_killed_status=$?
ok "deepseek killed status" "$deep_killed_status" "124"
ok "deepseek killed marker" "$(grep -c '^KILLED: wall-clock cap 0m reached$' "$REPO/build/logs/DS-KILLED.out")" "1"
ok "deepseek killed is not a start failure" "$(grep -c '^FAILED: ' "$REPO/build/logs/DS-KILLED.out")" "0"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-KILLED "normal" >/dev/null)
ok "deepseek stale marker ignored" "$(grep -c '^KILLED: ' "$REPO/build/logs/DS-KILLED.out")" "0"
# Issue #114: deepcode can exit before a session exists. No unrelated .jsonl may become the session,
# and the failure is recorded next to the usage line so the chain can name the reason.
DEEP_SESSION_SETUP='printf "unrelated run\n" >"$DIR/other-session.jsonl"'
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" DEEP_EXIT=1 DEEP_STDERR='Execution failed before a session was created.' DEEP_SESSION_SETUP="$DEEP_SESSION_SETUP" /bin/bash "$HERE/bin/agent-deepseek" DS-STARTFAIL "prompt" >/dev/null); deep_startfail_status=$?
unset DEEP_SESSION_SETUP
ok "deepseek start failure invents no session" "$(grep -c '^session:' "$REPO/build/logs/DS-STARTFAIL.out")" "0"
ok "deepseek start failure marker" "$(grep -c '^FAILED: deepcode start failed (no session created)$' "$REPO/build/logs/DS-STARTFAIL.out")" "1"
ok "deepseek start failure usage line" "$(grep -c '^usage: unavailable (no session)$' "$REPO/build/logs/DS-STARTFAIL.out")" "1"
ok "deepseek start failure keeps exit" "$deep_startfail_status" "1"
# A resume of an unknown session fails the same way and must not re-record a session line.
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" DEEP_EXIT=1 DEEP_STDERR='No saved session found with ID "ghost".' /bin/bash "$HERE/bin/agent-deepseek" DS-RESUMEFAIL --resume ghost "again" >/dev/null); deep_resumefail_status=$?
ok "deepseek resume failure marker" "$(grep -c '^FAILED: deepcode resume failed (unknown session)$' "$REPO/build/logs/DS-RESUMEFAIL.out")" "1"
ok "deepseek resume failure records no session" "$(grep -c '^session:' "$REPO/build/logs/DS-RESUMEFAIL.out")" "0"
ok "deepseek resume failure keeps exit" "$deep_resumefail_status" "1"
(cd "$REPO" && /bin/bash "$HERE/bin/agent-deepseek" BAD --effort medium prompt >/dev/null 2>&1); ok "medium rejected" "$?" "2"
mkdir -p "$REPO/sub"
(cd "$REPO/sub" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-SUB "prompt" >/dev/null)
ok "deepseek from subdir footers" "$(grep -c '^session: fake-session$' "$REPO/build/logs/DS-SUB.out")" "1"
(cd "$REPO" && env HOME="$DEEP_HOME" FAKE_LEGACY=1 PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" DS-LEGACY "prompt" >/dev/null)
ok "deepseek legacy session footer" "$(grep -c '^session: fake-session$' "$REPO/build/logs/DS-LEGACY.out")" "1"

# Issue #136: deepcode mid-run failures with session created get a run failed marker
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" DEEP_EXIT=1 DEEP_STDERR='Execution failed: HTTP 502' /bin/bash "$HERE/bin/agent-deepseek" DS-DIAG-A "prompt" >/dev/null); ds_diag_a_status=$?
ok "deepseek run failed provider error marker" "$(grep -c '^FAILED: deepcode run failed after [0-9]*s exit [0-9]* (provider error (retryable)): ' "$REPO/build/logs/DS-DIAG-A.out")" "1"
ok "deepseek run failed provider error detail" "$(grep -c '^FAILED: deepcode run failed after [0-9]*s exit 1 (provider error (retryable)): Execution failed: HTTP 502$' "$REPO/build/logs/DS-DIAG-A.out")" "1"
ok "deepseek run failed provider error session" "$(grep -c '^session: fake-session$' "$REPO/build/logs/DS-DIAG-A.out")" "1"
ok "deepseek run failed provider error keeps exit" "$ds_diag_a_status" "1"
ok "deepseek run failed emits no start failed marker" "$(grep -c 'start failed' "$REPO/build/logs/DS-DIAG-A.out")" "0"

(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" DEEP_EXIT=3 DEEP_STDERR='boom' /bin/bash "$HERE/bin/agent-deepseek" DS-DIAG-B "prompt" >/dev/null); ds_diag_b_status=$?
ok "deepseek run failed local failure marker" "$(grep -c '^FAILED: deepcode run failed after [0-9]*s exit 3 (local failure): no error line in log$' "$REPO/build/logs/DS-DIAG-B.out")" "1"
ok "deepseek run failed local failure session" "$(grep -c '^session: fake-session$' "$REPO/build/logs/DS-DIAG-B.out")" "1"
ok "deepseek run failed local failure keeps exit" "$ds_diag_b_status" "3"
ok "deepseek run failed local failure emits no start failed marker" "$(grep -c 'start failed' "$REPO/build/logs/DS-DIAG-B.out")" "0"

(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" DEEP_EXIT=1 DEEP_STDERR='Execution failed before a session was created.' /bin/bash "$HERE/bin/agent-deepseek" DS-DIAG-C "prompt" >/dev/null); ds_diag_c_status=$?
ok "deepseek run failed mid-run provider error marker" "$(grep -c '^FAILED: deepcode run failed after [0-9]*s exit 1 (provider error (retryable)): Execution failed before a session was created\.$' "$REPO/build/logs/DS-DIAG-C.out")" "1"
ok "deepseek run failed mid-run session recorded" "$(grep -c '^session: fake-session$' "$REPO/build/logs/DS-DIAG-C.out")" "1"
ok "deepseek run failed mid-run keeps exit" "$ds_diag_c_status" "1"
ok "deepseek run failed mid-run emits no start failed marker" "$(grep -c 'start failed' "$REPO/build/logs/DS-DIAG-C.out")" "0"

(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" DEEP_EXIT=0 /bin/bash "$HERE/bin/agent-deepseek" DS-DIAG-D0 "prompt" >/dev/null)
ok "deepseek run failed absent on exit 0" "$(grep -c 'deepcode run failed' "$REPO/build/logs/DS-DIAG-D0.out")" "0"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" DEEP_EXIT=124 /bin/bash "$HERE/bin/agent-deepseek" DS-DIAG-D124 "prompt" >/dev/null)
ok "deepseek run failed absent on exit 124" "$(grep -c 'deepcode run failed' "$REPO/build/logs/DS-DIAG-D124.out")" "0"

# ---- AK-usage: one usage line per run, from the session index or codex log ----
printf '[agents]\nallowed = ["codex", "deepseek", "glm"]\n' >"$REPO/.agent-kit.toml"
U_INDEX_PY="$T/usage-index.py"
cat >"$U_INDEX_PY" <<'PY'
import json, sys
path, prompt, direct, cached, completion, reasoning, reqs, model = sys.argv[1:9]
usage = {"prompt_tokens": int(prompt), "completion_tokens": int(completion),
         "prompt_tokens_details": {"cached_tokens": int(cached)},
         "completion_tokens_details": {"reasoning_tokens": int(reasoning)}}
if direct != "-":
    usage["prompt_cache_hit_tokens"] = int(direct)
entry = {"id": "fake-session", "usage": usage, "usagePerModel": {model: {"total_reqs": int(reqs)}}}
with open(path, "w", encoding="utf-8") as handle:
    json.dump({"version": 1, "entries": [entry]}, handle)
PY
U_INDEX="$DEEP_HOME/.deepcode/projects/$(basename "$REPO")-$(python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$REPO")/sessions-index.json"
mkdir -p "$(dirname "$U_INDEX")" "$DEEP_HOME/.deepcode"
printf '{"env":{"BASE_URL":"https://api.example.test/v1","API_KEY":"sk-SECRET-123"}}' >"$DEEP_HOME/.deepcode/settings.json"
python3 "$U_INDEX_PY" "$U_INDEX" 1000 - 900 50 20 3 m-x
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" U-DS "prompt" >/dev/null)
ok "deepseek usage line from session index" "$(grep -c '^usage: model=m-x provider=api.example.test requests=3 prompt=1000 cached=900 hit=90.0% miss=100 output=50 reasoning=20$' "$REPO/build/logs/U-DS.out")" "1"
ok "usage never leaks api key" "$(grep -r sk-SECRET-123 "$REPO/build/logs" "$AGENT_RUNS_DIR" 2>/dev/null | wc -l)" "0"
ok "registry records usage" "$(python3 -c "import json;print(json.load(open('$AGENT_RUNS_DIR/U-DS.run.json'))['usage']['cached'])")" "900"
python3 "$U_INDEX_PY" "$U_INDEX" 1000 700 900 50 20 3 m-x
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" U-DS-DIRECT "prompt" >/dev/null)
ok "deepseek direct cache fields win" "$(grep -c '^usage: model=m-x provider=api.example.test requests=3 prompt=1000 cached=700 hit=70.0% miss=300 output=50 reasoning=20$' "$REPO/build/logs/U-DS-DIRECT.out")" "1"
python3 "$U_INDEX_PY" "$U_INDEX" 1000 - 900 50 20 3 m-x
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" U-DS-RESUME "p1" >/dev/null)
# The fake bumps the same entry during the resume, so the resume must report only its delta.
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" U_INDEX="$U_INDEX" U_INDEX_PY="$U_INDEX_PY" \
    DEEP_SESSION_SETUP='python3 "$U_INDEX_PY" "$U_INDEX" 1600 - 1500 80 30 5 m-x' \
    /bin/bash "$HERE/bin/agent-deepseek" U-DS-RESUME --resume last "p2" >/dev/null)
ok "deepseek resume usage is delta" "$(grep -c '^usage: model=m-x provider=api.example.test requests=2 prompt=600 cached=600 hit=100.0% miss=0 output=30 reasoning=10$' "$REPO/build/logs/U-DS-RESUME.out")" "1"
CX_TURNS="$T/cx-turns.json"
printf '%s\n' \
    '{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":50,"cache_write_input_tokens":0,"output_tokens":10,"reasoning_output_tokens":1}}' \
    '{"type":"turn.completed","usage":{"input_tokens":200,"cached_input_tokens":150,"cache_write_input_tokens":0,"output_tokens":20,"reasoning_output_tokens":2}}' >"$CX_TURNS"
(cd "$REPO" && env CODEX_TURN_LOG="$CX_TURNS" CODEX_THREAD_ID=th-usage PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" U-CX --model test-model "usage p1" >/dev/null)
# A fresh/resumed codex run publishes its own <ID>.out, so keep this run's report
# before the resume replaces it.
cp "$REPO/build/logs/U-CX.out" "$T/cx-usage-first.out"
printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":40,"cached_input_tokens":40,"output_tokens":4,"reasoning_output_tokens":0}}' >"$CX_TURNS"
(cd "$REPO" && env CODEX_TURN_LOG="$CX_TURNS" PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" U-CX --resume last --model test-model "usage p2" >/dev/null)
(cd "$REPO" && env CODEX_FINAL_TEXT="final answer" PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" U-CX-NL --model test-model "p" >/dev/null 2>&1)
ok "codex usage line starts its own line" "$(grep -cx 'final answer' "$REPO/build/logs/U-CX-NL.out")|$(grep -c '^usage: ' "$REPO/build/logs/U-CX-NL.out")" "1|1"
ok "codex usage sums turns after resume marker" "$(grep -c '^usage: model=test-model provider=openai requests=2 prompt=300 cached=200 hit=66.7% miss=100 output=30 reasoning=3$' "$T/cx-usage-first.out")|$(grep -c '^usage: model=test-model provider=openai requests=1 prompt=40 cached=40 hit=100.0% miss=0 output=4 reasoning=0$' "$REPO/build/logs/U-CX.out")" "1|1"
rm -f "$U_INDEX"
(cd "$REPO" && env HOME="$DEEP_HOME" DEEP_EXIT=3 PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" U-DS-UNAVAIL "prompt" >/dev/null); usage_unavail=$?
ok "usage unavailable keeps exit status" "$usage_unavail|$(grep -c '^usage: unavailable (' "$REPO/build/logs/U-DS-UNAVAIL.out")" "3|1"
(cd "$REPO" && /bin/bash "$HERE/bin/agent-deepseek" DANGLING --resume >/dev/null 2>&1); ok "dangling flag rejected" "$?" "2"
(cd "$REPO" && /bin/bash "$HERE/bin/agent-deepseek" EMPTY --resume "" prompt >/dev/null 2>&1); ok "empty flag rejected" "$?" "2"
(cd "$REPO" && /bin/bash "$HERE/bin/agent-deepseek" 'bad/id' prompt >/dev/null 2>&1); ok "bad ID rejected" "$?" "2"
printf '[agents]\nallowed = ["deepseek"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && /bin/bash "$HERE/bin/agent-glm" BLOCKED prompt >/dev/null 2>&1); ok "GLM allowlist" "$?" "3"
ok "blocked GLM leaves no registry" "$([[ -e "$AGENT_RUNS_DIR/BLOCKED.run.json" ]] && echo yes || echo no)" "no"
ok "run suite does not leak temp user turns" "$(real_user_turn_temp_leaks)" "0"

# ---- AK-provider: named provider profiles, the key only through the environment ----
printf '[agents]\nallowed = ["codex", "deepseek"]\n' >"$REPO/.agent-kit.toml"
PROVIDERS="$T/providers"; mkdir -p "$PROVIDERS"; chmod 700 "$PROVIDERS"
printf '{"base_url":"https://gw.example.test/v1","codex_base_url":"https://gw.example.test/codex/v1","api_key":"sk-PROVIDER-SECRET-9","model":"prov-model"}' >"$PROVIDERS/gw.json"
chmod 600 "$PROVIDERS/gw.json"
printf '{"base_url":"https://other.example.test/v1","codex_base_url":"https://other.example.test/codex/v1","api_key":"sk-PROVIDER-SECRET-9","model":"other-model"}' >"$PROVIDERS/other.json"
chmod 600 "$PROVIDERS/other.json"
export AGENT_KIT_PROVIDERS="$PROVIDERS"   # never the real profile directory
PIO="$T/provider-io"; mkdir -p "$PIO"      # every provider wrapper call captures stdout and stderr here
python3 "$U_INDEX_PY" "$U_INDEX" 1000 - 900 50 20 3 m-x
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" PV-DS --provider gw "provider prompt" >"$PIO/pv-ds.out" 2>"$PIO/pv-ds.err")
ok "deepseek provider exports endpoint" "$(grep -c '^DEEPCODE_BASE_URL=https://gw.example.test/v1$' "$DEEP_LOG")|$(grep -c '^DEEPCODE_MODEL=prov-model$' "$DEEP_LOG")|$(field PV-DS provider)|$(field PV-DS model)|$(grep -c '^DEEPCODE_API_KEY_LEN=20$' "$DEEP_LOG")" "1|1|gw|prov-model|1"
(cd "$REPO" && env PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" PV-CX --provider gw "provider codex prompt" >"$PIO/pv-cx.out" 2>"$PIO/pv-cx.err")
provider_argv="$(grep 'provider codex prompt' "$CODEX_ARGV_LOG")"
ok "codex provider config args" "$([[ "$provider_argv" == *'model_provider=gw'* ]] && echo a1)|$([[ "$provider_argv" == *'model_providers.gw.base_url="https://gw.example.test/codex/v1"'* ]] && echo a2)|$([[ "$provider_argv" == *'model_providers.gw.env_key="AGENT_KIT_PROVIDER_KEY"'* ]] && echo a3)|$([[ "$provider_argv" == *' -m prov-model '* ]] && echo a4)|$(grep -c '^AGENT_KIT_PROVIDER_KEY_LEN=20$' "$CODEX_ARGV_LOG")" "a1|a2|a3|a4|1"
chmod 644 "$PROVIDERS/gw.json"
private_deep_before="$(wc -l <"$DEEP_LOG")"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" PV-PRIVATE --provider gw "prompt" >"$PIO/pv-private.out" 2>"$PIO/pv-private.err"); pv_private=$?
chmod 600 "$PROVIDERS/gw.json"
ok "provider profile must be private" "$pv_private|$(grep -c 'provider gw' "$PIO/pv-private.err")|$(( $(wc -l <"$DEEP_LOG") - private_deep_before ))" "2|1|0"
private_codex_before="$(wc -l <"$CODEX_ARGV_LOG")"
(cd "$REPO" && env PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" PV-UNKNOWN --provider nope "prompt" >"$PIO/pv-unknown.out" 2>"$PIO/pv-unknown.err"); pv_unknown=$?
ok "unknown provider exits 2" "$pv_unknown|$(grep -c 'provider nope' "$PIO/pv-unknown.err")|$(( $(wc -l <"$CODEX_ARGV_LOG") - private_codex_before ))" "2|1|0"
(cd "$REPO" && env CODEX_THREAD_ID=th-prov PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" PV-RESUME --provider gw "provider resume one" >"$PIO/pv-resume1.out" 2>"$PIO/pv-resume1.err")
(cd "$REPO" && env PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" PV-RESUME --resume last "provider resume two" >"$PIO/pv-resume2.out" 2>"$PIO/pv-resume2.err")
ok "provider carried on resume" "$([[ "$(grep 'provider resume two' "$CODEX_ARGV_LOG")" == *'model_provider=gw'* ]] && echo carried)|$(field PV-RESUME provider)|$(grep -c '^AGENT_KIT_PROVIDER_KEY_LEN=20$' "$CODEX_ARGV_LOG")" "carried|gw|3"
# A resume with another provider must not reuse the model of the first provider's profile.
(cd "$REPO" && env CODEX_THREAD_ID=th-sw PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" PV-SWITCH --provider gw "switch one" >"$PIO/pv-switch1.out" 2>"$PIO/pv-switch1.err")
(cd "$REPO" && env PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" PV-SWITCH --resume last --provider other "switch two" >"$PIO/pv-switch2.out" 2>"$PIO/pv-switch2.err")
switch_argv="$(grep 'switch two' "$CODEX_ARGV_LOG")"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" PV-DSWITCH --provider gw "dswitch one" >"$PIO/pv-dswitch1.out" 2>"$PIO/pv-dswitch1.err")
deep_switch_mark="$(wc -l <"$DEEP_LOG")"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" PV-DSWITCH --resume last --provider other "dswitch two" >"$PIO/pv-dswitch2.out" 2>"$PIO/pv-dswitch2.err")
deep_switch_tail="$(tail -n "+$((deep_switch_mark + 1))" "$DEEP_LOG")"
ok "resume with other provider drops carried model" "$([[ "$switch_argv" == *'model_provider=other'* ]] && echo p1)|$([[ "$switch_argv" == *' -m other-model '* ]] && echo p2)|$([[ "$switch_argv" == *'prov-model'* ]] && echo leaked || echo clean)|$(printf '%s\n' "$deep_switch_tail" | grep -c '^DEEPCODE_MODEL=other-model$')|$(printf '%s\n' "$deep_switch_tail" | grep -c '^DEEPCODE_MODEL=prov-model$')" "p1|p2|clean|1|0"
# A resume without --provider keeps the provider of the first run, so the worker gets the same endpoint.
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" PV-DSCARRY --provider gw "dcarry one" >"$PIO/pv-dcarry1.out" 2>"$PIO/pv-dcarry1.err")
deep_carry_mark="$(wc -l <"$DEEP_LOG")"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" PV-DSCARRY --resume last "dcarry two" >"$PIO/pv-dcarry2.out" 2>"$PIO/pv-dcarry2.err")
deep_carry_tail="$(tail -n "+$((deep_carry_mark + 1))" "$DEEP_LOG")"
ok "deepseek provider carried on resume" "$(printf '%s\n' "$deep_carry_tail" | grep -c '^DEEPCODE_BASE_URL=https://gw.example.test/v1$')|$(printf '%s\n' "$deep_carry_tail" | grep -c '^DEEPCODE_MODEL=prov-model$')" "1|1"
# Every provider run (fresh, codex, resume, refusals) is covered: the key is nowhere in the wrapper
# output, the logs, the registry or the argv logs. The profiles directory itself holds the key and is
# deliberately not scanned.
leak_paths=("$PIO" "$REPO/build/logs" "$AGENT_RUNS_DIR" "$DEEP_LOG" "$CODEX_ARGV_LOG")
leak_missing=""
for leak_path in "${leak_paths[@]}"; do
    [[ -e "$leak_path" ]] || leak_missing="$leak_missing $leak_path"
done
ok "provider key never leaks" "$(grep -r sk-PROVIDER-SECRET-9 "${leak_paths[@]}" 2>/dev/null | wc -l)|$([[ -z "$leak_missing" ]] && echo all-present || echo "missing:$leak_missing")" "0|all-present"
# The key lines run with the shell trace off, so `bash -x` never prints the secret.
(cd "$REPO" && env PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash -x "$HERE/bin/agent-codex" PV-XTRACE --provider gw "xtrace prompt" >"$PIO/pv-xtrace.out" 2>"$PIO/pv-xtrace.err")
ok "provider key hidden from xtrace" "$(grep -c 'sk-PROVIDER-SECRET-9' "$PIO/pv-xtrace.err")|$(grep -c 'sk-PROVIDER-SECRET-9' "$PIO/pv-xtrace.out")" "0|0"
# A bad provider name never reaches the worker.
bad_names_before="$(wc -l <"$CODEX_ARGV_LOG")"
bad_name_status=0; bad_name_msg=0; bad_index=0
for bad_name in Bad ../x openai; do
    bad_index=$((bad_index + 1))
    (cd "$REPO" && env PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" "PV-BAD$bad_index" --provider "$bad_name" "prompt" >"$PIO/pv-bad.out" 2>"$PIO/pv-bad.err")
    bad_status=$?
    [[ "$bad_status" == 2 ]] || bad_name_status=1
    grep -Eq 'invalid name|reserved name' "$PIO/pv-bad.err" || bad_name_msg=1
done
ok "provider bad names refused" "$bad_name_status|$bad_name_msg|$(( $(wc -l <"$CODEX_ARGV_LOG") - bad_names_before ))" "0|0|0"
# An unsafe profile never reaches the worker either.
unsafe_dir="$T/providers-unsafe"; mkdir -p "$unsafe_dir"; chmod 700 "$unsafe_dir"
printf '{"base_url":"https://gw.example.test/v1","codex_base_url":"https://gw.example.test/codex/v1","api_key":"sk-PROVIDER-SECRET-9"}' >"$unsafe_dir/link.json"
chmod 600 "$unsafe_dir/link.json"; ln -sf "$unsafe_dir/link.json" "$unsafe_dir/symlink.json"
printf '{"base_url":"https://gw.example.test/v1","codex_base_url":"https://gw.example.test/codex/v1"}' >"$unsafe_dir/nokey.json"
chmod 600 "$unsafe_dir/nokey.json"
printf '{"base_url":"https://gw.example.test/v1","codex_base_url":"https://gw.example.test/codex/v1","api_key":"sk-PROVIDER-SECRET-9\n"}' >"$unsafe_dir/newline.json"
chmod 600 "$unsafe_dir/newline.json"
printf '{"base_url":"https://gw.example.test/v1","codex_base_url":"https://gw.example.test/codex/v1","api_key":"sk-PROVIDER-SECRET-9"}' >"$unsafe_dir/ok.json"
chmod 600 "$unsafe_dir/ok.json"
unsafe_group_dir="$T/providers-group"; mkdir -p "$unsafe_group_dir"; chmod 700 "$unsafe_group_dir"
cp "$unsafe_dir/ok.json" "$unsafe_group_dir/ok.json"; chmod 600 "$unsafe_group_dir/ok.json"; chmod 775 "$unsafe_group_dir"
unsafe_before="$(wc -l <"$CODEX_ARGV_LOG")"
unsafe_status=0
for unsafe_name in symlink nokey newline; do
    (cd "$REPO" && env AGENT_KIT_PROVIDERS="$unsafe_dir" PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" "PV-UNSAFE-$unsafe_name" --provider "$unsafe_name" "prompt" >"$PIO/pv-unsafe.out" 2>"$PIO/pv-unsafe.err")
    [[ "$?" == 2 ]] || unsafe_status=1
done
(cd "$REPO" && env AGENT_KIT_PROVIDERS="$unsafe_group_dir" PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" PV-UNSAFE-group --provider ok "prompt" >"$PIO/pv-unsafe.out" 2>"$PIO/pv-unsafe.err")
[[ "$?" == 2 ]] || unsafe_status=1
ok "provider unsafe profiles refused" "$unsafe_status|$(( $(wc -l <"$CODEX_ARGV_LOG") - unsafe_before ))" "0|0"
# A refused provider leaves no usage snapshot behind.
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" PV-SNAP --provider gw "snap one" >"$PIO/pv-snap1.out" 2>"$PIO/pv-snap1.err")
chmod 644 "$PROVIDERS/gw.json"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" PV-SNAP --resume last --provider gw "snap two" >"$PIO/pv-snap2.out" 2>"$PIO/pv-snap2.err"); snap_status=$?
chmod 600 "$PROVIDERS/gw.json"
snap_left="$(find "$AGENT_RUNS_DIR/tmp" -name 'usage.PV-SNAP.before.*' 2>/dev/null | wc -l)"
ok "provider refusal leaves no snapshot" "$snap_status|$snap_left" "2|0"
ok "usage line reports provider" "$(grep -c '^usage: model=m-x provider=gw requests=3 prompt=1000 cached=900 hit=90.0% miss=100 output=50 reasoning=20$' "$REPO/build/logs/PV-DS.out")" "1"
rm -f "$U_INDEX"

# ---- AK-resume: same ID, same log, registry restarted, no raw session handling ----
printf '[agents]\nallowed = ["codex", "deepseek"]\n' >"$REPO/.agent-kit.toml"
printf 'inherit brief\n' >"$T/resume-inherit-brief.md"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-KEEP "p1" >/dev/null)
rs_keep_pid="$(field RS-KEEP pid)"; rs_keep_started_before="$(field RS-KEEP started)"
sleep 1
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-KEEP --resume last "p2" >/dev/null)
rs_keep_log="$REPO/build/logs/RS-KEEP.log"
ok "resume keeps prior log lines" "$(grep -c -- '-x -p p1' "$rs_keep_log")|$(grep -c '^--- agent-run resume ' "$rs_keep_log")|$(grep -c -- '-x -r fake-session -p p2' "$rs_keep_log")" "1|1|1"
rs_keep_started="$(field RS-KEEP started)"; rs_keep_pid_after="$(field RS-KEEP pid)"
ok "resume registry restarts and ends" "$([[ "$rs_keep_started" != "$rs_keep_started_before" ]] && echo new-started)|$([[ "$rs_keep_pid_after" != "$rs_keep_pid" ]] && echo new-pid)|$(field RS-KEEP status)" "new-started|new-pid|exit 0"

deep_argv_before="$(wc -l <"$DEEP_LOG")"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-NONE --resume last "p" >/dev/null 2>"$T/resume-none.err"); rs_none_status=$?
ok "resume last without session exits 2" "$rs_none_status|$(cat "$T/resume-none.err")|$(( $(wc -l <"$DEEP_LOG") - deep_argv_before ))" "2|agent-deepseek: no session recorded for RS-NONE|0"

# A resume without --model/--effort/--minutes must run the worker with the first run's values, not the defaults.
printf 'session: good-1\nsession: \nsession: bad/id\n' >"$REPO/build/logs/RS-EMPTY.log"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-EMPTY --resume last "p" >/dev/null)
ok "resume last skips empty session line" "$(grep -c -- '-x -r good-1 ' "$REPO/build/logs/RS-EMPTY.out")" "1"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-M --model m1 --effort high --minutes 7 "p1" >/dev/null)
deep_resume_mark="$(wc -l <"$DEEP_LOG")"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-M --resume last "p2" >/dev/null)
deep_resume_tail="$(tail -n "+$((deep_resume_mark + 1))" "$DEEP_LOG")"
ok "resume reuses first-run model and effort" "$(printf '%s\n' "$deep_resume_tail" | grep -c '^DEEPCODE_MODEL=m1$')|$(printf '%s\n' "$deep_resume_tail" | grep -c '^DEEPCODE_REASONING_EFFORT=high$')|$(field RS-M capMinutes)" "1|1|7"
deep_resume_mark="$(wc -l <"$DEEP_LOG")"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-M --resume last --model m2 "p3" >/dev/null)
deep_resume_tail="$(tail -n "+$((deep_resume_mark + 1))" "$DEEP_LOG")"
ok "resume flag overrides carried model" "$(printf '%s\n' "$deep_resume_tail" | grep -c '^DEEPCODE_MODEL=m2$')|$(printf '%s\n' "$deep_resume_tail" | grep -c '^DEEPCODE_REASONING_EFFORT=high$')" "1|1"

# A registry record written for another repo (same ID, keyed by ID only) carries no model, effort or cap.
printf 'session: other-repo-session\n' >"$REPO/build/logs/RS-OTHER.log"
registry_other_repo RS-OTHER model=m-carried effort=high capMinutes=7
deep_resume_mark="$(wc -l <"$DEEP_LOG")"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-OTHER --resume last "p" >/dev/null 2>"$T/resume-other.err")
deep_resume_tail="$(tail -n "+$((deep_resume_mark + 1))" "$DEEP_LOG")"
ok "resume ignores registry from other repo" "$(printf '%s\n' "$deep_resume_tail" | grep -c '^DEEPCODE_MODEL=$')|$(printf '%s\n' "$deep_resume_tail" | grep -c '^DEEPCODE_REASONING_EFFORT=$')|$(printf '%s\n' "$deep_resume_tail" | grep -c -- '-r other-repo-session ')|$(field RS-OTHER capMinutes)|$(grep -c "^agent-deepseek: ignoring registry of RS-OTHER from another repo ($T/other-repo)$" "$T/resume-other.err")" "1|1|1|20|1"

(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-INHERIT --role review --model inherited-model "p1" >/dev/null)
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-INHERIT --resume last "p2" >/dev/null)
(cd "$REPO" && agent-run RS-BRIEF --brief "$T/resume-inherit-brief.md" -- true >/dev/null)
(cd "$REPO" && agent-run RS-BRIEF --append -- true >/dev/null)
ok "resume inherits brief and role" "$(field RS-INHERIT role)|$(field RS-INHERIT model)|$(field RS-BRIEF brief)|$(grep -c '^--- agent-run resume ' "$REPO/build/logs/RS-INHERIT.log")" "review|inherited-model|$REPO/build/logs/RS-BRIEF.brief.md|1"
agent-run RS-LAUNCHER --launcher agent-codex -- true >/dev/null
agent-run RS-LAUNCHER --append -- true >/dev/null
ok "resume keeps launcher" "$(field RS-LAUNCHER launcher)" "agent-codex"

# --append of an ID whose record belongs to another repo carries none of its brief, role or launcher.
printf 'inherited brief from the other repo\n' >"$T/other-repo-brief.md"
registry_other_repo RS-OTHER-APPEND brief="$T/other-repo-brief.md" role=review launcher=agent-codex
(cd "$REPO" && agent-run RS-OTHER-APPEND --append -- true >/dev/null 2>"$T/append-other.err"); rs_append_other=$?
ok "run append ignores other repo brief" "$rs_append_other|$(registry_key RS-OTHER-APPEND brief)|$(registry_key RS-OTHER-APPEND role)|$(registry_key RS-OTHER-APPEND launcher)|$(grep -c "^agent-run: ignoring registry of RS-OTHER-APPEND from another repo ($T/other-repo)$" "$T/append-other.err")" "0|absent|absent|absent|1"

(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-FRESH "old-marker-fresh" >/dev/null)
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-FRESH "new-marker" >/dev/null)
ok "fresh run still truncates log" "$(grep -c 'old-marker-fresh' "$REPO/build/logs/RS-FRESH.log")|$(grep -c 'new-marker' "$REPO/build/logs/RS-FRESH.log")" "0|1"

printf 'resume link sentinel\n' >"$T/resume-link-target"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-LINK "p1" >/dev/null)
rm -f "$REPO/build/logs/RS-LINK.log"
ln -s "$T/resume-link-target" "$REPO/build/logs/RS-LINK.log"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-LINK --resume fake-session "p2" >"$T/resume-link.out" 2>"$T/resume-link.err"); rs_link_status=$?
ok "resume symlinked log exits 75" "$rs_link_status|$(cat "$T/resume-link-target")" "75|resume link sentinel"

# A live run must not be restarted under itself: the registry, log, .out and pid stay untouched.
sleep 30 & rs_live_pid=$!
python3 - "$AGENT_RUNS_DIR/RS-LIVE.run.json" "$rs_live_pid" "$REPO" <<'PY'
import json, sys
path, pid, root = sys.argv[1], int(sys.argv[2]), sys.argv[3]
record = {"id": "RS-LIVE", "agent": "deepcode", "pid": pid, "runner": pid, "cwd": root,
          "started": "2000-01-01T00:00:00+0000", "log": root + "/build/logs/RS-LIVE.log",
          "status": "running", "capMinutes": 20}
open(path, "w", encoding="utf-8").write(json.dumps(record) + "\n")
PY
printf 'live log sentinel\n' >"$REPO/build/logs/RS-LIVE.log"
printf 'live out sentinel\n' >"$REPO/build/logs/RS-LIVE.out"
rs_live_registry_before="$(digest "$AGENT_RUNS_DIR/RS-LIVE.run.json")"
(cd "$REPO" && env HOME="$DEEP_HOME" PATH="$DEEP_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-deepseek" RS-LIVE --resume some-id "p" >/dev/null 2>"$T/resume-live.err"); rs_live_status=$?
exit_notify_before="$(wc -l <"$EXIT_NOTIFY_LOG" | tr -d ' ')"
(cd "$REPO" && AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$EXIT_NOTIFY_BIN:$HERE/bin:/usr/bin:/bin" "$INSTALLED_BIN/agent-run" RS-LIVE --append -- true >/dev/null 2>&1); exit_resume_status=$?
ok "refused resume has no worker exit inbox or notification" "$exit_resume_status|$([[ -e "$REPO/build/logs/RS-LIVE.pm" ]] && echo present || echo absent)|$(( $(wc -l <"$EXIT_NOTIFY_LOG" | tr -d ' ') - exit_notify_before ))" "75|absent|0"
ok "resume refuses running run" "$rs_live_status|$(grep -c 'still running' "$T/resume-live.err")|$(cat "$REPO/build/logs/RS-LIVE.log")|$(field RS-LIVE pid)" "75|1|live log sentinel|$rs_live_pid"
ok "deepseek resume refused leaves outputs" "$(cat "$REPO/build/logs/RS-LIVE.out")|$(digest "$AGENT_RUNS_DIR/RS-LIVE.run.json")" "live out sentinel|$rs_live_registry_before"

# The same refusal through agent-codex: 75, and no .out/.log/registry rewrite.
python3 - "$AGENT_RUNS_DIR/RS-CX-LIVE.run.json" "$rs_live_pid" "$REPO" <<'PY'
import json, sys
path, pid, root = sys.argv[1], int(sys.argv[2]), sys.argv[3]
record = {"id": "RS-CX-LIVE", "agent": "codex", "pid": pid, "runner": pid, "cwd": root,
          "started": "2000-01-01T00:00:00+0000", "log": root + "/build/logs/RS-CX-LIVE.log",
          "status": "running", "capMinutes": 20, "sandbox": "read-only"}
open(path, "w", encoding="utf-8").write(json.dumps(record) + "\n")
PY
printf 'codex live log sentinel\n' >"$REPO/build/logs/RS-CX-LIVE.log"
printf 'codex live out sentinel\n' >"$REPO/build/logs/RS-CX-LIVE.out"
rs_cx_live_registry_before="$(digest "$AGENT_RUNS_DIR/RS-CX-LIVE.run.json")"
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" RS-CX-LIVE --resume x "p" >/dev/null 2>"$T/resume-cx-live.err"); rs_cx_live_status=$?
ok "codex resume refused leaves outputs" "$rs_cx_live_status|$(cat "$REPO/build/logs/RS-CX-LIVE.out")|$(cat "$REPO/build/logs/RS-CX-LIVE.log")|$(digest "$AGENT_RUNS_DIR/RS-CX-LIVE.run.json")" "75|codex live out sentinel|codex live log sentinel|$rs_cx_live_registry_before"
kill "$rs_live_pid" 2>/dev/null; wait "$rs_live_pid" 2>/dev/null

(cd "$REPO" && CODEX_THREAD_ID=th-123 PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" RS-CX --model test-model "cx p1" >/dev/null)
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" RS-CX --resume last --sandbox read-only --model test-model "cx p2" >/dev/null)
rs_cx_status=$?
ok "codex resume last uses thread id" "$([[ $rs_cx_status -eq 0 ]] && echo exit-0)|$(grep -c ' resume th-123 ' "$CODEX_ARGV_LOG")|$(grep -c '"thread_id":"th-123"' "$REPO/build/logs/RS-CX.log")|$(grep -c '^--- agent-run resume ' "$REPO/build/logs/RS-CX.log")" "exit-0|1|1|1"

(cd "$REPO" && CODEX_THREAD_ID=th-cm PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" RS-CM --model gpt-x --effort high --minutes 9 --sandbox read-only "cm p1" >/dev/null)
rs_cm_mark="$(wc -l <"$CODEX_ARGV_LOG")"
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" RS-CM --resume last --sandbox read-only "cm p2" >/dev/null)
rs_cm_argv="$(tail -n "+$((rs_cm_mark + 1))" "$CODEX_ARGV_LOG")"
ok "codex resume reuses first-run model and effort" "$([[ "$rs_cm_argv" == *' -m gpt-x '* ]] && echo model)|$([[ "$rs_cm_argv" == *'model_reasoning_effort=high'* ]] && echo effort)|$(field RS-CM capMinutes)" "model|effort|9"

# A codex registry record from another repo must not carry its sandbox (danger-full-access is possible),
# model, effort or cap into this repo's resumed run.
printf '{"type":"thread.started","thread_id":"th-other"}\n' >"$REPO/build/logs/RS-CX-OTHER.log"
registry_other_repo RS-CX-OTHER model=gpt-carried effort=high capMinutes=9 sandbox=danger-full-access provider=gw flags=go
rs_cx_other_mark="$(wc -l <"$CODEX_ARGV_LOG")"
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" RS-CX-OTHER --resume last "cx other p" >/dev/null 2>"$T/resume-cx-other.err"); rs_cx_other_status=$?
rs_cx_other_argv="$(tail -n "+$((rs_cx_other_mark + 1))" "$CODEX_ARGV_LOG")"
ok "codex resume ignores registry from other repo" "$rs_cx_other_status|$([[ "$rs_cx_other_argv" == *' -m gpt-6-luna '* ]] && echo default-model)|$([[ "$rs_cx_other_argv" == *'model_reasoning_effort=low'* ]] && echo default-effort)|$([[ "$rs_cx_other_argv" == *' -s workspace-write '* ]] && echo default-sandbox)|$([[ "$rs_cx_other_argv" != *'GOPROXY'* ]] && echo no-flags)|$(registry_key RS-CX-OTHER model)|$(field RS-CX-OTHER capMinutes)|$(grep -c "^agent-codex: ignoring registry of RS-CX-OTHER from another repo ($T/other-repo)$" "$T/resume-cx-other.err")" "0|default-model|default-effort|default-sandbox|no-flags|gpt-6-luna|20|1"

# A resumed review must keep its read-only sandbox instead of coming back writable.
(cd "$REPO" && CODEX_THREAD_ID=th-sb PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" RS-SB --sandbox read-only --minutes 9 "sb p1" >/dev/null)
rs_sb_mark="$(wc -l <"$CODEX_ARGV_LOG")"
(cd "$REPO" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" RS-SB --resume last "sb p2" >/dev/null)
rs_sb_argv="$(tail -n "+$((rs_sb_mark + 1))" "$CODEX_ARGV_LOG")"
ok "codex resume keeps read-only sandbox" "$([[ "$rs_sb_argv" == *' -s read-only '* ]] && echo sandbox)|$(field RS-SB sandbox)|$(field RS-SB capMinutes)" "sandbox|read-only|9"

# Cache flags are part of the run too: a resumed run without --go must stay offline-ready.
GO_FAKE="$T/go-fake"; mkdir -p "$GO_FAKE" "$T/go-cache"
printf '#!/usr/bin/env bash\nif [[ "$1" == env && "$2" == GOMODCACHE ]]; then echo "$GO_CACHE"; fi\n' >"$GO_FAKE/go"
chmod +x "$GO_FAKE/go"
(cd "$REPO" && CODEX_THREAD_ID=th-fl PATH="$GO_FAKE:$CODEX_BIN:$HERE/bin:/usr/bin:/bin" GO_CACHE="$T/go-cache" /bin/bash "$HERE/bin/agent-codex" RS-FL --go "fl p1" >/dev/null)
rs_fl_mark="$(wc -l <"$CODEX_ARGV_LOG")"
(cd "$REPO" && PATH="$GO_FAKE:$CODEX_BIN:$HERE/bin:/usr/bin:/bin" GO_CACHE="$T/go-cache" /bin/bash "$HERE/bin/agent-codex" RS-FL --resume last "fl p2" >/dev/null)
rs_fl_argv="$(tail -n "+$((rs_fl_mark + 1))" "$CODEX_ARGV_LOG")"
rs_fl_cache=""; rs_fl_offline=""
rs_fl_want='GOMODCACHE="'"$T"'/go-cache"'
[[ "$rs_fl_argv" == *"$rs_fl_want"* ]] && rs_fl_cache=cache
[[ "$rs_fl_argv" == *'GOPROXY="off"'* ]] && rs_fl_offline=offline
ok "codex resume keeps cache flags" "$(field RS-FL flags)|$rs_fl_cache|$rs_fl_offline" "go|cache|offline"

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
(cd "$WS/svc/b" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" WS-CODEX --model test-model "workspace prompt" >/dev/null)
workspace_argv=$(grep 'workspace prompt' "$CODEX_ARGV_LOG")
ok "workspace Codex skips git check" "$([[ $workspace_argv == *--skip-git-repo-check* ]] && echo yes || echo no)" "yes"
(cd "$WS/svc/b" && PATH="$CODEX_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-codex" WS-RESUME --resume S --model test-model "workspace resume" >/dev/null)
workspace_resume_argv=$(grep 'workspace resume' "$CODEX_ARGV_LOG")
ok "workspace Codex resume ordering" "$([[ $workspace_resume_argv == *'--skip-git-repo-check resume S'* && $workspace_resume_argv != *writable_roots* ]] && echo yes || echo no)" "yes"
fresh_argv=$(grep 'fresh prompt' "$CODEX_ARGV_LOG")
ok "repo Codex keeps git check" "$([[ $fresh_argv == *--skip-git-repo-check* ]] && echo yes || echo no)" "no"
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
INSTALLED_ROUTE_BIN="$T/installed-route-bin"; INSTALLED_ROUTE_LIB="$T/installed-route-lib"; mkdir -p "$INSTALLED_ROUTE_BIN" "$INSTALLED_ROUTE_LIB"
cp "$HERE/bin/agent-route" "$HERE/bin/agent-review" "$INSTALLED_ROUTE_BIN/"; cp "$HERE"/lib/* "$INSTALLED_ROUTE_LIB/"
route_record ROUTE-INSTALLED codex 'exit 1'
(cd "$ROUTE_ROOT" && AGENT_KIT_LIB="$INSTALLED_ROUTE_LIB" PATH="$ROUTE_TOOLS:$INSTALLED_ROUTE_BIN:$PATH" agent-review --route ROUTE-INSTALLED "$T/route-findings.md" >/dev/null)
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

rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota >"$T/agy-quota-noallow.out" 2>"$T/agy-quota-noallow.err"); agy_quota_noallow=$?
ok "agy quota needs agents.allowed" "$agy_quota_noallow|$(grep -c 'agent-agy: not in agents.allowed' "$T/agy-quota-noallow.err")|$([[ -e "$AGY_STATE" ]] && echo ran || echo norun)" "3|1|norun"

printf '[agents]\nallowed = ["codex", "agy"]\n' >"$REPO/.agent-kit.toml"

rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota >"$T/agy-quota.out" 2>"$T/agy-quota.err"); agy_quota_status=$?
ok "agy quota prints usage" "$agy_quota_status|$(cmp -s "$T/agy-quota.out" "$AGY_FIXTURE" && echo match || echo nomatch)|$([[ ! -e "$REPO/.agent-runs/--quota.run.json" ]] && echo norun || echo ran)" "0|match|norun"

rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota extra >/dev/null 2>&1); agy_quota_bad1=$?
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota --allow-claude >/dev/null 2>&1); agy_quota_bad2=$?
ok "agy quota rejects extra args" "$agy_quota_bad1|$agy_quota_bad2|$([[ -e "$AGY_STATE" ]] && echo ran || echo norun)" "2|2|norun"

(cd "$REPO" && env SSH_CONNECTION="1.2.3.4 1234 5.6.7.8 22" SSH_CLIENT="1.2.3.4 1234 22" SSH_TTY="/dev/pts/9" SSH_AUTH_SOCK="/tmp/ssh-agent.sock" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota >/dev/null); agy_quota_ssh_status=$?
agy_quota_ssh_check="$(python3 - "$AGY_STATE" <<'PY'
import json, sys
ssh = json.load(open(sys.argv[1], encoding="utf-8"))[-1]["ssh"]
print("|".join("unset" if ssh.get(k) is None else str(ssh.get(k)) for k in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "SSH_AUTH_SOCK")))
PY
)"
ok "agy quota unsets SSH vars" "$agy_quota_ssh_status|$agy_quota_ssh_check" "0|unset|unset|unset|unset"
rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CLAUDE --model claude-opus-5-5-high "p" >"$T/agy-claude.out" 2>"$T/agy-claude.err"); agy_claude=$?
ok "agy launcher refuses claude models" "$agy_claude|$(grep -c 'claude models are reserved for the PM' "$T/agy-claude.err")|$([[ -e "$AGY_STATE" ]] && echo ran || echo norun)" "2|1|norun"

(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CLAUDE-NOFLAG --min-quota 5 --model claude-opus-5-5-high "p" >"$T/agy-claude-noflag.out" 2>"$T/agy-claude-noflag.err"); agy_claude_noflag=$?
ok "agy claude still refused without flag" "$agy_claude_noflag|$(grep -c 'claude models are reserved for the PM' "$T/agy-claude-noflag.err")|$([[ -e "$AGY_STATE" ]] && echo ran || echo norun)" "2|1|norun"

(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-ODD1 --allow-claude --model claude-haiku-5-5 "p" >/dev/null 2>&1); agy_cl_odd1=$?
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-ODD2 --allow-claude --model claude-opus-5-5-xhigh "p" >/dev/null 2>&1); agy_cl_odd2=$?
ok "agy allow-claude rejects odd claude id" "$agy_cl_odd1|$agy_cl_odd2|$([[ -e "$AGY_STATE" ]] && echo ran || echo norun)" "2|2|norun"

(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-BADM1 --model gemini-4-argon-ultra "p" >/dev/null 2>&1); agy_badm1=$?
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-BADM2 --model gpt-4o "p" >/dev/null 2>&1); agy_badm2=$?
ok "agy launcher refuses model outside pattern" "$agy_badm1|$agy_badm2|$([[ -e "$AGY_STATE" ]] && echo ran || echo norun)" "2|2|norun"

(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-BAD-ALLOW1 --allow 'rm -rf *' "p" >/dev/null 2>&1); agy_bada1=$?
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-BAD-ALLOW2 --allow 'a; b' "p" >/dev/null 2>&1); agy_bada2=$?
ok "agy launcher rejects unsafe allow" "$agy_bada1|$agy_bada2|$([[ -e "$AGY_STATE" ]] && echo ran || echo norun)" "2|2|norun"

agy_calls() { python3 -c 'import json,sys,os; print(len(json.load(open(sys.argv[1]))) if os.path.exists(sys.argv[1]) else 0)' "$AGY_STATE"; }
AGY_TEST_BIN="$T/agy-test-bin"; mkdir -p "$AGY_TEST_BIN"
cp "$HERE/bin/agent-agy" "$HERE/bin/agent-run" "$AGY_TEST_BIN/"
rm -f "$EXIT_NOTIFY_LOG"
(cd "$REPO" && env AGY_DENIED=1 AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$AGY_BIN:$EXIT_NOTIFY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" AGY-VERDICT-BLOCKED --auto-resume 0 "prompt" >/dev/null); agy_verdict_blocked=$?
wait_for_file "$EXIT_NOTIFY_LOG" || true
ok "agy blocked pm line and push" "$agy_verdict_blocked|$(grep -c ' worker blocked: sed -n 1p README.md$' "$REPO/build/logs/AGY-VERDICT-BLOCKED.pm")|$(grep -c ' worker exit' "$REPO/build/logs/AGY-VERDICT-BLOCKED.pm" || true)|$(cat "$EXIT_NOTIFY_LOG")" "5|1|0|AGY-VERDICT-BLOCKED worker blocked: sed -n 1p README.md|agent-agy/gemini-4-hydrogen-high|--level|warn"
rm -f "$AGY_STATE" "$EXIT_NOTIFY_LOG"
secret_cmd="curl -s -X POST https://uat.example/login -H 'Authorization: Bearer tok-SEKRET-1' -d '{\"email\":\"a@b.c\" \"password\":\"PW-SEKRET-2\"}'"
(cd "$REPO" && env AGY_DENY_SEQ="$secret_cmd" AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$AGY_BIN:$EXIT_NOTIFY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" AGY-SECRET --auto-resume 0 prompt >/dev/null); ar=$?
wait_for_file "$EXIT_NOTIFY_LOG" || true
ok "agy redacts denied summaries" "$ar|$(grep -l SEKRET "$REPO/build/logs/AGY-SECRET.pm" "$AGENT_RUNS_DIR/AGY-SECRET.run.json" "$REPO/build/logs/AGY-SECRET.out" "$EXIT_NOTIFY_LOG" | wc -l | tr -d ' ')|$(grep -c 'worker blocked: curl' "$REPO/build/logs/AGY-SECRET.pm")" "5|0|1"
MISSING_LIB="$T/missing-redact-lib"; mkdir -p "$MISSING_LIB"; cp "$INSTALLED_LIB"/*.py "$MISSING_LIB/"; rm -f "$MISSING_LIB/redact.py"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_DENY_SEQ="$secret_cmd" AGENT_KIT_LIB="$MISSING_LIB" PATH="$AGY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" AGY-NO-REDACT --auto-resume 0 prompt >/dev/null); ar=$?
ok "agy missing redactor fails closed" "$ar|$(field AGY-NO-REDACT status)" "5|blocked: denied command (redaction unavailable)"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_FIXTURE_REPLAY="$HERE/test/fixtures/agy-ask-noanswer.jsonl" AGY_FIXTURE_MODE=noask AGENT_KIT_LIB="$MISSING_LIB" PATH="$AGY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" AGY-NO-REDACT-PATH --auto-resume 0 prompt >/dev/null); ar=$?
ok "agy missing redactor drops denied path" "$ar|$(field AGY-NO-REDACT-PATH status)" "5|blocked: denied read_file"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_UNKNOWN_COMMAND=1 PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-UNKNOWN --auto-resume 0 prompt >/dev/null); ar=$?
ok "agy extracts command from denial" "$ar|$(field AGY-UNKNOWN status)" "5|blocked: find README.md"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_ASK_NOWAIT=1 PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-NOWAIT prompt >/dev/null); ar=$?
ok "agy no-wait question stops run" "$ar|$(agy_calls)|$(field AGY-NOWAIT status)|$(cat "$REPO/build/logs/AGY-NOWAIT.ask")" "5|1|asked, no answer: q?|q?"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-NOWAIT --resume last a >/dev/null 2>&1); ar=$?
ok "agy resume removes question" "$ar|$([[ -e "$REPO/build/logs/AGY-NOWAIT.ask" ]] && echo exists || echo absent)" "0|absent"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_ASK_STALE=1 PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-STALE-ASK prompt >/dev/null); ar=$?
ok "agy ignores stale question" "$ar|$(field AGY-STALE-ASK status)|$(cat "$REPO/build/logs/AGY-STALE-ASK.ask")" "0|exit 0|old question"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_ASK_SYMLINK="$REPO/build/logs/AGY-STALE-ASK.ask" PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-LINK-ASK prompt >/dev/null); ar=$?
ok "agy ignores symlink question" "$ar|$(field AGY-LINK-ASK status)" "0|exit 0"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-ALLOW-WARN --allow 'curl jq' prompt >/dev/null 2>"$T/allow-warn")
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-ALLOW-OK --allow 'git diff' prompt >/dev/null 2>"$T/allow-ok")
ok "agy warns on combined allow commands" "$(grep -c 'one prefix rule' "$T/allow-warn")|$(grep -c 'one prefix rule' "$T/allow-ok" || true)" "1|0"
rm -f "$EXIT_NOTIFY_LOG"
(cd "$REPO" && env AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$AGY_BIN:$EXIT_NOTIFY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" AGY-VERDICT-CLEAN "prompt" >/dev/null); agy_verdict_clean=$?
wait_for_file "$EXIT_NOTIFY_LOG" || true
ok "agy clean run pm line and push" "$agy_verdict_clean|$(grep -c ' worker exit 0$' "$REPO/build/logs/AGY-VERDICT-CLEAN.pm")|$(grep -c ' worker exit' "$REPO/build/logs/AGY-VERDICT-CLEAN.pm")|$(cat "$EXIT_NOTIFY_LOG")" "0|1|1|AGY-VERDICT-CLEAN exit 0|agent-agy/gemini-4-hydrogen-high|--level|ok"
(cd "$REPO" && env AGY_NO_RESULT=1 AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$AGY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" AGY-VERDICT-NORESULT "prompt" >/dev/null); agy_verdict_noresult=$?
ok "agy no result pm line" "$agy_verdict_noresult|$(grep -c ' worker exit 1$' "$REPO/build/logs/AGY-VERDICT-NORESULT.pm")|$(grep -c ' worker exit 0$' "$REPO/build/logs/AGY-VERDICT-NORESULT.pm" || true)" "1|1|0"
# A run killed at its cap keeps the killed: status and exit 124 even though the log holds a denial.
(cd "$REPO" && env AGY_DENIED=1 AGY_HOLD=1 AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$AGY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" AGY-CAP-KILL --minutes 0 --auto-resume 0 "prompt" >/dev/null 2>&1); agy_cap_kill=$?
ok "agy cap kill keeps killed status" "$agy_cap_kill|$(field AGY-CAP-KILL status | cut -c1-7)|$(grep -c ' worker killed: wall-clock cap 0m reached$' "$REPO/build/logs/AGY-CAP-KILL.pm")|$(grep -c ' worker killed' "$REPO/build/logs/AGY-CAP-KILL.pm")" "124|killed:|1|1"


(cd "$REPO" && env AGY_DENIED=1 PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-DENIED --auto-resume 0 --preset worktree --pnpm "prompt" >/dev/null); agy_denied_status=$?
ok "agy denied exits blocked" "$agy_denied_status|$(field AGY-DENIED status)|$(grep -c 'blocked: sed -n 1p README.md' "$REPO/build/logs/AGY-DENIED.out")|$(PATH="$HERE/bin:$PATH" agent-status AGY-DENIED | grep -c 'blocked: sed -n 1p README.md')" "5|blocked: sed -n 1p README.md|1|1"
agy_preset_check="$(python3 - "$AGY_STATE" <<'PYPRESET'
import json, sys
args = json.load(open(sys.argv[1]))[-1]['argv']
allow = json.loads(args[args.index('--settings')+1])['permissions']['allow']
required = ['git branch --show-current','git rev-parse','find','grep -rn','pwd','pnpm run verify','pnpm run test','pnpm run typecheck','pnpm run lint','pnpm run format','pnpm exec vitest','pnpm exec prettier','bash scripts/check.sh']
assert all('command('+x+')' in allow for x in required)
assert 'command(sed -n)' not in allow and 'command(rg)' not in allow
assert all('*' not in rule and 'git -C' not in rule and not set(rule[8:-1].split()) & {'push','commit','checkout','reset','rm','mv','curl'} for rule in allow)
assert 'Edit with file tools, not sed or python. Explore with read_file and grep. If a command is denied, do not retry it: use another tool or run `agent-ask`.' in args[args.index('-p')+1]
print('ok')
PYPRESET
)"
ok "agy preset rules and preamble" "$agy_preset_check" "ok"
rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-GITC-PRESET --preset worktree --auto-resume 0 "prompt" >/dev/null)
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-GITC-PLAIN --auto-resume 0 "prompt" >/dev/null)
agy_gitc_check="$(python3 - "$AGY_STATE" <<'PYGITC'
import json, sys
records = json.load(open(sys.argv[1], encoding="utf-8"))
with_preset = records[-2]["argv"]
without = records[-1]["argv"]
with_prompt = with_preset[with_preset.index("-p") + 1]
without_prompt = without[without.index("-p") + 1]
print("ok" if "Do not run `git -C`; " in with_prompt and "Do not run `git -C`" in without_prompt else "bad")
PYGITC
)"
ok "agy preamble forbids git -C" "$agy_gitc_check" "ok"
rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" T9 --auto-resume 0 "prompt" >/dev/null)
agy_brief_check="$(python3 - "$AGY_STATE" <<'PYBRIEF'
import json, sys
args = json.load(open(sys.argv[1], encoding="utf-8"))[-1]["argv"]
allow = json.loads(args[args.index("--settings") + 1])["permissions"]["allow"]
prompt = args[args.index("-p") + 1]
want = "Run Verify only with `agent-brief verify T9` (all) or `agent-brief verify T9 <n>` (one command); never cd, --dir or -C."
print("|".join(["yes" if "command(agent-brief verify T9)" in allow else "no",
                "yes" if want in prompt else "no"]))
PYBRIEF
)"
ok "agy adds brief verify rule" "$agy_brief_check" "yes|yes"
rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-NOBRIEF --auto-resume 0 "prompt" >/dev/null)
agy_nobrief_check="$(python3 - "$AGY_STATE" <<'PYNOBRIEF'
import json, sys
args = json.load(open(sys.argv[1], encoding="utf-8"))[-1]["argv"]
allow = json.loads(args[args.index("--settings") + 1])["permissions"]["allow"]
prompt = args[args.index("-p") + 1]
print("|".join(["no" if not any("agent-brief verify" in rule for rule in allow) else "yes",
                "yes" if "agent-brief verify" in prompt else "no"]))
PYNOBRIEF
)"
ok "agy no brief no verify rule" "$agy_nobrief_check" "no|no"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-DENIED --resume last "resume" >/dev/null 2>"$T/agy-denied-resume.err"); agy_denied_resume=$?
ok "agy denied resume reports command" "$agy_denied_resume|$(grep -c 'agent-agy: previous run denied: sed -n 1p README.md' "$T/agy-denied-resume.err")" "0|1"
ok "agy clean resume ignores earlier denial" "$agy_denied_resume|$(field AGY-DENIED status)|$(grep -c '^--- agent-run resume ' "$REPO/build/logs/AGY-DENIED.log")|$(grep -c 'blocked:' "$REPO/build/logs/AGY-DENIED.out")" "0|exit 0|1|0"

# Auto-resume scenarios each start with an empty call log.
rm -f "$AGY_STATE" "$EXIT_NOTIFY_LOG"
(cd "$REPO" && env AGY_DENY_FIRST=1 AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$AGY_BIN:$EXIT_NOTIFY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" AGY-AUTO-FIRST "prompt" >/dev/null); ar=$?
wait_for_file "$EXIT_NOTIFY_LOG" || true
ar_args="$(python3 - "$AGY_STATE" <<'PY'
import json,sys
a=json.load(open(sys.argv[1]))[1]['argv']
print('ok' if a[a.index('--conversation')+1]=='4e14eebf-6024-4fed-b2d8-2a7cc0c4a947' and 'sed -n 1p README.md' in a[1] and 'Edit with file tools' in a[1] and 'agent-ask AGY-AUTO-FIRST --inbox' in a[1] else 'bad')
PY
)"
ok "agy auto-resume continues after denial" "$ar|$(agy_calls)|$ar_args|$(grep -c ' worker blocked: sed -n 1p README.md (auto-resume 1/2)$' "$REPO/build/logs/AGY-AUTO-FIRST.pm")|$(grep -c ' worker exit 0$' "$REPO/build/logs/AGY-AUTO-FIRST.pm")|$(wc -l < "$EXIT_NOTIFY_LOG" | tr -d ' ')|$(cat "$EXIT_NOTIFY_LOG")|$(field AGY-AUTO-FIRST status)|$(field AGY-AUTO-FIRST capMinutes)|$(grep -c '^--- agent-run resume ' "$REPO/build/logs/AGY-AUTO-FIRST.log")|$(grep -c "requests=3 prompt=360 cached=283 output=102 reasoning=36" "$REPO/build/logs/AGY-AUTO-FIRST.out")" "0|2|ok|1|1|1|AGY-AUTO-FIRST exit 0|agent-agy/gemini-4-hydrogen-high|--level|ok|exit 0|20|1|1"
agy_resume_prompt="$(python3 - "$AGY_STATE" <<'PYRESUMEPROMPT'
import json, sys
a = json.load(open(sys.argv[1]))[1]['argv']
print('ok' if 'Your last action was denied by policy:' in a[a.index('-p') + 1] and 'agent-ask AGY-AUTO-FIRST --no-wait' in a[a.index('-p') + 1] and 'then end the run.' in a[a.index('-p') + 1] and 'Your last shell command was denied by policy' not in a[a.index('-p') + 1] else 'bad')
PYRESUMEPROMPT
)"
ok "agy resume prompt says action" "$agy_resume_prompt" "ok"
AGY_REFUSE_BIN="$T/agy-refuse-bin"; mkdir -p "$AGY_REFUSE_BIN"
cat >"$AGY_REFUSE_BIN/agent-run" <<'EOF'
#!/usr/bin/env bash
if [[ -f "$AGY_STATE" ]]; then exit 75; fi
exec "$AGY_REAL_RUN" "$@"
EOF
chmod +x "$AGY_REFUSE_BIN/agent-run"
rm -f "$AGY_STATE" "$EXIT_NOTIFY_LOG"
(cd "$REPO" && env AGY_DENY_FIRST=1 AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGY_REAL_RUN="$HERE/bin/agent-run" PATH="$AGY_BIN:$EXIT_NOTIFY_BIN:$AGY_REFUSE_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" AGENT_KIT_LIB="$INSTALLED_LIB" "$AGY_TEST_BIN/agent-agy" AGY-AUTO-REFUSE "prompt" >/dev/null); ar=$?
wait_for_file "$EXIT_NOTIFY_LOG" || true
ok "agy auto-resume refused resume keeps verdict" "$ar|$(field AGY-AUTO-REFUSE status)|$(grep -c ' worker blocked: sed -n 1p README.md$' "$REPO/build/logs/AGY-AUTO-REFUSE.pm")|$(wc -l < "$EXIT_NOTIFY_LOG" | tr -d ' ')" "5|blocked: sed -n 1p README.md|1|1"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_DENY_DONE=1 PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-AUTO-DONE "prompt" >/dev/null); ar=$?
ar_done="$(python3 - "$AGY_STATE" <<'PYDONE'
import json,sys
a=json.load(open(sys.argv[1]))[1]['argv']
print('ok' if 'bash -n bin/agent-agy' in a[1] else 'bad')
PYDONE
)"
ok "agy auto-resume names done-state denial" "$ar|$(agy_calls)|$(grep -c ' worker blocked: bash -n bin/agent-agy (auto-resume 1/2)$' "$REPO/build/logs/AGY-AUTO-DONE.pm")|$ar_done" "0|2|1|ok"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_DENY_OTHER=1 PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-OTHER --auto-resume 0 "prompt" >/dev/null); ar=$?
ok "agy non-command denial ignores earlier command" "$ar|$(field AGY-OTHER status)" "5|blocked: denied other"
AGY_ASK_FIXTURE="$HERE/test/fixtures/agy-ask-noanswer.jsonl"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_FIXTURE_REPLAY="$AGY_ASK_FIXTURE" AGY_FIXTURE_MODE=noask PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-READFILE --auto-resume 0 "prompt" >/dev/null); ar=$?
ok "agy read_file denial names path" "$ar|$(field AGY-READFILE status)|$(grep -c 'blocked: denied read_file: ~/.config/mise/config.toml' "$REPO/build/logs/AGY-READFILE.out")|$(tail -1 "$REPO/build/logs/AGY-READFILE.pm" | sed 's/^.* worker/worker/')" "5|blocked: denied read_file: ~/.config/mise/config.toml|1|worker blocked: denied read_file: ~/.config/mise/config.toml"
rm -f "$AGY_STATE" "$EXIT_NOTIFY_LOG"
(cd "$REPO" && env AGY_FIXTURE_REPLAY="$AGY_ASK_FIXTURE" AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$AGY_BIN:$EXIT_NOTIFY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" OTP-0-fix3 "prompt" >/dev/null); ar=$?
wait_for_file "$EXIT_NOTIFY_LOG" || true
agy_ask_q='Should verify commands be prefixed with cd wt/web-app@task-OTP-0/web-app && or run directly?'
ok "agy unanswered ask status" "$ar|$(agy_calls)|$(field OTP-0-fix3 status)|$(grep -cF "asked, no answer: $agy_ask_q" "$REPO/build/logs/OTP-0-fix3.out")|$(tail -1 "$REPO/build/logs/OTP-0-fix3.pm" | sed 's/^[^ ]* //' | cut -c1-31)|$(cut -d'|' -f1 "$EXIT_NOTIFY_LOG")" "5|1|asked, no answer: $agy_ask_q|1|worker asked, no answer: Should|OTP-0-fix3 worker asked, no answer: $agy_ask_q"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_FIXTURE_REPLAY="$AGY_ASK_FIXTURE" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" OTP-0-fix3 "prompt" >/dev/null); agy_ask_resume_status="$(field OTP-0-fix3 status)"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" OTP-0-fix3 --resume last "yes, prefix with cd" >/dev/null 2>"$T/agy-ask-resume.err"); ar=$?
ok "agy resume last names unanswered ask" "$agy_ask_resume_status|$ar|$(grep -cF "agent-agy: previous run asked, no answer: $agy_ask_q" "$T/agy-ask-resume.err")" "asked, no answer: $agy_ask_q|0|1"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_FIXTURE_REPLAY="$AGY_ASK_FIXTURE" AGY_FIXTURE_MODE=askcmd PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" OTP-0-fix3 "prompt" >/dev/null); ar=$?
ok "agy ask with command denial no resume" "$ar|$(agy_calls)|$(field OTP-0-fix3 status)" "5|1|blocked: sed -n 1p README.md (asked, no answer: $agy_ask_q)"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_FIXTURE_REPLAY="$AGY_ASK_FIXTURE" AGY_FIXTURE_MODE=emptystep PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-EMPTY-STEP --auto-resume 0 "prompt" >/dev/null); ar=$?
ok "agy denied path survives empty step" "$ar|$(field AGY-EMPTY-STEP status)" "5|blocked: denied read_file: ~/.config/mise/config.toml"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_FIXTURE_REPLAY="$AGY_ASK_FIXTURE" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" OTHER-ID "prompt" >/dev/null); ar=$?
ok "agy ask for other ID ignored" "$ar|$(field OTHER-ID status)" "5|blocked: denied read_file: ~/.config/mise/config.toml"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_FIXTURE_REPLAY="$AGY_ASK_FIXTURE" AGY_FIXTURE_MODE=answered PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" OTP-0-fix3 --auto-resume 0 "prompt" >/dev/null); ar=$?
ok "agy ask answered not flagged" "$ar|$(field OTP-0-fix3 status)" "5|blocked: denied read_file: ~/.config/mise/config.toml"
rm -f "$AGY_STATE" "$EXIT_NOTIFY_LOG"
(cd "$REPO" && env AGY_DENIED=1 AGENT_NOTIFY=1 AGENT_NOTIFY_PLATFORM=none EXIT_NOTIFY_LOG="$EXIT_NOTIFY_LOG" AGENT_KIT_LIB="$INSTALLED_LIB" PATH="$AGY_BIN:$EXIT_NOTIFY_BIN:$AGY_TEST_BIN:$HERE/bin:$PATH" "$AGY_TEST_BIN/agent-agy" AGY-AUTO-REPEAT "prompt" >/dev/null); ar=$?
wait_for_file "$EXIT_NOTIFY_LOG" || true
ok "agy auto-resume stops on repeat denial" "$ar|$(agy_calls)|$(field AGY-AUTO-REPEAT status)|$(wc -l < "$EXIT_NOTIFY_LOG" | tr -d ' ')" "5|2|blocked: sed -n 1p README.md|1"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_DENY_SEQ='cmd one,cmd two,cmd three,cmd four' PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-AUTO-CAP "prompt" >/dev/null); ar=$?
ok "agy auto-resume caps at limit" "$ar|$(agy_calls)|$(grep -c ' (auto-resume 1/2)$' "$REPO/build/logs/AGY-AUTO-CAP.pm")|$(grep -c ' (auto-resume 2/2)$' "$REPO/build/logs/AGY-AUTO-CAP.pm")|$(tail -1 "$REPO/build/logs/AGY-AUTO-CAP.pm" | sed 's/^.* worker/worker/')" "5|3|1|1|worker blocked: cmd three"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_DENIED=1 PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-AUTO-OFF --auto-resume 0 "prompt" >/dev/null); ar=$?
ok "agy auto-resume off" "$ar|$(agy_calls)" "5|1"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_DENY_NORESULT=1 PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-AUTO-NOCID "prompt" >/dev/null); ar=$?
ok "agy auto-resume needs conversation" "$ar|$(agy_calls)" "5|1"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_DENY_FIRST=1 PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-AUTO-TIME1 --minutes 1 "prompt" >/dev/null 2>"$T/agy-time.err"); ar=$?
ar_time="$ar|$(agy_calls)|$(grep -c 'auto-resume skipped: under 2 min left' "$T/agy-time.err")"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGY_DENY_FIRST=1 PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-AUTO-TIME20 --minutes 20 "prompt" >/dev/null); ar=$?
ar_timeout="$(python3 -c 'import json,sys; a=json.load(open(sys.argv[1]))[1]["argv"]; print(a[a.index("--print-timeout")+1])' "$AGY_STATE")"
case "$ar_timeout" in 19m|20m) ar_timeout=ok;; esac
ok "agy auto-resume time budget" "$ar_time|$ar|$(agy_calls)|$ar_timeout" "5|1|1|0|2|ok"
rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-AUTO-BAD1 --auto-resume x "prompt" >/dev/null 2>&1); ar1=$?
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-AUTO-BAD2 --auto-resume 6 "prompt" >/dev/null 2>&1); ar2=$?
ok "agy auto-resume rejects bad value" "$ar1|$ar2|$(agy_calls)" "2|2|0"
printf '[agents]\nallowed = ["codex", "agy"]\n[agy]\nallow = ["npm test", "make check"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-CONFIG "prompt" >/dev/null); ar=$?
ar_config="$(cd "$REPO" && PATH="$HERE/bin:$PATH" agent-kit config agy.allow | tr '\n' '|')"
ar_rules="$(python3 - "$AGY_STATE" <<'PY'
import json,sys
a=json.load(open(sys.argv[1]))[-1]['argv']; rules=json.loads(a[a.index('--settings')+1])['permissions']['allow']
print('ok' if 'command(npm test)' in rules and 'command(make check)' in rules else 'bad')
PY
)"
ok "agy config allow rules" "$ar|$ar_config|$ar_rules" "0|npm test|make check||ok"
printf '[agents]\nallowed = ["codex", "agy"]\n[agy]\nallow = ["a; b"]\n' >"$REPO/.agent-kit.toml"
rm -f "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-CONFIG-BAD "prompt" >/dev/null 2>&1); ar=$?
printf '[agents]\nallowed = ["codex", "agy"]\n[agy]\nallow = ["a\\nb"]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-CONFIG-NEWLINE "prompt" >/dev/null 2>&1); ar_newline=$?
printf '[agents]\nallowed = ["codex", "agy"]\n[agy]\nallow = [""]\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" "$HERE/bin/agent-agy" AGY-CONFIG-EMPTY "prompt" >/dev/null 2>&1); ar_empty=$?
(cd "$REPO" && PATH="$HERE/bin:$PATH" agent-kit config --dump >/dev/null 2>&1); ar_dump=$?
ok "agy config allow rejects unsafe" "$ar|$ar_newline|$ar_empty|$ar_dump|$(agy_calls)" "2|2|2|2|0"
printf '[agents]\nallowed = ["codex", "agy"]\n' >"$REPO/.agent-kit.toml"

(cd "$REPO" && env SSH_CONNECTION="1.2.3.4 1234 5.6.7.8 22" SSH_CLIENT="1.2.3.4 1234 22" SSH_TTY="/dev/pts/9" SSH_AUTH_SOCK="/tmp/ssh-agent.sock" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-FLAGS --model gemini-4-hydrogen-high --effort high --minutes 15 --role review --allow "npm test" "headless prompt" >/dev/null); agy_flags_status=$?
agy_flags_check="$(python3 - "$AGY_STATE" <<'PY'
import json, sys
rec = json.load(open(sys.argv[1], encoding="utf-8"))[-1]
argv = rec["argv"]
def val(flag):
    i = argv.index(flag)
    return argv[i + 1]
has_p = argv[0] == "-p" and "headless prompt\n\nRun at most one agent-ask AGY-FLAGS --inbox per major step" in argv[1]
flags_ok = (
    has_p
    and val("--model") == "gemini-4-hydrogen-high"
    and val("--effort") == "high"
    and val("--mode") == "accept-edits"
    and val("--output-format") == "stream-json"
    and val("--print-timeout") == "15m"
)
print("ok" if flags_ok else f"bad:{argv}")
PY
)"
ok "agy launcher passes headless flags" "$agy_flags_status|$agy_flags_check|$(field AGY-FLAGS agent)|$(field AGY-FLAGS model)|$(field AGY-FLAGS effort)|$(field AGY-FLAGS capMinutes)|$(field AGY-FLAGS role)" "0|ok|agy|gemini-4-hydrogen-high|high|15|review"

agy_ssh_check="$(python3 - "$AGY_STATE" <<'PY'
import json, sys
ssh = json.load(open(sys.argv[1], encoding="utf-8"))[-1]["ssh"]
print("|".join("unset" if ssh.get(k) is None else str(ssh.get(k)) for k in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "SSH_AUTH_SOCK")))
PY
)"
ok "agy launcher unsets SSH vars" "$agy_ssh_check" "unset|unset|unset|unset"

agy_allow_check="$(python3 - "$AGY_STATE" <<'PY'
import json, sys
argv = json.load(open(sys.argv[1], encoding="utf-8"))[-1]["argv"]
settings = json.loads(argv[argv.index("--settings") + 1])
allow = settings["permissions"]["allow"]
expected = [
    f"command({w})" for w in [
        "git status", "git diff", "git log", "git show", "git ls-files",
        "ls", "cat", "head", "tail", "wc", "grep",
        "agent-ask", "agent-status", "node --test",
        "bash test/run.sh", "bash test/forge.sh", "bash test/cache.sh",
        "bash test/task-ws.sh", "bash test/gitlab.sh",
        "npm test",
    ]
]
no_star = all("*" not in item for item in allow)
print("ok" if allow == expected and no_star else f"bad:{allow}")
PY
)"
ok "agy launcher passes allow rules" "$agy_allow_check" "ok"

(cd "$REPO" && env AGY_CONV_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-RES "first turn" >/dev/null)
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-RES --resume last "second turn" >/dev/null); agy_res_status=$?
agy_res_conv="$(python3 - "$AGY_STATE" <<'PY'
import json, sys
argv = json.load(open(sys.argv[1], encoding="utf-8"))[-1]["argv"]
print(argv[argv.index("--conversation") + 1] if "--conversation" in argv else "missing")
PY
)"
agy_res_count_before="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-NORES --resume last "no turn" >/dev/null 2>&1); agy_nores_status=$?
agy_res_count_after="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")"
ok "agy launcher resume last" "$agy_res_status|$agy_res_conv|$agy_nores_status|$((agy_res_count_after - agy_res_count_before))" "0|aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee|2|0"

# An agy record from another repo must not carry its model, effort or cap into this repo's resume.
printf '{"event":"result","result":{"conversation_id":"bbbbbbbb-cccc-dddd-eeee-ffffffffffff"}}\n' >"$REPO/build/logs/AGY-OTHER.log"
registry_other_repo AGY-OTHER model=claude-opus-5-5-high effort=high capMinutes=9
agy_other_count_before="$(python3 -c 'import json,sys,os; print(len(json.load(open(sys.argv[1]))) if os.path.exists(sys.argv[1]) else 0)' "$AGY_STATE")"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-OTHER --resume last "p" >/dev/null 2>"$T/resume-agy-other.err"); agy_other_status=$?
agy_other_argv="$(python3 - "$AGY_STATE" "$agy_other_count_before" <<'PY'
import json, sys
argv = json.load(open(sys.argv[1], encoding="utf-8"))[int(sys.argv[2])]["argv"]
parts = []
parts.append("default-model" if argv[argv.index("--model") + 1] == "gemini-4-hydrogen-high" else "carried-model")
parts.append("no-effort" if "--effort" not in argv else "carried-effort")
parts.append("conv" if argv[argv.index("--conversation") + 1] == "bbbbbbbb-cccc-dddd-eeee-ffffffffffff" else "bad-conv")
print("|".join(parts))
PY
)"
ok "agy resume ignores registry from other repo" "$agy_other_status|$agy_other_argv|$(field AGY-OTHER model)|$(field AGY-OTHER capMinutes)|$(grep -c "^agent-agy: ignoring registry of AGY-OTHER from another repo ($T/other-repo)$" "$T/resume-agy-other.err")" "0|default-model|no-effort|conv|gemini-4-hydrogen-high|20|1"

(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-BADRES1 --resume not-a-uuid "p" >/dev/null 2>&1); agy_badres1=$?
agy_badres_before="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-BADRES2 --resume ------------------------------------ "p" >/dev/null 2>&1); agy_badres2=$?
agy_res_count_bad="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")"
ok "agy launcher resume bad id" "$agy_badres1|$agy_badres2|$((agy_res_count_bad - agy_badres_before))" "2|2|0"

(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-OUT "out prompt" >/dev/null)
agy_out_lines="$(tr '\n' '|' <"$REPO/build/logs/AGY-OUT.out")"
ok "agy launcher writes out and usage" "$agy_out_lines" "Final agy answer|usage: model=gemini-4-hydrogen-high provider=google requests=2 prompt=350 cached=280 output=100 reasoning=35|"

AGY_PWN="$T/agy-pwned"
agy_tricky_prompt="\$(touch $AGY_PWN) \"double\" 'single'"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-PROMPT "$agy_tricky_prompt" >/dev/null)
agy_prompt_check="$(python3 - "$AGY_STATE" "$agy_tricky_prompt" <<'PY'
import json, sys
argv = json.load(open(sys.argv[1], encoding="utf-8"))[-1]["argv"]
want = "Edit with file tools, not sed or python. Explore with read_file and grep. If a command is denied, do not retry it: use another tool or run `agent-ask`.\nDo not probe for tools with which or command -v; run the command you need directly. Run one-line commands only, no \\ line continuations.\nDo not run `git -C`; your branch is checked by the PM. Run commands from the current directory only.\n\n" + sys.argv[2] + "\n\nRun at most one agent-ask AGY-PROMPT --inbox per major step (new notes = instructions); if a question is open, end the run.\nMissing information? Run: agent-ask AGY-PROMPT --no-wait \"<question>\", then end the run unless a task step can still be done without the answer. Never poll for an answer or use manage_task to check agent-ask.\nLarge output (JSON, logs, long lists): filter it with a short python3 or jq command that prints only what you need; never read it raw.\nDo not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl.\nReading code: locate with grep -n (or rg -n) first, then read at most about 150 lines per sed -n range; never cat a file over 16 KB.\nBefore writing new code, reuse what the repo, the standard library or the platform already provides; write the minimum the brief needs, never cutting validation, error handling or tests."
print("ok" if argv[0] == "-p" and argv[1] == want and argv[2] == "--model" else f"bad:{argv[:3]}")
PY
)"
ok "agy launcher prompt stays one argument" "$agy_prompt_check|$([[ -e "$AGY_PWN" ]] && echo pwned || echo safe)" "ok|safe"

(cd "$REPO" && env AGY_NO_RESULT=1 PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-NORESULT "crash prompt" >/dev/null 2>&1); agy_noresult_status=$?
ok "agy launcher no result event fails" "$([[ $agy_noresult_status -ne 0 ]] && echo nonzero || echo zero)|$(cat "$REPO/build/logs/AGY-NORESULT.out")" "nonzero|agy: no result event"

(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-OK --allow-claude --model claude-opus-5-5-high "claude prompt" >"$T/agy-cl-ok.out" 2>"$T/agy-cl-ok.err"); agy_cl_ok_status=$?
agy_cl_ok_model="$(python3 - "$AGY_STATE" <<'PY'
import json, sys
recs = json.load(open(sys.argv[1], encoding="utf-8"))
last = recs[-1]["argv"]
print(last[last.index("--model") + 1] if "--model" in last else "missing")
PY
)"
ok "agy allow-claude ok runs agy" "$agy_cl_ok_status|$agy_cl_ok_model|$(grep -c 'agent-agy: Claude pool ok (weekly=100% five-hour=100%)' "$T/agy-cl-ok.err")" "0|claude-opus-5-5-high|1"

AGY_LOW_W="$T/agy-usage-low-w.txt"
printf "Claude and GPT models\tWeekly Limit Remaining\t15%%\t2026-11-13T06:52:21Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%%\t2026-11-06T11:52:21Z\n" >"$AGY_LOW_W"
agy_recs_before="$(python3 -c 'import json,sys,os; print(len(json.load(open(sys.argv[1])))) if os.path.exists(sys.argv[1]) else print(0)' "$AGY_STATE")"
(cd "$REPO" && env AGY_USAGE_FIXTURE="$AGY_LOW_W" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-LOW-W --allow-claude --model claude-opus-5-5-high "p" >"$T/agy-cl-low-w.out" 2>"$T/agy-cl-low-w.err"); agy_cl_low_w_status=$?
agy_non_usage_seen="$(python3 - "$AGY_STATE" "$agy_recs_before" <<'PY'
import json, sys
recs = json.load(open(sys.argv[1], encoding="utf-8"))[int(sys.argv[2]):]
non_usage = [r for r in recs if not (len(r["argv"]) >= 2 and r["argv"][0] == "-p" and r["argv"][1] == "/usage")]
print(len(non_usage))
PY
)"
ok "agy allow-claude low weekly blocks" "$agy_cl_low_w_status|$agy_non_usage_seen|$(grep -c 'agent-agy: Claude pool low (weekly=15% five-hour=100%, min=20%): use real Claude' "$T/agy-cl-low-w.err")" "4|0|1"

AGY_LOW_F="$T/agy-usage-low-f.txt"
printf "Claude and GPT models\tWeekly Limit Remaining\t100%%\t2026-11-13T06:52:21Z\nClaude and GPT models\tFive Hour Limit Remaining\t19%%\t2026-11-06T11:52:21Z\n" >"$AGY_LOW_F"
(cd "$REPO" && env AGY_USAGE_FIXTURE="$AGY_LOW_F" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-LOW-F --allow-claude --model claude-opus-5-5-high "p" >"$T/agy-cl-low-f.out" 2>"$T/agy-cl-low-f.err"); agy_cl_low_f_status=$?
AGY_EXACT_F="$T/agy-usage-exact-f.txt"
printf "Claude and GPT models\tWeekly Limit Remaining\t100%%\t2026-11-13T06:52:21Z\nClaude and GPT models\tFive Hour Limit Remaining\t20%%\t2026-11-06T11:52:21Z\n" >"$AGY_EXACT_F"
(cd "$REPO" && env AGY_USAGE_FIXTURE="$AGY_EXACT_F" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-EXACT-F --allow-claude --model claude-opus-5-5-high "p" >/dev/null 2>&1); agy_cl_exact_f_status=$?
ok "agy allow-claude low five-hour blocks" "$agy_cl_low_f_status|$(grep -c 'agent-agy: Claude pool low (weekly=100% five-hour=19%, min=20%): use real Claude' "$T/agy-cl-low-f.err")|$agy_cl_exact_f_status" "4|1|0"

AGY_NO_CL="$T/agy-usage-no-cl.txt"
printf "Gemini Models\tWeekly Limit Remaining\t99%%\t2026-11-13T05:56:41Z\nGemini 4 Argon\tGemini 4 Argon Weekly Limit\t87%%\t2026-11-13T06:00:15Z\n" >"$AGY_NO_CL"
(cd "$REPO" && env AGY_USAGE_FIXTURE="$AGY_NO_CL" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-MISS --allow-claude --model claude-opus-5-5-high "p" >"$T/agy-cl-miss.out" 2>"$T/agy-cl-miss.err"); agy_cl_miss_status=$?
ok "agy allow-claude missing row blocks" "$agy_cl_miss_status|$(grep -c 'agent-agy: Claude pool low (weekly=?% five-hour=n/a, min=20%): use real Claude' "$T/agy-cl-miss.err")" "4|1"

(cd "$REPO" && env AGY_USAGE_EXIT=1 PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-FAIL --allow-claude --model claude-opus-5-5-high "p" >"$T/agy-cl-fail.out" 2>"$T/agy-cl-fail.err"); agy_cl_fail_status=$?
ok "agy allow-claude usage failure blocks" "$agy_cl_fail_status|$(grep -c 'agent-agy: Claude pool low (weekly=?% five-hour=n/a, min=20%): use real Claude' "$T/agy-cl-fail.err")" "4|1"

AGY_QUOTA_40="$T/agy-usage-40.txt"
printf "Claude and GPT models\tWeekly Limit Remaining\t40%%\t2026-11-13T06:52:21Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%%\t2026-11-06T11:52:21Z\n" >"$AGY_QUOTA_40"
(cd "$REPO" && env AGY_USAGE_FIXTURE="$AGY_QUOTA_40" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-MQ50 --allow-claude --min-quota 50 --model claude-opus-5-5-high "p" >"$T/agy-cl-mq50.out" 2>"$T/agy-cl-mq50.err"); agy_cl_mq50_status=$?
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-MQBAD --allow-claude --min-quota abc --model claude-opus-5-5-high "p" >/dev/null 2>&1); agy_cl_mqbad_status=$?
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CL-MQBIG --allow-claude --min-quota 18446744073709551716 --model claude-opus-5-5-high "p" >/dev/null 2>&1); agy_cl_mqbig_status=$?
ok "agy allow-claude min-quota override" "$agy_cl_mq50_status|$(grep -c 'agent-agy: Claude pool low (weekly=40% five-hour=100%, min=50%): use real Claude' "$T/agy-cl-mq50.err")|$agy_cl_mqbad_status|$agy_cl_mqbig_status" "4|1|2|2"

agy_recs_gem_before="$(python3 -c 'import json,sys,os; print(len(json.load(open(sys.argv[1])))) if os.path.exists(sys.argv[1]) else print(0)' "$AGY_STATE")"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-GEM-FLAG --allow-claude --model gemini-4-argon-medium "gemini prompt" >/dev/null); agy_gem_flag_status=$?
agy_gem_usage_calls="$(python3 - "$AGY_STATE" "$agy_recs_gem_before" <<'PY'
import json, sys
recs = json.load(open(sys.argv[1], encoding="utf-8"))[int(sys.argv[2]):]
usage_calls = [r for r in recs if len(r["argv"]) >= 2 and r["argv"][0] == "-p" and r["argv"][1] == "/usage"]
print(len(usage_calls))
PY
)"
ok "agy allow-claude gemini skips quota" "$agy_gem_flag_status|$agy_gem_usage_calls" "0|0"

INSTALLED_AGY_BIN="$T/installed-agy-bin"; INSTALLED_AGY_LIB="$T/installed-agy-lib"
mkdir -p "$INSTALLED_AGY_BIN" "$INSTALLED_AGY_LIB"
cp "$HERE/bin/agent-agy" "$INSTALLED_AGY_BIN/agent-agy"
chmod +x "$INSTALLED_AGY_BIN/agent-agy"
rm -rf "$HERE/lib/__pycache__"
cp "$HERE"/lib/* "$INSTALLED_AGY_LIB/"
(cd "$REPO" && env AGENT_KIT_LIB="$INSTALLED_AGY_LIB" PATH="$AGY_BIN:$INSTALLED_AGY_BIN:$HERE/bin:$PATH" "$INSTALLED_AGY_BIN/agent-agy" AGY-INSTALLED --model gpt-oss-120b-medium "installed prompt" >/dev/null); agy_inst_status=$?
(cd "$REPO" && env AGENT_KIT_LIB="$INSTALLED_AGY_LIB" PATH="$AGY_BIN:$INSTALLED_AGY_BIN:$HERE/bin:$PATH" "$INSTALLED_AGY_BIN/agent-agy" --quota >"$T/installed-quota.out"); agy_inst_quota_status=$?
if (( agy_inst_quota_status != 0 )) || ! cmp -s "$T/installed-quota.out" "$AGY_FIXTURE"; then agy_inst_status=1; fi
(cd "$REPO" && env AGY_DENIED=1 AGENT_KIT_LIB="$INSTALLED_AGY_LIB" PATH="$AGY_BIN:$INSTALLED_AGY_BIN:$HERE/bin:$PATH" "$INSTALLED_AGY_BIN/agent-agy" AGY-INSTALLED-DENIED --auto-resume 0 "installed prompt" >/dev/null); agy_inst_denied=$?
ok "agy installed denied" "$agy_inst_denied|$(field AGY-INSTALLED-DENIED status)" "5|blocked: sed -n 1p README.md"
ok "agy installed blocked pm line" "$(grep -c ' worker blocked: sed -n 1p README.md$' "$REPO/build/logs/AGY-INSTALLED-DENIED.pm")|$(grep -c ' worker exit' "$REPO/build/logs/AGY-INSTALLED-DENIED.pm" || true)" "1|0"
ok "agy launcher installed copy" "$agy_inst_status|$([[ ! -e "$T/lib" ]] && echo nolib)|$(tail -1 "$REPO/build/logs/AGY-INSTALLED.out")" "0|nolib|usage: model=gpt-oss-120b-medium provider=google requests=2 prompt=350 cached=280 output=100 reasoning=35"

exit $FAIL
