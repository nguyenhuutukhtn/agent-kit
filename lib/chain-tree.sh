# agent-chain module: tree snapshot and checkpoint helpers. Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
tree() {
 "$AGENT_KIT_PYTHON" - "$PRIVATE/repos.json" "$WORKTREE" "$1" "$ID" "$LIB" "${AGENT_RUNS_DIR:-$HOME/.agent-runs}" "${2:-}" "${RECORDED_BRIEF:-$BRIEF}" "${CODER_EXIT:-not-run}" "$ROOT" "$WORKSPACE_BASE" "${ENTRY_BASE:-}" "$DECISIONS" "$VERIFY_PAIRS" "$VERIFY_MIN" "$FIX_MIN" "$REVIEWER" "$TESTER" "$EFFORT" "$EFFORT_GIVEN" "$REVIEW_MIN" "$REVIEW_TARGET" "$NO_REVIEW" "$ALLOW_PEAK" "${FIX_ROUNDS:-0}" "${PREV_FINDINGS_COUNT:-0}" "$AUTO_CODER" "$AUTO_REVIEWER" "$AUTO_TESTER" "${CUR_CODER_FAMILY:-}" "${CUR_CODER_NAME:-}" "${CUR_CODER_TOOL:-}" "${CUR_CODER_MODEL:-}" "${ACCOUNT:-}" "$NO_TESTER" "${args[@]+"${args[@]}"}" <<'PYTREE'
import hashlib,json,os,stat,subprocess,sys,tempfile
sys.path.insert(0,sys.argv[5])
import chain_registry, pipeline
ident = sys.argv[4]
record=chain_registry.read(os.path.join(sys.argv[6], 'chains', ident+'.json'),check_live=False)
if not record or not isinstance(record.get('owns'),list): sys.exit(2)
repos=json.load(open(sys.argv[1])) or [{'worktree':sys.argv[2]}]
owns=record['owns'] if len(repos)==1 else []
def generated(path): return path=='build' or path.startswith('build/')
def uncovered(paths):
 if not owns or not paths or any(not o for o in owns): return []
 proc=subprocess.run([sys.executable,os.path.join(sys.argv[5],'pipeline.py'),'path-covers','--uncovered','--',*paths],input='\n'.join(owns)+'\n',capture_output=True,text=True)
 if proc.returncode!=0: sys.exit(2)
 return proc.stdout.splitlines()
result={}; outside=[]; outside_files={}
for entry in repos:
 wt=entry['worktree']
 command=['git','ls-files','-z','--cached','--others','--exclude-standard']
 if owns and all(owns): command+=['--']+[':(literal)'+p for p in owns]
 paths=subprocess.check_output(command,cwd=wt).split(b'\0')
 wt_outside=[]
 if owns:
  status=subprocess.check_output(['git','status','--porcelain=v1','-z','--untracked-files=all'],cwd=wt).split(b'\0')
  candidates=[]; i=0
  while i<len(status) and status[i]:
   item=status[i]; i+=1; path=os.fsdecode(item[3:])
   if not generated(path): candidates.append(path)
   if item[:2].find(b'R')>=0 or item[:2].find(b'C')>=0:
    if i<len(status):
     path=os.fsdecode(status[i]); i+=1
     if not generated(path): candidates.append(path)
  wt_outside=uncovered(candidates)
 outside+=wt_outside
 outside_raw={os.fsencode(p) for p in wt_outside}
 paths=set(paths)|outside_raw
 for raw in paths:
  if not raw: continue
  path=os.fsdecode(raw); full=os.path.join(wt,path)
  if generated(path): continue
  try:
   st=os.lstat(full); digest=hashlib.sha256()
   if stat.S_ISLNK(st.st_mode): digest.update(b'link:'+os.fsencode(os.readlink(full)))
   elif stat.S_ISREG(st.st_mode):
    digest.update(b'file:'+str(st.st_mode & 0o111).encode()+b':')
    with open(full,'rb') as f:
     while True:
      block=f.read(1024*1024)
      if not block: break
      digest.update(block)
   else: continue
  except FileNotFoundError:
   if raw not in outside_raw: continue
   digest=hashlib.sha256(b'deleted')
  key=(entry.get('repo','')+'/' if len(repos)>1 else '')+path
  (outside_files if raw in outside_raw else result)[key]=digest.hexdigest()
snapshot={'files':result,'outside':sorted(set(outside)),'outside_files':outside_files}
with open(sys.argv[3],'w') as f: json.dump(snapshot,f,sort_keys=True)
mode = sys.argv[7]
if mode in ('initial', 'checkpoint', 'failed-checkpoint', 'coder-failed'):
 directory=os.path.join(sys.argv[6], 'chains')
 entry_path=os.path.join(directory, ident+'.entry')
 prev_stage_trees={}
 try:
  prev = json.load(open(entry_path, encoding='utf-8'))
  if isinstance(prev.get('stage_trees'), dict): prev_stage_trees = dict(prev['stage_trees'])
 except (OSError, ValueError, TypeError):
  prev = {}
 th = pipeline.tree_hash(snapshot)
 if mode == 'checkpoint':
  prev_stage_trees['verify'] = th
  prev_stage_trees.setdefault('code', th)
 saved_repos=json.load(open(sys.argv[1]))
 entry=dict(id=ident, brief=sys.argv[8], coder_exit=sys.argv[9], root=sys.argv[10],
            worktree=sys.argv[2], workspace_base=sys.argv[11], base_branch=sys.argv[12],
            decisions=open(sys.argv[13], encoding='utf-8').read(), verify_pairs=json.load(open(sys.argv[14])),
            verify_minutes=sys.argv[15], fix_minutes=sys.argv[16],
            reviewer=sys.argv[17], tester=sys.argv[18], effort=sys.argv[19],
            effort_given=(sys.argv[20] == '1'), review_minutes=sys.argv[21], review_target=sys.argv[22],
            no_review=(sys.argv[23] == '1'), allow_peak=(sys.argv[24] == '1'),
            no_tester=(sys.argv[35] == '1'),
            fix_rounds=int(sys.argv[25]), last_review_findings_count=int(sys.argv[26]),
            auto_coder=(sys.argv[27] == '1'), auto_reviewer=(sys.argv[28] == '1'),
            auto_tester=(sys.argv[29] == '1'), coder_family=sys.argv[30],
            coder_name=sys.argv[31], coder_tool=sys.argv[32],
            coder_model=sys.argv[33], account=sys.argv[34],
            command=sys.argv[36:],
            tree=snapshot, tree_hash=th, stage_trees=prev_stage_trees,
            repos=saved_repos, fix_ran=(int(sys.argv[25]) > 0),
            verify_passed=(mode == 'checkpoint'),
            has_verify_checkpoint=(mode in ('checkpoint', 'failed-checkpoint')),
            coder_failed=(mode == 'coder-failed'),
            coder_changed_tree=(mode == 'coder-failed' and th != prev.get('tree_hash')))
 os.makedirs(directory,exist_ok=True)
 fd,path=tempfile.mkstemp(dir=directory,prefix='.entry-')
 try:
  with os.fdopen(fd,'w',encoding='utf-8') as f: json.dump(entry,f)
  os.replace(path,entry_path)
 finally:
  if os.path.exists(path): os.unlink(path)
PYTREE
}

check_tree() {
 tree "$PRIVATE/after.json" || return 2
 "$AGENT_KIT_PYTHON" - "$PRIVATE/before.json" "$PRIVATE/after.json" "$PRIVATE/outside-reported" >>"$LOG" <<'PYCOMPARE'
import json,os,sys
try:
 before=json.load(open(sys.argv[1])); after=json.load(open(sys.argv[2]))
 changed=sorted(k for k in before['files'].keys() | after['files'].keys() if before['files'].get(k)!=after['files'].get(k))
 bo=before.get('outside_files',{}); ao=after.get('outside_files',{})
 outside=sorted((set(before['outside']) ^ set(after['outside'])) | {k for k in bo.keys() | ao.keys() if bo.get(k)!=ao.get(k)})
except (OSError,ValueError,KeyError,TypeError): sys.exit(2)
if outside and not os.path.exists(sys.argv[3]):
 print('Tree outside Owns changed during review: '+', '.join(outside[:10]))
 open(sys.argv[3], 'w').close()
if changed: print('Changed during review: '+', '.join(changed[:10])); sys.exit(1)
PYCOMPARE
}

refresh_checkpoint() { # $1 = snapshot; optional $2 marks Verify as passed; optional $3 stage name; optional $4 fix_rounds; optional $5 findings_count
 "$AGENT_KIT_PYTHON" - "$1" "$ID" "${AGENT_RUNS_DIR:-$HOME/.agent-runs}" "${2:-}" "$LIB" "${3:-}" "${4:-}" "${5:-}" <<'PYREFRESH'
import json, os, sys, tempfile
sys.path.insert(0, sys.argv[5])
import pipeline
snapshot = json.load(open(sys.argv[1]))
ident = sys.argv[2]
directory = os.path.join(sys.argv[3], 'chains')
path = os.path.join(directory, ident + '.entry')
with open(path, encoding='utf-8') as f: entry = json.load(f)
th = pipeline.tree_hash(snapshot)
entry['tree'] = snapshot
entry['tree_hash'] = th
stage_trees = entry.get('stage_trees')
if not isinstance(stage_trees, dict):
    stage_trees = {}
if sys.argv[6]:
    stage_trees[sys.argv[6]] = th
entry['stage_trees'] = stage_trees
if sys.argv[4] == 'pm-fix':
    entry['fix_ran'] = True
    entry['fix_rounds'] = max(1, int(entry.get('fix_rounds') or 0))
    entry['verify_passed'] = False
if sys.argv[4] == 'verified':
    entry['verify_passed'] = True
    entry['has_verify_checkpoint'] = True
    entry['coder_failed'] = False
    stage_trees['verify'] = th
if sys.argv[7]:
    entry['fix_rounds'] = int(sys.argv[7])
    entry['fix_ran'] = int(sys.argv[7]) > 0
if sys.argv[8]:
    entry['last_review_findings_count'] = int(sys.argv[8])
fd, temp = tempfile.mkstemp(dir=directory, prefix='.entry-')
try:
    with os.fdopen(fd, 'w', encoding='utf-8') as f: json.dump(entry, f)
    os.replace(temp, path)
finally:
    if os.path.exists(temp): os.unlink(temp)
PYREFRESH
}

record_stage_tree() { # $1 = stage name, $2 = snapshot json path
    "$AGENT_KIT_PYTHON" - "$ID" "${AGENT_RUNS_DIR:-$HOME/.agent-runs}" "$LIB" "$1" "$2" <<'PYSTREE'
import json, os, sys, tempfile
sys.path.insert(0, sys.argv[3])
import pipeline
ident, runs_dir, stage, snap_path = sys.argv[1], sys.argv[2], sys.argv[4], sys.argv[5]
snapshot = json.load(open(snap_path))
th = pipeline.tree_hash(snapshot)
directory = os.path.join(runs_dir, 'chains')
path = os.path.join(directory, ident + '.entry')
if os.path.exists(path):
    with open(path, encoding='utf-8') as f: entry = json.load(f)
    st = entry.get('stage_trees')
    if not isinstance(st, dict): st = {}
    st[stage] = th
    entry['stage_trees'] = st
    entry['tree_hash'] = th
    fd, temp = tempfile.mkstemp(dir=directory, prefix='.entry-')
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f: json.dump(entry, f)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp): os.unlink(temp)
print(th)
PYSTREE
}
