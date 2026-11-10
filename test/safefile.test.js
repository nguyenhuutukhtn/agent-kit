'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');

const ROOT = path.join(__dirname, '..');
const SAFEFILE = path.join(ROOT, 'lib', 'safefile.py');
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
