#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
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
def named(name, check):
    try:
        check()
    except Exception:
        print('FAIL ' + name, file=sys.stderr)
        raise
    print('ok   ' + name)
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
def pre(command): return dict(p, hook_event_name='PreToolUse', tool_name='Bash', tool_input={'command': command})
def post(command, response=None):
    payload = dict(p, hook_event_name='PostToolUse', tool_name='Bash', tool_input={'command': command})
    if response is not None: payload['tool_response'] = response
    return payload
def launched(ident):
    return {'stdout': 'agent-chain: %s detached pid 123 log /tmp/%s.detach.log\n' % (ident, ident), 'stderr': '', 'interrupted': False}
def deny_reason(out):
    d = out['hookSpecificOutput']; assert d['hookEventName'] == 'PreToolUse' and d['permissionDecision'] == 'deny', out
    return d['permissionDecisionReason']
launch = 'setsid nohup agent-opencode W1 "work" >build/logs/W1.log 2>&1 &'
reason = deny_reason(run(pre(launch)))
assert 'launch' in reason.lower() and 'agent-wait W1' in reason and 'run_in_background' in reason, reason
assert run(bash(launch)) is None and run(post(launch)) is None
reason = deny_reason(run(pre('true & agent-opencode W5 "work" &')))
assert 'agent-wait W5' in reason and 'W4' not in reason, reason
reason = deny_reason(run(pre('setsid nohup agent-codex W6 "work" >build/logs/W6.log 2>&1')))
assert 'agent-wait W6' in reason, reason
assert run(pre(launch), env={'AGENT_KIT_NO_WAIT_GUARD':'1'}) is None
deny_reason(run(pre(launch), env={'AGENT_KIT_NO_WAIT_GUARD':'0'}))
assert run(pre('ls -la')) is None and run(bash('ls -la')) is None
assert run(pre('setsid nohup agent-codex W2 "work" & agent-wait W2')) is None
assert run(pre('setsid nohup agent-codex W7 "work" & agent-chain --wait W7')) is None
assert run(pre('setsid nohup agent-opencode W3 --help &')) is None
assert run(pre('setsid nohup agent-opencode W8 --dry-run &')) is None
reason = deny_reason(run(pre('agent-codex W14 "work" & agent-codex --help')))
assert 'agent-wait W14' in reason, reason
reason = deny_reason(run(pre('setsid nohup agent-codex W15 "work" & agent-codex --dry-run')))
assert 'agent-wait W15' in reason, reason
ctx = run(post('agent-chain T3 --detach --brief docs/tasks/T3.md --reviewer deepseek -- agent-codex T3 "work" & agent-codex --help', launched('T3')))['hookSpecificOutput']['additionalContext']
assert 'launched T3: register a background wait now' in ctx, ctx
assert run(pre('true & agent-opencode W4 "work"')) is None
assert run(pre('agent-chain T1 --detach --brief docs/tasks/T1.md --reviewer deepseek -- agent-codex T1 "work"')) is None
ctx = run(post('agent-chain T1 --detach --brief docs/tasks/T1.md --reviewer deepseek -- agent-codex T1 "work"', launched('T1')))['hookSpecificOutput']['additionalContext']
assert 'launched T1: register a background wait now (agent-chain --wait --all --new with run_in_background)' in ctx and ctx.count('launched T1') == 1, ctx
assert run(bash('agent-chain T2 --detach --dry-run --brief docs/tasks/T2.md --reviewer deepseek -- agent-codex T2 "work"')) is None
# A refused or failed launch prints no launched warning.
def refused_launch_is_quiet():
    refused = post('agent-chain T8 --detach --brief docs/tasks/T8.md --reviewer agy:sonnet-55 --review-effort high -- agent-codex T8 "work"', {'stdout': '', 'stderr': 'agent-chain: --review-effort applies only to --reviewer deepseek|codex:<model|key>\n', 'interrupted': False})
    assert run(refused) is None, run(refused)
    assert run(post('agent-chain T9 --detach --brief docs/tasks/T9.md --reviewer deepseek -- agent-codex T9 "work"', 'Exit code 2\nagent-chain: bad launch')) is None
named('pm guard suppresses launched warning after a refused or failed launch', refused_launch_is_quiet)
# --rerun and --replace-reviewer --detach are covered by the same launch wait-guard.
def detached_subcommands_are_guarded():
    assert run(pre('agent-chain --rerun T4 --detach --from code')) is None
    assert run(pre('agent-chain --replace-reviewer T5 --detach --reviewer deepseek')) is None
    ctx = run(post('agent-chain --rerun T4 --detach --from code', launched('T4')))['hookSpecificOutput']['additionalContext']
    assert 'launched T4: register a background wait now (agent-chain --wait --all --new with run_in_background)' in ctx, ctx
    ctx = run(post('agent-chain --replace-reviewer T5 --detach --reviewer deepseek', launched('T5')))['hookSpecificOutput']['additionalContext']
    assert 'launched T5: register a background wait now (agent-chain --wait --all --new with run_in_background)' in ctx, ctx
    assert run(post('agent-chain --rerun T6 --detach --from code', {'stdout': '', 'stderr': 'agent-chain: unknown ID T6\n'})) is None
named('pm guard covers detach on rerun and replace-reviewer', detached_subcommands_are_guarded)
reason = deny_reason(run(pre('agent-codex W9 "use agent-wait" &')))
assert 'agent-wait W9' in reason, reason
reason = deny_reason(run(pre('setsid nohup agent-codex W13 "use agent-wait" >build/logs/W13.log 2>&1 &')))
assert 'agent-wait W13' in reason, reason
reason = deny_reason(run(pre('setsid nohup agent-codex W10 "run agent-chain --wait and --help now" &')))
assert 'agent-wait W10' in reason, reason
assert run(pre('echo "agent-codex W1" &')) is None
assert run(pre('setsid nohup echo "agent-codex W1" &')) is None
assert run(pre('AGENT_KIT_NO_WAIT_GUARD=1 setsid nohup agent-codex W11 "work" &')) is None
deny_reason(run(pre('AGENT_KIT_NO_WAIT_GUARD=0 setsid nohup agent-codex W12 "work" &')))
assert run('{bad') is None
PY
