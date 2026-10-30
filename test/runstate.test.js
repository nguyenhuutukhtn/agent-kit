'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');

const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), 'runstate-'));
const make = (root, id, status, extra) => {
  const dir = path.join(root, 'build', 'logs'); fs.mkdirSync(dir, { recursive: true });
  const run = Object.assign({ id, agent: 'codex', cwd: root, started: '2026-10-29T00:00:00+0000', status, log: path.join(dir, id + '.log') }, extra || {});
  fs.writeFileSync(path.join(root, id + '.run.json'), JSON.stringify(run));
  return { dir, run };
};

test('readRuns covers running, exit, killed and lastStep', () => {
  const root = tmp(); process.env.AGENT_RUNS_DIR = root;
  const a = make(root, 'A1', 'running');
  fs.writeFileSync(path.join(a.dir, 'A1.log'), JSON.stringify({ type: 'item.completed', item: { type: 'agent_message', text: 'a final step' } }) + '\n');
  const b = make(root, 'B1', 'exit 0', { ended: '2026-10-29T00:00:02+0000' }); fs.writeFileSync(path.join(b.dir, 'B1.log'), '');
  const c = make(root, 'C1', 'killed: cap'); fs.writeFileSync(path.join(c.dir, 'C1.log'), '');
  const rs = require('../extension/runstate.js');
  const out = rs.readRuns();
  assert.deepStrictEqual(out.map((x) => x.status).sort(), ['exit 0', 'killed: cap', 'running']);
  assert.strictEqual(out.find((x) => x.id === 'A1').lastStep, '💬 a final step');
  assert.strictEqual(out.find((x) => x.id === 'C1').killed, 'cap');
});

test('pending ask requires a newer ask and deepcode say is readable', () => {
  const root = tmp(); process.env.AGENT_RUNS_DIR = root;
  const a = make(root, 'Q1', 'running', { agent: 'deepcode' });
  fs.writeFileSync(path.join(a.dir, 'Q1.log'), '');
  fs.writeFileSync(path.join(a.dir, 'Q1.answer'), 'yes\n');
  fs.writeFileSync(path.join(a.dir, 'Q1.ask'), 'choose A\n');
  const old = new Date(Date.now() - 2000); const fresh = new Date(Date.now()); fs.utimesSync(path.join(a.dir, 'Q1.answer'), old, old); fs.utimesSync(path.join(a.dir, 'Q1.ask'), fresh, fresh);
  const rs = require('../extension/runstate.js');
  assert.strictEqual(rs.readRuns()[0].pendingAsk, 'choose A');
  fs.writeFileSync(path.join(a.dir, 'Q1.answer'), 'done\n');
  assert.strictEqual(rs.readRuns()[0].pendingAsk, null);
  assert.strictEqual(rs.sameRun({ id: 'Q1', started: 'x' }, { id: 'Q1', started: 'x' }), true);
  assert.strictEqual(rs.sameRun({ id: 'Q1', started: 'x' }, { id: 'Q1', started: 'y' }), false);
});

test('large logs are tailed at most 64 KiB', () => {
  const root = tmp(); process.env.AGENT_RUNS_DIR = root;
  const a = make(root, 'BIG', 'running');
  fs.writeFileSync(path.join(a.dir, 'BIG.log'), Buffer.alloc(5 * 1024 * 1024, 'x'));
  const rs = require('../extension/runstate.js');
  const original = fs.readSync; let largest = 0;
  fs.readSync = function (fd, buffer, offset, length, position) { largest = Math.max(largest, length); return original.call(fs, fd, buffer, offset, length, position); };
  try { rs.state(a.run); } finally { fs.readSync = original; }
  assert.ok(largest <= 64 * 1024, 'read ' + largest + ' bytes');
});

test('deepcode discovery and session tail stay within 128 KiB total', () => {
  const root = tmp(); const home = tmp(); const priorHome = process.env.HOME;
  process.env.HOME = home; process.env.AGENT_RUNS_DIR = root;
  const a = make(root, 'DC', 'running', { agent: 'deepcode' });
  fs.writeFileSync(path.join(a.dir, 'DC.log'), '');
  const sessions = path.join(home, '.deepcode', 'projects', root.replace(/\//g, '-'));
  fs.mkdirSync(sessions, { recursive: true });
  const first = JSON.stringify({ role: 'assistant', createTime: new Date().toISOString(), content: 'start' });
  fs.writeFileSync(path.join(sessions, 'session.jsonl'), first + '\n' + 'x'.repeat(5 * 1024 * 1024));
  const rs = require('../extension/runstate.js');
  const original = fs.readSync; let total = 0;
  fs.readSync = function (fd, buffer, offset, length, position) { total += length; return original.call(fs, fd, buffer, offset, length, position); };
  try { rs.state(a.run); } finally { fs.readSync = original; if (priorHome === undefined) delete process.env.HOME; else process.env.HOME = priorHome; }
  assert.ok(total <= 128 * 1024, 'read ' + total + ' bytes');
});

test('diff emits ask and end only on the transition', () => {
  const rs = require('../extension/runstate.js');
  const prev = { id: 'X', started: 's', status: 'running', pendingAsk: null };
  const next = { id: 'X', started: 's', status: 'exit 3', pendingAsk: 'why?', killed: null };
  assert.deepStrictEqual(rs.diff(prev, next).map((x) => x.type), ['ask', 'end']);
  assert.deepStrictEqual(rs.diff(next, next), []);
});

test('dead runner is stale while live runner with dead pid and no runner stay running', () => {
  const rs = require('../extension/runstate.js');
  const base = { id: 'PID', agent: 'codex', cwd: process.cwd(), started: new Date().toISOString(), status: 'running' };
  assert.strictEqual(rs.state(Object.assign({}, base, { runner: 99999999 })).status, 'stale');
  assert.strictEqual(rs.state(Object.assign({}, base, { runner: process.pid, pid: 99999999 })).status, 'running');
  assert.strictEqual(rs.state(Object.assign({}, base, { pid: 99999999 })).status, 'running');
});
