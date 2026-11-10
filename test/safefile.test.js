'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync } = require('child_process');

const ROOT = path.join(__dirname, '..');
const SAFEFILE = path.join(ROOT, 'lib', 'safefile.py');
const HAS_SELECT_POLL = spawnSync('python3', ['-c', 'import select; select.poll']).status === 0;
const waitFor = async (fn, limit = 2000) => {
  const end = Date.now() + limit;
  while (Date.now() < end) {
    if (fn()) return true;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  return fn();
};
const fixture = () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'safefile-tail-'));
  fs.mkdirSync(path.join(root, 'build', 'logs'), { recursive: true });
  return root;
};

function startTail(root, id) {
  return spawn('python3', [SAFEFILE, '--root', root, 'tail', `${id}.log`], {
    stdio: ['ignore', 'pipe', 'pipe'],
  });
}

test('tail follows active log and exits after terminal output marker', async (t) => {
  const root = fixture();
  const log = path.join(root, 'build', 'logs', 'TAIL-ACTIVE.log');
  const output = path.join(root, 'build', 'logs', 'TAIL-ACTIVE.out');
  const child = startTail(root, 'TAIL-ACTIVE');
  let stdout = '';
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => { stdout += chunk; });
  t.after(() => { if (!child.killed) child.kill('SIGKILL'); });

  fs.writeFileSync(log, 'first line\n');
  assert.ok(await waitFor(() => stdout.includes('first line\n')));
  fs.appendFileSync(log, 'second line\n');
  assert.ok(await waitFor(() => stdout.includes('second line\n')));
  fs.writeFileSync(output, 'final response\n');
  assert.ok(await waitFor(() => child.exitCode !== null));
  assert.equal(child.exitCode, 0);
});

test('tail exits when its output pipe closes', async (t) => {
  const root = fixture();
  const log = path.join(root, 'build', 'logs', 'TAIL-PIPE.log');
  const child = startTail(root, 'TAIL-PIPE');
  fs.writeFileSync(log, 'line\n');
  t.after(() => { if (!child.killed) child.kill('SIGKILL'); });
  child.stdout.destroy();
  fs.appendFileSync(log, 'another line\n');
  assert.ok(await waitFor(() => child.exitCode !== null));
  assert.equal(child.exitCode, 0);
});

test('tail exits when its launcher is gone', async (t) => {
  const root = fixture();
  const sub = spawn('bash', ['-c', 'python3 "$0" --root "$1" --launcher $$ tail ORPHAN.log >/dev/null 2>&1 & echo $!', SAFEFILE, root], {
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let out = '';
  let pid = 0;
  sub.stdout.setEncoding('utf8');
  sub.stdout.on('data', (c) => { out += c; });
  t.after(() => { if (!sub.killed) sub.kill('SIGKILL'); });
  t.after(() => { if (pid) { try { process.kill(pid, 'SIGKILL'); } catch {} } });
  assert.ok(await waitFor(() => out.trim().length > 0, 3000));
  pid = parseInt(out.trim().split('\n')[0], 10);
  const dead = await waitFor(() => {
    try {
      process.kill(pid, 0);
      return false;
    } catch (err) {
      return err.code === 'ESRCH';
    }
  }, 3000);
  assert.ok(dead);
});

test('tail default launcher exits when parent dies', async (t) => {
  const root = fixture();
  const sub = spawn('bash', ['-c', 'python3 "$0" --root "$1" tail ORPHAN-DEF.log >/dev/null 2>&1 & echo $!; sleep 1', SAFEFILE, root], {
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let out = '';
  let pid = 0;
  sub.stdout.setEncoding('utf8');
  sub.stdout.on('data', (c) => { out += c; });
  t.after(() => { if (!sub.killed) sub.kill('SIGKILL'); });
  t.after(() => { if (pid) { try { process.kill(pid, 'SIGKILL'); } catch {} } });
  assert.ok(await waitFor(() => out.trim().length > 0, 3000));
  pid = parseInt(out.trim().split('\n')[0], 10);
  const dead = await waitFor(() => {
    try {
      process.kill(pid, 0);
      return false;
    } catch (err) {
      return err.code === 'ESRCH';
    }
  }, 3000);
  assert.ok(dead);
});

test('tail exits when an idle reader closes', async (t) => {
  if (!HAS_SELECT_POLL) {
    t.skip('select.poll unavailable');
    return;
  }
  const root = fixture();
  const log = path.join(root, 'build', 'logs', 'TAIL-IDLE.log');
  fs.writeFileSync(log, 'one\n');
  const child = startTail(root, 'TAIL-IDLE');
  let stdout = '';
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => { stdout += chunk; });
  t.after(() => { if (!child.killed) child.kill('SIGKILL'); });

  assert.ok(await waitFor(() => stdout.includes('one\n'), 3000));
  child.stdout.destroy();
  assert.ok(await waitFor(() => child.exitCode !== null, 3000));
  assert.equal(child.exitCode, 0);
});

test('tail drains the last lines before a terminal exit', async (t) => {
  const root = fixture();
  const log = path.join(root, 'build', 'logs', 'TAIL-DRAIN.log');
  const output = path.join(root, 'build', 'logs', 'TAIL-DRAIN.out');
  fs.writeFileSync(log, 'a\n');
  const child = startTail(root, 'TAIL-DRAIN');
  const closed = new Promise((r) => child.once('close', r));
  let stdout = '';
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => { stdout += chunk; });
  t.after(() => { if (!child.killed) child.kill('SIGKILL'); });

  assert.ok(await waitFor(() => stdout.includes('a\n'), 3000));
  fs.appendFileSync(log, 'b\nc');
  fs.writeFileSync(output, 'final\n');
  assert.ok(await Promise.race([closed.then(() => true), new Promise((r) => setTimeout(() => r(false), 3000))]));
  assert.equal(child.exitCode, 0);
  assert.ok(stdout.endsWith('b\nc\n'));
});

test('tail on a finished run prints the log and exits', async (t) => {
  const root = fixture();
  const log = path.join(root, 'build', 'logs', 'TAIL-FINISHED.log');
  const output = path.join(root, 'build', 'logs', 'TAIL-FINISHED.out');
  fs.writeFileSync(log, 'x\ny\n');
  fs.writeFileSync(output, 'done\n');
  const child = startTail(root, 'TAIL-FINISHED');
  const closed = new Promise((r) => child.once('close', r));
  let stdout = '';
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => { stdout += chunk; });
  t.after(() => { if (!child.killed) child.kill('SIGKILL'); });

  assert.ok(await Promise.race([closed.then(() => true), new Promise((r) => setTimeout(() => r(false), 3000))]));
  assert.equal(child.exitCode, 0);
  assert.equal(stdout, 'x\ny\n');
});
