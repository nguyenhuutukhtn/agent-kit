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
  const worker = path.join(dir, 'agent-run');
  const detachedWorker = path.join(dir, 'background-worker');
  const registryWorker = path.join(dir, 'registry-worker');
  for (const name of [worker, detachedWorker, registryWorker]) {
    fs.writeFileSync(name, '#!/usr/bin/env bash\necho "$$" >"$1/$3.pid"\nsleep "$2" & echo "$!" >"$1/$3-desc.pid"\nwait\n');
    fs.chmodSync(name, 0o755);
  }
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
elif [[ "$mode" == worker ]]; then
  bash -c 'source "$1" 2>/dev/null; setsid "${detachedWorker}" "$4" "$3" detached & echo "$!" >"$4/detached.pid"; "${worker}" "$4" 303 same & echo "$!" >"$4/same.pid"; "${registryWorker}" "$4" 304 registry & echo "$!" >"$4/registry.pid"; printf "{\\\"pid\\\":%s,\\\"runner\\\":%s,\\\"status\\\":\\\"running\\\"}\\n" "$(cat "$4/registry.pid")" "$(cat "$4/registry.pid")" >"$4/worker.run.json"; wait' bash "$marker" "${detachedWorker}" 302 "$runs" "${worker}" "${registryWorker}" &
  root_pid="$!"
  echo "$root_pid" >"$runs/root.pid"
  sleep 301 &
  echo "$!" >"$runs/sibling.pid"
  for _ in $(seq 100); do [[ -s "$runs/registry-desc.pid" && -s "$runs/detached-desc.pid" && -s "$runs/same-desc.pid" ]] && break; sleep 0.02; done
  AGENT_RUNS_DIR="$runs" AGENT_KIT_SESSION_REAP=1 bash "$hook" <<<"$payload"
  echo done >"$runs/hook.done"
  wait "$root_pid" 2>/dev/null || true
elif [[ "$mode" == late ]]; then
  while [[ ! -e "$runs/start-late" ]]; do sleep 0.01; done
  bash -c 'source "$1" 2>/dev/null; sleep 300 & wait' bash "$marker" &
  echo "$!" >"$runs/root.pid"
  while :; do sleep 1; done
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
    const missing = spawnSync('python3', [PROCS, 'reap', '--pid', '999999999'], { encoding: 'utf8' });
    assert.strictEqual(missing.status, 0); assert.strictEqual(missing.stdout, '');
    const runs = path.join(dir, 'hook-runs'); fs.mkdirSync(runs);
    const hookPayload = JSON.stringify({ hook_event_name: 'SessionEnd', session_id: 'nclaude12' });
    spawnSync('bash', ['-c', '(setsid bash "$1" <<<"$2") & exit 0', 'bash', HOOK, hookPayload], { env: Object.assign({}, process.env, { AGENT_RUNS_DIR: runs, AGENT_KIT_SESSION_REAP: '1' }), stdio: 'ignore' });
    assert.ok(await waitFor(() => fs.existsSync(path.join(runs, 'session-end.log')), 3000));
    const lines = fs.readFileSync(path.join(runs, 'session-end.log'), 'utf8').trim().split('\n');
    assert.strictEqual(lines.length, 1); assert.match(lines[0], / nclaude1 NOCLAUDE$/);
  } finally { try { process.kill(-sleeper.pid, 'SIGKILL'); } catch (e) {} }
});

test('reap is off with AGENT_KIT_SESSION_REAP=0', async (t) => {
  const f = startFixture('normal', '0'); t.after(() => stop(f.child));
  const rootFile = path.join(f.runs, 'root.pid');
  assert.ok(await waitFor(() => fs.existsSync(rootFile)));
  const root = Number(fs.readFileSync(rootFile));
  assert.ok(await waitFor(() => fs.existsSync(path.join(f.runs, 'hook.done'))));
  const desc = Number(fs.readFileSync(path.join(f.runs, 'desc.pid')));
  assert.ok(alive(root) && alive(desc));
  assert.ok(!fs.existsSync(path.join(f.runs, 'session-end.log')));
});

test('reap logs killed shells', async (t) => {
  const f = startFixture(); t.after(() => stop(f.child));
  const rootFile = path.join(f.runs, 'root.pid');
  assert.ok(await waitFor(() => fs.existsSync(rootFile)));
  const root = Number(fs.readFileSync(rootFile));
  assert.ok(await waitFor(() => fs.existsSync(path.join(f.runs, 'session-end.log'))));
  const log = fs.readFileSync(path.join(f.runs, 'session-end.log'), 'utf8');
  assert.match(log, new RegExp(`^\\S+ \\S+ ${root} bash `, 'm'));
  assert.doesNotMatch(log, / FAILED | NOSTART /);
});

test('reap spares a worker launched from a background shell', async (t) => {
  const f = startFixture('worker');
  t.after(() => {
    stop(f.child);
    for (const name of ['detached', 'same', 'registry']) {
      try { process.kill(-Number(fs.readFileSync(path.join(f.runs, name + '.pid'))), 'SIGKILL'); } catch (e) {}
    }
  });
  assert.ok(await waitFor(() => fs.existsSync(path.join(f.runs, 'hook.done'))));
  for (const name of ['detached', 'same', 'registry']) {
    assert.ok(alive(Number(fs.readFileSync(path.join(f.runs, name + '.pid')))), name + ' worker survives');
    assert.ok(alive(Number(fs.readFileSync(path.join(f.runs, name + '-desc.pid')))), name + ' descendant survives');
  }
  assert.ok(!alive(Number(fs.readFileSync(path.join(f.runs, 'root.pid')))));
});

test('reap skips shells started after the hook', async (t) => {
  const f = startFixture('late'); t.after(() => stop(f.child));
  const root = path.join(f.runs, 'root.pid'); const boundary = Date.now() / 1000 - 2;
  fs.writeFileSync(path.join(f.runs, 'start-late'), ''); assert.ok(await waitFor(() => fs.existsSync(root)));
  const result = spawnSync('python3', [PROCS, 'reap', '--pid', String(f.child.pid), '--not-before', String(boundary)], { encoding: 'utf8' });
  assert.strictEqual(result.status, 0); assert.strictEqual(result.stdout, ''); assert.ok(alive(Number(fs.readFileSync(root))));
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

test('count reports unreadable process table', () => {
  const python = spawnSync('sh', ['-c', 'command -v python3'], { encoding: 'utf8' }).stdout.trim();
  const result = spawnSync(python, [PROCS, 'count', '--cwd', process.cwd()], { env: Object.assign({}, process.env, { PATH: '/no-such-path' }), encoding: 'utf8' });
  assert.strictEqual(result.status, 3); assert.strictEqual(result.stdout, '');
});

test('reap logs NOPROC without ps', () => {
  const dir = tmp(); const runs = path.join(dir, 'runs'); fs.mkdirSync(runs);
  const bin = path.join(dir, 'bin'); fs.mkdirSync(bin);
  const python = spawnSync('sh', ['-c', 'command -v python3'], { encoding: 'utf8' }).stdout.trim();
  fs.symlinkSync(python, path.join(bin, 'python3'));
  fs.writeFileSync(path.join(bin, 'ps'), '#!/bin/sh\nexit 1\n'); fs.chmodSync(path.join(bin, 'ps'), 0o755);
  const payload = JSON.stringify({ hook_event_name: 'SessionEnd', session_id: 'noproc12' });
  const result = spawnSync('/bin/bash', ['-c', '/bin/bash "$1" <<<"$2"', 'bash', HOOK, payload], {
    env: Object.assign({}, process.env, { PATH: bin + ':/usr/bin', AGENT_RUNS_DIR: runs, AGENT_KIT_SESSION_REAP: '1' }), encoding: 'utf8'
  });
  assert.strictEqual(result.status, 0);
  assert.match(fs.readFileSync(path.join(runs, 'session-end.log'), 'utf8'), / noproc12 NOPROC\n?$/);
});

test('count skips an unreadable claude cwd', () => {
  const code = `import sys; sys.path.insert(0, ${JSON.stringify(path.join(ROOT, 'lib'))}); import claude_procs as c; c._processes=lambda: {1:{'pid':1,'ppid':0,'elapsed':'1','command':'claude'},2:{'pid':2,'ppid':0,'elapsed':'1','command':'claude'}}; c._cwd=lambda p: '/tmp/repo' if p == 1 else None; raise SystemExit(c.count('/tmp/repo'))`;
  const result = spawnSync('python3', ['-B', '-c', code], { encoding: 'utf8' });
  assert.strictEqual(result.status, 0); assert.match(result.stdout, /^1 1 \/tmp\/repo$/m);
});

test('reap does not report a reaped root as FAILED', async (t) => {
  const f = startFixture(); t.after(() => stop(f.child));
  assert.ok(await waitFor(() => fs.existsSync(path.join(f.runs, 'session-end.log'))));
  assert.doesNotMatch(fs.readFileSync(path.join(f.runs, 'session-end.log'), 'utf8'), / FAILED /);
});

test('state file has no claude_pid', () => {
  const dir = tmp();
  const payload = JSON.stringify({ hook_event_name: 'UserPromptSubmit', session_id: 'state1234', cwd: '/repo/one' });
  const result = spawnSync('bash', ['-c', 'printf "%s\\n" "$1" | bash "$2"', 'bash', payload, HOOK], {
    env: Object.assign({}, process.env, { AGENT_RUNS_DIR: dir, AGENT_KIT_SESSION_REAP: '0' }),
    encoding: 'utf8',
  });
  assert.strictEqual(result.status, 0);
  const state = JSON.parse(fs.readFileSync(path.join(dir, 'pm-state123.state.json')));
  assert.ok(!Object.prototype.hasOwnProperty.call(state, 'claude_pid'));
});
