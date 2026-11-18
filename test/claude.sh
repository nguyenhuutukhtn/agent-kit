#!/usr/bin/env bash
export AGENT_KIT_JAIL=off
set -uo pipefail
SOURCE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_NO_ADDENDUM=1
mkdir -p "$HOME" "$T/bin" "$T/repo"
export PATH="$T/bin:$SOURCE/bin:/usr/bin:/bin" CLAUDE_BIN="$T/bin/claude" T
cat >"$T/bin/agent-kit" <<'FAKE'
#!/usr/bin/env bash
case $1 in root) pwd;; config) [[ ${DENY:-0} == 1 ]] || echo claude;; esac
FAKE
cat >"$T/bin/claude" <<'FAKE'
#!/usr/bin/env bash
[[ ${1:-} != --version ]] || { echo fake; exit 0; }
printf '%s\0' "$@" >"$T/argv"
[[ ${NO_RESULT:-0} != 1 ]] || exit 0
if [[ ${ERROR_RESULT:-0} == 1 ]]; then error=true; subtype=error; else error=false; subtype=success; fi
printf '{"type":"result","subtype":"%s","is_error":%s,"result":"VERDICT: PASS","session_id":"abc-123","num_turns":2,"permission_denials":[{}],"usage":{"input_tokens":10,"cache_creation_input_tokens":5,"cache_read_input_tokens":20,"output_tokens":7,"output_tokens_details":{"thinking_tokens":3}},"modelUsage":{"claude-haiku-5-5":{}}}\n' "$subtype" "$error"
FAKE
chmod +x "$T/bin/agent-kit" "$T/bin/claude"
cd "$T/repo" || exit 1
git init -q
fail() { echo "FAIL $*" >&2; exit 1; }
agent-claude task --model opus --effort high --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || { cat "$T/stderr"; cat "$T/stdout"; fail launch; }
python3 - "$T/argv" "$AGENT_RUNS_DIR/task.run.json" <<'PY' || fail argv-registry
import json, sys
a=open(sys.argv[1], 'rb').read().decode().split('\0')
for arg in ('--model','opus','--effort','high','--output-format','stream-json','--verbose','--tools','Read,Grep,Glob,Bash','--permission-prompts','none','--strict-mcp-config','--setting-sources','','--name','agent-kit task'): assert arg in a, arg
assert not any(x in arg for arg in a for x in ('Write','Edit','--bare','bypassPermissions','--dangerously'))
r=json.load(open(sys.argv[2])); assert r['session_id']=='abc-123' and r['usage']['prompt']==35 and r['usage']['model']=='claude-haiku-5-5'
PY
grep -qx 'VERDICT: PASS' build/logs/task.out || fail output
grep -q '^usage: model=claude-haiku-5-5 provider=anthropic' build/logs/task.out || fail output-usage
grep -q 'usage: model=claude-haiku-5-5 provider=anthropic requests=2 prompt=35 cached=20 hit=57.1% miss=15 output=7 reasoning=3' "$T/stdout" || fail usage
grep -q 'permission denials: 1' "$T/stderr" || fail denials
agent-claude task --resume last --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail resume
python3 - "$T/argv" <<'PY' || fail resume-argv
import sys
a=open(sys.argv[1],'rb').read().decode().split('\0'); assert a[a.index('--resume')+1]=='abc-123'; assert a[a.index('--model')+1]=='opus'; assert a[a.index('--effort')+1]=='high'
PY
DENY=1 agent-claude denied prompt >/dev/null 2>&1; [[ $? == 3 ]] || fail denied
mv "$CLAUDE_BIN" "$T/hidden"; agent-claude missing prompt >/dev/null 2>&1; [[ $? == 127 ]] || fail missing; mv "$T/hidden" "$CLAUDE_BIN"
NO_RESULT=1 agent-claude empty --minutes 1 prompt >"$T/stdout" 2>&1 || fail empty
 grep -q '^FAILED: claude produced no result (exit 0)' build/logs/empty.out || fail empty-output
grep -q 'usage: unavailable' "$T/stdout" || fail empty-usage
ERROR_RESULT=1 agent-claude error --minutes 1 prompt >"$T/stdout" 2>&1; [[ $? != 0 ]] || fail error
# Simulate agent-run's capped result without waiting a minute.
cat >"$T/bin/agent-run" <<'FAKE'
#!/usr/bin/env bash
id=$1
mkdir -p "$AGENT_RUNS_DIR" build/logs
printf '{"cwd":"%s","model":"sonnet","effort":"high","capMinutes":1}\n' "$PWD" > "$AGENT_RUNS_DIR/$id.run.json"
printf '%s\n' '{"type":"system","subtype":"init","session_id":"capped-session"}' > "build/logs/$id.log"
printf '%s\n' 'minute cap reached' > "build/logs/$id.killed"
exit 124
FAKE
chmod +x "$T/bin/agent-run"
agent-claude capped --effort high --minutes 1 prompt >"$T/stdout" 2>"$T/stderr"; [[ $? == 124 ]] || fail cap-status
python3 - "$AGENT_RUNS_DIR/capped.run.json" <<'PY' || fail cap-session
import json, sys
assert json.load(open(sys.argv[1]))['session_id'] == 'capped-session'
PY
grep -qx 'KILLED: minute cap reached' build/logs/capped.out || fail cap-reason
grep -qx 'usage: unavailable (no result)' build/logs/capped.out || fail cap-usage
rm "$T/bin/agent-run"
agent-claude capped --resume last --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail cap-resume
python3 - "$T/argv" <<'PY' || fail cap-resume-argv
import sys
a=open(sys.argv[1], 'rb').read().decode().split('\0')
assert a[a.index('--resume')+1] == 'capped-session'
assert a[a.index('--effort')+1] == 'high'
PY
printf 'ok claude launcher\n'
