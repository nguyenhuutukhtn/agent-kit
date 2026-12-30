#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Shell tests for agent-agy account rotation (fake agy, no real login, temp dirs only).
# Usage: bash test/agy-accounts.sh
export AGENT_KIT_NO_ADDENDUM=1  # launchers skip the registry prompt addendum (tested in test/addendum.sh)
export AGENT_AGY_NO_MODEL_CHECK=1
export AGENT_NOTIFY_CHILD_TIMEOUT=0.2
export AGENT_RUN_WATCHDOG_INTERVAL=0.05
export AGENT_RUN_NETWATCH_INTERVAL=0.02
# Python's locale coercion injects LC_CTYPE when LANG is unset, which would make the recorded child
# environment depend on the caller's shell; pin a locale so both arms of the default-env case match.
export LANG="${LANG:-C.UTF-8}"
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
mkdir -p "$HOME"
export AGENT_RUNS_DIR="$T/runs"
unset AGENT_AGY_ACCOUNTS_DIR AGENT_KIT_LIB GIT_CONFIG_GLOBAL AGENT_REAL_HOME
unset AGY_USAGE_FIXTURE AGY_FAIL_HOME AGY_DROP_TEXT AGY_CONV_ID AGY_RESP
AGY_BIN="$T/agy-bin"; mkdir -p "$AGY_BIN"
export AGY_STATE="$T/agy-state.json"

FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok $1"; else echo "FAIL $1: $2 != $3"; FAIL=1; fi; }
calls() { python3 -c 'import json,os,sys; print(len(json.load(open(sys.argv[1]))) if os.path.exists(sys.argv[1]) else 0)' "$AGY_STATE"; }
count_lines() { grep -c "$1" "$2" 2>/dev/null || true; }
launch_model() { local env_args=() arg; for arg in "$@"; do case "$arg" in *=*) env_args+=("$arg") ;; *) break ;; esac; done; (cd "$REPO" && env -u AGENT_AGY_NO_MODEL_CHECK "${env_args[@]+"${env_args[@]}"}" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" "${@:${#env_args[@]}+1}"); }

# Fake agy: records argv plus the environment an account needs, answers /usage from $HOME/usage.txt
# (else $AGY_USAGE_FIXTURE), and emits stream-json like the real CLI. AGY_FAIL_HOME makes the run on
# that one account end without a result event after dropping its quota to AGY_DROP_TEXT.
cat >"$AGY_BIN/agy" <<'EOF'
#!/usr/bin/env python3
import json, os, sys

state_path = os.environ["AGY_STATE"]
try:
    with open(state_path, encoding="utf-8") as handle:
        records = json.load(handle)
except (OSError, ValueError):
    records = []
keys = ("HOME", "PATH", "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "SSH_AUTH_SOCK",
        "AGENT_RUNS_DIR", "AGENT_KIT_LIB", "GIT_CONFIG_GLOBAL", "AGENT_REAL_HOME",
        "GOMODCACHE", "GOPROXY", "GOFLAGS", "GONOPROXY", "GOPRIVATE")
records.append({"argv": sys.argv[1:], "env": {key: os.environ.get(key) for key in keys}})
with open(state_path, "w", encoding="utf-8") as handle:
    json.dump(records, handle)

args = sys.argv[1:]
home = os.environ.get("HOME", "")
# A slow /usage on the account named by AGY_QUOTA_SLEEP_HOME ("<seconds>:<home suffix>").
if len(args) >= 2 and args[0] == "-p" and args[1] == "/usage" and os.environ.get("AGY_QUOTA_SLEEP"):
    seconds, _, suffix = os.environ["AGY_QUOTA_SLEEP"].partition(":")
    if home.endswith("/" + suffix):
        import time
        time.sleep(float(seconds))
# A bare call is the interactive login of --account-add: write the token unless told not to.
if not args and not os.environ.get("AGY_LOGIN_NO_TOKEN"):
    token = os.path.join(home, ".gemini", "antigravity-cli", "antigravity-oauth-token" + os.environ.get("AGY_TOKEN_SUFFIX", ""))
    os.makedirs(os.path.dirname(token), exist_ok=True)
    with open(token, "w", encoding="utf-8") as handle:
        handle.write("fake-token")
if args == ["models"]:
    path = os.path.join(home, "models.txt")
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        if text.startswith("FAIL"):
            raise SystemExit(1)
        if text.startswith("SLEEP"):
            import time
            time.sleep(5)
        sys.stdout.write(text)
    else:
        sys.stdout.write("Fetching available models...\ngemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\ngemini-4-hydrogen-medium\tGemini 4 Hydrogen (Medium)\ngemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)\nclaude-sonnet-5-5-medium\tClaude Sonnet 5.5 (Medium)\nclaude-opus-4-6-thinking\tClaude Opus 4.6 (Thinking)\ngpt-oss-120b-medium\tGPT-OSS 120B (Medium)\n")
    raise SystemExit(0)
if len(args) >= 2 and args[0] == "-p" and args[1] == "/usage":
    text = None
    path = os.path.join(home, "usage.txt")
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    else:
        fixture = os.environ.get("AGY_USAGE_FIXTURE", "")
        if fixture and os.path.exists(fixture):
            with open(fixture, encoding="utf-8") as handle:
                text = handle.read()
    if text is None or text.startswith("FAIL"):
        raise SystemExit(1)
    sys.stdout.write(text)
    raise SystemExit(0)

if os.environ.get("AGY_CAPTURE_LIVE"):
    import time
    path = os.path.join(os.environ["AGENT_RUNS_DIR"], "AGY-LIVE.run.json")
    for _ in range(500):
        try:
            with open(path, encoding="utf-8") as handle:
                record = json.load(handle)
            break
        except (OSError, ValueError):
            time.sleep(0.01)
    else:
        raise SystemExit("live record missing")
    print(json.dumps({"event": "result", "result": {"conversation_id": "11111111-2222-3333-4444-555555555555"}}), flush=True)
    with open(os.environ["AGY_CAPTURE_LIVE"], "w", encoding="utf-8") as handle:
        json.dump({"leaked": "AGENT_RUN_RECORD_EXTRA" in os.environ}, handle)
    time.sleep(30)

fail_home = os.environ.get("AGY_FAIL_HOME", "")
if fail_home and os.path.realpath(home) == os.path.realpath(fail_home):
    drop = os.environ.get("AGY_DROP_TEXT", "")
    if drop:
        with open(os.path.join(home, "usage.txt"), "w", encoding="utf-8") as handle:
            handle.write(drop)
    print(json.dumps({"event": "step_update", "step_update": {
        "conversation_id": "x", "step_index": 1, "state": "ACTIVE", "step_type": "agent_response"}}))
    raise SystemExit(0)

if "--conversation" in args:
    cid = args[args.index("--conversation") + 1]
else:
    cid = os.environ.get("AGY_CONV_ID", "11111111-2222-3333-4444-555555555555")
print(json.dumps({"event": "step_update", "step_update": {
    "conversation_id": "x", "step_index": 1, "state": "DONE", "step_type": "agent_response",
    "usage": {"input_tokens": 10, "output_tokens": 5, "thinking_tokens": 1, "cache_read_tokens": 3}}}))
print(json.dumps({"event": "result", "result": {
    "conversation_id": cid, "status": "SUCCESS", "response": os.environ.get("AGY_RESP", "fake agy answer")}}))
EOF
chmod +x "$AGY_BIN/agy"

# call_field <index> <field>: one recorded agy call (-1 = the last one). Homes print as their last
# path component so assertions can say "a", "b" or "home" (the real HOME) compactly.
call_field() {
    python3 - "$AGY_STATE" "$1" "$2" <<'PY'
import json, os, sys

path, index, field = sys.argv[1], int(sys.argv[2]), sys.argv[3]
calls = json.load(open(path, encoding="utf-8"))
if index < 0:
    index += len(calls)
call = calls[index]
argv, env = call["argv"], call["env"]


def home_label(value):
    return os.path.basename(value) if value else "unset"


def is_usage(item):
    return item["argv"][:2] == ["-p", "/usage"]

def is_models(item):
    return item["argv"] == ["models"]


def is_run(item):
    return bool(item["argv"]) and not is_usage(item) and not is_models(item)


if field == "kind":
    print("models" if is_models(call) else ("usage" if is_usage(call) else ("run" if is_run(call) else "bare")))
elif field == "home":
    print(home_label(env.get("HOME")))
elif field == "ssh":
    print(env.get("SSH_CONNECTION") or "unset")
elif field == "path":
    print(env.get("PATH") or "unset")
elif field == "runs":
    print(env.get("AGENT_RUNS_DIR") or "unset")
elif field == "gitcfg":
    print(env.get("GIT_CONFIG_GLOBAL") or "unset")
elif field == "realhome":
    print(env.get("AGENT_REAL_HOME") or "unset")
elif field == "kitlib":
    print(env.get("AGENT_KIT_LIB") or "unset")
elif field == "models-n":
    print(sum(1 for item in calls if is_models(item)))
elif field == "usage-n":
    print(sum(1 for item in calls if is_usage(item)))
elif field == "run-n":
    print(sum(1 for item in calls if is_run(item)))
elif field == "run-homes":
    print(",".join(home_label(item["env"].get("HOME")) for item in calls if is_run(item)) or "none")
elif field == "conversation":
    print(argv[argv.index("--conversation") + 1] if "--conversation" in argv else "none")
elif field == "continue":
    prompt = argv[argv.index("-p") + 1] if "-p" in argv else ""
    wanted = "Previous attempt stopped on quota. Continue from the current working tree; do not redo finished steps."
    print("yes" if wanted in prompt else "no")
else:
    raise SystemExit("unknown field: " + field)
PY
}

# write_usage <file> <weekly> <wreset> <five> <freset> <argon> <areset> <claude> <creset>
# "-" omits that row, so a pool can be made deliberately incomplete. Values follow agy's shape.
write_usage() {
    local file=$1 weekly=$2 wreset=$3 five=$4 freset=$5 argon=$6 areset=$7 claude=$8 creset=$9
    local cfive
    if (( $# >= 10 )); then cfive=${10}; else cfive=$claude; fi
    : >"$file"
    [[ "$weekly" != - ]] && printf 'Gemini Models\tWeekly Limit Remaining\t%s%%\t%s\n' "$weekly" "$wreset" >>"$file"
    [[ "$five" != - ]] && printf 'Gemini Models\tFive Hour Limit Remaining\t%s%%\t%s\n' "$five" "$freset" >>"$file"
    if [[ "$claude" != - ]]; then
        printf 'Claude and GPT models\tWeekly Limit Remaining\t%s%%\t%s\n' "$claude" "$creset" >>"$file"
        [[ "$cfive" == - ]] || printf 'Claude and GPT models\tFive Hour Limit Remaining\t%s%%\t%s\n' "$cfive" "$creset" >>"$file"
    fi
    [[ "$argon" != - ]] && printf 'Gemini 4 Argon\tGemini 4 Argon Weekly Limit\t%s%%\t%s\n' "$argon" "$areset" >>"$file"
    return 0
}

REPO="$T/repo"; mkdir -p "$REPO"
(cd "$REPO" && git init -q)
printf '[agents]\nallowed = ["codex", "agy"]\n' >"$REPO/.agent-kit.toml"

# Every case starts from a clean registry, quota cache, account dir, real HOME and call log.
case_reset() {
    rm -rf "$T/runs" "$T/acc" "$T/home" "$AGY_STATE"
    mkdir -p "$T/home"
    unset AGY_LOGIN_NO_TOKEN AGY_QUOTA_SLEEP
    unset AGENT_AGY_ACCOUNTS_DIR AGY_USAGE_FIXTURE AGY_FAIL_HOME AGY_DROP_TEXT
}
ACC="$T/acc"
ready_accounts() {
    for account in "$@"; do mkdir -p "$ACC/$account/.gemini/antigravity-cli"; printf token >"$ACC/$account/.gemini/antigravity-cli/antigravity-oauth-token"; done
}

# ---- accounts none keeps default env ----
# Without an extra account a launch behaves exactly as before: one agy run, SSH unset, no /usage
# call. Unset and empty accounts dir must also record the same argv/env.
case_reset
(unset AGENT_AGY_ACCOUNTS_DIR; cd "$REPO" && PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-NONE --model gemini-3-pro --auto-resume 0 "p" >"$T/none1.out" 2>"$T/none1.err"); none1=$?
mkdir -p "$ACC"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-NONE --model gemini-3-pro --auto-resume 0 "p" >"$T/none2.out" 2>"$T/none2.err"); none2=$?
none_check="$(python3 - "$AGY_STATE" "$HOME" "$AGY_BIN:$PATH" <<'PY'
import json, sys

calls = json.load(open(sys.argv[1], encoding="utf-8"))
home, path = sys.argv[2], sys.argv[3]
if len(calls) != 2:
    print("calls=%d" % len(calls))
    raise SystemExit(0)
first, second = calls
env = first["env"]
ssh = ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "SSH_AUTH_SOCK")
print("|".join([
    "calls=2",
    "kind=run" if first["argv"] and first["argv"][:2] != ["-p", "/usage"] else "kind=other",
    "usage=none" if not any(c["argv"][:2] == ["-p", "/usage"] for c in calls) else "usage=yes",
    "ssh=unset" if not any(env.get(key) for key in ssh) else "ssh=set",
    "home=real" if env.get("HOME") == home else "home=" + str(env.get("HOME")),
    "path=same" if env.get("PATH") == path else "path=" + str(env.get("PATH")),
    "inject=none" if not env.get("GIT_CONFIG_GLOBAL") and not env.get("AGENT_REAL_HOME") else "inject=yes",
    "argv=same" if first["argv"] == second["argv"] else "argv=diff",
    "env=same" if first["env"] == second["env"] else "env=diff",
]))
PY
)"
ok "accounts none keeps default env" "$none1|$none2|$none_check" "0|0|calls=2|kind=run|usage=none|ssh=unset|home=real|path=same|inject=none|argv=same|env=same"

# ---- accounts auto picks soonest weekly reset ----
case_reset
mkdir -p "$ACC/a" "$ACC/b" "$ACC/c"
ready_accounts a b c
write_usage "$ACC/a/usage.txt" 95 2026-11-20T00:00:00Z 90 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-15T00:00:00Z 90 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/c/usage.txt" 95 2026-11-18T00:00:00Z 90 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-SOONEST --model gemini-3-pro --auto-resume 0 "p" >"$T/soonest.out" 2>"$T/soonest.err"); soonest=$?
ok "accounts auto picks soonest weekly reset" \
    "$soonest|$(call_field -1 run-homes)|$(count_lines '^agent-agy: account b$' "$T/soonest.err")|$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["account"])' "$T/runs/AGY-SOONEST.run.json")" \
    "0|b|1|b"

# ---- accounts auto skips low five-hour ----
case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 10 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 90 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-SKIPFIVE --model gemini-3-pro --auto-resume 0 "p" >"$T/skipfive.out" 2>"$T/skipfive.err"); skipfive=$?
ok "accounts auto skips low five-hour" \
    "$skipfive|$(call_field -1 run-homes)|$(count_lines '^agent-agy: account b$' "$T/skipfive.err")" \
    "0|b|1"

# ---- weekly-only auto account selection ----
case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
write_usage "$ACC/a/usage.txt" 95 2026-11-15T00:00:00Z - - - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-18T00:00:00Z - - - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-WEEKLY-AUTO --model gemini-3-pro --auto-resume 0 "p" >"$T/weekly-auto.out" 2>"$T/weekly-auto.err"); weekly_auto=$?
ok "auto picks an account with weekly-only quota" "$weekly_auto|$(call_field -1 run-homes)" "0|a"

case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
write_usage "$ACC/a/usage.txt" 10 2026-11-15T00:00:00Z - - - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-18T00:00:00Z - - - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-WEEKLY-MIN --account auto --account-min 30 --model gemini-3-pro --auto-resume 0 "p" >"$T/weekly-min.out" 2>"$T/weekly-min.err"); weekly_min=$?
ok "auto skips weekly-only account below account-min" "$weekly_min|$(call_field -1 run-homes)" "0|b"

case_reset
mkdir -p "$ACC/solo"
ready_accounts solo
write_usage "$ACC/solo/usage.txt" - - - - - - 99 2026-11-18T00:00:00Z - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CLAUDE-WEEKLY --allow-claude --model claude-sonnet-5-5-medium --auto-resume 0 "p" >"$T/claude-weekly.out" 2>"$T/claude-weekly.err"); claude_weekly=$?
ok "allow-claude gate passes with weekly-only quota" "$claude_weekly|$(call_field -1 run-n)|$(grep -c '^agent-agy: Claude pool ok (weekly=99% five-hour=n/a)$' "$T/claude-weekly.err")|$(python3 - "$AGY_STATE" <<'PY'
import json,sys
calls=json.load(open(sys.argv[1],encoding="utf-8"))
print("yes" if any("--model" in c["argv"] and c["argv"][c["argv"].index("--model")+1] == "claude-sonnet-5-5-medium" for c in calls) else "no")
PY
)" "0|1|1|yes"

case_reset
mkdir -p "$ACC/solo"
ready_accounts solo
write_usage "$ACC/solo/usage.txt" - - - - - - 10 2026-11-18T00:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CLAUDE-LOW --account solo --allow-claude --min-quota 20 --model claude-sonnet-5-5-medium --auto-resume 0 "p" >"$T/claude-low.out" 2>"$T/claude-low.err"); claude_low=$?
ok "allow-claude gate refuses weekly-only quota below min-quota" "$claude_low|$(grep -c 'five-hour=n/a' "$T/claude-low.err" || true)|$(call_field -1 run-n)" "4|1|0"

case_reset
mkdir -p "$ACC/solo"
ready_accounts solo
write_usage "$ACC/solo/usage.txt" - - - - - - 90 2026-11-18T00:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CLAUDE-THINK --account solo --allow-claude --model claude-opus-4-6-thinking --auto-resume 0 "p" >"$T/claude-think.out" 2>"$T/claude-think.err"); claude_think=$?
ok "claude thinking id accepted" "$claude_think|$(call_field -1 run-n)|$(grep -c 'invalid model' "$T/claude-think.err" || true)" "0|1|0"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CLAUDE-BAD --account solo --allow-claude --model claude-foo --auto-resume 0 "p" >"$T/claude-bad.out" 2>"$T/claude-bad.err"); claude_bad=$?
ok "claude bad id refused" "$claude_bad|$(call_field -1 run-n)|$(grep -c '^agent-agy: invalid model: claude-foo$' "$T/claude-bad.err" || true)" "2|1|1"

case_reset
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-DEFAULT --auto-resume 0 "p" >"$T/default.out" 2>"$T/default.err"); default_status=$?
ok "default model is gemini-4-hydrogen-high" "$default_status|$(python3 - "$AGY_STATE" <<'PY'
import json,sys
calls=json.load(open(sys.argv[1],encoding="utf-8"))
print("yes" if any("--model" in c["argv"] and c["argv"][c["argv"].index("--model")+1] == "gemini-4-hydrogen-high" for c in calls) else "no")
PY
)" "0|yes"

# ---- accounts auto pool by model ----
# Argon needs the Argon weekly row on top of both Gemini Models rows: a has perfect Gemini and Claude
# rows but no Argon row, so it must lose to b. A claude model only looks at the Claude rows, and
# --min-quota then checks the account that was selected.
case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - 100 2026-11-19T00:00:00Z
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z 90 2026-11-17T00:00:00Z 100 2026-11-17T00:00:00Z
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-POOL-ARGON --model gemini-4-argon-high --auto-resume 0 "p" >"$T/pool-argon.out" 2>"$T/pool-argon.err"); pool_argon=$?
argon_home="$(call_field -1 run-homes)"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-POOL-CLAUDE --allow-claude --min-quota 40 --model claude-opus-5-5-high --auto-resume 0 "p" >"$T/pool-claude.out" 2>"$T/pool-claude.err"); pool_claude=$?
ok "accounts auto pool by model" \
    "$pool_argon|$argon_home|$pool_claude|$(call_field -1 run-homes)|$(count_lines '^agent-agy: Claude pool ok (weekly=100% five-hour=100%)$' "$T/pool-claude.err")" \
    "0|b|0|b|1"

# ---- accounts auto none eligible exits 4 ----
case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
write_usage "$ACC/a/usage.txt" 10 2026-11-13T00:00:00Z 90 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 5 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-NOELIGIBLE --model gemini-3-pro --auto-resume 0 "p" >"$T/noeligible.out" 2>"$T/noeligible.err"); noeligible=$?
ok "accounts auto none eligible exits 4" \
    "$noeligible|$(count_lines '^a: gemini weekly 10% five-hour 90%$' "$T/noeligible.err")|$(count_lines '^b: gemini weekly 95% five-hour 5%$' "$T/noeligible.err")|$(count_lines '^default: quota unavailable$' "$T/noeligible.err")|$(call_field -1 run-n)" \
    "4|1|1|1|0"

# ---- accounts env for extra account ----
# A literal ~ and $HOME in PATH must arrive expanded to the real HOME, and the account keeps the
# caller's SSH_CONNECTION when there is one.
case_reset
mkdir -p "$ACC/solo"
ready_accounts solo
write_usage "$ACC/solo/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env PATH="~/.local/bin:\$HOME/tools:$AGY_BIN:$HERE/bin:/usr/bin:/bin" AGENT_AGY_ACCOUNTS_DIR="$ACC" /bin/bash "$HERE/bin/agent-agy" AGY-ENV --account solo --model gemini-3-pro --auto-resume 0 "p" >"$T/env.out" 2>"$T/env.err"); env_status=$?
env_check="$(printf '%s|%s|%s|%s|%s|%s' "$(call_field -1 kind)" "$(call_field -1 home)" "$(call_field -1 ssh)" "$(call_field -1 runs)" "$(call_field -1 gitcfg)" "$(call_field -1 realhome)")"
env_path="$(call_field -1 path)"
env_kitlib="$(call_field -1 kitlib)"
rm -f "$AGY_STATE"
(cd "$REPO" && env SSH_CONNECTION="1.2.3.4 111 5.6.7.8 22" AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-ENV2 --account solo --model gemini-3-pro --auto-resume 0 "p" >"$T/env2.out" 2>"$T/env2.err"); env2=$?
ok "accounts env for extra account" \
    "$env_status|$env_check|$env_path|$env_kitlib|$env2|$(call_field -1 ssh)" \
    "0|run|solo|127.0.0.1 0 127.0.0.1 22|$AGENT_RUNS_DIR|$HOME/.gitconfig|$HOME|$HOME/.local/bin:$HOME/tools:$AGY_BIN:$HERE/bin:/usr/bin:/bin|$HERE/lib|0|1.2.3.4 111 5.6.7.8 22"

# ---- agy installed layout kitlib ----
# The installed sibling lib directory exists but has no agent-kit files, so it must use the
# explicit override or the real user's installed share path.
case_reset
. "$HERE/test/lib-installed.sh"
installed_layout_use
mkdir -p "$ACC/solo"
ready_accounts solo
write_usage "$ACC/solo/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env AGENT_KIT_LIB="$INST_LIB" AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$INST_BIN/agent-agy" AGY-INST-OVERRIDE --account solo --model gemini-3-pro --auto-resume 0 "p" >"$T/inst-override.out" 2>"$T/inst-override.err"); inst_override=$?
inst_override_check="$(call_field -1 kind)|$(call_field -1 kitlib)"
rm -f "$AGY_STATE"
(cd "$REPO" && env -u AGENT_KIT_LIB AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$INST_BIN/agent-agy" AGY-INST-DEFAULT --account solo --model gemini-3-pro --auto-resume 0 "p" >"$T/inst-default.out" 2>"$T/inst-default.err"); inst_default=$?
ok "agy installed layout kitlib" "$inst_override_check|$(call_field -1 kind)|$(call_field -1 kitlib)" "run|$INST_LIB|run|$INST_LIB"

# ---- accounts quota cache reused ----
# The account a run just used has spent quota, so its cache entry is dropped; every other account
# stays cached for 600 s. The second launch therefore asks only "default" (never cached: it has no
# readable quota here) and the account that just ran.
case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CACHE-1 --model gemini-3-pro --auto-resume 0 "p" >"$T/cache1.out" 2>"$T/cache1.err"); cache1=$?
after_first="$(calls)"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-CACHE-2 --model gemini-3-pro --auto-resume 0 "p" >"$T/cache2.out" 2>"$T/cache2.err"); cache2=$?
cache_check="$(python3 - "$AGY_STATE" "$after_first" <<'PY'
import json, os, sys

calls = json.load(open(sys.argv[1], encoding="utf-8"))
split = int(sys.argv[2])
first, second = calls[:split], calls[split:]


def usage_homes(items):
    return ",".join(os.path.basename(item["env"].get("HOME") or "unset")
                    for item in items if item["argv"][:2] == ["-p", "/usage"])


print("|".join([
    "first-n=%d" % len(first),
    "first-usage=%s" % usage_homes(first),
    "second-usage=%s" % usage_homes(second),
    "second-runs=%d" % sum(1 for item in second if item["argv"] and item["argv"][:2] != ["-p", "/usage"]),
]))
PY
)"
ok "accounts quota cache reused" "$cache1|$cache2|$cache_check" "0|0|first-n=4|first-usage=home,a,b|second-usage=home,a|second-runs=1"

# ---- accounts resume keeps account ----
case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-RESUME --model gemini-3-pro --auto-resume 0 "p" >"$T/resume1.out" 2>"$T/resume1.err"); resume1=$?
first_home="$(call_field -1 run-homes)"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-RESUME --resume last "p" >"$T/resume2.out" 2>"$T/resume2.err"); resume2=$?
resume2_check="$(printf '%s|%s|%s|%s' "$(call_field -1 run-homes)" "$([[ "$(call_field -1 conversation)" == none ]] && echo none || echo recorded)" "$(call_field -1 usage-n)" "$(count_lines '^agent-agy: account ' "$T/resume2.err")")"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-RESUME --resume last --account b "p" >"$T/resume3.out" 2>"$T/resume3.err"); resume3=$?
ok "accounts resume keeps account" \
    "$resume1|$first_home|$resume2|$resume2_check|$resume3|$(count_lines 'differs from recorded run account' "$T/resume3.err")" \
    "0|a|0|a|recorded|0|0|2|1"

# Kill the wrapper and runner while the fake worker is still running.
case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
(cd "$REPO" && exec env AGY_CAPTURE_LIVE="$T/live.json" AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-LIVE --account b --auto-resume 0 p >"$T/live.out" 2>"$T/live.err") &
live_wrapper=$!
python3 - "$T/live.json" <<'PYWAIT'
import os, sys, time
for _ in range(500):
    if os.path.isfile(sys.argv[1]) and os.path.getsize(sys.argv[1]): break
    time.sleep(0.01)
else: raise SystemExit("live worker did not start")
PYWAIT
kill -KILL "$live_wrapper" 2>/dev/null || true
wait "$live_wrapper" 2>/dev/null || true
live_check="$(python3 - "$T/live.json" "$T/runs/AGY-LIVE.run.json" <<'PYLIVE'
import json, os, signal, sys
with open(sys.argv[1]) as handle: capture = json.load(handle)
with open(sys.argv[2]) as handle: record = json.load(handle)
for key in ('runner', 'pid'):
    try: os.kill(record[key], signal.SIGKILL)
    except ProcessLookupError: pass
print("%s|%s|%s|%s|%s|%s" % (record.get("account"), record.get("status"), record.get("edit_only"), record.get("pnpm"), record.get("preset"), capture["leaked"]))
PYLIVE
)"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-LIVE --resume last --account a p >"$T/live-other.out" 2>"$T/live-other.err"); live_other=$?
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-LIVE --resume last --account b p >"$T/live-resume.out" 2>"$T/live-resume.err"); live_resume=$?
ok "killed run supports account resume without leaking extra" "$live_check|$live_other|$(count_lines 'differs from recorded run account' "$T/live-other.err")|$live_resume" "b|running|False|False||False|2|1|0"
for extra in '{"closed":true}' '{"account":true}'; do
    (cd "$REPO" && env AGENT_RUN_RECORD_EXTRA="$extra" /bin/bash "$HERE/bin/agent-run" AGY-INVALID -- true >"$T/invalid.out" 2>"$T/invalid.err"); invalid=$?
    ok "invalid record extra $extra rejected" "$invalid|$(count_lines 'agent-run: invalid AGENT_RUN_RECORD_EXTRA' "$T/invalid.err")" "2|1"
done

# ---- accounts exhausted switches once ----
# The run on a ends without a result while a's quota drops to 2%: one fresh run on b with the continue
# line, each attempt with its own conversation, and the registry ends with b. An explicit --account a
# never switches.
case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
drop="$(printf 'Gemini Models\tWeekly Limit Remaining\t96%%\t2026-11-13T00:00:00Z\nGemini Models\tFive Hour Limit Remaining\t2%%\t2026-11-11T12:00:00Z\n')"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY_FAIL_HOME="$ACC/a" AGY_DROP_TEXT="$drop" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-SWITCH --model gemini-3-pro --auto-resume 0 "original prompt" >"$T/switch.out" 2>"$T/switch.err"); switched=$?
exhausted_cache="$(python3 -c 'import json,sys; print("yes" if json.load(open(sys.argv[1])).get("exhausted") else "no")' "$T/runs/agy-quota/a.json" 2>/dev/null || echo missing)"
switch_check="$(printf '%s|%s|%s|%s|%s' "$(call_field -1 run-n)" "$(call_field -1 run-homes)" "$(call_field -1 continue)" "$(call_field -1 conversation)" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["account"])' "$T/runs/AGY-SWITCH.run.json")")"
switch_accounts="$(count_lines '^agent-agy: account ' "$T/switch.err")"
rm -f "$AGY_STATE"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY_FAIL_HOME="$ACC/a" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-SWITCH --account a --model gemini-3-pro --auto-resume 0 "original prompt" >"$T/explicit.out" 2>"$T/explicit.err"); explicit=$?
ok "accounts exhausted switches once" \
    "$switched|$switch_check|$exhausted_cache|$switch_accounts|$explicit|$(call_field -1 run-n)|$(call_field -1 usage-n)" \
    "0|2|a,b|yes|none|b|yes|2|1|1|0"

# ---- accounts add rejects bad name ----
case_reset
mkdir -p "$ACC/taken"
ready_accounts taken
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add Bad_Name >"$T/add1.out" 2>"$T/add1.err"); add_bad=$?
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add taken >"$T/add2.out" 2>"$T/add2.err"); add_taken=$?
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add >"$T/add3.out" 2>"$T/add3.err"); add_none=$?
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add auto >/dev/null 2>&1); add_reserved=$?
rm -f "$AGY_STATE"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add fresh >"$T/add4.out" 2>"$T/add4.err"); add_fresh=$?
ok "accounts add rejects bad name" \
    "$add_bad|$add_taken|$add_none|$add_reserved|$add_fresh|$(tail -n 1 "$T/add4.out")|$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$ACC/fresh")|$(call_field -1 kind)|$(call_field -1 home)|$([[ -d "$ACC/Bad_Name" ]] && echo dir || echo nodir)" \
    "2|2|2|2|0|$ACC/fresh|0o700|bare|fresh|nodir"

# ---- requested account readiness and add cases ----
case_reset
(cd "$REPO" && env AGY_TOKEN_SUFFIX=-unified AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add unified >"$T/unified.out" 2>"$T/unified.err"); st=$?
ok "accounts add accepts unified token" "$st|$([[ -s "$ACC/unified/.gemini/antigravity-cli/antigravity-oauth-token-unified" ]] && echo token)" "0|token"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add unified >"$T/unified2.out" 2>"$T/unified2.err"); st=$?
ok "accounts add preserves unified account" "$st|$([[ -s "$ACC/unified/.gemini/antigravity-cli/antigravity-oauth-token-unified" ]] && echo token)" "2|token"

case_reset
mkdir -p "$ACC/ready/.gemini/antigravity-cli"
printf token >"$ACC/ready/.gemini/antigravity-cli/antigravity-oauth-token"
before="$(calls)"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add ready >"$T/ar.out" 2>"$T/ar.err"); st=$?
ok "accounts add existing ready refuses" "$st|$(calls)|$(grep -c 'already logged in' "$T/ar.err")" "2|$before|1"

case_reset
mkdir -p "$ACC/retry"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add retry >"$T/retry.out" 2>"$T/retry.err"); st=$?
ok "accounts add reruns tokenless login" "$st|$([[ -s "$ACC/retry/.gemini/antigravity-cli/antigravity-oauth-token" ]] && echo token)|$(grep -c 'logging in again' "$T/retry.err")" "0|token|1"

case_reset
mkdir -p "$ACC/fail"
(cd "$REPO" && env AGY_LOGIN_NO_TOKEN=1 AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add fail >"$T/fail.out" 2>"$T/fail.err"); st=$?
ok "accounts add removes dir on failed login" "$st|$([[ -e "$ACC/fail" ]] && echo exists || echo removed)|$(grep -c 'did not finish; removed' "$T/fail.err")" "1|removed|1"

case_reset
mkdir -p "$ACC/linkparent"
ln -s "$ACC/absent-target" "$ACC/linkparent/linked"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC/linkparent" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --account-add linked >"$T/link.out" 2>"$T/link.err"); st=$?
ok "accounts add refuses symlink" "$st|$(calls)|$(grep -c 'account linked is a symlink, refusing' "$T/link.err")|$([[ -L "$ACC/linkparent/linked" ]] && echo link || echo missing)" "2|0|1|link"

case_reset
mkdir -p "$ACC/ready/.gemini/antigravity-cli" "$ACC/unready"
printf token >"$ACC/ready/.gemini/antigravity-cli/antigravity-oauth-token"
write_usage "$ACC/ready/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-NOTREADY --account auto --model gemini-3-pro --auto-resume 0 p >"$T/nr.out" 2>"$T/nr.err"); st=$?
ok "accounts auto skips not logged in" "$st|$(call_field -1 run-homes)|$(python3 -c 'import json,sys; print(sum(1 for c in json.load(open(sys.argv[1])) if c["env"].get("HOME","").endswith("/unready")))' "$AGY_STATE")" "0|ready|0"

case_reset
mkdir -p "$ACC/missing"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota --account missing >"$T/qnr.out" 2>"$T/qnr.err"); st=$?
ok "accounts quota not logged in" "$st|$(calls)|$(grep -c 'account missing not logged in' "$T/qnr.err")" "2|0|1"

case_reset
mkdir -p "$ACC/missing"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota --account all >"$T/qallnr.out" 2>"$T/qallnr.err"); st=$?
ok "accounts quota all not logged in" "$st|$(grep -c '^== missing: not logged in$' "$T/qallnr.out")|$(calls)" "1|1|1"

case_reset
mkdir -p "$ACC/missing"
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-EXPLICIT --account missing p >"$T/enr.out" 2>"$T/enr.err"); st=$?
ok "accounts explicit not logged in exits 2" "$st|$(calls)|$(grep -c 'account missing not logged in' "$T/enr.err")" "2|0|1"

case_reset
mkdir -p "$ACC/slow" "$ACC/ready/.gemini/antigravity-cli"
ready_accounts slow
mkdir -p "$T/qtmp"
printf token >"$ACC/ready/.gemini/antigravity-cli/antigravity-oauth-token"
write_usage "$ACC/ready/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
started="$(date +%s)"
(cd "$REPO" && env TMPDIR="$T/qtmp" AGY_QUOTA_SLEEP=10:slow AGENT_AGY_QUOTA_SECONDS=1 AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-TIMEOUT --account auto --model gemini-3-pro --auto-resume 0 p >"$T/to.out" 2>"$T/to.err"); st=$?
elapsed=$(( $(date +%s) - started ))
ok "accounts quota timeout leaves no temp" "$(find "$T/qtmp" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d ' ')" "0"
ok "accounts quota read times out" "$st|$(call_field -1 run-homes)|$([[ $elapsed -le 7 ]] && echo fast || echo "slow ${elapsed}s")|$(python3 -c 'import json,sys; print(sum(1 for c in json.load(open(sys.argv[1])) if c["env"].get("HOME","").endswith("/slow")))' "$AGY_STATE")" "0|ready|fast|1"

# A fast quota read must return at once even with a long cap (the watchdog must not hold the pipe).
case_reset
ready_accounts quick
write_usage "$ACC/quick/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
started="$(date +%s)"
(cd "$REPO" && env AGENT_AGY_QUOTA_SECONDS=20 AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-QUICK --account auto --model gemini-3-pro --auto-resume 0 p >"$T/quick.out" 2>"$T/quick.err"); st=$?
elapsed=$(( $(date +%s) - started ))
ok "accounts quota read returns before cap" "$st|$([[ $elapsed -le 12 ]] && echo fast || echo "slow ${elapsed}s")|$(call_field -1 run-homes)" "0|fast|quick"

# ---- accounts quota all ----
# One header per account; the failing account prints "quota unavailable" and the others still print.
case_reset
mkdir -p "$ACC/a" "$ACC/b" "$ACC/c"
ready_accounts a b c
write_usage "$ACC/a/usage.txt" 91 2026-11-13T00:00:00Z 92 2026-11-11T12:00:00Z - - - -
printf 'FAIL\n' >"$ACC/b/usage.txt"
write_usage "$ACC/c/usage.txt" 93 2026-11-20T00:00:00Z 94 2026-11-11T12:00:00Z - - - -
write_usage "$T/fixture-default.txt" 99 2026-11-21T00:00:00Z 98 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY_USAGE_FIXTURE="$T/fixture-default.txt" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota --account all >"$T/quota-all.out" 2>"$T/quota-all.err"); quota_all=$?
quota_check="$(python3 - "$T/quota-all.out" <<'PY'
import sys

lines = [line.rstrip("\n") for line in open(sys.argv[1], encoding="utf-8")]
headers = [line[3:] for line in lines if line.startswith("== ") and ": " not in line]
# A failing account prints only its "quota unavailable" line, never a bare header.
failing = [line for line in lines if line.startswith("== ") and line.endswith(": quota unavailable")]
tables = [line.split("\t")[2] for line in lines if line.count("\t") >= 3]
print("|".join([",".join(headers), str(len(failing)),
                failing[0] if failing else "none", ",".join(tables)]))
PY
)"
ok "accounts quota all" \
    "$quota_all|$quota_check|$(call_field -1 usage-n)" \
    "1|default,a,c|1|== b: quota unavailable|99%,98%,91%,92%,93%,94%|4"

# ---- model offer validation and listing ----
case_reset
(launch_model AGY-MODEL-BAD --model claude-sonnet-5-5-thinking --allow-claude --auto-resume 0 p >"$T/model-bad.out" 2>"$T/model-bad.err"); model_bad=$?
ok "model check refuses unknown model" "$model_bad|$(grep -c 'model claude-sonnet-5-5-thinking not offered' "$T/model-bad.err")|$(grep -c 'accepted:.*claude-sonnet-5-5-medium' "$T/model-bad.err")|$(call_field -1 kind)|$(call_field -1 models-n)|$(call_field -1 run-n)" "2|1|1|models|1|0"

case_reset
(launch_model AGY-MODEL-OK --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>"$T/model-ok.err"); model_ok=$?
ok "model check accepts listed model" "$model_ok|$(call_field -1 kind)" "0|run"

case_reset
(launch_model AGY-MODEL-CACHE --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>&1)
(launch_model AGY-MODEL-CACHE2 --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>&1); cache_status=$?
cache_format="$(head -1 "$T/runs/agy-models/default.txt" | grep -Ec '^# [0-9]+$')"
cache_models_n="$(call_field -1 models-n)"
(launch_model AGENT_AGY_MODELS_TTL=0 AGY-MODEL-TTL --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>&1); ttl_status=$?
ttl_models_n="$(call_field -1 models-n)"
ok "model check uses cache" "$cache_status|$cache_models_n|$cache_format|$ttl_status|$ttl_models_n" "0|1|1|0|2"

case_reset
mkdir -p "$T/runs/agy-models"
printf '# %s\ngemini-4-hydrogen-high\n' "$(date +%s)" >"$T/runs/agy-models/default.txt"
(launch_model AGY-MODEL-STALE --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>&1); stale_status=$?
ok "model check refreshes stale miss" "$stale_status|$(call_field 0 kind)|$(call_field -1 kind)" "0|models|run"

case_reset
printf 'FAIL\n' >"$HOME/models.txt"
(launch_model AGY-MODEL-FAIL --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>"$T/model-fail.err"); fail_status=$?
ok "model check list unavailable continues" "$fail_status|$(grep -c 'model list unavailable (account default); skipping model check' "$T/model-fail.err")|$(call_field -1 kind)" "0|1|run"

case_reset
printf 'SLEEP\n' >"$HOME/models.txt"
started="$(date +%s)"
(launch_model AGENT_AGY_QUOTA_SECONDS=1 AGY-MODEL-TIMEOUT --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>"$T/model-timeout.err"); timeout_status=$?
elapsed=$(( $(date +%s) - started ))
ok "model check timeout continues" "$timeout_status|$(grep -c 'model list unavailable (account default); skipping model check' "$T/model-timeout.err")|$(call_field -1 kind)|$([[ $elapsed -lt 10 ]] && echo fast || echo slow)" "0|1|run|fast"

case_reset
ready_accounts a b
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/a/models.txt"
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$ACC/b/models.txt"
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY-MODEL-B --account b --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>"$T/model-b.err"); model_b=$?
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY-MODEL-A --account a --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>"$T/model-a.err"); model_a=$?
ok "model check per account" "$model_b|$model_a|$(grep -c 'model gemini-4-hydrogen-low not offered' "$T/model-b.err")|$(call_field -1 home)" "2|0|1|a"

case_reset
(launch_model --models >"$T/models.out" 2>"$T/models.err"); models_status=$?
models_expected=$'gemini-4-hydrogen-high\ngemini-4-hydrogen-medium\ngemini-4-hydrogen-low\nclaude-sonnet-5-5-medium\nclaude-opus-4-6-thinking\ngpt-oss-120b-medium'
ok "models flag lists slugs" "$models_status|$(cat "$T/models.out")|$(grep -c Fetching "$T/models.out")" "0|$models_expected|0"
printf 'FAIL\n' >"$HOME/models.txt"
(launch_model --models >/dev/null 2>"$T/models-fail.err"); models_fail=$?
ok "models flag unavailable exits 3" "$models_fail" "3"

case_reset
ready_accounts a
mkdir -p "$ACC/empty"
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/a/models.txt"
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" --models --account a >"$T/models-a.out" 2>"$T/models-a.err"); models_a=$?
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" --models --account empty >/dev/null 2>"$T/models-empty.err"); models_empty=$?
ok "models flag per account" "$models_a|$(cat "$T/models-a.out")|$models_empty" "0|gemini-4-hydrogen-low|2"

case_reset
(cd "$REPO" && env AGENT_AGY_NO_MODEL_CHECK=1 PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-MODEL-OPT --model gemini-4-hydrogen-low --auto-resume 0 p >/dev/null 2>&1); opt_status=$?
ok "model check opt-out" "$opt_status|$(call_field -1 models-n)|$(call_field -1 kind)" "0|0|run"

# ---- auto account selection with model offer ----
case_reset
ready_accounts a b
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$ACC/a/models.txt"
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/b/models.txt"
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY-AUTO-MODEL-SKIP --model gemini-4-hydrogen-low --auto-resume 0 p >"$T/amskip.out" 2>"$T/amskip.err"); am_skip=$?
ok "auto skips account without the model" "$am_skip|$(call_field -1 run-homes)" "0|b"

case_reset
ready_accounts a b
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$HOME/models.txt"
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$ACC/a/models.txt"
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$ACC/b/models.txt"
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY-AUTO-MODEL-NONE --model gemini-4-hydrogen-low --auto-resume 0 p >"$T/amnone.out" 2>"$T/amnone.err"); am_none=$?
ok "auto no account offers model exits 2" "$am_none|$(grep -c 'model gemini-4-hydrogen-low not offered by any logged-in account' "$T/amnone.err")|$(call_field -1 run-n)" "2|1|0"

case_reset
ready_accounts a b
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$HOME/models.txt"
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/a/models.txt"
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$ACC/b/models.txt"
write_usage "$ACC/a/usage.txt" 10 2026-11-13T00:00:00Z 90 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY-AUTO-MODEL-QUOTA --model gemini-4-hydrogen-low --auto-resume 0 p >"$T/amquota.out" 2>"$T/amquota.err"); am_quota=$?
ok "auto offering account out of quota exits 4" \
    "$am_quota|$(count_lines '^b: model gemini-4-hydrogen-low not offered$' "$T/amquota.err")|$(count_lines '^a: gemini weekly 10% five-hour 90%$' "$T/amquota.err")|$(count_lines '^default: model gemini-4-hydrogen-low not offered$' "$T/amquota.err")|$(call_field -1 run-n)" \
    "4|1|1|1|0"

case_reset
ready_accounts a b
printf 'FAIL\n' >"$ACC/a/models.txt"
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/b/models.txt"
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY-AUTO-UNK1 --model gemini-4-hydrogen-low --auto-resume 0 p >"$T/amunk1.out" 2>"$T/amunk1.err"); am_unk1=$?
am_unk1_home="$(call_field -1 run-homes)"
case_reset
ready_accounts a b
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$HOME/models.txt"
printf 'FAIL\n' >"$ACC/a/models.txt"
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$ACC/b/models.txt"
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY-AUTO-UNK2 --model gemini-4-hydrogen-low --auto-resume 0 p >"$T/amunk2.out" 2>"$T/amunk2.err"); am_unk2=$?
ok "auto unavailable model list ranks last" "$am_unk1|$am_unk1_home|$am_unk2|$(call_field -1 run-homes)" "0|b|0|a"

case_reset
ready_accounts a b
mkdir -p "$T/runs/agy-models"
printf '# %s\ngemini-4-hydrogen-high\n' "$(date +%s)" >"$T/runs/agy-models/a.txt"
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/a/models.txt"
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/b/models.txt"
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY-AUTO-STALE --model gemini-4-hydrogen-low --auto-resume 0 p >"$T/amstale.out" 2>"$T/amstale.err"); am_stale=$?
ok "auto stale model cache refreshes before skipping" "$am_stale|$(call_field -1 run-homes)" "0|a"

case_reset
ready_accounts a b c
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/a/models.txt"
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$ACC/b/models.txt"
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/c/models.txt"
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-15T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/c/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
drop="$(printf 'Gemini Models\tWeekly Limit Remaining\t96%%\t2026-11-13T00:00:00Z\nGemini Models\tFive Hour Limit Remaining\t2%%\t2026-11-11T12:00:00Z\n')"
(launch_model AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY_FAIL_HOME="$ACC/a" AGY_DROP_TEXT="$drop" AGY-AUTO-SWITCH --model gemini-4-hydrogen-low --auto-resume 0 "original prompt" >"$T/amswitch.out" 2>"$T/amswitch.err"); am_switch=$?
ok "auto switch skips account without the model" "$am_switch|$(call_field -1 run-n)|$(call_field -1 run-homes)" "0|2|a,c"

case_reset
ready_accounts a b
printf 'gemini-4-hydrogen-high\tHydrogen High\n' >"$ACC/a/models.txt"
printf 'gemini-4-hydrogen-low\tHydrogen Low\n' >"$ACC/b/models.txt"
write_usage "$ACC/a/usage.txt" 95 2026-11-13T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(cd "$REPO" && env AGENT_AGY_NO_MODEL_CHECK=1 AGENT_AGY_ACCOUNTS_DIR="$ACC" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-AUTO-NOMODEL --model gemini-4-hydrogen-low --auto-resume 0 p >"$T/amnomodel.out" 2>"$T/amnomodel.err"); am_nomodel=$?
ok "auto no model check keeps quota only" "$am_nomodel|$(call_field -1 models-n)|$(call_field -1 run-homes)" "0|0|a"

# ---- quota and models outside repo / disallowed repo ----
case_reset
NOREPO="$(mktemp -d)"
write_usage "$T/fixture-default.txt" 95 2026-11-20T00:00:00Z 95 2026-11-11T12:00:00Z - - - -
(cd "$NOREPO" && env AGY_USAGE_FIXTURE="$T/fixture-default.txt" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota >"$T/q-norepo.out" 2>"$T/q-norepo.err"); q_norepo=$?
ok "quota works outside repo" "$q_norepo|$(grep -c 'Gemini Models' "$T/q-norepo.out")|$(grep -c 'not inside a git repository' "$T/q-norepo.err")" "0|2|0"

case_reset
mkdir -p "$ACC/a" "$ACC/b"
ready_accounts a b
write_usage "$ACC/a/usage.txt" 91 2026-11-13T00:00:00Z 92 2026-11-11T12:00:00Z - - - -
write_usage "$ACC/b/usage.txt" 93 2026-11-20T00:00:00Z 94 2026-11-11T12:00:00Z - - - -
write_usage "$T/fixture-default.txt" 99 2026-11-21T00:00:00Z 98 2026-11-11T12:00:00Z - - - -
(cd "$NOREPO" && env AGENT_AGY_ACCOUNTS_DIR="$ACC" AGY_USAGE_FIXTURE="$T/fixture-default.txt" PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota --account all >"$T/qall-norepo.out" 2>"$T/qall-norepo.err"); qall_norepo=$?
qall_sections="$(grep -c '^== ' "$T/qall-norepo.out")"
ok "quota all works outside repo" "$qall_norepo|$qall_sections|$(grep -c 'not inside a git repository' "$T/qall-norepo.err")" "0|3|0"

case_reset
(cd "$NOREPO" && PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --models >"$T/models-norepo.out" 2>"$T/models-norepo.err"); models_norepo=$?
ok "models works outside repo" "$models_norepo|$(cat "$T/models-norepo.out")|$(grep -c 'not inside a git repository' "$T/models-norepo.err")" "0|$models_expected|0"

(cd "$NOREPO" && PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-NOREPO --model gemini-3-pro --auto-resume 0 p >"$T/run-norepo.out" 2>"$T/run-norepo.err"); run_norepo=$?
ok "run outside repo fails" "$run_norepo|$(grep -c 'not inside a git repository' "$T/run-norepo.err")" "2|1"
rm -rf "$NOREPO"

case_reset
REPO_NOAGY="$T/repo-noagy"
mkdir -p "$REPO_NOAGY"
(cd "$REPO_NOAGY" && git init -q)
printf '[agents]\nallowed = ["codex"]\n' >"$REPO_NOAGY/.agent-kit.toml"
(cd "$REPO_NOAGY" && PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --quota >"$T/q-noagy.out" 2>"$T/q-noagy.err"); q_noagy=$?
(cd "$REPO_NOAGY" && PATH="$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" --models >"$T/m-noagy.out" 2>"$T/m-noagy.err"); m_noagy=$?
ok "disallowed repo quota exits 3" "$q_noagy|$(grep -c 'not in agents.allowed' "$T/q-noagy.err")" "3|1"
ok "disallowed repo models exits 3" "$m_noagy|$(grep -c 'not in agents.allowed' "$T/m-noagy.err")" "3|1"

# ---- agent-agy --go default account and --help ----
case_reset
help_out="$("/bin/bash" "$HERE/bin/agent-agy" --help)"
ok "agy help lists --go" "$([[ "$help_out" == *'[--go]'* ]] && echo yes || echo no)" yes
GO_FAKE_BIN="$T/go-fake-bin"; mkdir -p "$GO_FAKE_BIN"
cat >"$GO_FAKE_BIN/go" <<SH
#!/usr/bin/env bash
if [[ "\$1" == env && "\$2" == GOMODCACHE ]]; then echo "$T/host-gomod"; fi
SH
chmod +x "$GO_FAKE_BIN/go"
(cd "$REPO" && env GOPRIVATE="private.invalid/*" PATH="$GO_FAKE_BIN:$AGY_BIN:$PATH" /bin/bash "$HERE/bin/agent-agy" AGY-GO-DEF --go --model gemini-3-pro --auto-resume 0 "go task" >"$T/go-def.out" 2>"$T/go-def.err"); go_def=$?
go_def_check="$(python3 - "$AGY_STATE" "$T/host-gomod" <<'PYGODEF'
import json, sys
calls = json.load(open(sys.argv[1], encoding="utf-8"))
host_mod = sys.argv[2]
call = calls[-1]
argv, env = call["argv"], call["env"]
settings = json.loads(argv[argv.index("--settings") + 1])
allow = settings["permissions"]["allow"]
print("|".join([
    "allow=" + ("yes" if "command(go)" in allow else "no"),
    "mod=" + ("yes" if env.get("GOMODCACHE") == host_mod else str(env.get("GOMODCACHE"))),
    "proxy=" + str(env.get("GOPROXY")),
    "goprivate=" + ("unset" if env.get("GOPRIVATE") is None else str(env.get("GOPRIVATE"))),
]))
PYGODEF
)"
ok "default account agy --go allows go with host cache and GOPROXY=off" "$go_def|$go_def_check" "0|allow=yes|mod=yes|proxy=off|goprivate=unset"

exit "$FAIL"
