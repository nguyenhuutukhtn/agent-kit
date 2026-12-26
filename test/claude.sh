#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -uo pipefail
SOURCE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_NO_ADDENDUM=1
unset CLAUDE_CONFIG_DIR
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
if [[ -n ${RATE_EVENTS:-} ]]; then printf '%b\n' "$RATE_EVENTS"; fi
if [[ ${ERROR_RESULT:-0} == 1 ]]; then error=true; subtype=error; else error=false; subtype=success; fi
if [[ -n ${FIRST_RESULT:-} ]]; then printf '{"type":"result","subtype":"success","is_error":false,"result":"%s","session_id":"abc-123"}\n' "$FIRST_RESULT"; fi
printf '{"type":"result","subtype":"%s","is_error":%s,"result":"%s","session_id":"abc-123","num_turns":2,"permission_denials":[{}],"usage":{"input_tokens":10,"cache_creation_input_tokens":5,"cache_read_input_tokens":20,"output_tokens":7,"output_tokens_details":{"thinking_tokens":3}},"modelUsage":{"claude-haiku-5-5":{}}}\n' "$subtype" "$error" "${RESULT_TEXT:-VERDICT: PASS}"
FAKE
chmod +x "$T/bin/agent-kit" "$T/bin/claude"
cd "$T/repo" || exit 1
git init -q
fail() { rm -f "$T/bin/agent-run"; echo "FAIL $*" >&2; exit 1; }
agent-claude task --model opus --effort high --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || { cat "$T/stderr"; cat "$T/stdout"; fail launch; }
python3 - "$T/argv" "$AGENT_RUNS_DIR/task.run.json" <<'PY' || fail argv-registry
import json, sys
a=open(sys.argv[1], 'rb').read().decode().split('\0')
rules='You are a read-only reviewer. Run git in the current working directory, never with -C. Produce the final message in English, with findings one per line as path:line — BLOCK|SHOULD|NOTE: <fix> and a last VERDICT line.\nCheck the PM inbox only by prefixing a command you already run: agent-ask task --inbox; <command>. Missing information? Run: agent-ask task "<question>" and use its answer. Filter large output.\nDo not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl.'
assert a == ['-p','--model','opus','--output-format','stream-json','--verbose','--tools','Read,Grep,Glob,Bash','--allowedTools','Read,Grep,Glob,Bash(git diff:*),Bash(git log:*),Bash(git show:*),Bash(git status:*),Bash(agent-ask:*)','--permission-prompts','none','--strict-mcp-config','--setting-sources','','--append-system-prompt',rules,'--name','agent-kit task','--effort','high','prompt','']
for arg in ('--model','opus','--effort','high','--output-format','stream-json','--verbose','--tools','Read,Grep,Glob,Bash','--permission-prompts','none','--strict-mcp-config','--setting-sources','','--name','agent-kit task'): assert arg in a, arg
assert not any(x in arg for arg in a for x in ('Write','Edit','--bare','bypassPermissions','--dangerously'))
r=json.load(open(sys.argv[2])); assert r['session_id']=='abc-123' and r['usage']['prompt']==35 and r['usage']['model']=='claude-haiku-5-5'
PY
grep -qx 'VERDICT: PASS' build/logs/task.out || fail output
grep -q '^usage: model=claude-haiku-5-5 provider=anthropic' build/logs/task.out || fail output-usage
grep -q 'usage: model=claude-haiku-5-5 provider=anthropic requests=2 prompt=35 cached=20 hit=57.1% miss=15 output=7 reasoning=3' "$T/stdout" || fail usage
grep -q 'permission denials: 1' "$T/stderr" || fail denials
agent-claude coder --role coding --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail coding
python3 - "$T/argv" "$AGENT_RUNS_DIR/coder.run.json" "$T/repo" "$AGENT_RUNS_DIR" <<'PYTEST' || fail coding-argv
import json, os, sys
a=open(sys.argv[1], 'rb').read().decode().split('\0')
def val(flag): return a[a.index(flag)+1]
assert val('--tools') == 'Read,Edit,Write,Grep,Glob,Bash'
assert val('--allowedTools') == 'Read,Grep,Glob,Bash,Edit(//%s/**),Write(//%s/**)' % (os.path.realpath(sys.argv[3]).lstrip('/'), os.path.realpath(sys.argv[3]).lstrip('/'))
assert val('--permission-mode') == 'acceptEdits' and val('--setting-sources') == ''
s=json.loads(val('--settings'))['sandbox']
assert s['enabled'] and s['autoAllowBashIfSandboxed'] and not s['allowUnsandboxedCommands'] and s['failIfUnavailable']
assert s['filesystem']['allowWrite'] == [os.path.realpath(sys.argv[3]), os.path.realpath(sys.argv[4])]
r=json.load(open(sys.argv[2])); assert r['role'] == 'coding' and r['sandbox'] == 'workspace-write'
assert all(l in val('--append-system-prompt') for l in ('Do not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl.', 'Reading code: locate with grep -n (or rg -n) first, then read at most about 150 lines per sed -n range; never cat a file over 16 KB.', 'Before writing new code, reuse what the repo, the standard library or the platform already provides; write the minimum the brief needs, never cutting validation, error handling or tests.'))
PYTEST
# Relative run directories and symlinked roots resolve to canonical grants.
ln -s "$T/repo" "$T/link"
cd "$T/repo" || exit 1
AGENT_RUNS_DIR=../relative-runs agent-claude relative --role coding --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || { cat "$T/stderr"; fail relative-launch; }
python3 - "$T/argv" "$T/repo" <<'PYTEST' || fail realpath-grants
import json,os,sys
a=open(sys.argv[1],'rb').read().decode().split('\0'); root=os.path.realpath(sys.argv[2])
s=json.loads(a[a.index('--settings')+1])['sandbox']
assert s['filesystem']['allowWrite'] == [root, os.path.realpath(root+'/../relative-runs')]
assert a[a.index('--allowedTools')+1] == 'Read,Grep,Glob,Bash,Edit(//%s/**),Write(//%s/**)' % (root.lstrip('/'),root.lstrip('/'))
PYTEST
cd "$T/repo" || exit 1
# Simulate the wrapper probe and capture the launcher invocation, including its required jail mode.
cat >"$T/bin/agent-run" <<'FAKE'
#!/usr/bin/env bash
if [[ ${1:-} == --jail-probe ]]; then
    [[ ${PROBE_STATUS:-0} == 0 ]] || printf 'first reason\nsecond reason\n' >&2
    exit "${PROBE_STATUS:-0}"
fi
printf '%s\0' "$AGENT_KIT_JAIL" "$@" > "$T/run-argv"
exit 75
FAKE
chmod +x "$T/bin/agent-run"
cd "$T/link" || exit 1
AGENT_KIT_JAIL=auto agent-claude jailed --role coding prompt >"$T/stdout" 2>"$T/stderr"; [[ $? == 75 ]] || fail jailed-launch
python3 - "$T/run-argv" "$T/repo" <<'PYTEST' || fail jailed-argv
import os,sys
a=open(sys.argv[1],'rb').read().decode().split('\0'); root=os.path.realpath(sys.argv[2]).lstrip('/')
assert a[0]=='require' and '--jail' in a and a[a.index('--sandbox')+1]=='danger-full-access'
assert '--settings' not in a and a[a.index('--allowedTools')+1]=='Read,Grep,Glob,Bash,Edit(//%s/**),Write(//%s/**)' % (root,root)
PYTEST
PROBE_STATUS=1 AGENT_KIT_JAIL=auto agent-claude fallback --role coding prompt >"$T/stdout" 2>"$T/stderr"; [[ $? == 75 ]] || fail fallback-status
grep -qx 'agent-claude: jail unavailable (first reason second reason); using the Claude sandbox' "$T/stderr" || fail fallback-warning
PROBE_STATUS=2 AGENT_KIT_JAIL=auto agent-claude badprobe --role coding prompt >"$T/stdout" 2>"$T/stderr"; [[ $? == 2 ]] || fail probe-error
grep -qx 'agent-claude: first reason second reason' "$T/stderr" || fail probe-error-message
rm "$T/bin/agent-run"
cd "$T/repo" || exit 1
agent-claude coder --resume last --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail coding-resume
python3 - "$T/argv" "$AGENT_RUNS_DIR/coder.run.json" <<'PYTEST' || fail coding-resume-argv
import json, sys
a=open(sys.argv[1],'rb').read().decode().split('\0'); assert a[a.index('--resume')+1] == 'abc-123' and '--settings' in a
r=json.load(open(sys.argv[2])); assert r['role'] == 'coding' and r['sandbox'] == 'workspace-write'
PYTEST
agent-claude coder --resume last --role review --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail review-override
python3 - "$T/argv" "$AGENT_RUNS_DIR/coder.run.json" <<'PYTEST' || fail review-override-argv
import json, sys
a=open(sys.argv[1],'rb').read().decode().split('\0'); assert '--settings' not in a and a[a.index('--tools')+1] == 'Read,Grep,Glob,Bash'
r=json.load(open(sys.argv[2])); assert r['role'] == 'review' and r['sandbox'] == 'read-only'
PYTEST
python3 - "$AGENT_RUNS_DIR/coder.run.json" <<'PYTEST'
import json,sys
p=sys.argv[1]; r=json.load(open(p)); r.pop('role',None); json.dump(r,open(p,'w'))
PYTEST
agent-claude coder --resume last --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail legacy-resume
python3 - "$T/argv" <<'PYTEST' || fail legacy-review
import sys
a=open(sys.argv[1],'rb').read().decode().split('\0'); assert a[a.index('--tools')+1]=='Read,Grep,Glob,Bash'
PYTEST
for unsafe in 'repo,comma' 'repo space'; do
    mkdir -p "$T/$unsafe"
    (cd "$T/$unsafe" && agent-claude unsafe --role coding prompt >"$T/stdout" 2>"$T/stderr")
    [[ $? == 2 ]] || fail unsafe-root
    grep -q 'repository path cannot contain a comma or space' "$T/stderr" || fail unsafe-root-message
done
agent-claude bad --role coder prompt >"$T/stdout" 2>"$T/stderr"; [[ $? == 2 ]] || fail invalid-role-status
grep -qx 'invalid role: coder (review|coding)' "$T/stderr" || fail invalid-role-message
agent-claude routed --role coding --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail route-setup
printf 'file:1 — fix this\n' >"$T/findings"
cat >"$T/bin/agent-claude" <<'FAKE'
#!/usr/bin/env bash
printf '%s\0' "$@" >"$T/routed-argv"
FAKE
chmod +x "$T/bin/agent-claude"
agent-route routed "$T/findings" --minutes 3 >"$T/stdout" 2>"$T/stderr" || fail route
python3 - "$T/routed-argv" <<'PYTEST' || fail route-argv
import sys
a=open(sys.argv[1],'rb').read().decode().split('\0'); assert a[:5] == ['routed','--resume','last','--minutes','3'] and 'fix this' in a[5]
PYTEST
rm "$T/bin/agent-claude"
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
CACHE_TEMP="$T/rate-cache"
mkdir -p "$CACHE_TEMP"
RATE_EVENTS='{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"seven_day":{"utilization":0.20,"resetsAt":1794800000}}}}\n{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1794888000,"rateLimitType":"five_hour","unifiedWindows":{"five_hour":{"utilization":0.07,"resetsAt":1794867000,"status":"allowed"},"seven_day":{"utilization":0.61,"resetsAt":1794888000,"status":"allowed"}}}}' CLAUDE_CONFIG_DIR= AGENT_KIT_CACHE="$CACHE_TEMP" agent-claude rate-test --minutes 1 prompt >"$T/stdout" 2>"$T/stderr"; status=$?
[[ $status == 0 ]] || fail rate-status
python3 - "$CACHE_TEMP/claude-rate.json" "$CACHE_TEMP" <<'PY' || fail rate-cache-content
import glob, json, sys
data = json.load(open(sys.argv[1]))
assert data["seven_day"]["used_percentage"] == 61
assert data["seven_day"]["resets_at"] == 1794888000
assert data["five_hour"]["used_percentage"] == 7
assert data["five_hour"]["resets_at"] == 1794867000
assert data["account"] == "-"
assert isinstance(data["updated"], int)
hashed = [x for x in glob.glob(sys.argv[2] + "/claude-rate.*.json") if not x.endswith("/claude-rate.json")]
assert len(hashed) >= 1
hdata = json.load(open(hashed[0]))
assert hdata["account"] == "-" and hdata["five_hour"]["used_percentage"] == 7
PY
RATE_EVENTS='{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.15,"resetsAt":1794867000}}}}' CLAUDE_CONFIG_DIR="$T/claude-b" AGENT_KIT_CACHE="$CACHE_TEMP" agent-claude rate-account --minutes 1 prompt >"$T/stdout" 2>"$T/stderr"; status=$?
[[ $status == 0 ]] || fail rate-account-status
python3 - "$CACHE_TEMP" <<'PY' || fail rate-account-content
import glob, json, sys
p = [x for x in glob.glob(sys.argv[1] + "/claude-rate.*.json") if not x.endswith("/claude-rate.json")]
accs = {json.load(open(x)).get("account"): json.load(open(x))["five_hour"]["used_percentage"] for x in p}
assert accs.get("claude-b") == 15
default_data = json.load(open(sys.argv[1] + "/claude-rate.json"))
assert default_data["five_hour"]["used_percentage"] == 7
PY
printf '%s' '{"updated":1,"seven_day":{"used_percentage":5,"resets_at":2}}' >"$CACHE_TEMP/claude-rate.json"
RATE_EVENTS='{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":true,"resetsAt":1794867000}}}}\n{"type":"rate_limit_event","rate_limit_info":{}}' CLAUDE_CONFIG_DIR= AGENT_KIT_CACHE="$CACHE_TEMP" agent-claude rate-bad --minutes 1 prompt >"$T/stdout" 2>"$T/stderr"; status=$?
[[ $status == 0 ]] || fail rate-bad-status
[[ $(cat "$CACHE_TEMP/claude-rate.json") == '{"updated":1,"seven_day":{"used_percentage":5,"resets_at":2}}' ]] || fail rate-bad-file
# Report clobber: a resumed turn (wake-up or fix round) keeps the earlier report in .out.
printf -- '- Output 1 mapped — app.txt:1\nusage: model=x\n' >build/logs/keep.out
printf '{"session_id":"keep-session","cwd":"%s","role":"coding"}\n' "$PWD" >"$AGENT_RUNS_DIR/keep.run.json"
RESULT_TEXT='done, tests pass' agent-claude keep --resume last --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail keep-wakeup
grep -qx -- '- Output 1 mapped — app.txt:1' build/logs/keep.out || fail keep-wakeup-report
grep -qx 'done, tests pass' build/logs/keep.out || fail keep-wakeup-new
RESULT_TEXT='fix round summary' agent-claude keep --resume last --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail keep-fix
grep -qx -- '- Output 1 mapped — app.txt:1' build/logs/keep.out && grep -qx 'done, tests pass' build/logs/keep.out && grep -qx 'fix round summary' build/logs/keep.out || fail keep-fix-report
# Fresh (non-resume) coding fix-round run keeps the earlier report too; a review-role run does not carry old output.
printf -- '- Output 1 mapped — app.txt:1\nusage: model=x\n' >build/logs/fresh.out
RESULT_TEXT='fix summary' agent-claude fresh --role coding --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail keep-fresh
grep -qx -- '- Output 1 mapped — app.txt:1' build/logs/fresh.out && grep -qx 'fix summary' build/logs/fresh.out || fail keep-fresh-report
printf 'old findings\n' >build/logs/rev.out
RESULT_TEXT='new review' agent-claude rev --role review --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail rev-run
! grep -q 'old findings' build/logs/rev.out || fail rev-no-carry
# Two final messages in one run (background-task wake-up): both reach .out and the gate passes.
FIRST_RESULT='- Output one done — app.txt:1\n- Output two done — app.txt:2' RESULT_TEXT='done, tests pass' agent-claude two --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail two-results
grep -qx -- '- Output one done — app.txt:1' build/logs/two.out && grep -qx 'done, tests pass' build/logs/two.out || fail two-results-out
mkdir -p docs/reports; cp build/logs/two.out docs/reports/two.md
printf '# two\n\n## Output\n\n1. Output one.\n2. Output two.\n\n## Verify\n\n```sh\ntrue\n```\n' >"$T/brief-two.md"
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-two.md" "$PWD" two >"$T/gate.out" 2>&1 || { cat "$T/gate.out"; fail two-results-gate; }
rm -f docs/reports/two.md; mv build/logs/two.out "$T/two.out"; printf 'done, tests pass\n' >build/logs/two.out
python3 "$SOURCE/lib/pipeline.py" acceptance-gate "$T/brief-two.md" "$PWD" two >"$T/gate.out" 2>&1 && fail two-results-gate-neg
printf 'ok claude launcher\n'
