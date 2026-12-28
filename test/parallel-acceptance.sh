#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
python3 - "$HERE" <<'PY'
import json, os, pathlib, re, shlex, shutil, subprocess, sys, tempfile, time

src = pathlib.Path(sys.argv[1]); t = pathlib.Path(tempfile.mkdtemp(prefix='parallel-acceptance.'))
runs = t/'runs'; runs.mkdir(); repo = t/'repo'; repo.mkdir(); bindir = t/'bin'; bindir.mkdir()
env = dict(os.environ, PATH=str(bindir)+os.pathsep+str(src/'bin')+os.pathsep+os.environ['PATH'], AGENT_RUNS_DIR=str(runs), AGENT_KIT_MODELS=str(t/'models.toml'), AGENT_KIT_CACHE=str(t/'cache'), AGENT_NOTIFY='0', AGENT_KIT_NO_ADDENDUM='1', AGENT_AGY_ACCOUNTS_DIR=str(t/'accounts'))
failures = 0

def run(cmd, cwd=repo, extra=None):
    e = dict(env); e.update(extra or {})
    try:
        return subprocess.run([str(x) for x in cmd], cwd=str(cwd), env=e, text=True, capture_output=True, timeout=8)
    except subprocess.TimeoutExpired as exc:
        return subprocess.CompletedProcess(cmd, 124, (exc.stdout or b'').decode(errors='replace') if isinstance(exc.stdout, bytes) else (exc.stdout or ''), ((exc.stderr or b'').decode(errors='replace') if isinstance(exc.stderr, bytes) else (exc.stderr or ''))+'\ncommand timed out')

def check(name, result, condition, expected):
    global failures
    if condition:
        print('ok '+name, flush=True); return
    failures += 1
    print('FAIL '+name+'\n  command: '+shlex.join([str(x) for x in result.args])+'\n  exit status: '+str(result.returncode)+'\n  expected: '+expected+'\n  stdout tail:\n'+ '\n'.join(result.stdout.splitlines()[-12:])+'\n  stderr tail:\n'+'\n'.join(result.stderr.splitlines()[-12:]), flush=True)

def git(*args, cwd=repo):
    r=run(['git', *args], cwd); check('fixture git '+args[0], r, r.returncode==0, 'exit 0') if r.returncode else None

git('init','-q'); git('config','user.email','test@example.com'); git('config','user.name','test')
(repo/'tracked').write_text('seed\n'); git('add','tracked'); git('commit','-qm','seed'); git('branch','-M','main')
brief=t/'brief'; brief.write_text('# Brief\nOwns: `tracked`\nLane: quick\n\n## Verify\n- true\n')
fake=bindir/'agent-qwen'; fake.write_text('#!/usr/bin/env bash\nwhile [[ -n ${FAKE_GATE:-} && ! -e $FAKE_GATE ]]; do sleep 0.05; done\n'); fake.chmod(0o755)
config=repo/'.agent-kit.toml'
commands=[['agent-kit','config','pm.max_workers'], ['agent-chain','invalid','--brief',brief,'--no-review','--','agent-qwen','invalid','prompt'], ['agent-task','start','X','--dry-run'], ['agent-run','--help']]
for value in ('-1','"x"'):
    config.write_text('[pm]\nmax_workers = '+value+'\n')
    for cmd in commands:
        r=run(cmd); diag=str(config)+':2: pm.max_workers: expected an integer >= 0'
        check('max_workers '+value+' '+cmd[0],r,r.returncode!=0 and diag in r.stdout+r.stderr,'nonzero and '+diag)
config.write_text('[pm]\nmax_workers = 10\n'); r=run(commands[0]); check('max_workers 10',r,r.returncode==0 and r.stdout.strip()=='10','exit 0 and value 10')
config.write_text('[pm]\nmax_workers = 0\ninvalid_key = 1\n'); r=run(commands[0]); check('other invalid config key',r,r.returncode==0 and r.stdout.strip()=='0' and 'unknown key pm.invalid_key (ignored' in r.stderr and 'not inside a git repository' not in r.stdout+r.stderr,'exit 0, value 0, warning names invalid_key, no repository error (AK-config-schema: unknown keys warn)')
config.unlink()

# Exercise the real, host-locked chain admission with live process records, as in test/chain.sh.
registry=src/'lib/chain_registry.py'; lock=src/'lib/hostlock.py'
def clear(): shutil.rmtree(runs/'chains',ignore_errors=True)
def admit(ident,pool,n,repository='/repo',account='',override=None):
    b=t/('brief-'+ident); b.write_text('# Brief\nOwns: `file'+str(n)+'`\n')
    root='/work/'+ident
    cmd=[sys.executable,lock,'run','chains','--',sys.executable,registry,'admit',ident,repository,root,str(os.getpid()),pool,b,'0']
    if account: cmd += [root,json.dumps([root]),'normal','deepseek',account]
    return run(cmd,extra={'AGENT_KIT_MODELS':str(override)} if override else None)
def accepted(label,r): check(label,r,r.returncode==0,'admitted (exit 0)')
def refused(label,r,*needles): check(label,r,r.returncode!=0 and all(x in r.stderr for x in needles),'refused and stderr contains '+', '.join(needles))
clear()
for i,pool in enumerate(('codex','deepseek','claude'),1): accepted('disjoint chain '+str(i),admit('D'+str(i),pool,i))
clear()
for i in range(1,4): accepted('opencode-free chain '+str(i),admit('O'+str(i),'opencode-free',i))
refused('opencode-free fourth',admit('O4','opencode-free',4),'opencode-free','limit 3','O1','O2','O3')
clear(); accepted('codex first',admit('C1','codex',1)); refused('codex second',admit('C2','codex',2),'codex','limit 1','C1'); refused('codex cross repo',admit('C3','codex',3,repository='/other'),'codex','limit 1','C1')
over=t/'override.toml'; over.write_text('[pool_limits]\ncodex = 2\n'); accepted('codex override second',admit('C4','codex',4,repository='/other',override=over))
clear(); over.write_text('[model.agy-hydrogen-high]\naccounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]\n')
accepted('agy first account',admit('G1','agy-gemini',1,account='acc1',override=over)); refused('agy duplicate account',admit('GD','agy-gemini',2,account='acc1',override=over),'acc1','G1')
for i in range(2,6): accepted('agy account '+str(i),admit('G'+str(i),'agy-gemini',i,account='acc'+str(i),override=over))
refused('agy capacity',admit('G6','agy-gemini',6,account='acc6',override=over),'agy-gemini','limit 5')
clear()
for value in ('codex = 0','codex = -1','codex = "two"','codex = true'):
    over.write_text('[pool_limits]\n'+value+'\n'); r=run([sys.executable,src/'lib/models.py'],extra={'AGENT_KIT_MODELS':str(over)}); check('invalid registry '+value,r,r.returncode!=0 and str(over)+':2:' in r.stderr,'nonzero with file and line')
over.write_text('[pool_limits]\nunknown-pool = 2\n'); r=run([sys.executable,src/'lib/models.py'],extra={'AGENT_KIT_MODELS':str(over)}); check('unknown pool warns and is ignored',r,r.returncode==0 and str(over)+':2:' in r.stderr and 'unknown pool unknown-pool (ignored; newer agent-kit?)' in r.stderr,'exit 0 with warning naming file and line')

# Keep an actual chain running while checking its reserved run IDs.
gate=t/'release'; chaincmd=['agent-chain','T-04','--brief',str(brief),'--no-review','--','agent-qwen','T-04','prompt']
log=(t/'chain.log').open('w+'); proc=subprocess.Popen(chaincmd,cwd=str(repo),env=dict(env,FAKE_GATE=str(gate)),stdout=log,stderr=subprocess.STDOUT,start_new_session=True)
try:
    record=runs/'chains/T-04.json'; end=time.monotonic()+6
    while time.monotonic()<end and not record.exists() and proc.poll() is None: time.sleep(.05)
    log.flush(); log.seek(0); output=log.read(); live=record.exists() and json.loads(record.read_text()).get('state')=='running'
    r=subprocess.CompletedProcess(chaincmd,proc.poll() if proc.poll() is not None else 0,output,'')
    check('T-04 chain running',r,live,'live chain registered')
    for ident,allowed in [('T-04-e2e',True),('T-04',False),('T-04-review',False)]:
        r=run(['agent-run',ident,'--','true']); check('run '+ident,r,(r.returncode==0 if allowed else r.returncode!=0 and 'T-04' in r.stderr),'allowed' if allowed else 'refused naming T-04')
finally:
    gate.touch()
    try: proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        import signal
        os.killpg(proc.pid,signal.SIGTERM); proc.wait(timeout=3)
    log.close()

# Worktree start needs a committed brief, an upstream, and a non-main branch.
origin=t/'origin.git'; r=run(['git','init','--bare','-q',origin]); check('bare origin fixture',r,r.returncode==0,'exit 0')
(repo/'docs/tasks').mkdir(parents=True,exist_ok=True); (repo/'docs/tasks/X.md').write_text('# X\n\n## Goal\nTest\n')
git('add','docs/tasks/X.md'); git('commit','-qm','brief'); git('remote','add','origin',str(origin)); git('push','-q','-u','origin','main'); git('switch','-qc','task/OTHER')
r=run(['agent-task','start','X','--worktree']); wt=t/'repo-X'; branch=run(['git','branch','--show-current'],cwd=wt) if wt.is_dir() else None
check('task start worktree with unset max_workers',r,r.returncode==0 and branch is not None and branch.stdout.strip()=='task/X','exit 0 and worktree on task/X')
if failures: print('Logs retained at '+str(t),flush=True)
else: shutil.rmtree(t)
sys.exit(min(failures,125))
PY
