#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export HERE
python3 - <<'PY'
import json, os, pathlib, subprocess, tempfile, time, signal, traceback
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
        traceback.print_exc()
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
    def holder_derive():
        import sys
        sys.path.insert(0, str(here/'lib'))
        from runstatus import derive
        assert derive({'status':'exit 0', 'holder':os.getpid()}) == 'exit 0'
        assert derive({'status':'running', 'holder':os.getpid(), 'runner':99999999}) == 'running'
        assert derive({'status':'running', 'holder':1e20, 'runner':99999999}) == 'stale'
        assert derive({'status':'exit 0', 'holder':99999999}) == 'exit 0'
        assert derive({'status':'exit 0'}) == 'exit 0'
    case('holder status derivation', holder_derive)
    def claude_ghost_derive():
        import sys
        sys.path.insert(0, str(here/'lib'))
        import snapshot
        from runstatus import derive
        ghost_runs = base/'ghost_runs'; ghost_runs.mkdir()
        old_env = os.environ.get('AGENT_RUNS_DIR'); os.environ['AGENT_RUNS_DIR'] = str(ghost_runs)
        try:
            now = time.time()
            aged = now - 40 * 60
            recent = now - 60
            assert derive({'id':'claude-missing', 'status':'running', 'pid':0}) == 'running'
            ghost_log = logs/'claude-ghost1.jsonl'
            ghost_rec = {'id':'claude-ghost1', 'agent':'claude', 'cwd':str(repo), 'log':str(ghost_log), 'status':'running', 'pid':0, 'agentId':'ghost1abcdef'}
            ghost_reg = ghost_runs/'claude-ghost1.run.json'
            ghost_reg.write_text(json.dumps(ghost_rec))
            os.utime(ghost_reg, (aged, aged))
            assert derive(ghost_rec) == 'done'
            row = snapshot.run_row(ghost_rec)
            assert row['status'] == 'done' and row['subagent'] is True and row['kind'] == 'ready', row
            ghost_log.write_text('x\n')
            os.utime(ghost_log, (recent, recent))
            assert derive(ghost_rec) == 'running'
            os.utime(ghost_log, (aged, aged))
            assert derive(ghost_rec) == 'done'
            fresh_rec = {'id':'claude-fresh1', 'agent':'claude', 'status':'running', 'pid':0}
            (ghost_runs/'claude-fresh1.run.json').write_text(json.dumps(fresh_rec))
            assert derive(fresh_rec) == 'running'
            other_rec = {'id':'OTHER-old', 'agent':'claude', 'status':'running', 'pid':0}
            other_reg = ghost_runs/'OTHER-old.run.json'
            other_reg.write_text(json.dumps(other_rec))
            os.utime(other_reg, (aged, aged))
            assert derive(other_rec) == 'running'
            assert derive(dict(ghost_rec, pid=os.getpid())) == 'running'
            assert derive(dict(ghost_rec, holder=os.getpid())) == 'running'
            assert derive(dict(ghost_rec, runner=os.getpid())) == 'running'
            assert derive(dict(ghost_rec, runner=99999999)) == 'stale'
        finally:
            if old_env is None: os.environ.pop('AGENT_RUNS_DIR', None)
            else: os.environ['AGENT_RUNS_DIR'] = old_env
    case('claude ghost subagent status derivation', claude_ghost_derive)
    def consumers():
        import sys
        sys.path.insert(0, str(here/'lib'))
        import close, claude_procs
        path=runs/'CONSUMER.run.json'
        path.write_text(json.dumps({'id':'CONSUMER','status':'running','holder':os.getpid(),'runner':99999999,'pid':123456}))
        old=os.environ.get('AGENT_RUNS_DIR'); os.environ['AGENT_RUNS_DIR']=str(runs)
        try:
            assert close.mark_closed('CONSUMER', 'now') == 'running'
            assert 'closed' not in json.loads(path.read_text())
            assert {123456,99999999}.issubset(claude_procs._running_pids(str(runs)))
            path.write_text(json.dumps({'id':'CONSUMER','status':'running','holder':99999999,'runner':99999999,'pid':123456}))
            assert 123456 not in claude_procs._running_pids(str(runs))
        finally:
            if old is None: os.environ.pop('AGENT_RUNS_DIR', None)
            else: os.environ['AGENT_RUNS_DIR']=old
    case('close and process protection use derived status', consumers)


    def wrapper_cases():
        home=base/'home'; home.mkdir(); fake=base/'bin'; fake.mkdir()
        subprocess.run(['git','init','-q',str(repo)], check=True)
        (repo/'.agent-kit.toml').write_text('[agents]\nallowed = ["agy"]\n')
        agy=fake/'agy'
        agy.write_text("""#!/usr/bin/env python3
import json, os, pathlib, sys, time
root=pathlib.Path(os.environ['TEST_ROOT'])
with open(root/'args', 'a') as f: f.write(json.dumps(sys.argv[1:])+'\\n')
with open(root/'env', 'a') as f: f.write(json.dumps({k:os.getenv(k) for k in ('AGENT_RUN_HOLDER','AGENT_RUN_WRAPPER_VERDICT')})+'\\n')
n=len((root/'env').read_text().splitlines())
(root/('started'+str(n))).touch()
while not (root/('release'+str(n))).exists(): time.sleep(.05)
if n == 1 and (os.environ.get('TEST_RESUME') or os.environ.get('TEST_BLOCKED')):
 print(pathlib.Path(os.environ['FIXTURE']).read_text())
else:
 print(json.dumps({'event':'result','result':{'conversation_id':'11111111-2222-3333-4444-555555555555','status':'SUCCESS','response':'done'}}))
""")
        agy.chmod(0o755)
        e=env.copy(); e.update(HOME=str(home), PATH=str(fake)+':'+str(here/'bin')+':'+e['PATH'], TEST_ROOT=str(base), FIXTURE=str(fixtures/'ew1-denied-background.jsonl'), AGENT_NOTIFY='0', AGENT_KIT_NO_ADDENDUM='1', AGENT_AGY_NO_MODEL_CHECK='1', AGENT_RUN_WATCHDOG_INTERVAL='.05', AGENT_RUN_NETWATCH_INTERVAL='.02', AGENT_NOTIFY_CHILD_TIMEOUT='.2')
        e.pop('AGENT_AGY_ACCOUNTS_DIR', None); e.pop('AGENT_KIT_LIB', None)
        def until(fn):
            end=time.monotonic()+15
            while time.monotonic()<end:
                if fn(): return
                time.sleep(.05)
            raise AssertionError('timed out waiting for condition')
        def launch(id, extra, args=()):
            return subprocess.Popen([str(here/'bin/agent-agy'), id, '--account','default','--minutes','5', *args, 'prompt'], cwd=repo, env=dict(e, **extra), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        p=launch('WAIT', {'TEST_RESUME':'1'})
        try:
            until(lambda:(base/'started1').exists() and (runs/'WAIT.run.json').exists())
            waiter=subprocess.Popen([str(here/'bin/agent-status'),'WAIT','--wait'], env=e, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            (base/'release1').touch()
            until(lambda:(base/'started2').exists() or p.poll() is not None)
            assert (base/'started2').exists(), 'resume did not start'
            assert waiter.poll() is None, 'wait returned before wrapper exited'
            current=json.loads((runs/'WAIT.run.json').read_text())
            assert current['status']=='running' and 'ended' not in current and current['holder']==p.pid, current
            (base/'release2').touch()
            assert p.wait(15)==0
            out, err=waiter.communicate(timeout=15)
            assert waiter.returncode==0 and out.splitlines()[0]=='WAIT exit 0', (out,err)
            current=json.loads((runs/'WAIT.run.json').read_text())
            assert 'holder' not in current and current['ended'], current
            assert current['pnpm'] is False and current['preset'] == '', current
            assert all(all(v is None for v in row.values()) for row in map(json.loads,(base/'env').read_text().splitlines()))
        finally:
            if p.poll() is None: p.kill(); p.wait()
        for f in ('env','args','started1','started2','release1','release2'):
            (base/f).unlink(missing_ok=True)
        p=launch('TERM', {})
        try:
            until(lambda:(base/'started1').exists() and (runs/'TERM.run.json').exists())
            p.send_signal(signal.SIGTERM)
            (base/'release1').touch()
            assert p.wait(15)==143
            status=subprocess.run([str(here/'bin/agent-status'),'TERM'],env=e,capture_output=True,text=True)
            assert status.stdout.splitlines()[0]=='TERM exit 143', status.stdout
        finally:
            if p.poll() is None: p.kill(); p.wait()
        def reset():
            for name in ('env','args','started1','started2','release1','release2'):
                (base/name).unlink(missing_ok=True)
        def record(id): return json.loads((runs/(id+'.run.json')).read_text())
        reset()
        p=launch('PNPM', {}, ('--pnpm',))
        try:
            until(lambda:(base/'started1').exists())
            (base/'release1').touch()
            assert p.wait(15)==0
            assert record('PNPM')['pnpm'] is True
        finally:
            if p.poll() is None: p.kill(); p.wait()
        reset()
        r=record('PNPM'); r['preset']='worktree'
        (runs/'PNPM.run.json').write_text(json.dumps(r))
        p=launch('PNPM', {}, ('--resume','last'))
        try:
            until(lambda:(base/'started1').exists() or p.poll() is not None)
            assert (base/'started1').exists(), 'resume did not start'
            args=json.loads((base/'args').read_text().splitlines()[0])
            settings=json.loads(args[args.index('--settings')+1])
            rules=json.dumps(settings)
            assert 'pnpm run verify' in rules and 'git branch --show-current' in rules, rules
            (base/'release1').touch()
            assert p.wait(15)==0
            r=record('PNPM'); assert r['pnpm'] is True and r['preset']=='worktree', r
        finally:
            if p.poll() is None: p.kill(); p.wait()
        reset()
        p=launch('BLOCK', {'TEST_BLOCKED':'1'}, ('--auto-resume','0'))
        try:
            until(lambda:(base/'started1').exists())
            (base/'release1').touch()
            assert p.wait(15)==5
            r=record('BLOCK'); assert r['status'].startswith('blocked:') and r.get('ended') and 'holder' not in r, r
        finally:
            if p.poll() is None: p.kill(); p.wait()
        reset()
        p=launch('CAP', {'AGENT_RUN_TEST_CAP_SECONDS':'1'})
        try:
            until(lambda:(base/'started1').exists())
            assert p.wait(15)==124
            r=record('CAP'); assert r['status'].startswith('killed:') and r.get('ended') and 'holder' not in r, r
        finally:
            if p.poll() is None: p.kill(); p.wait()
        reset()
        p=launch('KILL', {}, ('--attached',))
        try:
            until(lambda:(base/'started1').exists() and (runs/'KILL.run.json').exists())
            p.kill(); p.wait()
            (base/'release1').touch()
            def stale():
                q=subprocess.run([str(here/'bin/agent-status'),'KILL'],env=e,capture_output=True,text=True)
                return q.stdout.startswith('KILL stale')
            until(stale)
            r=record('KILL'); assert r['status']=='running' and r.get('sub_status')=='exit 0' and 'ended' not in r, r
        finally:
            if p.poll() is None: p.kill(); p.wait()
        reset()
        p=launch('REFUSE', {})
        try:
            until(lambda:(base/'started1').exists())
            (logs/'REFUSE.out').mkdir()
            (base/'release1').touch()
            code=p.wait(15); assert code==3, (code,record('REFUSE'))
            r=record('REFUSE'); assert r['status']=='exit 3' and r.get('ended') and 'holder' not in r, r
        finally:
            if p.poll() is None: p.kill(); p.wait()
    case('wrapper wait spans resumes and TERM finalizes', wrapper_cases)
raise SystemExit(bool(fail))
PY
