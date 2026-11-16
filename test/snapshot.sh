#!/usr/bin/env bash
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/snapshot.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
export AGENT_RUNS_DIR="$TMP/runs" TEST_ROOT="$TMP/repo" TEST_BIN="$TMP/bin/agent-kit" TEST_TMP="$TMP" AGENT_KIT_LIB="$ROOT/lib"
mkdir -p "$AGENT_RUNS_DIR/chains" "$TEST_ROOT/build/logs" "$TMP/bin"
cp "$ROOT/bin/agent-kit" "$TMP/bin/agent-kit"
cat > "$TMP/bin/agent-answer" <<'SH'
#!/usr/bin/env bash
if [[ ${ANSWER_FAIL:-} == 1 ]]; then echo 'delivery failed' >&2; exit 1; fi
printf '%s' "$2" > "$TEST_ROOT/build/logs/$1.answer"
SH
cat > "$TMP/bin/agent-quota" <<'SH'
#!/usr/bin/env bash
if [[ ${QUOTA_FAIL:-} == 1 ]]; then echo 'quota failed' >&2; exit 1; fi
printf '[{"pool":"test","account":"a","window":"day","remaining":50,"reset":"soon"}]\n'
SH
chmod +x "$TMP/bin/agent-answer" "$TMP/bin/agent-quota"
python3 - <<'PY'
import datetime, json, os, subprocess
r=os.environ['AGENT_RUNS_DIR']; root=os.environ['TEST_ROOT']; binary=os.environ['TEST_BIN']; logs=root+'/build/logs'
now=datetime.datetime.now(datetime.timezone.utc)
def date(hours): return (now-datetime.timedelta(hours=hours)).isoformat()
def put(name,obj):
 with open(r+'/'+name,'w') as f: json.dump(obj,f)
def run(*args, data=None, env=None): return subprocess.run([binary,'snapshot',*args],input=data,text=True,capture_output=True,env=env)
def check(name, condition):
 if not condition: raise AssertionError(name)
 print('ok '+name)
base=dict(agent='codex',model='m',account='a',cwd=root,log=logs+'/live.log')
put('live.run.json',dict(base,id='live',status='running',holder=os.getpid(),started=date(100)))
put('recent.run.json',dict(base,id='recent',status='done',started=date(2),ended=date(1)))
put('old.run.json',dict(base,id='old',status='done',started=date(50),ended=date(25)))
with open(r+'/broken.run.json','w') as f: f.write('{')
put('chains/dead.json',dict(id='dead',state='running',pid=99999999,pid_start='x',started=date(1),root=root,logs_root=root,phase='coding'))
with open(logs+'/live.ask','w') as f: f.write('Question? --token secret')
s=json.loads(run().stdout)
check('snapshot running first', s['runs'][0]['id']=='live')
check('snapshot 24h window', [x['id'] for x in s['runs']]==['live','recent'])
check('snapshot skips malformed', s['skipped']==1)
check('snapshot waiting question', s['runs'][0]['waiting'] and 'secret' not in s['runs'][0]['question'])
with open(logs+'/live.answer','w') as f: f.write('yes')
os.utime(logs+'/live.answer',ns=(os.stat(logs+'/live.ask').st_mtime_ns+1000000,)*2)
check('snapshot answered ask not waiting', not json.loads(run().stdout)['runs'][0]['waiting'])
check('snapshot dead chain', s['chains'][0]['state']=='NEEDS-PM: chain died')
with open(logs+'/dead.chain.md','w') as f: f.write('# summary\n')
with open(logs+'/live.log','w') as f: f.write('password=secret\nlast line\n')
d=json.loads(run('--detail','dead').stdout); l=json.loads(run('--detail','live').stdout)
check('detail summary and tail', d['summary']=='# summary\n' and 'last line' in l['log_tail'])
check('detail redacts secret', 'secret' not in l['log_tail'])
os.unlink(logs+'/live.log'); os.symlink('/etc/passwd',logs+'/live.log')
check('detail symlink refused', json.loads(run('--detail','live').stdout)['log_tail'] is None)
p=run('--detail','missing'); check('detail unknown id', p.returncode==1 and json.loads(p.stdout)['run'] is None)
check('quota wraps rows',json.loads(run('--quota').stdout)['quota'][0]['pool']=='test')
env=dict(os.environ,QUOTA_FAIL='1'); check('quota error',json.loads(run('--quota',env=env).stdout)['error']=='quota failed')
# Check the timeout path without waiting for an actual network timeout.
import contextlib, io, sys
from unittest.mock import patch
sys.path.insert(0,os.environ['AGENT_KIT_LIB'])
import snapshot
captured=io.StringIO()
with patch.dict(os.environ, AGENT_KIT_SNAPSHOT_BIN_DIR=os.path.dirname(binary)), patch.object(snapshot.subprocess,'run',side_effect=subprocess.TimeoutExpired('quota',15)) as mocked, contextlib.redirect_stdout(captured):
 result=snapshot.main(['--quota'])
check('quota timeout',result==0 and mocked.call_args.kwargs['timeout']==40 and json.loads(captured.getvalue())['error'])
os.unlink(logs+'/live.answer'); p=run('--answer','live',data='  hello  ')
check('answer delivers',p.returncode==0 and open(logs+'/live.answer').read()=='hello')
p=run('--answer','live',data='again'); check('answer not waiting',p.returncode==3 and open(logs+'/live.answer').read()=='hello')
check('answer empty',run('--answer','live',data=' ').returncode==2)
check('answer too long',run('--answer','live',data='x'*2001).returncode==2)
check('bad id',run('--detail','../bad').returncode==2)
# An unsafe ask remains visible, and delivery errors have their own exit status.
os.unlink(logs+'/live.answer'); os.unlink(logs+'/live.ask'); os.symlink('/etc/passwd',logs+'/live.ask')
item=next(x for x in json.loads(run().stdout)['runs'] if x['id']=='live')
check('snapshot unreadable ask waiting',item['waiting'] and item['question']=='(question unreadable)')
os.unlink(logs+'/live.ask')
with open(logs+'/live.ask','w') as f: f.write('a'*300+' --token secret '+ 'b'*250)
item=next(x for x in json.loads(run().stdout)['runs'] if x['id']=='live')
check('snapshot long question',len(item['question'])==500 and 'secret' not in item['question'] and item['question'].startswith('a'*300))
p=run('--answer','live',data='hello',env=dict(os.environ,ANSWER_FAIL='1'))
check('answer delivery failed',p.returncode==4 and p.stderr.strip()=='delivery failed' and not os.path.exists(logs+'/live.answer'))
# A long tail retains the end after redaction and the byte and line limits.
os.unlink(logs+'/live.log')
with open(logs+'/live.log','w') as f: f.write('x'*70000+'\n'+'long '+ 'y'*300+' --token secret\nEND\n')
tail=json.loads(run('--detail','live').stdout)['log_tail']
check('detail keeps end within 64k',len(tail.encode())<=65536 and tail.endswith('END\n') and 'y'*300 in tail and 'secret' not in tail)
with open(logs+'/live.log','w') as f: f.writelines('line %d\n' % n for n in range(250))
tail=json.loads(run('--detail','live').stdout)['log_tail']
check('detail last 200 lines',len(tail.splitlines())==200 and tail.startswith('line 50\n'))
outside=os.environ['TEST_TMP']+'/outside.log'
with open(outside,'w') as f: f.write('not visible')
put('outside.run.json',dict(base,id='outside',status='done',started=date(1),log=outside))
d=json.loads(run('--detail','outside').stdout)
check('detail log outside repo',d['log_tail'] is None and d['log_note']=='log outside repo: '+outside)
missing=os.environ['TEST_TMP']+'/empty'; os.mkdir(missing)
put('chains/empty.json',dict(id='empty',state='done',started=date(1),root=missing,logs_root=missing))
run('--detail','empty')
check('detail does not create directories',not os.path.exists(missing+'/build'))
with open(r+'/recursive.run.json','w') as f: f.write('['*2000+'0'+']'*2000)
check('snapshot skips recursive record',json.loads(run().stdout)['skipped']==2)
# Two live runs outrank newer finished runs; both lists stop at 50 records.
put('live2.run.json',dict(base,id='live2',status='running',holder=os.getpid(),started=date(90)))
for n in range(52):
 put('finished%02d.run.json'%n,dict(base,id='finished%02d'%n,status='done',started=date(1)))
 put('chains/finished%02d.json'%n,dict(id='finished%02d'%n,state='done',started=date(1),root=root))
start=subprocess.check_output(['ps','-o','lstart=','-p',str(os.getpid())],text=True,env=dict(os.environ,LC_ALL='C')).strip()
put('chains/live.json',dict(id='live',state='running',pid=os.getpid(),pid_start=start,started=date(90),root=root))
s=json.loads(run().stdout)
check('snapshot cap and live order',len(s['runs'])==50 and [x['id'] for x in s['runs'][:2]]==['live2','live'])
check('snapshot chain cap and live order',len(s['chains'])==50 and s['chains'][0]['id']=='live')
PY
