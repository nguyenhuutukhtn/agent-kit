#!/usr/bin/env bash
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export HERE
python3 - <<'PY'
import json, os, pathlib, subprocess, tempfile
here = pathlib.Path(os.environ['HERE'])
fixtures = here/'test/fixtures/agy'
fail = 0

def case(name, fn):
    global fail
    try:
        fn()
        print('ok - ' + name, flush=True)
    except Exception as exc:
        fail += 1
        print('not ok - ' + name + ': ' + repr(exc), flush=True)

with tempfile.TemporaryDirectory() as temp:
    base = pathlib.Path(temp); repo = base/'repo'; logs = repo/'build/logs'; logs.mkdir(parents=True)
    runs = base/'runs'; runs.mkdir(); log = logs/'TEST.log'
    env = os.environ.copy(); env['AGENT_RUNS_DIR'] = str(runs)
    record = {'id':'TEST', 'agent':'agy', 'cwd':str(repo), 'log':str(log), 'status':'exit 0', 'runner':os.getppid()}
    def write_record(): (runs/'TEST.run.json').write_text(json.dumps(record))
    def call(*args):
        return subprocess.run([str(here/'bin/agent-status'), 'TEST', *args], env=env, text=True, capture_output=True)
    def check(expected, status='exit 0'):
        record['status'] = status; write_record()
        p = call(); assert p.returncode == 0, p.stderr
        assert p.stdout.splitlines() == ['TEST '+status] + expected, p.stdout
        p = subprocess.run(['python3', str(here/'lib/runstatus.py'), 'TEST'], env=env, text=True, capture_output=True)
        assert p.returncode == 0 and p.stdout == 'TEST '+status+'\n', p.stdout
        p = subprocess.run(['python3', str(here/'lib/runstatus.py'), 'TEST', '--notes-only'], env=env, text=True, capture_output=True)
        assert p.returncode == 0 and p.stdout.splitlines() == expected, p.stdout
    ew = (fixtures/'ew1-denied-background.jsonl').read_text()
    mcp = (fixtures/'mcp-denied.jsonl').read_text()
    stderr = (fixtures/'mcp-denied.stderr').read_text()
    def full():
        log.write_text(ew); check(['denied: agent-task start EW-1 x2'])
        p = call('--wait'); assert p.returncode == 0 and p.stdout.splitlines() == ['TEST exit 0', 'denied: agent-task start EW-1 x2'], p.stdout
    case('full fixture and ended wait', full)
    def mcp_case():
        log.write_text(mcp+stderr); check(['denied: mcp(agentkit/ask_pm) x1'])
        log.write_text(stderr); check(['denied: mcp x1'])
    case('mcp denial and jetski attribution', mcp_case)
    def waiting():
        lines = ew.splitlines(keepends=True)
        end = next(i for i, line in enumerate(lines) if '"step_index":65' in line and '"state":"DONE"' in line)
        log.write_text(''.join(lines[:end+1])); check(['waiting-background: 5 polls'], 'running'); check([])
    case('background waiting only while running', waiting)
    def secret():
        step = {'step_update': {'state':'ERROR','step_type':'tool','tool_name':'run_command','tool_info':{'error':{'message':'unsandboxed "curl --token secretvalue": user denied'}}}}
        log.write_text(json.dumps(step)+'\n'); check(['denied: curl --token *** x1']); assert 'secretvalue' not in call().stdout
    case('redact denial target', secret)
    def review_cases():
        jetski = lambda kind: 'jetski: no output produced for the "'+kind+'" permission\n'
        log.write_text(jetski('mcp')+jetski('shell')); check(['denied: shell x2'])
        def event(step): return json.dumps({'step_update':step})+'\n'
        command = {'step_type':'tool','step_index':1,'tool_name':'run_command','state':'ACTIVE','tool_info':{'parameters':{'CommandLine':'echo pending'}}}
        other = {'step_type':'tool','step_index':2,'tool_name':'manage_task','state':'ERROR','tool_info':{'error':{'message':'denied permission for manage_task'}}}
        log.write_text(event(command)+event(other)+jetski('shell')); check(['denied: manage_task x1'])
        log.write_text(event(command)+'--- agent-run resume attempt ---\n'+jetski('shell')); check(['denied: shell x1'])
        log.write_text(event(other)+'--- agent-run resume attempt ---\n'+event(command)+jetski('shell')); check(['denied: echo pending x2'])
        command['state']='ERROR'; command['tool_info']['error']={'message':'unsandboxed "echo \x1bhello\x07": user denied'}
        log.write_text(event(command)); check(['denied: echo hello x1'])
        poll = {'step_type':'tool','tool_name':'wait','state':'DONE'}
        active = {'step_type':'tool','tool_name':'run_command','state':'ACTIVE'}
        log.write_text(event(poll)*3+event(active)); check([], 'running')
        log.write_bytes(event(command).encode()+b'x'*(2*1024*1024+10)+b'\n'+event(command).encode()); check(['denied: echo hello x1'])
    case('review denial, active tool and bounded tail cases', review_cases)
    def wait_exit_and_question():
        log.write_text(ew); record['status']='exit 7'; write_record()
        p=call('--wait'); assert p.returncode == 1 and p.stdout.splitlines() == ['TEST exit 7', 'denied: agent-task start EW-1 x2'], (p.returncode,p.stdout)
        (logs/'TEST.ask').write_text('Need input?')
        p=call('--wait'); assert p.returncode == 1 and p.stdout.splitlines() == ['TEST exit 7 asking', 'denied: agent-task start EW-1 x2', 'question: Need input?'], (p.returncode,p.stdout)
        (logs/'TEST.ask').unlink()
    case('ended wait retains exit code and orders question', wait_exit_and_question)
    def unsafe():
        log.write_text(ew); record['agent']='codex'; check([]); record['agent']='agy'
        log.unlink(); check([])
        target=base/'target'; target.write_text(ew); log.symlink_to(target); check([]); log.unlink()
        log.write_text('garbage\n{bad json\n'); check([])
    case('non-agy, missing, symlink and garbage logs', unsafe)
raise SystemExit(bool(fail))
PY
