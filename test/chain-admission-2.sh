#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on admission, owns, stop (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'resumed coder missing record uses tool default and starts'; then
# Missing run record falls back to tool default and chain starts.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last "x" >"$T/resume-missing.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder missing record uses tool default and starts'; check test "$resume_code" -eq 0; check test -z "$task_pool"

fi
if case_wanted 'resumed coder explicit model beats record and keeps recorded provider'; then
# Explicit --model on the coder line beats the record and keeps recorded provider.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'gpt-6-luna', 'provider': 'vercel', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last --model minimax/minimax-m3.1-flash "x" >"$T/resume-explicit.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool"))' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder explicit model beats record and keeps recorded provider'; check test "$resume_code" -eq 0; check test "$task_pool" = "vercel"
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"

fi
if case_wanted 'differing provider stops model carry'; then
# Differing --provider on coder line stops recorded model carry.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'minimax/minimax-m3.1-flash', 'provider': 'vercel', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last --provider other "x" >"$T/resume-differing.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='differing provider stops model carry'; check test "$resume_code" -eq 0; check test -z "$task_pool"
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"

fi
if case_wanted 'parallel refuses max_workers | parallel refuses legacy same root | overlapping Owns starts with one warning naming chain and path | glob lib/task-*.sh does not overlap lib/quality.py | parallel allows disjoint owns | parallel refuses same pool | default config admits three chains on different pools | opencode-free admits three and refuses fourth | codex refuses second with pool limit and running id | codex limit counts running chain in another repo | user pool_limits codex = 2 admits second and refuses third | agy-gemini refuses second chain on same account | agy-gemini admits five distinct active accounts and refuses sixth | explicit pool_limits overrides account count | parallel refuses this chain unknown pool | parallel refuses other chain unknown pool | parallel ignores dead record | parallel ignores recycled pid | parallel ignores owns annotations | parallel expands owns braces | registry admission serialization | wait returns on first needs-pm | wait returns when all ready | wait unknown id | wait unknown ID prints no such chain once and exits 7 | wait no ID prints usage | wait invalid arguments print usage | wait picks up delayed registration | wait plain returns old terminal record at once | wait new ignores old terminal record | wait new takes the flag before the ids | wait new reports a recent terminal record | wait new keeps polling a running record | wait new picks up the relaunched record | wait new reports a record rewritten during the wait | wait new reports a chain that went terminal after it began | wait new reports other ids before exiting on a stale one | wait new keeps waiting while a replacement is live | wait persists dead chain | wait registration value  | wait reports dead when persistence fails | registry incomplete arguments  | wait persists reused pid | phase ignores  | phase preserves finished bytes | phase sanitizes and caps detail | phase clears absent detail | wait returns on question'; then
# Exercise admission and batch waiting against isolated registry records.
python3 - "$SOURCE" "$T" <<'PYTEST' || failed=$((failed+1))
import json, os, subprocess, sys, time
source, tmp = sys.argv[1:]
lib = os.path.join(source, 'lib')
runs = os.path.join(tmp, 'parallel-runs')
env = dict(os.environ, AGENT_RUNS_DIR=runs, AGENT_CHAIN_WAIT_REGISTER_SECONDS='1')
registry = os.path.join(lib, 'chain_registry.py')
lock = os.path.join(lib, 'hostlock.py')
os.makedirs(runs, exist_ok=True)
def brief(name, owns):
 p = os.path.join(tmp, name + '.md')
 open(p, 'w').write('# Brief\nOwns: `' + owns + '`\n\n## Goal\n')
 return p
a = brief('pa', 'test/')
b = brief('pb', 'test/chain.sh')
c = brief('pc', 'other/file')
def clear():
 import shutil
 shutil.rmtree(os.path.join(runs, 'chains'), ignore_errors=True)
def admit(ident, root, pool, path, maximum=0, repo='/repo', account='', extra_env=None):
 cmd = [sys.executable, lock, 'run', 'chains', '--', sys.executable, registry, 'admit', ident, repo, root, str(os.getpid()), pool, path, str(maximum)]
 if account:
  cmd += [root, json.dumps([root]), 'normal', 'deepseek', account]
 run_env = dict(env, **(extra_env or {}))
 return subprocess.run(cmd, env=run_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
def check(name, condition):
 print(('ok   ' if condition else 'FAIL ') + name, flush=True)
 if not condition: failures.append(name)
failures=[]
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','b',c,1); check('parallel refuses max_workers', r.returncode == 2 and b'A' in r.stderr)
clear(); admit('A', '/a', 'a', a); path=os.path.join(runs,'chains','A.json'); data=json.load(open(path)); del data['roots']; json.dump(data,open(path,'w')); r=admit('B','/a','b',c); check('parallel refuses legacy same root', r.returncode == 2 and b'A' in r.stderr)
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','b',b); check('overlapping Owns starts with one warning naming chain and path', r.returncode == 0 and r.stderr.count(b'warning') == 1 and b'A' in r.stderr and b'test/chain.sh' in r.stderr)
gl = brief('pgl', 'lib/task-*.sh'); q = brief('pq', 'lib/quality.py'); tg = brief('ptg', 'lib/task-start.sh')
clear(); admit('A', '/a', 'a', gl); r=admit('B','/b','b',q); check('glob lib/task-*.sh does not overlap lib/quality.py', r.returncode == 0 and r.stderr == b'')
clear(); admit('A', '/a', 'a', gl); r=admit('B','/b','b',tg); check('glob lib/task-*.sh overlaps lib/task-start.sh', r.returncode == 0 and b'lib/task-start.sh' in r.stderr)
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','b',c); check('parallel allows disjoint owns', r.returncode == 0)
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','a',c); check('parallel refuses same pool', r.returncode == 2 and r.stderr.strip() == b'agent-chain: pool a limit 1 reached: A')
d = brief('pd', 'third/file')
e = brief('pe', 'fourth/file')
f = brief('pf', 'fifth/file')
g = brief('pg', 'sixth/file')
clear()
r1=admit('A','/a','codex',a); r2=admit('B','/b','deepseek',c); r3=admit('C','/c','claude',d)
check('default config admits three chains on different pools', r1.returncode == 0 and r2.returncode == 0 and r3.returncode == 0)
clear()
r1=admit('O1','/o1','opencode-free',a); r2=admit('O2','/o2','opencode-free',c); r3=admit('O3','/o3','opencode-free',d); r4=admit('O4','/o4','opencode-free',e)
check('opencode-free admits three and refuses fourth', r1.returncode == 0 and r2.returncode == 0 and r3.returncode == 0 and r4.returncode == 2 and b'opencode-free' in r4.stderr and b'limit 3' in r4.stderr and b'O1' in r4.stderr and b'O2' in r4.stderr and b'O3' in r4.stderr)
clear()
r1=admit('C1','/c1','codex',a,repo='/repo1'); r2=admit('C2','/c2','codex',c,repo='/repo1')
check('codex refuses second with pool limit and running id', r1.returncode == 0 and r2.returncode == 2 and b'codex' in r2.stderr and b'limit 1' in r2.stderr and b'C1' in r2.stderr)
r3=admit('C3','/c3','codex',a,repo='/repo2')
check('codex limit counts running chain in another repo', r3.returncode == 2 and b'codex' in r3.stderr and b'limit 1' in r3.stderr and b'C1' in r3.stderr)
codex_two = os.path.join(tmp, 'codex-two.toml')
open(codex_two, 'w').write('[pool_limits]\ncodex = 2\n')
r4=admit('C4','/c4','codex',c,repo='/repo2',extra_env={'AGENT_KIT_MODELS': codex_two})
r5=admit('C5','/c5','codex',d,repo='/repo3',extra_env={'AGENT_KIT_MODELS': codex_two})
check('user pool_limits codex = 2 admits second and refuses third', r4.returncode == 0 and r5.returncode == 2 and b'limit 2' in r5.stderr)
agy_accounts = os.path.join(tmp, 'agy-accounts.toml')
open(agy_accounts, 'w').write('[model.agy-hydrogen-high]\naccounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]\n[model.agy-neon-high]\naccounts = ["acc9"]\n')
clear()
ag1=admit('G1','/g1','agy-gemini',a,account='acc1',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag_dup=admit('GD','/gd','agy-gemini',c,account='acc1',extra_env={'AGENT_KIT_MODELS': agy_accounts})
check('agy-gemini refuses second chain on same account', ag1.returncode == 0 and ag_dup.returncode == 2 and b'acc1' in ag_dup.stderr and b'G1' in ag_dup.stderr)
ag2=admit('G2','/g2','agy-gemini',c,account='acc2',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag3=admit('G3','/g3','agy-gemini',d,account='acc3',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag4=admit('G4','/g4','agy-gemini',e,account='acc4',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag5=admit('G5','/g5','agy-gemini',f,account='acc5',extra_env={'AGENT_KIT_MODELS': agy_accounts})
ag6=admit('G6','/g6','agy-gemini',g,account='acc6',extra_env={'AGENT_KIT_MODELS': agy_accounts})
check('agy-gemini admits five distinct active accounts and refuses sixth', all(r.returncode == 0 for r in (ag2, ag3, ag4, ag5)) and ag6.returncode == 2 and b'agy-gemini' in ag6.stderr and b'limit 5' in ag6.stderr)
agy_override = os.path.join(tmp, 'agy-override.toml')
open(agy_override, 'w').write('[pool_limits]\nagy-gemini = 2\n[model.agy-hydrogen-high]\naccounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]\n')
clear()
ao1=admit('O1','/o1','agy-gemini',a,account='acc1',extra_env={'AGENT_KIT_MODELS': agy_override})
ao2=admit('O2','/o2','agy-gemini',c,account='acc2',extra_env={'AGENT_KIT_MODELS': agy_override})
ao3=admit('O3','/o3','agy-gemini',d,account='acc3',extra_env={'AGENT_KIT_MODELS': agy_override})
check('explicit pool_limits overrides account count', ao1.returncode == 0 and ao2.returncode == 0 and ao3.returncode == 2 and b'limit 2' in ao3.stderr)
clear(); admit('A', '/a', 'a', a); r=admit('B','/b','',c); check('parallel refuses this chain unknown pool', r.returncode == 2 and r.stderr.strip() == b'agent-chain: B has unknown quota pool (coder line has no resolvable --model)')
clear(); admit('A', '/a', '', a); r=admit('B','/b','b',c); check('parallel refuses other chain unknown pool', r.returncode == 2 and r.stderr.strip() == b'agent-chain: A has unknown quota pool' and b'(coder line' not in r.stderr)
clear(); admit('A', '/a', 'a', a); path=os.path.join(runs,'chains','A.json'); data=json.load(open(path)); data['pid']=99999999; json.dump(data,open(path,'w')); r=admit('B','/b','a',a,1); check('parallel ignores dead record', r.returncode == 0)
clear(); admit('A', '/a', 'a', a); path=os.path.join(runs,'chains','A.json'); data=json.load(open(path)); data['pid_start']='recycled process'; json.dump(data,open(path,'w')); r=admit('B','/b','a',a,1); check('parallel ignores recycled pid', r.returncode == 0)
annotated = os.path.join(tmp, 'annotated.md')
open(annotated, 'w').write('# Brief\nOwns: `src/{one,two}/**` (`test/chain.sh`)\n\n## Goal\n')
clear(); admit('A', '/a', 'a', annotated); r=admit('B','/b','b',b); check('parallel ignores owns annotations', r.returncode == 0)
expanded = brief('expanded', 'src/two/file')
clear(); admit('A', '/a', 'a', annotated); r=admit('B','/b','b',expanded); check('parallel expands owns braces', r.returncode == 0 and b'warning' in r.stderr)
clear(); processes=[]
for ident in ('A','B'):
 processes.append(subprocess.Popen([sys.executable, lock, 'run', 'chains', '--', sys.executable, registry, 'admit', ident, '/repo', '/'+ident, str(os.getpid()), ident, c, '1'], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
check('registry admission serialization', sorted(p.wait() for p in processes) == [0,2])
def state(ident, value, started=None):
 path=os.path.join(runs,'chains',ident+'.json'); os.makedirs(os.path.dirname(path),exist_ok=True)
 record=dict(id=ident, root=tmp, state=value, pid=os.getpid(), pid_start=subprocess.check_output(['ps','-o','lstart=','-p',str(os.getpid())], text=True, env=dict(os.environ, LC_ALL='C')).strip())
 if started is not None: record['started']=started
 json.dump(record,open(path,'w'))
def wait(*ids):
 return subprocess.run([sys.executable, registry, 'wait', *ids, '--minutes', '1'], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
clear(); state('A','NEEDS-PM: failed'); state('B','running'); check('wait returns on first needs-pm', wait('A','B').returncode == 6)
state('A','READY'); state('B','READY (1 fix round)'); check('wait returns when all ready', wait('A','B').returncode == 0)
check('wait unknown id', wait('missing').returncode == 7)
r=subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait','NOPE'],env=env,capture_output=True,timeout=5); check('wait unknown ID prints no such chain once and exits 7', r.returncode == 7 and r.stderr.decode().splitlines() == ['no such chain NOPE'])
r=subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait'],env=env,capture_output=True); check('wait no ID prints usage', r.returncode == 2 and b'usage:' in r.stderr)
for args in [('A','--minutes','0'), ('A','--minutes'), ('bad/id',)]:
 r=subprocess.run([sys.executable,registry,'wait',*args],env=env,capture_output=True)
 check('wait invalid arguments print usage',r.returncode == 2 and b'usage:' in r.stderr)
import threading
writer=threading.Thread(target=lambda: (time.sleep(1),state('delayed','READY')))
writer.start()
r=subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait','delayed'],env=dict(env,AGENT_CHAIN_WAIT_REGISTER_SECONDS='3'),capture_output=True,timeout=5)
writer.join(); check('wait picks up delayed registration',r.returncode == 0 and b'delayed READY' in r.stdout)
import datetime
def ago(seconds):
 return (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=seconds)).isoformat()
def wait_new(*args):
 return subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait',*args],env=dict(env,AGENT_CHAIN_WAIT_REGISTER_SECONDS='1',AGENT_CHAIN_WAIT_POLL_SECONDS='0.1'),capture_output=True,text=True,timeout=10)
state('old','READY',ago(600))
r=wait_new('old'); check('wait plain returns old terminal record at once',r.returncode == 0 and 'old READY' in r.stdout)
r=wait_new('old','--new'); check('wait new ignores old terminal record',r.returncode == 2 and 'no new chain old' in r.stderr)
r=wait_new('--new','old','--minutes','1'); check('wait new takes the flag before the ids',r.returncode == 2 and 'no new chain old' in r.stderr)
state('recent','NEEDS-PM: failed',ago(5))
r=wait_new('recent','--new'); check('wait new reports a recent terminal record',r.returncode == 6 and 'recent NEEDS-PM: failed' in r.stdout)
state('old','running',ago(600))
try:
 subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait','old','--new'],env=dict(env,AGENT_CHAIN_WAIT_REGISTER_SECONDS='1',AGENT_CHAIN_WAIT_POLL_SECONDS='0.1'),capture_output=True,timeout=3)
 running_reported=True
except subprocess.TimeoutExpired:
 running_reported=False
check('wait new keeps polling a running record', not running_reported)
writer=threading.Thread(target=lambda: (time.sleep(.6),state('relaunched','READY (1 fix round)',ago(0))))
writer.start()
r=wait_new('relaunched','--new'); writer.join()
check('wait new picks up the relaunched record',r.returncode == 0 and 'relaunched READY (1 fix round)' in r.stdout)
# The record keeps its old started time until the relaunch rewrites it; only then is it reported.
state('rewritten','READY',ago(600))
writer=threading.Thread(target=lambda: (time.sleep(.6),state('rewritten','NEEDS-PM: failed',ago(0))))
writer.start()
r=wait_new('rewritten','--new'); writer.join()
check('wait new reports a record rewritten during the wait',r.returncode == 6 and 'rewritten NEEDS-PM: failed' in r.stdout)
# A chain that was running when the wait began and goes terminal during it is still this wait's chain.
state('long','running',ago(600))
writer=threading.Thread(target=lambda: (time.sleep(.8),state('long','NEEDS-PM: no reviewer verdict',ago(600))))
writer.start()
r=wait_new('long','--new'); writer.join()
check('wait new reports a chain that went terminal after it began',r.returncode == 6 and 'no new chain' not in r.stderr and 'long NEEDS-PM: no reviewer verdict' in r.stdout)
# A stale ID must not hide the other IDs' states when the register window expires.
state('stale','READY',ago(600)); state('other','READY (1 fix round)',ago(5))
r=wait_new('stale','other','--new')
check('wait new reports other ids before exiting on a stale one',r.returncode == 2 and 'no new chain stale' in r.stderr and 'other READY (1 fix round)' in r.stdout)
# A live replacement owns the ID, so its old started does not make it stale.
state('swapping','NEEDS-PM: stopped by agent-stop',ago(600))
os.makedirs(os.path.join(runs,'chains','swapping.replacing'),exist_ok=True)
owner=subprocess.check_output(['ps','-o','lstart=','-p',str(os.getpid())], text=True, env=dict(os.environ, LC_ALL='C')).strip()
json.dump([os.getpid(),owner],open(os.path.join(runs,'chains','swapping.replacing','owner'),'w'))
try:
 subprocess.run([os.path.join(source,'bin','agent-chain'),'--wait','swapping','--new','--minutes','1'],env=dict(env,AGENT_CHAIN_WAIT_REGISTER_SECONDS='1',AGENT_CHAIN_WAIT_POLL_SECONDS='0.1'),capture_output=True,text=True,timeout=3); swapping_rc='reported'
except subprocess.TimeoutExpired:
 swapping_rc='waiting'
check('wait new keeps waiting while a replacement is live', swapping_rc == 'waiting')
import shutil; shutil.rmtree(os.path.join(runs,'chains','swapping.replacing'), ignore_errors=True)
state('dead','running'); dead_path=os.path.join(runs,'chains','dead.json'); data=json.load(open(dead_path)); data['pid']=99999999; json.dump(data,open(dead_path,'w'))
r=wait('dead'); check('wait persists dead chain',r.returncode == 6 and b'dead NEEDS-PM: chain died' in r.stdout and json.load(open(dead_path))['state'] == 'NEEDS-PM: chain died')
sys.path.insert(0, lib)
import chain_registry
from unittest import mock
import contextlib, io
chain_registry.DIRECTORY = os.path.join(runs, 'chains')
for value, expected in [('60s', 60), ('', 60), ('nan', 60), ('inf', 60), ('-5', 0)]:
 out, err = io.StringIO(), io.StringIO()
 with mock.patch.dict(os.environ, {'AGENT_CHAIN_WAIT_REGISTER_SECONDS': value}), mock.patch.object(chain_registry.time, 'monotonic', side_effect=[0, 0, expected]), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
  code = chain_registry.wait(['not-registered'])
 check('wait registration value '+repr(value), code == 7 and 'no such chain not-registered' in err.getvalue())
data['state'] = 'running'; json.dump(data,open(dead_path,'w'))
out = io.StringIO()
with mock.patch.object(chain_registry, 'write', side_effect=OSError('disk full')), contextlib.redirect_stdout(out):
 code = chain_registry.wait(['dead'])
check('wait reports dead when persistence fails', code == 6 and 'dead NEEDS-PM: chain died' in out.getvalue())
for args in ([], ['phase'], ['phase', 'missing']):
 r=subprocess.run([sys.executable,registry,*args],env=env,capture_output=True)
 check('registry incomplete arguments '+repr(args), r.returncode == 2 and b'Traceback' not in r.stderr)
state('reused','running'); reused_path=os.path.join(runs,'chains','reused.json'); data=json.load(open(reused_path)); data['pid_start']='recycled'; json.dump(data,open(reused_path,'w'))
r=wait('reused'); check('wait persists reused pid',r.returncode == 6 and json.load(open(reused_path))['state'] == 'NEEDS-PM: chain died')
state('finished','READY'); finished_path=os.path.join(runs,'chains','finished.json'); before=open(finished_path,'rb').read()
for ident in ('absent','finished'):
 r=subprocess.run([sys.executable,registry,'phase',ident,'verify','ignored'],env=env,capture_output=True)
 check('phase ignores '+ident,r.returncode == 0)
check('phase preserves finished bytes',open(finished_path,'rb').read() == before and not os.path.exists(os.path.join(runs,'chains','absent.json')))
state('phase','running')
r=subprocess.run([sys.executable,registry,'phase','phase','verify','a\n\t\x1b'+('x'*210)],env=env,capture_output=True)
data=json.load(open(os.path.join(runs,'chains','phase.json')))
check('phase sanitizes and caps detail',r.returncode == 0 and data['phase_detail'] == ('a   '+('x'*210))[:200] and bool(data['phase_started']))
r=subprocess.run([sys.executable,registry,'phase','phase','review'],env=env,capture_output=True)
check('phase clears absent detail',r.returncode == 0 and json.load(open(os.path.join(runs,'chains','phase.json')))['phase_detail'] == '')
state('A','running'); os.makedirs(os.path.join(tmp,'build','logs'),exist_ok=True)
open(os.path.join(tmp,'build','logs','A.ask'),'w').write('Which option?')
json.dump(dict(id='A',status='running',runner=os.getpid(),cwd=tmp),open(os.path.join(runs,'A.run.json'),'w'))
r=wait('A'); check('wait returns on question', r.returncode == 4 and b'question: Which option?' in r.stdout)
sys.exit(bool(failures))
PYTEST
fi
if case_wanted 'agent-chain refuses second live chain on same agy account'; then
# ---- AK-parallel-chains: agent-chain extracts --account and enforces per-account admission ----
reset_case
cat > "$T/agy-acc.toml" <<'EOF'
[model.agy-hydrogen-high]
accounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]
EOF
printf 'Owns: `a.txt`\nLane: quick\n\n## Verify\n- true\n' > "$T/brief-acc1.md"
printf 'Owns: `b.txt`\nLane: quick\n\n## Verify\n- true\n' > "$T/brief-acc2.md"
mkdir -p "$T/wt-acc2"
git worktree add -q -b task/acc2 "$T/wt-acc2" HEAD
rm -f "$T/acc-gate"; CODER_GATE="$T/acc-gate" AGENT_KIT_MODELS="$T/agy-acc.toml" "$SOURCE/bin/agent-chain" acc-task1 --brief "$T/brief-acc1.md" --no-review -- agent-agy acc-task1 --model gemini-4-hydrogen-high --account acc2 prompt >"$T/acc1.out" 2>"$T/acc1.err" & acc1_pid=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/chains/acc-task1.json"
(cd "$T/wt-acc2" && AGENT_KIT_MODELS="$T/agy-acc.toml" "$SOURCE/bin/agent-chain" acc-task2 --brief "$T/brief-acc2.md" --no-review -- agent-agy acc-task2 --model gemini-4-hydrogen-high --account acc2 prompt >"$T/acc2.out" 2>"$T/acc2.err"); acc2_rc=$?
name='agent-chain refuses second live chain on same agy account'; check test "$acc2_rc" -eq 2; check contains "$T/acc2.err" 'acc2'; check contains "$T/acc2.err" 'acc-task1'
"$SOURCE/bin/agent-stop" acc-task1 >/dev/null 2>&1 || true
wait "$acc1_pid" 2>/dev/null || true
git worktree remove --force "$T/wt-acc2" >/dev/null 2>&1 || true

fi
if case_wanted 'review owns edit reports path'; then
# Owns snapshots compare actual content, including across commits.
reset_case; rm -f build/tasks/task.json; printf 'Owns: `tracked`\n\n## Verify\n- true\n' > brief.md
CHANGE_TREE=1; export CHANGE_TREE; run_chain
name='review owns edit reports path'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'Changed during review: tracked'
fi
if case_wanted 'review outside commit preserves owns'; then
reset_case; printf 'Owns: `tracked`\n\n## Verify\n- true\n' > brief.md
OUTSIDE_CHANGE=1; export OUTSIDE_CHANGE; run_chain; unset OUTSIDE_CHANGE
name='review outside commit preserves owns'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'Tree outside Owns changed during review: outside-review'
rm -f outside-review
fi
if case_wanted 'empty HEAD change preserves owns'; then
reset_case; printf 'Owns: `tracked`\n\n## Verify\n- true\n' > brief.md
EMPTY_COMMIT=1; export EMPTY_COMMIT; run_chain; unset EMPTY_COMMIT
name='empty HEAD change preserves owns'; check test "$code" -eq 0; check not_contains build/logs/task.chain.md 'Tree outside Owns changed during review:'
git reset -q --hard HEAD~1
fi
if case_wanted 'missing review registry is infrastructure failure'; then
reset_case; REMOVE_CHAIN_RECORD=1; export REMOVE_CHAIN_RECORD; run_chain; unset REMOVE_CHAIN_RECORD
name='missing review registry is infrastructure failure'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot read tree'
fi
if case_wanted 'live chain refuses manual run | live chain allows unrelated hyphenated run | codex launch and resume obey chain owner | chain owner refusal leaves outputs agent-claude | chain owner refusal leaves outputs agent-codex | chain owner respects owned run ids | chain owner permits its launches | replacement refuses coding | replacement refuses before Verify | stop chain in coding | finished chain does not own id'; then
# A real chain record guards manual run IDs, and stopping prevents the next stage.
reset_case; CODER_GATE="$T/coder-gate"; export CODER_GATE; rm -f "$CODER_GATE"
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stop-chain.out" 2>&1 & chain_pid=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/chains/task.json"; wait_for 60 test -s "$T/calls"
for run_id in task task-review; do
 "$SOURCE/bin/agent-run" "$run_id" -- true >"$T/owner.out" 2>&1; owner_code=$?
 name='live chain refuses manual run'; check test "$owner_code" -eq 75; check contains "$T/owner.out" 'agent-chain task is running'; check test ! -e "$AGENT_RUNS_DIR/$run_id.run.json"
done
"$SOURCE/bin/agent-run" task-e2e -- true >"$T/owner-e2e.out" 2>&1; e2e_code=$?
name='live chain allows unrelated hyphenated run'; check test "$e2e_code" -eq 0; check test -e "$AGENT_RUNS_DIR/task-e2e.run.json"
rm -f "$AGENT_RUNS_DIR/task-e2e.run.json"
for mode in fresh resume; do
 args=(); [[ $mode == resume ]] && args=(--resume session123)
 "$SOURCE/bin/agent-codex" task-review "${args[@]+"${args[@]}"}" prompt >"$T/owner-wrapper.out" 2>&1; owner_code=$?
 name='codex launch and resume obey chain owner'; check test "$owner_code" -eq 75; check contains "$T/owner-wrapper.out" 'agent-chain task is running'; check test ! -e "$AGENT_RUNS_DIR/task-review.run.json"
done
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/claude"; chmod +x "$T/bin/claude"
printf 'keep output\n' > build/logs/task-review.out
printf 'keep log\n' > build/logs/task-review.log
cp build/logs/task-review.out "$T/owner-expected.out"; cp build/logs/task-review.log "$T/owner-expected.log"
for wrapper in agent-claude agent-codex; do
 "$SOURCE/bin/$wrapper" task-review prompt >"$T/owner-wrapper.out" 2>&1; owner_code=$?
 name="chain owner refusal leaves outputs $wrapper"; check test "$owner_code" -eq 75; check contains "$T/owner-wrapper.out" 'is running (phase'; check cmp -s "$T/owner-expected.out" build/logs/task-review.out; check cmp -s "$T/owner-expected.log" build/logs/task-review.log
done
for run_id in task2 taskX-review task-e2e; do
 python3 "$SOURCE/lib/chain_registry.py" owner "$run_id"; owner_code=$?
 name='chain owner respects owned run ids'; check test "$owner_code" -eq 0
done
AGENT_CHAIN_OWNER=task python3 "$SOURCE/lib/chain_registry.py" owner task-review; owner_code=$?
name='chain owner permits its launches'; check test "$owner_code" -eq 0
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement refuses coding'; check test "$swap_code" -eq 2; check contains "$T/swap" 'phase coding'
"$SOURCE/bin/agent-stop" task >"$T/stop.out" 2>&1; stop_code=$?; wait "$chain_pid" 2>/dev/null || true; unset CODER_GATE
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='replacement refuses before Verify'; check test "$swap_code" -eq 2; check contains "$T/swap" 'never passed Verify'
name='stop chain in coding'; check test "$stop_code" -eq 0; check contains "$T/stop.out" 'stopped chain task'; check contains build/logs/task.chain.md 'State: NEEDS-PM: stopped by agent-stop'; check count_is agent-deepseek 0
python3 "$SOURCE/lib/chain_registry.py" owner task; owner_code=$?
name='finished chain does not own id'; check test "$owner_code" -eq 0
"$SOURCE/bin/agent-chain" --wait task >"$T/stopped-wait" 2>&1; wait_code=$?; check test "$wait_code" -eq 6; check contains "$T/stopped-wait" 'task NEEDS-PM: stopped by agent-stop'
fi
if case_wanted 'stop chain in review | replace stopped chain with dead marker owner'; then
reset_case; REVIEW_GATE="$T/review-hold"; export REVIEW_GATE; rm -f "$REVIEW_GATE"
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stop-review.out" 2>&1 & chain_pid=$!
wait_for 60 test -f "$T/review-count"
AGENT_CHAIN_OWNER=task "$SOURCE/bin/agent-run" task-review --minutes 1 -- bash -c 'sleep 30' >"$T/review-run.out" 2>&1 & review_runner=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/task-review.run.json"
review_pid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$AGENT_RUNS_DIR/task-review.run.json")
"$SOURCE/bin/agent-stop" task >"$T/stop.out" 2>&1; stop_code=$?; wait "$chain_pid" 2>/dev/null || true; unset REVIEW_GATE
wait "$review_runner" 2>/dev/null || true
name='stop chain in review'; check test "$stop_code" -eq 0; check contains "$T/stop.out" 'stopped task-review (pid '; check not_running "$review_pid"; check contains build/logs/task.chain.md 'State: NEEDS-PM: stopped by agent-stop'; sleep 0.2 # negative settle: no second review may start after the stop (load can only hide a bug, not fake one)
check test "$(cat "$T/review-count")" -eq 1; check count_is agent-route 0
# Replace the just-stopped chain and preserve its actual stop time.
STOP_END=$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["review_attempts"][-1]["end_reason"] == "stopped"; print(r["review_attempts"][-1]["end"])' "$AGENT_RUNS_DIR/chains/task.json") || failed=$((failed+1))
mkdir "$AGENT_RUNS_DIR/chains/task.replacing"
printf '[99999999,"old process"]\n' > "$AGENT_RUNS_DIR/chains/task.replacing/owner"
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >"$T/swap" 2>&1; swap_code=$?
name='replace stopped chain with dead marker owner'; check test "$STOP_END" = "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["review_attempts"][0]["end"])' "$AGENT_RUNS_DIR/chains/task.json")"; check test "$swap_code" -eq 0; check count_is agent-agy 1; check contains build/logs/task.chain.md 'State: READY'; check contains build/logs/task.chain.md 'stopped'; check test ! -e "$AGENT_RUNS_DIR/chains/task.replacing"
fi
if case_wanted 'stop orphan review without live chain'; then
# An orphaned review run is still stopped when its chain is gone.
"$SOURCE/bin/agent-run" orphan-review --minutes 1 -- bash -c 'sleep 30' >"$T/orphan.out" 2>&1 & orphan_runner=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/orphan-review.run.json"
orphan_pid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$AGENT_RUNS_DIR/orphan-review.run.json")
"$SOURCE/bin/agent-stop" orphan >"$T/orphan-stop.out" 2>&1; orphan_code=$?; wait "$orphan_runner" 2>/dev/null || true
name='stop orphan review without live chain'; check contains "$T/orphan-stop.out" 'no run file for orphan'; check contains "$T/orphan-stop.out" 'stopped orphan-review (pid '; check not_running "$orphan_pid"
fi
if case_wanted 'stop resumes on failure and skips malformed pid'; then
python3 - "$SOURCE/lib" <<'PYGUARD' || failed=$((failed+1))
import os, signal, sys
from unittest import mock
sys.path.insert(0, sys.argv[1])
import chain_registry as c
record={'id':'T','pid':12345,'pid_start':'original','state':'running'}
signals=[]
with mock.patch.object(c,'live_records',return_value=[record]), mock.patch.object(c,'process_start',return_value='original'), mock.patch.object(c.os,'kill',side_effect=lambda p,s: signals.append((p,s))), mock.patch.object(c.subprocess,'check_output',side_effect=OSError('failure')):
 assert c.stop(['T']) == 1
assert signals == [(12345,signal.SIGSTOP),(12345,signal.SIGCONT)]
with mock.patch.object(c,'live_records',return_value=[dict(record,pid=None)]):
 assert c.stop(['T']) == 0
print('ok   stop resumes on failure and skips malformed pid')
PYGUARD
fi
if case_wanted 'review target wakes once | replacement refuses verify | replacement refuses fix | replacement refuses invalid reviewer | live replacement marker respected | replace live review with stale marker | review config honored | review config target and cap are honored | replacement consumes one admission slot | review prompt source starts at the left margin'; then
# Share the live replacement scenarios; the reviewer gate avoids fixed sleeps.
export AGENT_CHAIN_WAIT_POLL_SECONDS=0.2
printf '[review]\ntarget_minutes = 3\ncap_minutes = 8\n' > .agent-kit.toml
START_TARGET_WAIT=1 AGENT_CHAIN_REVIEW_TARGET_SECONDS=0.5 AGENT_TEST_REAL_CONFIG=1
export START_TARGET_WAIT AGENT_CHAIN_REVIEW_TARGET_SECONDS AGENT_TEST_REAL_CONFIG
start_slow_review
unset START_TARGET_WAIT AGENT_CHAIN_REVIEW_TARGET_SECONDS
wait "$target_wait_pid"; target_wait_code=$?
name='review target wakes once'; check test "$target_wait_code" -eq 5; check contains "$T/target-wait" 'review over target: task reviewer deepseek'; check contains "$T/target-wait" 'agent-chain --replace-reviewer task --reviewer deepseek'; check test "$(grep -c '^agent-notify' "$T/calls")" -eq 1
python3 - "$AGENT_RUNS_DIR/chains/task.json" <<'PYTARGET' || failed=$((failed+1))
import json,sys
r=json.load(open(sys.argv[1])); assert r['review_over_target'] and 'over target' in r['phase_detail'] and r['review_target']==3 and r['review_cap']==8
print('ok   review config target and cap are honored')
PYTARGET
"$SOURCE/bin/agent-chain" --wait task >"$T/swap-wait" 2>&1 & wait_pid=$!
# Negative check: the waiter must still be waiting while the reviewer is held (a settle, not a condition, so load can only hide a bug, never fake one).
sleep 0.2
check kill -0 "$wait_pid"
# Refusals must not stop the live reviewer or alter its record.
for phase in verify fix; do
 python3 "$SOURCE/lib/chain_registry.py" phase task "$phase"
 "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
 name="replacement refuses $phase"; check test "$swap_code" -eq 2; check contains "$T/swap" "phase $phase"
done
python3 "$SOURCE/lib/chain_registry.py" phase task review
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer codex:deepseek-flash >"$T/swap" 2>&1; swap_code=$?
name='replacement refuses invalid reviewer'; check test "$swap_code" -eq 2; check contains "$T/swap" 'agent-chain: --reviewer'
# A live marker is respected; a dead or recycled owner can be reclaimed.
mkdir "$AGENT_RUNS_DIR/chains/task.replacing"
python3 - "$SOURCE/lib" "$$" "$AGENT_RUNS_DIR/chains/task.replacing/owner" <<'PYOWNER'
import json,sys
sys.path.insert(0,sys.argv[1]); import chain_registry
pid=int(sys.argv[2]); json.dump([pid,chain_registry.process_start(pid)],open(sys.argv[3],'w'))
PYOWNER
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/swap" 2>&1; swap_code=$?
name='live replacement marker respected'; check test "$swap_code" -eq 2; check contains "$T/swap" 'replacement already in progress'; check kill -0 "$chain_pid"
printf '[%s,"old process"]\n' "$$" > "$AGENT_RUNS_DIR/chains/task.replacing/owner"
python3 - <<'PYLOG'
with open('build/logs/task-review.log','w') as f:
 for n in range(250): f.write('line %03d\n' % n)
PYLOG
AGENT_CHAIN_REVIEW_TARGET_SECONDS=30 REVIEW_GATE="$T/review-release" "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer codex:gpt-x >"$T/swap" 2>&1 & swap_pid=$!
wait_for 60 test -s "$T/review-2.argv"
python3 - "$SOURCE/lib" "$AGENT_RUNS_DIR/chains/task.json" "$$" "$T" <<'PYREPLACEDADMISSION' || failed=$((failed+1))
import json,os,subprocess,sys
lib,path,pid,tmp=sys.argv[1:]; record=json.load(open(path))
assert record['state']=='running' and record['phase']=='review' and record['reviewer'].startswith('codex:')
result=subprocess.run([sys.executable,os.path.join(lib,'chain_registry.py'),'admit','other',record['repo'],os.path.join(tmp,'other'),pid,'other',record['brief'],'1',record['logs_root']],capture_output=True,text=True)
assert result.returncode==2 and 'pm.max_workers=1' in result.stderr, result.stderr
print('ok   replacement consumes one admission slot')
PYREPLACEDADMISSION
touch "$T/review-release"
wait "$swap_pid"; swap_code=$?
wait "$chain_pid" 2>/dev/null || true; wait "$wait_pid"; wait_code=$?
name='replace live review with stale marker'; check test "$swap_code" -eq 0; check test "$wait_code" -eq 0; check count_is agent-agy 1; check count_is agent-codex 1; check count_is agent-notify 2; check contains build/logs/task.chain.md 'Verify PASS'; check contains build/logs/task.chain.md 'Review attempts:'; check contains build/logs/task.chain.md 'replaced'; check contains build/logs/task-review.attempt-1.out 'in progress'; check contains build/logs/task-review.attempt-1.log 'line 050'; check not_contains build/logs/task-review.attempt-1.log 'line 049'; check contains build/logs/task.chain.md 'State: READY'; check test ! -e "$AGENT_RUNS_DIR/chains/task.replacing"
python3 - "$T/review-1.argv" <<'PYPROMPT' || failed=$((failed+1))
import sys
args=open(sys.argv[1],'rb').read().decode().split('\0')
assert '\nreview git diff ' in args[-2] and '\n review git diff ' not in args[-2]
print('ok   review prompt source starts at the left margin')
PYPROMPT
name='review config honored'; check contains "$T/calls" 'finish within 3 minutes'; check argv_ok 1 agent-deepseek task-review --role review --effort low --minutes 8
unset AGENT_TEST_REAL_CONFIG
rm -f .agent-kit.toml
fi
suite_done
