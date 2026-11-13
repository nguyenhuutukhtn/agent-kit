'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const Module = require('module');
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

test('Claude subagents with sessionId appear only in their owning PM room', () => {
  const scene = require('../extension/scene.js');
  const cwd = '/one/repo-a';
  const desks = office.buildOffice({ now, pmStates: [
    { cwd, session: 'pm-one', state: 'working', updated: now },
    { cwd, session: 'pm-two', state: 'working', updated: now }
  ], runs: [
    { id: 'claude-one', agent: 'claude', sessionId: 'pm-one', cwd, started: at(1000), status: 'running' },
    { id: 'claude-two', agent: 'claude', sessionId: 'pm-two', cwd, started: at(1000), status: 'running' },
    { id: 'claude-other', agent: 'claude', sessionId: 'missing', cwd, started: at(1000), status: 'running' }
  ] });
  const research = desks.find((desk) => desk.id === 'research').items;
  assert.deepStrictEqual(research.map((item) => item.id), ['claude-one', 'claude-two']);
  const rooms = scene.buildScene(desks, now).rooms;
  assert.deepStrictEqual(rooms.map((room) => [room.id, room.pm.length, room.clusters.research.people.length]), [['repo-a', 2, 2]]);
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

function officeHarness(rows) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'office-extension-'));
  const runs = path.join(root, 'runs'); const workspace = path.join(root, 'workspace');
  fs.mkdirSync(runs); fs.mkdirSync(workspace);
  process.env.HOME = root; process.env.AGENT_RUNS_DIR = runs;
  const commands = new Map(); const ghCalls = []; let panel;
  const disposables = [];
  const disposable = (fn) => ({ dispose: fn || (() => {}) });
  const vscode = {
    ViewColumn: { Beside: 2 }, StatusBarAlignment: { Left: 1 },
    Uri: { file(fsPath) { return { fsPath }; }, joinPath(base, name) { return { fsPath: path.join(base.fsPath, name) }; }, parse(value) { return { scheme: String(value).split(':', 1)[0] }; } },
    RelativePattern: class RelativePattern { constructor(base, glob) { this.base = base; this.glob = glob; } },
    workspace: {
      workspaceFolders: [{ uri: { fsPath: workspace } }],
      getConfiguration() { return { get() { return 'none'; } }; },
      createFileSystemWatcher() { return { onDidCreate() {}, onDidChange() {}, dispose() {} }; }
    },
    commands: { registerCommand(name, fn) { commands.set(name, fn); return disposable(() => commands.delete(name)); } },
    window: {
      createStatusBarItem() { return { show() {}, dispose() {} }; }, showInformationMessage() {}, showWarningMessage() { return Promise.resolve(); }, showErrorMessage() {}, showQuickPick() { return Promise.resolve(); },
      createWebviewPanel() {
        const messages = []; let viewState; let disposed;
        panel = {
          visible: true,
          webview: { cspSource: 'vscode-webview:', asWebviewUri(uri) { return uri; }, postMessage(message) { messages.push(message); }, onDidReceiveMessage() {} },
          reveal() {}, onDidDispose(fn) { disposed = fn; }, onDidChangeViewState(fn) { viewState = fn; },
          messages, refresh() { viewState(); }, dispose() { if (disposed) disposed(); }
        };
        return panel;
      },
      registerWebviewViewProvider() { return disposable(); }
    },
    env: { openExternal() {} }
  };
  const childProcess = { execFile(file, args, options, callback) {
    ghCalls.push({ file, args, options }); callback(null, JSON.stringify(rows)); return { stdin: { end() {} } };
  } };
  const originalLoad = Module._load;
  const extensionFile = require.resolve('../extension/extension.js');
  delete require.cache[extensionFile];
  Module._load = function(request, parent, isMain) {
    if (request === 'vscode') return vscode;
    if (request === 'child_process') return childProcess;
    return originalLoad.call(this, request, parent, isMain);
  };
  try {
    const extension = require('../extension/extension.js');
    const context = { extensionUri: { fsPath: path.join(__dirname, '..', 'extension') }, subscriptions: disposables, globalState: { get() { return []; }, update() {} } };
    extension.activate(context);
    return { ghCalls, open() { commands.get('agentMonitor.openOffice')(); return panel; }, dispose() { for (const item of disposables) item.dispose(); if (panel) panel.dispose(); fs.rmSync(root, { recursive: true, force: true }); } };
  } finally {
    Module._load = originalLoad;
    delete require.cache[extensionFile];
  }
}

function withOfficeHarness(rows, check) {
  const prior = { HOME: process.env.HOME, AGENT_RUNS_DIR: process.env.AGENT_RUNS_DIR };
  const harness = officeHarness(rows);
  try { check(harness); } finally {
    harness.dispose();
    if (prior.HOME === undefined) delete process.env.HOME; else process.env.HOME = prior.HOME;
    if (prior.AGENT_RUNS_DIR === undefined) delete process.env.AGENT_RUNS_DIR; else process.env.AGENT_RUNS_DIR = prior.AGENT_RUNS_DIR;
  }
}

test('office refresh with all PRs cached posts once', () => {
  withOfficeHarness([{ number: 7, title: 'cached PR', url: 'https://example.test/7' }], (harness) => {
    const panel = harness.open(); // Cold refresh warms the cache.
    assert.strictEqual(harness.ghCalls.length, 1);
    panel.messages.length = 0;
    panel.refresh();
    assert.strictEqual(panel.messages.filter((m) => m.type === 'office').length, 1);
  });
});

test('office refresh with a fresh PR change posts twice', () => {
  withOfficeHarness([{ number: 8, title: 'fresh PR title', url: 'https://example.test/8' }], (harness) => {
    const panel = harness.open();
    const messages = panel.messages.filter((m) => m.type === 'office');
    assert.strictEqual(harness.ghCalls.length, 1);
    assert.strictEqual(messages.length, 2);
    assert.match(JSON.stringify(messages[1]), /fresh PR title/);
  });
});

test('registry state keeps sessionId and log so the Office filter works end to end', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ak-office-'));
  const prev = process.env.AGENT_RUNS_DIR; process.env.AGENT_RUNS_DIR = dir;
  try {
    const cwd = '/one/repo-a';
    const mk = (id, sessionId) => fs.writeFileSync(path.join(dir, id + '.run.json'), JSON.stringify({ id, agent: 'claude', readonly: true, pid: 0, cwd, started: at(1000), status: 'running', sessionId }));
    mk('claude-mine', 'pm-one'); mk('claude-foreign', 'pm-gone');
    const runs = runstate.readRuns();
    const desks = office.buildOffice({ now, runs, pmStates: [{ cwd, session: 'pm-one', state: 'working', updated: now }] });
    assert.deepStrictEqual(desks.find((d) => d.id === 'research').items.map((i) => i.id), ['claude-mine']);
  } finally { if (prev === undefined) delete process.env.AGENT_RUNS_DIR; else process.env.AGENT_RUNS_DIR = prev; fs.rmSync(dir, { recursive: true, force: true }); }
});

test('Office tag shows the model once', () => {
  const scene = require('../extension/scene.js');
  assert.ok(!/gpt-5 · gpt-5/.test(scene.tagLine({ label: 'agent-codex/gpt-5', model: 'gpt-5', elapsedMs: 0 })));
});

test('closed killed run is not failed', () => {
  const scene = require('../extension/scene.js');
  // Ended 30 s ago: a plain killed run is a failure, a closed one only lingers as finished.
  const killed = { id: 'AK-closed', role: 'coding', cwd: '/one/repo-a', started: at(30000), ended: at(30000), status: 'killed: cap' };
  const plain = office.buildOffice({ now, runs: [killed] });
  assert.strictEqual(plain.find((d) => d.id === 'coding').state, 'failed');
  const desks = office.buildOffice({ now, runs: [Object.assign({}, killed, { closed: '2026-11-10T10:00:00+07:00' })] });
  const coding = desks.find((d) => d.id === 'coding');
  assert.strictEqual(coding.state, 'idle');
  assert.strictEqual(coding.items[0].closed, '2026-11-10T10:00:00+07:00');
  const strip = scene.buildScene(desks, now).statusStrip;
  assert.strictEqual(strip.failed, 0);
  assert.strictEqual(strip.finished, 1);
});

test('worktree runs and PM state group under the main repository', () => {
  const { execFileSync } = require('child_process');
  const scene = require('../extension/scene.js');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'office-worktree-'));
  const main = path.join(root, 'main-repo'); const one = path.join(root, 'wt-one'); const two = path.join(root, 'wt-two');
  const keys = ['GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_CEILING_DIRECTORIES'];
  const prior = {}; keys.forEach((key) => { prior[key] = process.env[key]; });
  process.env.GIT_CONFIG_GLOBAL = '/dev/null'; process.env.GIT_CONFIG_NOSYSTEM = '1';
  delete process.env.GIT_DIR; delete process.env.GIT_WORK_TREE; delete process.env.GIT_CEILING_DIRECTORIES;
  const env = Object.assign({}, process.env);
  const git = (args, cwd) => execFileSync('git', args, { cwd: cwd || main, env, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  try {
    fs.mkdirSync(main);
    git(['init', '-q'], main);
    fs.writeFileSync(path.join(main, 'README'), 'repo\n');
    git(['-c', 'user.name=Test', '-c', 'user.email=test@example.test', 'add', 'README'], main);
    git(['-c', 'user.name=Test', '-c', 'user.email=test@example.test', 'commit', '-q', '-m', 'init'], main);
    git(['worktree', 'add', '-q', one, '-b', 'wt-one'], main);
    git(['worktree', 'add', '-q', two, '-b', 'wt-two'], main);
    const pm = { cwd: one, session: 'pm', state: 'working', updated: now };
    const runs = [main, one, two].map((cwd, i) => ({ id: 'work-' + i, role: 'coding', cwd, started: at(1000), status: 'running' }));
    const desks = office.buildOffice({ now, runs, pmStates: [pm] });
    assert.deepStrictEqual(desks.find((d) => d.id === 'coding').items.map((item) => item.repo), ['main-repo', 'main-repo', 'main-repo']);
    assert.strictEqual(desks.find((d) => d.id === 'pm').items[0].repo, 'main-repo');
    assert.deepStrictEqual(scene.buildScene(desks, now).rooms.map((room) => room.id), ['main-repo']);
    fs.rmSync(two, { recursive: true, force: true });
    const cached = office.buildOffice({ now, runs: [{ id: 'cached', role: 'coding', cwd: two, started: at(1000), status: 'running' }] });
    assert.strictEqual(cached.find((d) => d.id === 'coding').items[0].repo, 'main-repo');
    const later = path.join(root, 'later-worktree');
    const before = office.buildOffice({ now, runs: [{ id: 'later', role: 'coding', cwd: later, started: at(1000), status: 'running' }] });
    assert.strictEqual(before.find((d) => d.id === 'coding').items[0].repo, 'later-worktree');
    git(['worktree', 'add', '-q', later, '-b', 'later-worktree'], main);
    const after = office.buildOffice({ now, runs: [{ id: 'later', role: 'coding', cwd: later, started: at(1000), status: 'running' }] });
    assert.strictEqual(after.find((d) => d.id === 'coding').items[0].repo, 'main-repo');
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
    keys.forEach((key) => { if (prior[key] === undefined) delete process.env[key]; else process.env[key] = prior[key]; });
  }
});

test('repo grouping falls back for plain, missing, and empty cwd values; repoOf can be injected', () => {
  const plain = fs.mkdtempSync(path.join(os.tmpdir(), 'plain-dir-'));
  try {
  const desks = office.buildOffice({ now, runs: [
    { id: 'plain', role: 'coding', cwd: plain, started: at(1000), status: 'running' },
    { id: 'missing', role: 'coding', cwd: '/no/such/dir-x', started: at(1000), status: 'running' },
    { id: 'empty', role: 'coding', cwd: '', started: at(1000), status: 'running' }
  ] });
  assert.deepStrictEqual(desks.find((d) => d.id === 'coding').items.map((item) => item.repo), [path.basename(plain), 'dir-x', '(unknown)']);
  const injected = office.buildOffice({ now, repoOf(cwd) { return 'injected-' + (cwd || 'empty'); }, runs: [
    { id: 'run', role: 'coding', cwd: '/anything', started: at(1000), status: 'running' }
  ], pmStates: [{ cwd: '/pm', state: 'working', updated: now }], userTurn: [{ cwd: '/user', title: 'turn', time: now }] });
  assert.strictEqual(injected.find((d) => d.id === 'coding').items[0].repo, 'injected-/anything');
  assert.strictEqual(injected.find((d) => d.id === 'pm').items[0].repo, 'injected-/pm');
  assert.strictEqual(injected.find((d) => d.id === 'user').items[0].repo, 'injected-/user');
  } finally { fs.rmSync(plain, { recursive: true, force: true }); }
});

test('failed repository lookup runs once per cwd per build and retries on the next build', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'office-fail-cache-'));
  const bin = path.join(root, 'bin'); const counter = path.join(root, 'calls'); const cwd = path.join(root, 'plain');
  fs.mkdirSync(bin); fs.mkdirSync(cwd);
  const script = path.join(bin, 'git');
  fs.writeFileSync(script, '#!/bin/sh\nprintf x >> "$GIT_TEST_COUNTER"\nexit 1\n'); fs.chmodSync(script, 0o755);
  const prior = { PATH: process.env.PATH, GIT_TEST_COUNTER: process.env.GIT_TEST_COUNTER };
  process.env.PATH = bin + path.delimiter + prior.PATH; process.env.GIT_TEST_COUNTER = counter;
  try {
    const runs = Array.from({ length: 4 }, (_, i) => ({ id: 'failed-' + i, role: 'coding', cwd, started: at(1000), status: 'running' }));
    office.buildOffice({ now, runs });
    assert.strictEqual(fs.readFileSync(counter, 'utf8').length, 1);
    office.buildOffice({ now, runs });
    assert.strictEqual(fs.readFileSync(counter, 'utf8').length, 2);
  } finally {
    if (prior.PATH === undefined) delete process.env.PATH; else process.env.PATH = prior.PATH;
    if (prior.GIT_TEST_COUNTER === undefined) delete process.env.GIT_TEST_COUNTER; else process.env.GIT_TEST_COUNTER = prior.GIT_TEST_COUNTER;
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('successful repository cache clears at 200 entries', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'office-cache-bound-'));
  const bin = path.join(root, 'bin'); const counter = path.join(root, 'calls');
  fs.mkdirSync(bin);
  const script = path.join(bin, 'git');
  const common = path.join(root, 'main-repo', '.git');
  fs.writeFileSync(script, '#!/bin/sh\nprintf x >> "$GIT_TEST_COUNTER"\nprintf "%s\\n" "$GIT_TEST_COMMON"\n'); fs.chmodSync(script, 0o755);
  const keys = ['PATH', 'GIT_TEST_COUNTER', 'GIT_TEST_COMMON']; const prior = {};
  keys.forEach((key) => { prior[key] = process.env[key]; });
  process.env.PATH = bin + path.delimiter + process.env.PATH; process.env.GIT_TEST_COUNTER = counter; process.env.GIT_TEST_COMMON = common;
  try {
    const dirs = Array.from({ length: 201 }, (_, i) => path.join(root, 'cwd-' + i));
    dirs.forEach((cwd) => fs.mkdirSync(cwd));
    dirs.forEach((cwd) => office.buildOffice({ now, runs: [{ id: cwd, role: 'coding', cwd, started: at(1000), status: 'running' }] }));
    assert.strictEqual(fs.readFileSync(counter, 'utf8').length, 201);
    office.buildOffice({ now, runs: [{ id: 'again', role: 'coding', cwd: dirs[0], started: at(1000), status: 'running' }] });
    assert.strictEqual(fs.readFileSync(counter, 'utf8').length, 202);
  } finally {
    keys.forEach((key) => { if (prior[key] === undefined) delete process.env[key]; else process.env[key] = prior[key]; });
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('hung git is killed by the resolver timeout', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'office-hung-git-'));
  const bin = path.join(root, 'bin'); const cwd = path.join(root, 'plain-dir');
  fs.mkdirSync(bin); fs.mkdirSync(cwd);
  const script = path.join(bin, 'git');
  fs.writeFileSync(script, '#!/bin/sh\ntrap "" TERM\nsleep 30\n'); fs.chmodSync(script, 0o755);
  const prior = process.env.PATH;
  process.env.PATH = bin + path.delimiter + prior;
  try {
    const started = Date.now();
    const desks = office.buildOffice({ now, runs: [{ id: 'hung', role: 'coding', cwd, started: at(1000), status: 'running' }] });
    assert.ok(Date.now() - started < 5000);
    assert.strictEqual(desks.find((d) => d.id === 'coding').items[0].repo, 'plain-dir');
  } finally {
    process.env.PATH = prior;
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('running chains occupy QC between workers and render without an agent', () => {
  const chain = { id: 'AK-chain', root: '/one/repo-a', state: 'running', phase: 'verify', detail: 'bash test/chain.sh', elapsedMs: 60000 };
  const build = (runs, chains = [chain]) => office.buildOffice({ now, runs, chains, repoOf: () => 'repo-a' });
  const desks = build([]);
  const qc = desks.find((d) => d.id === 'qc');
  assert.equal(qc.state, 'working');
  assert.deepStrictEqual(qc.items, [{ id: 'AK-chain', kind: 'chain', repo: 'repo-a', label: 'chain verify', lastStep: 'bash test/chain.sh', status: 'running', elapsedMs: 60000 }]);
  const scene = require('../extension/scene.js').buildScene(desks, now);
  assert.ok(!JSON.stringify(scene).includes('undefined'));
  const worker = { id: 'AK-chain-review', cwd: chain.root, role: 'review', status: 'running', started: at(1000) };
  assert.equal(build([worker]).find((d) => d.id === 'qc').items.length, 0);
  assert.equal(build([{ ...worker, id: chain.id }]).find((d) => d.id === 'qc').items.length, 0);
  assert.equal(build([{ ...worker, id: 'AK-10' }], [{ ...chain, id: 'AK-1' }]).find((d) => d.id === 'qc').items.length, 1);
  assert.equal(build([], [{ ...chain, state: 'READY' }]).find((d) => d.id === 'qc').items.length, 0);
  assert.equal(build([{ ...worker, status: 'done', ended: at(500) }]).find((d) => d.id === 'qc').items.length, 1);
});
