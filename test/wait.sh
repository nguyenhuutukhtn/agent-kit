#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/runs"
export AGENT_RUNS_DIR="$tmp/runs" TEST_ROOT="$tmp" TEST_WAIT="$root/bin/agent-wait" TEST_LIB="$root/lib"
python3 - <<'PY'
import json, os, pathlib, shutil, subprocess, sys, threading, time
sys.path.insert(0, os.environ['TEST_LIB'])
import chain_registry
runs = pathlib.Path(os.environ['AGENT_RUNS_DIR'])
root = pathlib.Path(os.environ['TEST_ROOT'])
wait = os.environ['TEST_WAIT']
env = dict(os.environ, AGENT_WAIT_POLL_SECONDS='0.05', AGENT_CHAIN_WAIT_POLL_SECONDS='0.05', AGENT_WAIT_REGISTER_SECONDS='1', AGENT_KIT_LIB=os.environ['TEST_LIB'])

logs = root / 'build' / 'logs'
logs.mkdir(parents=True)
LOG_MTIME = 1700000000

def write(ident, log_text='wip\n', **fields):
    log = logs / (ident + '.log')
    log.write_text(log_text)
    os.utime(log, (LOG_MTIME, LOG_MTIME))
    record = dict(id=ident, cwd=str(root), log=str(log), **fields)
    (runs / (ident + '.run.json')).write_text(json.dumps(record))

def stamp():
    return time.strftime('%H:%M', time.localtime(LOG_MTIME))

def dead(ident, *extra):
    lines = [ident + ' dead (no result, log idle since ' + stamp() + ')']
    lines.extend(extra)
    return '\n'.join(lines) + '\n'

def dead_case(ident, log_text, record, resume=None):
    write(ident, log_text=log_text, status='running', pid=999999999, runner=999999999, **record)
    extra = ['resume: ' + resume] if resume else []
    r = run(ident, timeout=5)
    assert r.returncode == 1 and r.stdout == dead(ident, *extra), (ident, r.returncode, r.stdout, r.stderr)

def run(*args, timeout=10):
    return subprocess.run([wait, *args], env=env, capture_output=True, text=True, timeout=timeout)

write('DONE', status='exit 0')
r = run('DONE')
assert r.returncode == 0 and r.stdout == 'DONE exit 0\n', (r.returncode, r.stdout, r.stderr)

r = run('MISSING')
assert r.returncode == 3, (r.returncode, r.stdout, r.stderr)

sleeper = subprocess.Popen(['sleep', '0.4'])
try:
    write('SLEEP', status='running', pid=sleeper.pid, runner=sleeper.pid)
    began = time.monotonic()
    threading.Timer(0.4, sleeper.wait).start()
    p = subprocess.Popen([wait, 'SLEEP'], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(0.15)
    assert p.poll() is None, 'agent-wait returned before the worker exited'
    out, err = p.communicate(timeout=10)
    assert p.returncode == 1 and out == dead('SLEEP'), (p.returncode, out, err)
    assert time.monotonic() - began >= 0.3, 'agent-wait did not wait for the sleeping run'
finally:
    if sleeper.poll() is None:
        sleeper.kill(); sleeper.wait()

write('LIVE', status='running', runner=os.getpid(), pid=os.getpid())
began = time.monotonic()
r = run('LIVE', '--minutes', '0.02', timeout=5)
assert r.returncode == 124 and time.monotonic() - began < 5, (r.returncode, r.stdout, r.stderr)

write('GONE', status='running', pid=999999999, runner=999999999)
r = run('GONE', timeout=5)
assert r.returncode == 1 and r.stdout == dead('GONE'), (r.returncode, r.stdout, r.stderr)
write('PIDONLY', status='running', pid=999999999)
r = run('PIDONLY', timeout=5)
assert r.returncode == 1 and r.stdout == dead('PIDONLY'), (r.returncode, r.stdout, r.stderr)
write('DEADHOLDER', status='running', holder=999999999, pid=999999999)
r = run('DEADHOLDER', timeout=5)
assert r.returncode == 1 and r.stdout == dead('DEADHOLDER'), (r.returncode, r.stdout, r.stderr)

# One dead-run log fixture per observed session-id form; deepseek and qwen have no resume line.
dead_case('RES-CLAUDE', '{"type":"system","subtype":"init","session_id":"claude-sess-1"}\n',
          record={'agent': 'claude'}, resume='agent-claude RES-CLAUDE --resume claude-sess-1')
dead_case('RES-CODEX', '{"type":"thread.started","thread_id":"thread-abc"}\n',
          record={'agent': 'codex'}, resume='agent-codex RES-CODEX --resume thread-abc')
dead_case('RES-AGY', '{"event":"step_update","step_update":{"conversation_id":"11111111-2222-3333-4444-555555555555"}}\n',
          record={'agent': 'agy'}, resume='agent-agy RES-AGY --resume 11111111-2222-3333-4444-555555555555')
dead_case('RES-OPENCODE', '{"type":"text","sessionID":"ses-123","part":{"text":"hi"}}\n',
          record={'agent': 'opencode'}, resume='agent-opencode RES-OPENCODE --resume ses-123')
dead_case('RES-CLAUDE-REC', 'plain\n', record={'agent': 'claude', 'session_id': 'claude-record-2'},
          resume='agent-claude RES-CLAUDE-REC --resume claude-record-2')
dead_case('RES-DEEPSEEK', 'session: ds-1\n', record={'agent': 'deepseek', 'session': 'ds-1'})
dead_case('RES-QWEN', 'plain\n', record={'agent': 'qwen'})
r = run('DONE', 'RES-CLAUDE', timeout=5)
assert r.returncode == 1 and r.stdout == 'DONE exit 0\n' + dead(
    'RES-CLAUDE', 'resume: agent-claude RES-CLAUDE --resume claude-sess-1'), (r.returncode, r.stdout, r.stderr)

chains = runs / 'chains'; chains.mkdir()
(chains / 'CHAIN.json').write_text(json.dumps(dict(id='CHAIN', state='READY', root=str(root), logs_root=str(root))))
r = run('CHAIN', timeout=5)
assert r.returncode == 0 and r.stdout == 'CHAIN READY\n', (r.returncode, r.stdout, r.stderr)

pid_start = chain_registry.process_start(os.getpid())
assert pid_start, 'cannot determine test process start time'

def chain_record(ident, state, **fields):
    record = dict(id=ident, state=state, root=str(root), logs_root=str(root), pid=os.getpid(), pid_start=pid_start)
    record.update(fields)
    chain_registry.write(record)
    pipeline_path = chains / (ident + chain_registry.chain_state.PIPELINE_SUFFIX)
    if pipeline_path.exists():
        pipeline_record = json.loads(pipeline_path.read_text())
        pipeline_record[chain_registry.chain_state.STATE_FIELD] = state
        pipeline_path.write_text(json.dumps(pipeline_record))

def update_chain(ident, **fields):
    path = chains / (ident + '.json')
    record = json.loads(path.read_text())
    record.update(fields)
    chain_registry.write(record)

def later(delay, fn):
    threading.Thread(target=lambda: (time.sleep(delay), fn()), daemon=True).start()

# A registry entry written just after agent-wait starts is waited for, not reported unknown.
threading.Timer(0.2, lambda: write('RACE-RUN', status='exit 0')).start()
r = run('RACE-RUN', timeout=10)
assert r.returncode == 0 and r.stdout == 'RACE-RUN exit 0\n', (r.returncode, r.stdout, r.stderr)
threading.Timer(0.2, lambda: chain_record('RACE-CHAIN', 'READY')).start()
r = run('RACE-CHAIN', timeout=10)
assert r.returncode == 0 and r.stdout == 'RACE-CHAIN READY\n', (r.returncode, r.stdout, r.stderr)

# A terminal chain must not end the wait while another chain is still running.
chain_record('MIXA', 'NEEDS-PM: failed')
chain_record('MIXB', 'running')
later(0.4, lambda: chain_record('MIXB', 'READY'))
r = run('MIXA', 'MIXB', timeout=10)
assert r.returncode == 0 and r.stdout == 'MIXA NEEDS-PM: failed\nMIXB READY\n', (r.returncode, r.stdout, r.stderr)

# A held question wakes agent-chain --wait early; agent-wait keeps waiting for terminal state.
chain_record('QUESTION', 'running')
(chains / 'QUESTION.pipeline.json').write_text(json.dumps(dict(id='QUESTION', state='running', stages=[dict(name='code', status='held', question='Which option?')])))
later(0.4, lambda: chain_record('QUESTION', 'READY'))
r = run('QUESTION', timeout=10)
assert r.returncode == 0 and r.stdout == 'QUESTION READY\n', (r.returncode, r.stdout, r.stderr)

# A review-over-target warning wakes agent-chain --wait early; keep waiting.
chain_record('REVIEW', 'running', phase='review', reviewer='deepseek', review_started='2026-01-01T00:00:00+00:00', review_target=3, review_cap=8)
def review_transitions():
    update_chain('REVIEW', review_over_target=True)
    time.sleep(0.4)
    chain_record('REVIEW', 'READY', phase='done')
later(0.3, review_transitions)
r = run('REVIEW', timeout=10)
assert r.returncode == 0 and r.stdout == 'REVIEW READY\n', (r.returncode, r.stdout, r.stderr)

# Without --minutes, an agent-chain --wait timeout is retried rather than becoming a four-hour limit.
fakebin = root / 'fakebin'; fakebin.mkdir()
shutil.copy2(wait, fakebin / 'agent-wait')
os.chmod(fakebin / 'agent-wait', 0o755)
count_path = root / 'fake-count'
chain_path = chains / 'TIMEOUT.json'
chain_record('TIMEOUT', 'running')
(fakebin / 'agent-chain').write_text(
    '#!/usr/bin/env python3\n'
    'import json, sys\n'
    'count_path = %r\n'
    'chain_path = %r\n'
    'try:\n'
    '    n = int(open(count_path).read())\n'
    'except Exception:\n'
    '    n = 0\n'
    'n += 1\n'
    'open(count_path, "w").write(str(n))\n'
    'print("delegated chain report path")\n'
    'if n == 1:\n'
    '    sys.exit(3)\n'
    'record = json.load(open(chain_path))\n'
    'record["state"] = "READY"\n'
    'json.dump(record, open(chain_path, "w"))\n'
    'sys.exit(0)\n' % (str(count_path), str(chain_path))
)
os.chmod(fakebin / 'agent-chain', 0o755)
r = subprocess.run([str(fakebin / 'agent-wait'), 'TIMEOUT'], env=env, capture_output=True, text=True, timeout=5)
assert r.returncode == 0 and r.stdout == 'TIMEOUT READY\n', (r.returncode, r.stdout, r.stderr)
assert int(count_path.read_text()) == 2, count_path.read_text()
PY
