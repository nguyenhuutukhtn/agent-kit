#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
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
if [[ ${QUOTA_ERROR_ROW:-} == 1 ]]; then printf '[{"pool":"p","account":"-","window":"-","remaining":"error","reset":"HTTP 500 --token secret\\nmore"},{"pool":"test","account":"a","window":"day","remaining":50,"reset":"soon"}]\n'; exit 0; fi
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
# Token fixtures cover archived records, worktrees, normalization and week boundaries.
repos=[tmp for tmp in (os.environ['TEST_TMP']+'/tokens-a', os.environ['TEST_TMP']+'/tokens-b', os.environ['TEST_TMP']+'/tokens-wt')]
for path in repos: os.makedirs(path+'/build/logs')
os.makedirs(repos[0]+'/.git/worktrees/wt')
os.makedirs(repos[1]+'/.git')
with open(repos[2]+'/.git','w') as f: f.write('gitdir: '+repos[0]+'/.git/worktrees/wt\n')
os.makedirs(r+'/archive')
for name,path in [('token-a',repos[0]),('token-wt',repos[2])]: put(name+'.run.json',dict(id=name,cwd=path))
put('archive/token-b.run.json',dict(id='token-b',cwd=repos[1]))
def ledger(path, lines):
 with open(path+'/build/logs/test.usage.jsonl','w') as f:
  for line in lines: f.write((json.dumps(line) if isinstance(line,dict) else line)+'\n')
def entry(time,provider,prompt,cached,output): return dict(time=time,provider=provider,usage=dict(prompt=prompt,cached=cached,output=output,requests=1))
ledger(repos[0],[entry('2026-11-29T12:00:00+00:00','google',100,400,20),'{',dict(time='2026-11-30T12:00:00+00:00',usage=None)])
ledger(repos[1],[entry('2026-11-30T12:00:00+00:00','openai',500,400,10)])
ledger(repos[2],[entry('2026-11-30T12:00:00+00:00','google',100,400,40)])
tokens=json.loads(run('--tokens',env=dict(os.environ,AGENT_KIT_SNAPSHOT_NOW='2026-12-04T12:00:00+00:00',TZ='UTC')).stdout)
check('token series and malformed', tokens['skipped']==1 and [len(tokens['series'][k]) for k in ('day','week','month')]==[14,8,6])
weeks=tokens['series']['week']; check('token week boundary', weeks[-2]['input']==500 and weeks[-1]['input']==1000)
projects=weeks[-1]['projects']; check('token worktree and sorting', [p['name'] for p in projects]==['tokens-a','tokens-b'] and [p['input'] for p in projects]==[500,500])
for name in ('token-a','token-wt'): os.unlink(r+'/'+name+'.run.json')
os.unlink(r+'/archive/token-b.run.json')
base=dict(agent='codex',model='m',account='a',cwd=root,log=logs+'/live.log')
put('live.run.json',dict(base,id='live',status='running',holder=os.getpid(),started=date(100)))
put('recent.run.json',dict(base,id='recent',status='done',started=date(2),ended=date(1)))
put('old.run.json',dict(base,id='old',status='done',started=date(50),ended=date(25)))
with open(r+'/broken.run.json','w') as f: f.write('{')
put('chains/dead.json',dict(id='dead',state='running',pid=99999999,pid_start='x',started=date(1),root=root,logs_root=root,phase='coding'))
with open(logs+'/live.ask','w') as f: f.write('Question? --token secret')
s=json.loads(run().stdout)
check('snapshot running first', s['runs'][0]['id']=='live')
check('snapshot weekly window', [x['id'] for x in s['runs']]==['live','recent','old'])
check('snapshot skips malformed', s['skipped']==1)
check('snapshot waiting question', s['runs'][0]['waiting'] and 'secret' not in s['runs'][0]['question'])
with open(logs+'/live.answer','w') as f: f.write('yes')
os.utime(logs+'/live.answer',ns=(os.stat(logs+'/live.ask').st_mtime_ns+1000000,)*2)
check('snapshot answered ask not waiting', not json.loads(run().stdout)['runs'][0]['waiting'])
check('snapshot dead chain', s['chains'][0]['state']=='NEEDS-PM: chain died')
# Chain presentation carries the review target and the attempt count.
row=snapshot_row=None
import sys
sys.path.insert(0,os.environ['AGENT_KIT_LIB'])
import snapshot
row=snapshot.chain_row(dict(id='review', state='running', phase='review', root=root, review_target=10, review_cap=15, review_started=date(1), review_over_target=True, review_attempts=[{},{}]))
check('snapshot review fields', (row['review_target'],row['review_cap'],row['review_started'],row['review_over_target'],row['review_attempts'])==(10,15,date(1),True,2))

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
# Presentation fields: repo, kind, label, detail, step; detail verdict and findings.
tmp=os.environ['TEST_TMP']
os.makedirs(tmp+'/mainrepo/.git'); os.makedirs(tmp+'/mainrepo/sub/deep')
os.makedirs(tmp+'/wtmain/.git/worktrees/n'); os.makedirs(tmp+'/wt/src')
with open(tmp+'/wt/.git','w') as f: f.write('gitdir: '+tmp+'/wtmain/.git/worktrees/n\n')
os.makedirs(tmp+'/plain/dir')
def rows(): 
 s=json.loads(run().stdout); return {x['id']:x for x in s['runs']}, {x['id']:x for x in s['chains']}
for n in [x for x in os.listdir(r) if x.endswith('.json')]: os.unlink(r+'/'+n)
for n in os.listdir(r+'/chains'): os.unlink(r+'/chains/'+n)
pb=dict(agent='codex',model='m',account='a',started=date(1),ended=date(1))
put('g1.run.json',dict(pb,id='g1',status='exit 0',cwd=tmp+'/mainrepo/sub/deep'))
put('g2.run.json',dict(pb,id='g2',status='exit 0',cwd=tmp+'/wt/src'))
put('g3.run.json',dict(pb,id='g3',status='exit 0',cwd=tmp+'/plain/dir'))
rr,_=rows()
check('repo from git dir', rr['g1']['repo']=='mainrepo')
check('repo from worktree file', rr['g2']['repo']=='wtmain')
# A stray .git above the temp dir must not matter: hide every marker for this check.
with patch.object(snapshot.os.path,'isdir',return_value=False), patch.object(snapshot.os.path,'isfile',return_value=False):
 check('repo fallback basename', snapshot.repo_name(tmp+'/plain/dir')=='dir' and snapshot.repo_name(tmp+'/nowhere/x')=='x')
for n in ('g1','g2','g3'): os.unlink(r+'/'+n+'.run.json')
chain=lambda i,state,phase=None,**k: put('chains/%s.json'%i,dict(id=i,state=state,phase=phase,started=date(1),root=root,logs_root=root,**k))
start=subprocess.check_output(['ps','-o','lstart=','-p',str(os.getpid())],text=True,env=dict(os.environ,LC_ALL='C')).strip()
for i,ph in (('c1','coding'),('c2','verify'),('c3','review'),('c4','fix'),('c5','verify-fix')):
 chain(i,'running',ph,pid=os.getpid(),pid_start=start)
for i,st in (('d1','READY'),('d2','READY (1 fix round)'),('d3','NEEDS-PM: design finding'),('d4','NEEDS-PM: verify failed after fix'),('d5','NEEDS-PM: FIX without precise findings'),('d6','NEEDS-PM: route failed (exit 2: no route)'),('d7','NEEDS-PM: coder exit 1'),('d8','NEEDS-PM: verify timeout: sleep 30'),('d9','NEEDS-PM: verify env after fix: foo')):
 chain(i,st,'done' if i=='d1' else 'review')
put('w.run.json',dict(base,id='w',status='running',holder=os.getpid(),started=date(1)))
put('x0.run.json',dict(pb,id='x0',status='exit 0',cwd=root)); put('x1.run.json',dict(pb,id='x1',status='exit 3',cwd=root))
put('x2.run.json',dict(pb,id='x2',status='killed (cap)',cwd=root)); put('x3.run.json',dict(pb,id='x3',status='stale',cwd=root))
put('l.run.json',dict(base,id='l',status='running',holder=os.getpid(),started=date(1)))
for f in ('w.ask',): open(logs+'/'+f,'w').write('Pick one?')
rr,cc=rows(); kd=lambda x:(x['kind'],x['label'],x['detail'])
check('kind running phase', kd(cc['c1'])==('running','Running','Code') and kd(cc['c2'])[2]=='Verify' and kd(cc['c3'])[2]=='Review' and kd(cc['c4'])[2]=='Fix' and kd(cc['c5'])[2]=='Verify' and kd(rr['l'])[:2]==('running','Running'))
check('kind needs answer', kd(rr['w'])==('needs-answer','Needs your answer',None) and rr['w']['status']=='running')
check('kind ready fix round', kd(cc['d1'])==('ready','Ready',None) and kd(cc['d2'])==('ready','Ready','1 fix round') and cc['d2']['state']=='READY (1 fix round)')
check('kind needs pm design', kd(cc['d3'])==('needs-pm','Needs PM decision','design'))
check('kind needs pm verify', kd(cc['d4'])==('needs-pm','Needs PM decision','verify failed') and kd(cc['d5'])==('needs-pm','Needs PM decision','unclear findings'))
check('kind needs pm verify timeout env', kd(cc['d8'])==('needs-pm','Needs PM decision','verify timeout') and kd(cc['d9'])==('needs-pm','Needs PM decision','verify env'))
check('kind failed other', kd(cc['d6'])==('failed','Failed','route failed') and kd(cc['d7'])==('failed','Failed','coder exit 1'))
check('kind run exit codes', kd(rr['x0'])==('ready','Done',None) and kd(rr['x1'])==('failed','Failed','exit 3') and kd(rr['x2'])==('failed','Failed','killed (cap)') and kd(rr['x3'])==('failed','Failed','stale'))
os.makedirs(root+'/.git',exist_ok=True); cc=rows()[1]
check('chain step', [cc[i]['step'] for i in ('c1','c2','c3','c4','c5','d1')]==[1,2,3,4,4,4] and cc['c1']['repo']==os.path.basename(root))
chain('v','NEEDS-PM: design finding','review')
body='# Chain v\n\nState: x\nVerdict: FIX\n\nlog line\n\nFindings:\nlib/a.py:42 — first --token secret problem\nDESIGN: poll in background?\n\nReviewer output:\nVERDICT: FIX\nlib/zzz.py:1 — not a finding\n'
open(logs+'/v.chain.md','w').write(body)
d=json.loads(run('--detail','v').stdout)
check('detail verdict and findings', d['verdict']=='FIX' and d['findings'][0]=={'where':'lib/a.py:42','text':d['findings'][0]['text'],'design':False} and 'secret' not in d['findings'][0]['text'] and d['findings'][1]=={'where':None,'text':'poll in background?','design':True} and len(d['findings'])==2)
open(logs+'/v.chain.md','w').write('Verdict: FIX\n\nFindings:\n'+''.join('f.py:%d — t%d\n'%(n,n) for n in range(60))+'\nReviewer output:\n')
check('detail findings cap 50', len(json.loads(run('--detail','v').stdout)['findings'])==50)
body='# Chain v\n\nState: x\nVerdict: FIX\n\nlog\n\nFindings:\nlib/a.py:42 — real finding\n\nReviewer output:\nVERDICT: FIX\nDESIGN: poll in background?\nDESIGN: poll in background?\nDESIGN: second question\n\nFix round diff stat:\n'
open(logs+'/v.chain.md','w').write(body)
f=json.loads(run('--detail','v').stdout)['findings']
check('detail design from reviewer output', [(x['design'],x['text']) for x in f]==[(False,'real finding'),(True,'poll in background?'),(True,'second question')])
for i,st in (('s1','NEEDS-PM: design finding'),('s2','NEEDS-PM: no reviewer verdict'),('s3','NEEDS-PM: FIX without precise findings'),('s4','NEEDS-PM: verify failed after fix'),('s5','NEEDS-PM: coder exit 1'),('s6','READY')):
 put('chains/%s.json'%i,dict(id=i,state=st,started=date(1),root=root))
cc=rows()[1]
check('chain step from state', [cc[i]['step'] for i in ('s1','s2','s3','s4','s5','s6')]==[3,3,3,2,1,4])
# Quota binary lookup without AGENT_KIT_SNAPSHOT_BIN_DIR: PATH lookup, and a clean error when missing.
fakebin=os.environ['TEST_TMP']+'/pathbin'; os.makedirs(fakebin)
import shutil as _sh
_sh.copy(os.environ['TEST_TMP']+'/bin/agent-quota',fakebin+'/agent-quota')
base_env={k:v for k,v in os.environ.items() if k!='AGENT_KIT_SNAPSHOT_BIN_DIR'}
check('quota via PATH', json.loads(run('--quota',env=dict(base_env,PATH=fakebin+':'+os.environ['PATH'])).stdout)['quota'][0]['pool']=='test')
captured=io.StringIO()
with patch.dict(os.environ, AGENT_KIT_SNAPSHOT_BIN_DIR='', PATH='/nonexistent'), contextlib.redirect_stdout(captured):
 result=snapshot.main(['--quota'])
check('quota binary missing', result==0 and 'agent-quota not found' in json.loads(captured.getvalue())['error'])
put('claude-aaa.run.json',dict(pb,id='claude-aaa',agent='claude',status='done',cwd=root,agentId='aaa',log='/h/.claude/projects/p/s/subagents/agent-aaa.jsonl'))
put('plain.run.json',dict(pb,id='plain',status='done',cwd=root))
rr=rows()[0]
check('run subagent flag', rr['claude-aaa']['subagent'] is True and rr['plain']['subagent'] is False)
p=run('--quota',env=dict(os.environ,QUOTA_ERROR_ROW='1'))
qr=json.loads(p.stdout)['quota']
check('quota error row redacted one line', len(qr)==2 and 'secret' not in qr[0]['reset'] and '\n' not in qr[0]['reset'] and qr[1]['pool']=='test')

# Isolate the weekly snapshot and detail fixtures from the presentation cases.
for n in os.listdir(r):
 if n.endswith('.run.json'): os.unlink(r+'/'+n)
for n in os.listdir(r+'/chains'): os.unlink(r+'/chains/'+n)
put('week.run.json',dict(base,id='week',status='done',started=date(2),ended=date(1)))
put('ancient.run.json',dict(base,id='ancient',status='done',started=date(200),ended=date(199)))
put('ongoing.run.json',dict(base,id='ongoing',status='running',holder=os.getpid(),started=date(200)))
put('chains/shipped.json',dict(id='shipped',state='READY',started=date(2),phase_started=date(1),root=root))
put('chains/ancient.json',dict(id='ancient',state='READY',started=date(201),phase_started=date(200),root=root))
s=json.loads(run().stdout)
check('weekly fields and old records', all(k in s for k in ('activity','stats','feed')) and s['stats']['shipped']==1 and 'shipped' in [e['id'] for e in s['feed']] and 'ancient' not in [e['id'] for e in s['feed']])
check('old running record retained', 'ongoing' in [x['id'] for x in s['runs']])
check('old running record not in 7-day feed', 'ongoing' not in [e['id'] for e in s['feed']])

for sub in ('docs/archive/tasks','docs/reports','docs/archive/reports','build/scratch/demo/nested'):
 os.makedirs(root+'/'+sub,exist_ok=True)
brief=root+'/brief.md'
with open(brief,'w') as f: f.write('Current brief')
with open(root+'/docs/archive/tasks/demo.md','w') as f: f.write('Archived brief')
with open(root+'/docs/reports/demo.md','w') as f: f.write('Current report')
with open(root+'/docs/archive/reports/demo.md','w') as f: f.write('Archived report')
put('chains/demo.json',dict(id='demo',state='READY',started=date(1),root=root,logs_root=root,brief=brief))
shots=root+'/build/scratch/demo'
with open(shots+'/nested/picture.png','wb') as f: f.write(b'picture')
with open(shots+'/notes.txt','w') as f: f.write('not an image')
with open(shots+'/large.png','wb') as f: f.truncate((8 << 20)+1)
with open(tmp+'/outside.png','wb') as f: f.write(b'outside')
os.symlink(tmp+'/outside.png',shots+'/escape.png')
with open(shots+'/../outside.png','wb') as f: f.write(b'sibling')
d=json.loads(run('--detail','demo').stdout)
check('detail current brief report and shots', d['brief']=='Current brief' and d['report']=='Current report' and d['shots']==['nested/picture.png'])
check('detail missing run timing and cost', d.get('timing') is None and d.get('cost') is None)
os.unlink(brief); os.unlink(root+'/docs/reports/demo.md')
d=json.loads(run('--detail','demo').stdout)
check('detail archived brief and report', d['brief']=='Archived brief' and d['report']=='Archived report')
p=run('--image','demo','nested/picture.png')
check('image data url', p.returncode==0 and json.loads(p.stdout)['data']=='data:image/png;base64,cGljdHVyZQ==')
for ident,name in (('demo','../outside.png'),('demo','escape.png'),('demo','notes.txt'),('../bad','nested/picture.png')):
 p=run('--image',ident,name)
 check('image rejects '+ident+' '+name, p.returncode in (1,2) and not p.stdout)

# Containment, completion timestamps, cache recovery, and screenshot races.
outside=tmp+'/outside.md'
with open(outside,'w') as f: f.write('secret outside')
rec=dict(id='escape',root=root,brief=outside,state='READY',started=date(192),phase_started=date(190),ended=date(1))
check('outside brief and title rejected', snapshot.brief_file(rec) is None and snapshot.chain_title(rec) is None)
os.symlink(tmp,root+'/build/scratch/escape')
check('symlinked scratch rejected', snapshot.shots_dir(rec) is None)
check('parent id scratch rejected', snapshot.shots_dir(dict(rec,id='..')) is None)
put('chains/escape.json',rec)
s=json.loads(run().stdout)
check('old chain finished today in stats and feed', any(x['id']=='escape' for x in s['chains']) and s['stats']['shipped']>=2 and any(x['id']=='escape' for x in s['feed']))
put('escape.run.json',dict(base,id='escape',status='done',started=date(192),ended=date(90)))
timing=snapshot.chain_timing(rec)
check('timing uses ended', timing is not None and timing['total']==11460.0)
for value in (None, []):
 with open(snapshot.TITLES,'w') as f: json.dump(value,f)
 check('corrupt title cache '+str(value), snapshot.git_title(root,'missing.md','cache') is None)
original=snapshot.os.path.getsize
try:
 def gone(path): raise OSError('gone')
 snapshot.os.path.getsize=gone
 check('screenshot size error skipped', snapshot.list_shots(dict(id='demo',root=root))==[])
finally: snapshot.os.path.getsize=original
check('evil bug host rejected', snapshot.chain_bug(rec,'https://evil.example/?x=meegle') is None)
check('valid bug host accepted', snapshot.chain_bug(rec,'https://a.meegle.com/123456')['url']=='https://a.meegle.com/123456')

# All remote discovery commands are fakes, including git itself.
fake=tmp+'/remote-bin'; os.makedirs(fake)
import shutil
for command in ('bash','dirname','python3','ps'):
 assert shutil.which(command), 'missing host command: '+command
 os.symlink(shutil.which(command),fake+'/'+command)
def stub(name, body):
 path=fake+'/'+name
 with open(path,'w') as f: f.write('#!/bin/sh\n'+body+'\n')
 os.chmod(path,0o755)
stub('git', 'if [ "$3" = rev-parse ]; then echo true; else echo https://github.com/example/repo.git; fi')
stub('gh', 'printf %s ' + __import__('shlex').quote(json.dumps([dict(url='https://github.com/example/repo/pull/1',state='OPEN',title='Fix --token secret')])))
stub('glab', 'printf %s ' + __import__('shlex').quote(json.dumps([dict(web_url='https://gitlab.example/repo/-/merge_requests/1',state='opened',title='Fix --token secret')])))
remote_env=dict(os.environ,PATH=fake)
p=run('--links','demo',env=remote_env); links=json.loads(p.stdout)['links']
check('links github redacted', p.returncode==0 and len(links)==1 and links[0]['url']=='https://github.com/example/repo/pull/1' and links[0]['state']=='open' and 'secret' not in links[0]['title'])
stub('git', 'if [ "$3" = rev-parse ]; then echo true; else echo https://gitlab.example/repo.git; fi')
p=run('--links','demo',env=remote_env); links=json.loads(p.stdout)['links']
check('links gitlab redacted', p.returncode==0 and len(links)==1 and links[0]['url']=='https://gitlab.example/repo/-/merge_requests/1' and links[0]['state']=='opened' and 'secret' not in links[0]['title'])
stub('git', 'if [ "$3" = rev-parse ]; then echo true; else echo https://github.com/example/repo.git; fi')
stub('gh', 'exit 1')
p=run('--links','demo',env=remote_env)
check('links failing gh', p.returncode==0 and json.loads(p.stdout)['links']==[])
os.unlink(fake+'/gh')
p=run('--links','demo',env=remote_env)
check('links missing gh', p.returncode==0 and json.loads(p.stdout)['links']==[])

PY
