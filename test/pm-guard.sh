#!/usr/bin/env bash
set -eu
export AGENT_KIT_JAIL=off
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/repo" "$tmp/runs"; touch "$tmp/repo/.agent-kit.toml"
export AGENT_RUNS_DIR="$tmp/runs" TEST_REPO="$tmp/repo" TEST_TRANSCRIPT="$tmp/transcript" TEST_HOOK="$root/hooks/claude-pm-guard.sh"
python3 - <<'PY'
import json, os, subprocess
repo=os.environ['TEST_REPO']; transcript=os.environ['TEST_TRANSCRIPT']; hook=os.environ['TEST_HOOK']
p={'cwd':repo,'session_id':'session1','transcript_path':transcript,'tool_name':'Read','tool_input':{}}
def run(payload=p, env=None):
    r=subprocess.run(['bash',hook],input=payload if isinstance(payload,str) else json.dumps(payload),text=True,capture_output=True,env=dict(os.environ,**(env or {})))
    assert r.returncode == 0 and not r.stderr
    return json.loads(r.stdout) if r.stdout else None
def usage(n):
    with open(transcript,'w') as f: f.write(json.dumps({'type':'assistant','message':{'usage':{'input_tokens':n}}})+'\n')
usage(149999); assert run() is None
usage(150000); out=run(); assert 'context guard' in out['hookSpecificOutput']['additionalContext'] and 'decision' not in out and 'deny' not in json.dumps(out)
assert run() is None
usage(200000); assert 'context guard' in run()['hookSpecificOutput']['additionalContext']
with open(os.path.join(os.environ['AGENT_RUNS_DIR'], 'pm-session1.guard.json'), 'w') as f: json.dump({'last_warned': None}, f)
usage(200000); assert 'context guard' in run()['hookSpecificOutput']['additionalContext']
usage(300000); assert run(env={'AGENT_KIT_PM_GUARD':'0'}) is None
assert run(dict(p,cwd=os.path.dirname(repo))) is None
assert run(dict(p,agent_id='child')) is None
usage(0)
def bash(command, background=False): return dict(p,tool_name='Bash',tool_input={'command':command,'run_in_background':background})
assert 'run_in_background' in run(bash('agent-chain --wait X'))['hookSpecificOutput']['additionalContext']
assert run(bash('agent-chain --wait X',True)) is None
# Clear the background wait poll before counting status calls.
os.unlink(os.path.join(os.environ['AGENT_RUNS_DIR'],'pm-session1.guard.json'))
assert run(bash('agent-status X')) is None
assert run(bash('agent-status X')) is None
assert '3 status polls' in run(bash('agent-status X'))['hookSpecificOutput']['additionalContext']
assert run(bash('agent-status X')) is None
assert run('{bad') is None
PY
