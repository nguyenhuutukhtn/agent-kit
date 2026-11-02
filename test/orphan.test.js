'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync } = require('child_process');

const ROOT = path.join(__dirname, '..');
const HOOK = path.join(ROOT, 'hooks', 'claude-pm.sh');
const PROCS = path.join(ROOT, 'lib', 'claude_procs.py');
const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), 'orphan-'));
const waitFor = async (fn, limit = 2000) => {
  const end = Date.now() + limit;
  while (Date.now() < end) {
    if (fn()) return true;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  return fn();
};
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return false; } };

function makeFixture(dir) {
  const marker = path.join(dir, '.claude', 'shell-snapshots', 'snapshot-bash-1.sh');
  fs.mkdirSync(path.dirname(marker), { recursive: true });
  fs.writeFileSync(marker, ':');
  const script = path.join(dir, 'claude');
  fs.writeFileSync(script, `#!/usr/bin/env bash
set -u
mode="\${1:-normal}"
marker="$2"
hook="$3"
runs="$4"
payload="$5"
reap="\${6:-1}"
if [[ "$mode" == normal ]]; then
  bash -c 'source "$1" 2>/dev/null; sleep 300 & echo "$!" >"$2/desc.pid"; wait' bash "$marker" "$runs" &
  root_pid="$!"
  echo "$root_pid" >"$runs/root.pid"
  sleep 301 &
  echo "$!" >"$runs/sibling.pid"
  for _ in $(seq 100); do [[ -s "$runs/desc.pid" ]] && break; sleep 0.02; done
  AGENT_RUNS_DIR="$runs" AGENT_KIT_SESSION_REAP="$reap" bash "$hook" <<<"$payload"
  echo done >"$runs/hook.done"
  wait "$root_pid" 2>/dev/null || true
elif [[ "$mode" == ancestor ]]; then
  bash -c 'source "$1" 2>/dev/null; sleep 300 & wait' bash "$marker" &
  echo "$!" >"$runs/other.pid"
  AGENT_RUNS_DIR="$runs" AGENT_KIT_SESSION_REAP="$reap" bash -c 'echo "$$" >"$4/ancestor.pid"; source "$1" 2>/dev/null; bash "$2" <<<"$3"; echo done >"$4/hook.done"; sleep 300' bash "$marker" "$hook" "$payload" "$runs"
else
  while :; do sleep 1; done
fi
while :; do sleep 1; done
`);
  fs.chmodSync(script, 0o755);
  return { marker, script };
}

function startFixture(mode = 'normal', reap = '1') {
  const dir = tmp(); const runs = path.join(dir, 'runs'); fs.mkdirSync(runs);
  const { marker, script } = makeFixture(dir);
  const payload = JSON.stringify({ hook_event_name: 'SessionEnd', session_id: 'abcdef123456' });
  const child = spawn('bash', [script, mode, marker, HOOK, runs, payload, reap], { cwd: dir, detached: true, argv0: 'claude', stdio: ['ignore', 'ignore', 'ignore'] });
  return { dir, runs, marker, child };
}

function stop(child) {
  try { process.kill(-child.pid, 'SIGKILL'); } catch (e) {}
}

test('reap kills snapshot shells and their descendants', async (t) => {
  const f = startFixture(); t.after(() => stop(f.child));
  const rootFile = path.join(f.runs, 'root.pid');
  assert.ok(await waitFor(() => fs.existsSync(rootFile)));
  const root = Number(fs.readFileSync(rootFile));
  assert.ok(await waitFor(() => fs.existsSync(path.join(f.runs, 'hook.done'))));
  const desc = Number(fs.readFileSync(path.join(f.runs, 'desc.pid')));
  assert.ok(await waitFor(() => !alive(root) && !alive(desc)), 'snapshot shell and its sleep are gone');
});

test('reap keeps non-snapshot children and claude itself', async (t) => {
  const f = startFixture(); t.after(() => stop(f.child));
  assert.ok(await waitFor(() => fs.existsSync(path.join(f.runs, 'hook.done'))), 'hook ran');
  assert.ok(!alive(Number(fs.readFileSync(path.join(f.runs, 'root.pid')))), 'reap did run');
  assert.ok(alive(f.child.pid));
  assert.ok(alive(Number(fs.readFileSync(path.join(f.runs, 'sibling.pid')))));
});

test("reap skips the hook's own ancestor shell", async (t) => {
  const f = startFixture('ancestor'); t.after(() => stop(f.child));
  assert.ok(await waitFor(() => fs.existsSync(path.join(f.runs, 'hook.done'))), 'hook finished inside its ancestor shell');
  const ancestor = Number(fs.readFileSync(path.join(f.runs, 'ancestor.pid')));
  const other = Number(fs.readFileSync(path.join(f.runs, 'other.pid')));
  assert.ok(alive(ancestor));
  assert.ok(await waitFor(() => !alive(other)), 'the other snapshot shell is reaped');
  const log = fs.readFileSync(path.join(f.runs, 'session-end.log'), 'utf8');
  assert.match(log, new RegExp(' ' + other + ' ')); assert.doesNotMatch(log, new RegExp(' ' + ancestor + ' '));
  assert.ok(alive(f.child.pid));
});

test('reap without a claude ancestor does nothing', async () => {
  const dir = tmp(); const marker = path.join(dir, '.claude', 'shell-snapshots', 'snapshot-bash-1.sh');
  fs.mkdirSync(path.dirname(marker), { recursive: true }); fs.writeFileSync(marker, ':');
  const sleeper = spawn('bash', ['-c', `source "$1"; sleep 300`, 'bash', marker], { detached: true, stdio: 'ignore' });
  try {
    // Reap from an orphaned subshell: starting from this node process would walk up to the real Claude
    // session that runs the suite and kill its background shells.
    const status = path.join(dir, 'reap.status');
    spawnSync('bash', ['-c', '( sleep 0.2; python3 "$1" reap --pid "$BASHPID"; echo "$?" >"$2" ) & exit 0', 'bash', PROCS, status], { stdio: 'ignore' });
    assert.ok(await waitFor(() => fs.existsSync(status) && fs.readFileSync(status, 'utf8').trim() !== '', 3000));
    assert.strictEqual(fs.readFileSync(status, 'utf8').trim(), '0'); assert.ok(alive(sleeper.pid));
  } finally { try { process.kill(-sleeper.pid, 'SIGKILL'); } catch (e) {} }
});

test('reap is off with AGENT_KIT_SESSION_REAP=0', async (t) => {
  const f = startFixture('normal', '0'); t.after(() => stop(f.child));
  const rootFile = path.join(f.runs, 'root.pid');
  assert.ok(await waitFor(() => fs.existsSync(rootFile)));
  const root = Number(fs.readFileSync(rootFile));
  assert.ok(alive(root));
});

test('reap logs killed shells', async (t) => {
  const f = startFixture(); t.after(() => stop(f.child));
  const rootFile = path.join(f.runs, 'root.pid');
  assert.ok(await waitFor(() => fs.existsSync(rootFile)));
  const root = Number(fs.readFileSync(rootFile));
  assert.ok(await waitFor(() => fs.existsSync(path.join(f.runs, 'session-end.log'))));
  assert.match(fs.readFileSync(path.join(f.runs, 'session-end.log'), 'utf8'), new RegExp(`abcdef12.*${root}`));
});

test('count lists claude processes by cwd', async (t) => {
  const dir = tmp(); const other = tmp();
  const make = (cwd) => spawn('bash', [path.join(cwd, 'claude')], { cwd, detached: true, argv0: 'claude', stdio: 'ignore' });
  const script = path.join(dir, 'claude'); fs.writeFileSync(script, '#!/usr/bin/env bash\nwhile :; do sleep 1; done\n'); fs.chmodSync(script, 0o755);
  const otherScript = path.join(other, 'claude'); fs.writeFileSync(otherScript, fs.readFileSync(script)); fs.chmodSync(otherScript, 0o755);
  const a = make(dir); const b = make(dir); const c = make(other); t.after(() => [a, b, c].forEach(stop));
  await waitFor(() => alive(a.pid) && alive(b.pid) && alive(c.pid));
  const result = spawnSync('python3', [PROCS, 'count', '--cwd', dir], { encoding: 'utf8' });
  const pids = result.stdout.trim().split('\n').filter(Boolean).map((line) => Number(line.split(' ')[0]));
  assert.deepStrictEqual(pids.sort((x, y) => x - y), [a.pid, b.pid].sort((x, y) => x - y));
});
