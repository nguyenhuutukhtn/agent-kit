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
printf '{"type":"result","subtype":"success","is_error":false,"result":"%s","session_id":"abc-123","num_turns":2,"permission_denials":[{}],"usage":{"input_tokens":10,"cache_creation_input_tokens":5,"cache_read_input_tokens":20,"output_tokens":7,"output_tokens_details":{"thinking_tokens":3}},"modelUsage":{"claude-haiku-5-5":{}}}\n' "${RESULT_TEXT:-VERDICT: PASS}"
FAKE
chmod +x "$T/bin/agent-kit" "$T/bin/claude"
cd "$T/repo" || exit 1
git init -q
fail() { echo "FAIL $*" >&2; exit 1; }
# Fresh review through the real wrapper, agent-run and post-run.
agent-claude task --model opus --effort high --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || { cat "$T/stderr"; fail launch; }
python3 - "$T/argv" "$AGENT_RUNS_DIR/task.run.json" <<'PY' || fail review
import json, sys
a=open(sys.argv[1], 'rb').read().decode().split('\0')
rules=('You are a read-only reviewer. Run git in the current working directory, never with -C. Produce the final message in English, with findings one per line as path:line — BLOCK|SHOULD|NOTE: <fix> and a last VERDICT line.\n'
       'Check the PM inbox only by prefixing a command you already run: agent-ask task --inbox; <command>. Missing information? Run: agent-ask task "<question>" and use its answer. Filter large output.\n'
       'Do not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl.')
assert a == ['-p','--model','opus','--output-format','stream-json','--verbose','--tools','Read,Grep,Glob,Bash','--allowedTools','Read,Grep,Glob,Bash(git diff:*),Bash(git log:*),Bash(git show:*),Bash(git status:*),Bash(agent-ask:*)','--permission-prompts','none','--strict-mcp-config','--setting-sources','','--append-system-prompt',rules,'--name','agent-kit task','--effort','high','prompt','']
r=json.load(open(sys.argv[2])); assert r['session_id']=='abc-123' and r['usage']['prompt']==35 and r['usage']['model']=='claude-haiku-5-5'
PY
grep -q '^VERDICT: PASS$' build/logs/task.out || fail review-out
grep -q '^usage: model=claude-haiku-5-5 provider=anthropic' build/logs/task.out || fail output-usage
grep -q '^usage: model=claude-haiku-5-5 provider=anthropic requests=2 prompt=35 cached=20 hit=57.1% miss=15 output=7 reasoning=3$' "$T/stdout" || fail usage
grep -qx 'permission denials: 1' "$T/stderr" || fail denials
# Coding role: claude sandbox settings and grants, no jail when AGENT_KIT_JAIL=off.
agent-claude coder --role coding --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail coding
python3 - "$T/argv" "$AGENT_RUNS_DIR/coder.run.json" "$T/repo" "$AGENT_RUNS_DIR" <<'PYTEST' || fail coding-argv
import json, os, sys
a=open(sys.argv[1], 'rb').read().decode().split('\0')
def val(flag): return a[a.index(flag)+1]
root=os.path.realpath(sys.argv[3]).lstrip('/')
assert val('--tools') == 'Read,Edit,Write,Grep,Glob,Bash'
assert val('--allowedTools') == 'Read,Grep,Glob,Bash,Edit(//%s/**),Write(//%s/**)' % (root, root)
assert val('--permission-mode') == 'acceptEdits' and val('--setting-sources') == ''
s=json.loads(val('--settings'))['sandbox']
assert s['enabled'] and s['autoAllowBashIfSandboxed'] and not s['allowUnsandboxedCommands'] and s['failIfUnavailable']
assert s['filesystem']['allowWrite'] == [os.path.realpath(sys.argv[3]), os.path.realpath(sys.argv[4])]
r=json.load(open(sys.argv[2])); assert r['role'] == 'coding' and r['sandbox'] == 'workspace-write'
assert 'Treat Owns as a planning hint (edit outside it without asking' in val('--append-system-prompt')
PYTEST
# Resume last reads run.json session and carries model/effort.
agent-claude task --resume last --minutes 1 prompt >"$T/stdout" 2>"$T/stderr" || fail resume
python3 - "$T/argv" <<'PY' || fail resume-argv
import sys
a=open(sys.argv[1],'rb').read().decode().split('\0')
assert a[a.index('--resume')+1]=='abc-123' and a[a.index('--model')+1]=='opus' and a[a.index('--effort')+1]=='high'
PY
# agent-route resumes a claude run through the launcher contract.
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
printf 'ok claude launcher\n'
