'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const office = require('../extension/office.js');
const runstate = require('../extension/runstate.js');

const now = Date.now();
const at = (ms) => new Date(now - ms).toISOString();

test('office desks resolve roles and recent states', () => {
  const desks = office.buildOffice({ now, runs: [
    { id: 'ASK', role: 'coding', cwd: '/one/repo-a', started: at(1000), status: 'running', pendingAsk: 'question' },
    { id: 'K-R2', cwd: '/two/repo-b', started: at(5 * 60000), ended: at(5 * 60000), status: 'killed: cap' },
    { id: 'OLD', role: 'research', cwd: '/three/repo-c', started: at(11 * 60000), ended: at(11 * 60000), status: 'done' }
  ], pmStates: [{ cwd: '/one/repo-a', state: 'working', updated: now - 31 * 60000 }], userTurn: [{ cwd: '/one/repo-a', title: 'Decision', time: now }], prs: [] });
  assert.deepStrictEqual(desks.map((x) => x.id), ['pm', 'coding', 'review', 'qc', 'research', 'user']);
  assert.strictEqual(desks[1].state, 'asking'); assert.strictEqual(desks[1].items[0].repo, 'repo-a');
  assert.strictEqual(desks[2].state, 'failed'); assert.strictEqual(desks[2].items[0].repo, 'repo-b');
  assert.strictEqual(desks[3].state, 'idle'); assert.strictEqual(desks[3].items.length, 0);
  assert.strictEqual(desks[0].state, 'idle'); assert.strictEqual(desks[5].state, 'waiting-user');
  assert.match(desks[0].items[0].title, /repo-a · idle · 31m ago/);
});

test('invalid explicit role falls back to coding desk', () => {
  const desks = office.buildOffice({ now, runs: [{ id: 'AK-x', role: 'boss', cwd: '/repo', started: at(1000), status: 'running' }] });
  assert.deepStrictEqual(desks.find((x) => x.id === 'coding').items.map((x) => x.id), ['AK-x']);
});

test('user desk keeps three turns then PRs, capped at five', () => {
  const turns = Array.from({ length: 5 }, (_, i) => ({ title: 'turn-' + i, cwd: '/repo', time: now }));
  const prs = Array.from({ length: 4 }, (_, i) => ({ number: i + 1, title: 'pr-' + i, cwd: '/repo', url: 'https://example.test/' + i }));
  const user = office.buildOffice({ now, userTurn: turns, prs }).find((x) => x.id === 'user');
  assert.deepStrictEqual(user.items.map((x) => x.title), ['turn-0', 'turn-1', 'turn-2', 'pr-0', 'pr-1']);
});

test('roleOf follows explicit role and legacy identifiers', () => {
  assert.strictEqual(runstate.roleOf({ role: 'qc', id: 'x' }), 'qc');
  for (const id of ['AK-x-DS', 'AK-x-R2', 'WF1-R', 'X-review', 'AK-ws-rv1']) assert.strictEqual(runstate.roleOf({ id }), 'review');
  for (const id of ['X-qc', 'X-test']) assert.strictEqual(runstate.roleOf({ id }), 'qc');
  assert.strictEqual(runstate.roleOf({ role: 'review', id: 'x' }), 'review');
  assert.strictEqual(runstate.roleOf({ id: 'claude-1', agent: 'claude' }), 'research');
  assert.strictEqual(runstate.roleOf({ id: 'AK-x' }), 'coding');
  assert.strictEqual(runstate.roleOf({ role: 'boss', id: 'AK-x' }), 'coding');
});

test('rv2b suffixes infer review unless an explicit role wins', () => {
  assert.strictEqual(runstate.roleOf({ id: 'AK-multi-rv2b' }), 'review');
  assert.strictEqual(runstate.roleOf({ id: 'WF1-R2b' }), 'review');
  assert.strictEqual(runstate.roleOf({ id: 'X-rv2b', role: 'qc' }), 'qc');
});

test('pollRun reports registry completion, ignores same state, and marks a dead runner stale', () => {
  const { pollRun } = require('../extension/extension.js');
  const started = new Date().toISOString();
  const current = { id: 'POLL', agent: 'codex', cwd: process.cwd(), started, status: 'running' };
  const ended = new Date().toISOString();
  assert.strictEqual(pollRun(current, Object.assign({}, current, { status: 'exit 0', ended })).status, 'exit 0');
  assert.strictEqual(pollRun(current, current), null);
  assert.strictEqual(pollRun(current, Object.assign({}, current, { runner: 99999999 })).status, 'stale');
  assert.strictEqual(pollRun(Object.assign({}, current, { status: 'stale' }),
    Object.assign({}, current, { status: 'exit 0', ended })).status, 'exit 0');
});

test('user-turn reader is safe and prRepos deduplicates, filters, caps', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'office-')); const prior = process.env.AGENT_RUNS_DIR; process.env.AGENT_RUNS_DIR = dir;
  try { fs.writeFileSync(path.join(dir, 'user-turn.json'), '{bad'); assert.deepStrictEqual(office.readUserTurn(), []); } finally { if (prior === undefined) delete process.env.AGENT_RUNS_DIR; else process.env.AGENT_RUNS_DIR = prior; }
  const roots = []; for (let i = 0; i < 10; i++) roots.push(fs.mkdtempSync(path.join(os.tmpdir(), 'repo-')));
  const result = office.prRepos(roots.slice(0, 2), roots.slice(2).map((cwd) => ({ cwd, started: now })), [{ cwd: roots[0], updated: now }], [{ cwd: '/missing', time: now }], { now });
  assert.strictEqual(result.length, 8); assert.strictEqual(new Set(result).size, 8); assert.ok(!result.includes('/missing'));
});

test('prRepos ignores stale sources and resolves each raw cwd once', () => {
  const roots = [fs.mkdtempSync(path.join(os.tmpdir(), 'office-a-')), fs.mkdtempSync(path.join(os.tmpdir(), 'office-b-'))];
  const runs = Array.from({ length: 30 }, (_, i) => ({ cwd: roots[i % 2], started: i === 29 ? at(25 * 60 * 60 * 1000) : at(1000) }));
  let calls = 0;
  const result = office.prRepos([], runs, [{ cwd: '/stale-pm', updated: now - 25 * 60 * 60 * 1000 }], [{ cwd: '/stale-turn', time: now - 25 * 60 * 60 * 1000 }], { now, resolve(cwd) { calls++; return cwd; } });
  assert.deepStrictEqual(result, roots); assert.ok(calls <= 2);
});

test('buildOffice drops user-turn items older than 24 hours', () => {
  const user = office.buildOffice({ now, userTurn: [{ cwd: '/repo', title: 'old', time: now - 25 * 60 * 60 * 1000 }, { cwd: '/repo', title: 'new', time: now - 1000 }] }).find((x) => x.id === 'user');
  assert.deepStrictEqual(user.items.map((x) => x.title), ['new']);
});

test('buildOffice hides old PM states and keeps newest duplicate notice', () => {
  const user = office.buildOffice({ now, pmStates: [
    { cwd: '/old', state: 'working', updated: now - 3 * 60 * 60 * 1000 },
    { cwd: '/new', state: 'working', updated: now - 60 * 60 * 1000 }
  ], userTurn: [
    { cwd: '/repo', title: 'PR ready', url: 'https://example.test/1', time: now - 1000 },
    { cwd: '/repo', title: 'PR ready', url: 'https://example.test/1', time: now }
  ] });
  assert.deepStrictEqual(office.buildOffice({ now, pmStates: [
    { cwd: '/old', state: 'working', updated: now - 3 * 60 * 60 * 1000 },
    { cwd: '/new', state: 'working', updated: now - 60 * 60 * 1000 }
  ] })[0].items.map((x) => x.cwd), ['/new']);
  assert.strictEqual(user.find((x) => x.id === 'user').items.length, 1);
  assert.strictEqual(user.find((x) => x.id === 'user').items[0].time, now);
});

test('office run line includes elapsed minutes and pending question', () => {
  const { officeHtml } = require('../extension/extension.js');
  const script = officeHtml('n', 'csp').match(/<script[^>]*>([\s\S]*)<\/script>/)[1];
  assert.match(script, /elapsedMs/); assert.match(script, /pendingAsk\|\|x\.lastStep\|\|x\.status/);
  assert.match(script, /postMessage\(\{type:'ready'\}\)/);
});
