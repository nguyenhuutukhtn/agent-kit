# agent-chain module: Verify stage and acceptance gate. Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
verify() {
    python3 - "$VERIFY_PAIRS" "$VERIFY_MIN" "$LOG" "${AGENT_CHAIN_VERIFY_SECONDS:-}" "$LIB/hostlock.py" "$ID" "$PRIVATE/flaky" "$1" "$LIB/chain_registry.py" "$LOCK_CLASS" "${AGENT_CHAIN_LOCK_WAIT_SECONDS:-}" "$PRIVATE/verify-pass.json" <<'PY'
import hashlib, json, os, signal, subprocess, sys, time
path, minutes, log, override, hostlock, label, flaky, phase, registry, lock_class, lock_cap, passfile = sys.argv[1:]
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
 # After a fix round only failed lines and lines covering a changed path rerun; a pass on an unchanged tree is reused.
 old = passed.get(cwd + '\0' + line)
 if phase != 'verify-fix' or not old: return None
 changed = sorted(k for k in set(old) | set(now) if old.get(k) != now.get(k))
 if not changed: return 'tree unchanged'
 if 'HEAD' in changed or covered(line, cwd, changed): return None
 return 'no changed path covered: ' + ', '.join(changed[:5])
status_file = log + '.lockwait'
duration = float(override) if override else int(minutes)*60
deadline = time.monotonic() + duration
with open(path, encoding='utf-8') as src, open(log, 'a', encoding='utf-8') as out:
 for line, cwd in __import__('json').load(src):
  if not line.strip() or line.lstrip().startswith('#'): continue
  first = ''
  now = tree_files(cwd)
  why = reusable(line, cwd, now)
  if why:
   out.write('Verify PASS: %s\nVerify reused: %s\n' % (line, why)); continue
  for attempt in range(2):
   try: subprocess.run([sys.executable, registry, 'phase', label, phase, line], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
   except OSError: pass
   remaining = deadline - time.monotonic()
   if remaining <= 0: code, data = 124, 'deadline expired\n'
   else:
    try:
     try: os.unlink(status_file)
     except OSError: pass
     env = dict(os.environ, AGENT_HOSTLOCK_LABEL=label, AGENT_HOSTLOCK_CLASS=lock_class, AGENT_HOSTLOCK_STATUS=status_file, AGENT_HOSTLOCK_MAX_WAIT=lock_cap or '7200')
     asked = time.monotonic()
     p = subprocess.Popen([sys.executable, hostlock, 'run', 'heavy', '--', 'bash', '-c', line], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True, cwd=cwd, env=env)
     while p.poll() is None and not os.path.exists(status_file): time.sleep(0.1)
     waited = 0
     if os.path.exists(status_file):
      waited = time.monotonic() - asked
      try: parts = open(status_file).read().split()
      except OSError: parts = []
      try: waited = float(parts[0])
      except (IndexError, ValueError): pass
      deadline += waited; remaining = deadline - time.monotonic()
      if len(parts) > 1 and parts[1] != '-':
       out.write('Verify lock wait: %ds (was held by %s)\n' % (waited, parts[1] if len(parts) > 1 else '-'))
     try: data, _ = p.communicate(timeout=max(remaining, 0.1)); code = p.returncode
     except subprocess.TimeoutExpired:
      os.killpg(p.pid, signal.SIGKILL); data, _ = p.communicate(); code = 124
     data = data.decode('utf-8', 'replace')
    except OSError as e: code, data = 1, str(e) + '\n'
   if code == 0:
    if attempt:
     out.write('Verify FLAKY: %s\n%s' % (line, first or '(first failure produced no output)\n'))
     with open(flaky, 'a', encoding='utf-8') as f: f.write(line + '\n')
    else: out.write('Verify PASS: %s\n' % line)
    passed[cwd + '\0' + line] = now; save_pass()
    subprocess.run([sys.executable, os.path.join(os.path.dirname(registry), 'pipeline.py'), 'verify-record', cwd, line], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    break
   if code == 75 and not os.path.exists(status_file):
    holder = [l for l in data.splitlines() if 'wait cap exceeded' in l]
    who = holder[-1].split('held by ', 1)[-1].rstrip(')').split(' pid')[0] if holder else '?'
    out.write('Verify BLOCKED: %s\n%s' % (line, data))
    out.flush(); print('host lock held by ' + who); sys.exit(3)
   if code == 124:
    out.write('Verify FAIL: %s\n%s' % (line, ''.join(data.splitlines(keepends=True)[-20:])))
    out.flush(); print(line); sys.exit(1)
   if not attempt:
    first = ''.join(data.splitlines(keepends=True)[-20:])
   else:
    out.write('Verify FAIL: %s\n%s' % (line, ''.join(data.splitlines(keepends=True)[-20:])))
    out.flush(); print(line); sys.exit(1)
PY
}

run_acceptance_gate() {
    local reason GATE_WORKTREE=$WORKTREE
    # Workspace Owns are workspace-relative; the outside-Owns check only applies to a single repo.
    [[ $(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' "$PRIVATE/repos.json" 2>/dev/null || echo 0) -eq 0 ]] || GATE_WORKTREE=""
    reason=$(python3 "$LIB/pipeline.py" acceptance-gate "$BRIEF" "$ROOT" "$ID" "$GATE_WORKTREE" 2>>"$LOG")
    local rc=$?
    if [[ $rc -ne 0 ]]; then
        [[ -n $reason ]] || reason="acceptance gate error. Rule: Map report items 1-to-1 to brief Output items by ID/number or in order (wording may differ), each with concrete evidence (file path, line reference, or code span) and none marked not done."
        echo "Acceptance gate failed: $reason" >> "$LOG"
        p_stage code fail --ended now --edge acceptance-gate --tree "${CURRENT_TREE_HASH:-__NULL__}"
        STATE="NEEDS-PM: acceptance gate: $reason"
        finish
    fi
}

run_verify_stage() { # $1 = phase (verify|verify-fix), $2 = snapshot_path, $3 = save_checkpoint_mode (optional)
    local vphase=$1 snap_path=$2 cp_mode=${3:-}
    p_stage verify running --started now --ended __NULL__ --inc-attempt --edge "${VERIFY_EDGE:-__NULL__}" --state running
    python3 "$LIB/chain_registry.py" phase "$ID" "$vphase" || true
    FAILED=$(verify "$vphase"); VERIFY_STATUS=$?
    safe_write "$ID.chain.log" < "$LOG" || { p_stage verify fail --ended now; STATE='NEEDS-PM: cannot save Verify evidence'; finish; }
    if [[ -n $cp_mode ]]; then
        ENTRY_BASE=$WORKSPACE_BASE
        [[ -n $ENTRY_BASE ]] || ENTRY_BASE=$(agent-kit config repo.base_branch) || { p_stage verify fail --ended now; STATE='NEEDS-PM: cannot read base branch'; finish; }
        local actual_mode=$cp_mode
        [[ $VERIFY_STATUS == 0 ]] || actual_mode=failed-checkpoint
        tree "$snap_path" "$actual_mode" || { p_stage verify fail --ended now; if [[ $VERIFY_STATUS != 0 ]]; then STATE="NEEDS-PM: verify failed: $FAILED"; else STATE='NEEDS-PM: cannot save review state'; fi; finish; }
    else
        tree "$snap_path" || { p_stage verify fail --ended now; STATE='NEEDS-PM: cannot save review state'; finish; }
    fi
    CURRENT_TREE_HASH=$(python3 "$LIB/pipeline.py" tree-hash "$snap_path") || CURRENT_TREE_HASH=
    if [[ $VERIFY_STATUS == 3 ]]; then
        p_stage verify fail --ended now --edge verify-fail --tree "${CURRENT_TREE_HASH:-__NULL__}"
        STATE="NEEDS-PM: verify blocked: $FAILED"
        finish
    fi
    if [[ $VERIFY_STATUS != 0 ]]; then
        p_stage verify fail --ended now --edge verify-fail --tree "${CURRENT_TREE_HASH:-__NULL__}"
        if [[ $vphase == verify-fix ]]; then
            STATE="NEEDS-PM: verify failed after fix: $FAILED"
        else
            STATE="NEEDS-PM: verify failed: $FAILED"
        fi
        finish
    fi
    if [[ -z $cp_mode ]]; then
        refresh_checkpoint "$snap_path" verified verify "$FIX_ROUNDS" "$PREV_FINDINGS_COUNT" || { STATE='NEEDS-PM: cannot save review state'; finish; }
    fi
    p_stage verify pass --ended now --edge pass --tree "${CURRENT_TREE_HASH:-__NULL__}"
}
