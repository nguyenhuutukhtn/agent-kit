#!/usr/bin/env python3
# Verify stage driver (run by chain-verify.sh verify()): plans lines, runs them under one hostlock hold via verify_run.py, writes the chain log.
import hashlib, io, json, os, signal, subprocess, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import safefile
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from agentkit.shared.verify_heavy import any_heavy
values = sys.argv[1:]
path, minutes, log, override, hostlock, label, flaky, phase, registry, lock_class, lock_cap, passfile, vlog, vlog_rel, parallel, retry_min, serial, runner, detail = values[:19]
reuse = len(values) > 19 and values[19] == '1'
def tree_files(cwd):
 # HEAD plus content hashes of every modified/untracked file (build/logs churn ignored): the tree a Verify line passed on.
 def git(*a, data=None):
  return subprocess.run(['git', '-C', cwd, *a], capture_output=True, input=data).stdout
 files = {'HEAD': git('rev-parse', 'HEAD').decode().strip()}
 root = git('rev-parse', '--show-toplevel').decode().strip() or cwd
 # porcelain lists staged (index) and unstaged changes plus untracked files; status code + content hash per path.
 items = git('status', '--porcelain', '-z', '--untracked-files=all').decode('utf-8', 'replace').split('\0')
 i = 0
 while i < len(items):
  entry = items[i]; i += 1
  if len(entry) < 4: continue
  code, name = entry[:2], entry[3:]
  if code[0] in 'RC' or code[1] in 'RC':
   if i < len(items) and items[i]: files[items[i]] = 'gone'
   i += 1
  if name.startswith('build/logs/'): continue
  try:
   with open(os.path.join(root, name), 'rb') as f: files[name] = code + hashlib.sha1(f.read()).hexdigest()
  except OSError: files[name] = code + 'gone'
 return files
try: passed = json.load(open(passfile, encoding='utf-8'))
except (OSError, ValueError): passed = {}
def save_pass():
 try:
  with open(passfile + '.tmp', 'w', encoding='utf-8') as f: json.dump(passed, f)
  os.replace(passfile + '.tmp', passfile)
 except OSError: pass
def covered(line, cwd, changed):
 root = subprocess.run(['git', '-C', cwd, 'rev-parse', '--show-toplevel'], capture_output=True, text=True).stdout.strip() or cwd
 # Does a rerun matter? Literal path in the command, or the line runs a suite that test/suite-map.txt maps the changed path to. Unknown coverage fails closed.
 import fnmatch, re
 paths = [k for k in changed if k != 'HEAD']
 if any(k in line for k in paths): return True
 scripts = set(re.findall(r'test/([\w.-]+)\.sh', line))
 try: rules = [r.split() for r in open(os.path.join(root, 'test/suite-map.txt'), encoding='utf-8').read().splitlines() if r.strip() and not r.lstrip().startswith('#')]
 except OSError: return True
 if not scripts: return True
 for k in paths:
  targets = next((r[1:] for r in rules if len(r) > 1 and fnmatch.fnmatchcase(k, r[0])), None)
  if targets is None: return True
  for t in targets:
   if t == 'all' or t in scripts or (t == '@self' and k[:5] == 'test/' and k[5:-3] in scripts and k.endswith('.sh')): return True
 return False
def reusable(line, cwd, now):
 """Return why a passed Verify line is reused, or None when it must run.

 Args:
  line: Verify command text.
  cwd: Command working directory.
  now: Current tree fingerprint mapping.

 Returns:
  Reuse reason text, or None when the line must run.
 """
 # After a fix round or rerun only failed lines and lines covering a changed path rerun; an unchanged tree is reused.
 old = passed.get(cwd + '\0' + line)
 if (phase != 'verify-fix' and not (phase == 'verify' and reuse)) or not old: return None
 changed = sorted(k for k in set(old) | set(now) if old.get(k) != now.get(k))
 if not changed: return 'tree unchanged'
 if 'HEAD' in changed or covered(line, cwd, changed): return None
 return 'no changed path covered: ' + ', '.join(changed[:5])
status_file = log + '.lockwait'
duration = float(override) if override else int(minutes)*60
mins = '%g' % round(duration / 60, 2)
import re
def tail(data):
 t = ''.join(data.splitlines(keepends=True)[-20:])
 return t if t.endswith('\n') or not t else t + '\n'
def failing(data):
 # FAIL / "not ok" lines name the failing test; the first 20 reach the report and the fix prompt.
 return [l.strip() for l in re.sub(r'\x1b\[[0-9;]*m', '', data).splitlines() if re.search(r'(?:^|\s)(?:not ok|FAIL)\b', l)][:20]
with open(path, encoding='utf-8') as src: pairs = json.load(src)
entries, jobs = [], []
with open(log, 'a', encoding='utf-8') as out:
 for line, cwd in pairs:
  if not line.strip() or line.lstrip().startswith('#'): continue
  now = tree_files(cwd)
  why = reusable(line, cwd, now)
  if why: entries.append(('reused', line, cwd, now, why)); continue
  entries.append(('run', line, cwd, now, len(jobs))); jobs.append({'line': line, 'cwd': cwd})
 results, status = {}, 0
 if jobs:
  try: subprocess.run([sys.executable, registry, 'phase', label, phase, jobs[0]['line']], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
  except OSError: pass
  cfg = log + '.cfg.json'; res_file = log + '.results.json'
  for f in (status_file, res_file):
   try: os.unlink(f)
   except OSError: pass
  with open(cfg, 'w', encoding='utf-8') as f:
   json.dump({'jobs': jobs, 'parallel': 1 if serial == 'yes' else int(parallel), 'retry_max': int(retry_min) * 60, 'duration': duration, 'log': vlog, 'out': res_file, 'tasks_max': 300}, f)
  env = dict(os.environ, AGENT_HOSTLOCK_LABEL=label, AGENT_HOSTLOCK_CLASS=lock_class, AGENT_HOSTLOCK_STATUS=status_file, AGENT_HOSTLOCK_PARENT=str(os.getpid()), AGENT_HOSTLOCK_MAX_WAIT=lock_cap or '7200')
  try:
   # Docs-only Verify (no test/build command) skips the heavy host lock.
   wrap = [sys.executable, hostlock, 'run', 'heavy', '--'] if any_heavy(j['line'] for j in jobs) else []
   p = subprocess.Popen(wrap + [sys.executable, runner, cfg], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True, cwd=jobs[0]['cwd'], env=env)
   def reap(*_):
    # Killed while waiting for (or holding) the lock: take the wrapper and its children down, never leave them to acquire later.
    try: os.killpg(p.pid, signal.SIGKILL)
    except OSError: pass
    sys.exit(143)
   signal.signal(signal.SIGTERM, reap); signal.signal(signal.SIGHUP, reap)
   try: data, _ = p.communicate()
   except BaseException:
    reap()
   code = p.returncode; data = data.decode('utf-8', 'replace')
  except OSError as e: code, data = 1, str(e) + '\n'
  parts = open(status_file).read().split() if os.path.exists(status_file) else []
  if parts:
   if len(parts) > 1 and parts[1] != '-': out.write('Verify lock wait: %ds (was held by %s)\n' % (float(parts[0]), parts[1]))
  try: results = json.load(open(res_file, encoding='utf-8'))
  except (OSError, ValueError): results = {}
  if code == 75 and (not parts or parts[-1] == 'cap'):
   holder = [l for l in data.splitlines() if 'wait cap exceeded' in l]
   who = parts[1] if len(parts) > 2 else holder[-1].split('held by ', 1)[-1].rstrip(')').split(' pid')[0] if holder else '?'
   out.write('Verify BLOCKED: %s\n%s' % (jobs[0]['line'], data))
   out.flush(); print('host lock held by ' + who); sys.exit(3)
  if not results and code != 0:
   out.write('Verify ENV: %s (runner failed, exit %d)\n%s' % (jobs[0]['line'], code, tail(data)))
   out.flush(); print(jobs[0]['line']); sys.exit(5)
 first_bad = None; all_names = []
 for kind, line, cwd, now, extra in entries:
  if kind == 'reused':
   out.write('Verify PASS: %s\nVerify reused: %s\n' % (line, extra)); continue
  r = results.get(str(extra))
  if r is None: continue
  st = r['status']
  if st in ('pass', 'flaky'):
   if st == 'flaky':
    out.write('Verify FLAKY: %s\n%s' % (line, tail(r['first']) or '(first failure produced no output)\n'))
    with open(flaky, 'a', encoding='utf-8') as f: f.write(line + '\n')
   else: out.write('Verify PASS: %s\n' % line)
   passed[cwd + '\0' + line] = now; save_pass()
   subprocess.run([sys.executable, os.path.join(os.path.dirname(registry), 'pipeline.py'), 'verify-record', cwd, line], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
   continue
  if passed.pop(cwd + '\0' + line, None) is not None: save_pass()
  names = failing(r['data'])
  if st == 'timeout': out.write('Verify TIMEOUT %s after %s min\n%s' % (line, mins, tail(r['data'])))
  elif st == 'env': out.write('Verify ENV: %s (command not found or not executable, exit %d)\n%s' % (line, r['code'], tail(r['data'])))
  else: out.write('Verify FAIL: %s\n%s' % (line, tail(r['data'])))
  if names: out.write('Failing tests (first 20):\n' + '\n'.join(names) + '\n')
  out.write('Full output: %s\n' % vlog_rel)
  all_names += [(line, n) for n in names]
  if first_bad is None: first_bad = (st, line, names)
 out.flush()
 if first_bad:
  st, line, names = first_bad
  try:
   logs = safefile.logs_fd(os.path.dirname(os.path.dirname(os.path.dirname(vlog))))
   try: safefile.atomic_write(logs, os.path.basename(vlog)[:-len('.verify.log')] + '.verify-fail.txt', io.BytesIO(''.join(n + '\n' for k, n in all_names).encode()).read)
   finally: os.close(logs)
  except (SystemExit, OSError) as e: out.write('Verify: cannot write verify-fail.txt (%s)\n' % (e,)); out.flush()  # best effort: keep the real failure status
  with open(detail, 'w', encoding='utf-8') as f: f.write(' | '.join(n for _, n in all_names[:20]) + (' ' if all_names else '') + '(log %s)' % vlog_rel)
  print(line); sys.exit({'timeout': 4, 'env': 5}.get(st, 1))
