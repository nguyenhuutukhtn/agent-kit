'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const Module = require('module');
const runstate = require('../extension/runstate');

test('package activation', () => {
  const events = require('../extension/package.json').activationEvents;
  assert.ok(!events.includes('onStartupFinished'));
  assert.ok(events.includes('workspaceContains:.agent-kit.toml'));
  assert.ok(events.includes('workspaceContains:build/logs/*.log'));
});

test('ghost claude idle registry and log finish, active log stays running', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ghost-')); const prior = process.env.AGENT_RUNS_DIR;
  process.env.AGENT_RUNS_DIR = dir;
  try {
    const log = path.join(dir, 'log'); const file = path.join(dir, 'claude-test.run.json');
    const run = { id: 'claude-test', agent: 'claude', pid: 0, status: 'running', cwd: dir, log, started: new Date(Date.now() - 4000000).toISOString() };
    fs.writeFileSync(log, ''); fs.writeFileSync(file, JSON.stringify(run));
    const old = new Date(Date.now() - 1801000); fs.utimesSync(file, old, old); fs.utimesSync(log, old, old);
    assert.strictEqual(runstate.state(run).status, 'done');
    fs.utimesSync(log, new Date(), new Date()); assert.strictEqual(runstate.state(run).status, 'running');
  } finally { if (prior === undefined) delete process.env.AGENT_RUNS_DIR; else process.env.AGENT_RUNS_DIR = prior; fs.rmSync(dir, { recursive: true, force: true }); }
});

test('deepcode lookup cached after discovery', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'deepcache-')); const oldHome = process.env.HOME;
  process.env.HOME = root;
  const run = { id: 'cache-test', cwd: '/unique-cache', started: new Date(Date.now() - 1000).toISOString(), status: 'running', agent: 'deepcode' };
  const dir = path.join(root, '.deepcode', 'projects', '-unique-cache'); fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, 'session.jsonl'), '{}\n');
  const original = fs.readdirSync; let calls = 0;
  fs.readdirSync = function(...args) { calls++; return original.apply(this, args); };
  try { runstate.state(run); const first = calls; assert.ok(first > 0); runstate.state(run); assert.strictEqual(calls, first); }
  finally { fs.readdirSync = original; if (oldHome === undefined) delete process.env.HOME; else process.env.HOME = oldHome; fs.rmSync(root, { recursive: true, force: true }); }
});

function harness(check, options = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'perf-')); const runs = path.join(root, 'runs'); const cwd = path.join(root, 'repo'); fs.mkdirSync(runs); fs.mkdirSync(cwd);
  const prior = process.env.AGENT_RUNS_DIR; process.env.AGENT_RUNS_DIR = runs;
  const timers = new Map(); let next = 0; const oldSet = global.setTimeout, oldClear = global.clearTimeout, oldInterval = global.setInterval, oldClearInterval = global.clearInterval, oldWatch = fs.watch;
  global.setTimeout = (fn, ms) => { const id = ++next; timers.set(id, { fn, ms }); return id; }; global.clearTimeout = (id) => timers.delete(id);
  global.setInterval = () => ++next; global.clearInterval = () => {};
  const watchers = []; fs.watch = (file, fn) => { if (options.watchThrows && file === runs) throw Error('watch failed'); const w = { file, fn, closed: false, close() { this.closed = true; }, on(event, cb) { this[event] = cb; } }; watchers.push(w); return w; };
  const commands = new Map(); const panels = []; const subscriptions = []; const warnings = []; let throwStatus = false;
  const vscode = { ViewColumn: { Beside: 2 }, StatusBarAlignment: { Left: 1 }, Uri: { file(fsPath) { return { fsPath }; } }, RelativePattern: class {},
    workspace: { workspaceFolders: [{ uri: { fsPath: cwd } }], getConfiguration() { return { get() { return options.notify || 'off'; } }; }, createFileSystemWatcher() { return { onDidCreate() {}, onDidChange() {}, dispose() {} }; } },
    commands: { registerCommand(name, fn) { commands.set(name, fn); return { dispose() {} }; } },
    window: { createStatusBarItem() { if (throwStatus) { throwStatus = false; throw Error('status failure'); } return { show() {}, dispose() {} }; }, showWarningMessage(message) { warnings.push(message); return Promise.resolve(); }, registerWebviewViewProvider() { return { dispose() {} }; },
      createWebviewPanel() { const messages = []; let receive; const panel = { messages, webview: { cspSource: '', postMessage(m) { messages.push(m); }, onDidReceiveMessage(fn) { receive = fn; } }, onDidDispose() {}, reveal() {}, ready() { receive({ type: 'ready' }); } }; panels.push(panel); return panel; } } };
  const load = Module._load; const file = require.resolve('../extension/extension'); delete require.cache[file];
  Module._load = function(name, ...args) { return name === 'vscode' ? vscode : load.call(this, name, ...args); };
  const fire = (ms) => { const entry = [...timers.entries()].find(([, t]) => t.ms === ms); assert.ok(entry, 'missing timer ' + ms); timers.delete(entry[0]); entry[1].fn(); };
  let disposed = false;
  const dispose = () => { if (!disposed) { disposed = true; subscriptions.forEach((x) => x.dispose()); } };
  try {
    const ext = require(file); ext.activate({ subscriptions, globalState: { get() { return []; }, update() {} } });
    check({ cwd, runs, timers, watchers, panels, warnings, fire, dispose, throwNextStatus() { throwStatus = true; } });
  } finally { dispose(); Module._load = load; delete require.cache[file]; global.setTimeout = oldSet; global.clearTimeout = oldClear; global.setInterval = oldInterval; global.clearInterval = oldClearInterval; fs.watch = oldWatch; if (prior === undefined) delete process.env.AGENT_RUNS_DIR; else process.env.AGENT_RUNS_DIR = prior; fs.rmSync(root, { recursive: true, force: true }); }
}

test('idle poll interval, registry watch debounce and recovery', () => harness(({ cwd, runs, timers, watchers, panels, fire, throwNextStatus }) => {
  assert.ok([...timers.values()].some((t) => t.ms === 15000));
  const run = { id: 'new', cwd, started: new Date().toISOString(), status: 'running' }; const name = 'new.run.json'; const file = path.join(runs, name); fs.writeFileSync(file, JSON.stringify(run));
  const watch = watchers.find((w) => w.file === runs); watch.fn('rename', name); watch.fn('change', name);
  assert.strictEqual([...timers.values()].filter((t) => t.ms === 200).length, 1); fire(200);
  assert.strictEqual(panels.length, 1); assert.ok([...timers.values()].some((t) => t.ms === 2000));
  fire(2000); assert.ok([...timers.values()].some((t) => t.ms === 2000));
  fs.writeFileSync(file, JSON.stringify({ ...run, status: 'exit 1', ended: new Date().toISOString() })); fire(2000);
  assert.ok([...timers.values()].some((t) => t.ms === 15000));
  const second = { ...run, id: 'second' }; fs.writeFileSync(path.join(runs, 'second.run.json'), JSON.stringify(second)); throwNextStatus(); fire(15000);
  assert.ok([...timers.values()].some((t) => t.ms === 15000)); fire(15000); assert.ok([...timers.values()].some((t) => t.ms === 2000));
}));

test('finished tab stops after delayed final read and closes log watcher', () => harness(({ cwd, runs, timers, watchers, panels, fire }) => {
  const logs = path.join(cwd, 'build', 'logs'); fs.mkdirSync(logs, { recursive: true }); const log = path.join(logs, 'finish.log'); fs.writeFileSync(log, '');
  const run = { id: 'finish', cwd, log, started: new Date().toISOString(), status: 'running' }; const name = 'finish.run.json'; const file = path.join(runs, name); fs.writeFileSync(file, JSON.stringify(run)); watchers.find((w) => w.file === runs).fn('rename', name); fire(200); panels[0].ready();
  fs.writeFileSync(file, JSON.stringify({ ...run, status: 'exit 0', ended: new Date().toISOString() })); fire(1000);
  assert.ok(watchers.find((w) => w.file === log).closed);
  fs.appendFileSync(log, 'late final content\n'); fire(1000);
  assert.ok(JSON.stringify(panels[0].messages).includes('late final content'));
  assert.ok(![...timers.values()].some((t) => t.ms === 1000));
}));

test('disposal closes timers and watchers', () => harness(({ cwd, runs, timers, watchers, fire, dispose }) => {
  const logs = path.join(cwd, 'build', 'logs'); fs.mkdirSync(logs, { recursive: true }); const log = path.join(logs, 'x.log'); fs.writeFileSync(log, '');
  fs.writeFileSync(path.join(runs, 'x.run.json'), JSON.stringify({ id: 'x', cwd, log, started: new Date().toISOString(), status: 'running' })); watchers[0].fn('rename', 'x.run.json'); fire(200);
  watchers[0].fn('change', 'x.run.json'); dispose(); assert.strictEqual(timers.size, 0); assert.ok(watchers.every((w) => w.closed));
}));

test('registry watch failure fallback opens old discovered run', () => harness(({ cwd, runs, panels, fire }) => {
  fs.writeFileSync(path.join(runs, 'old.run.json'), JSON.stringify({ id: 'old', cwd, started: new Date(Date.now() - 11 * 60000).toISOString(), status: 'running' })); fire(15000); assert.strictEqual(panels.length, 1);
}, { watchThrows: true }));

test('registry watch error leaves fallback active', () => harness(({ cwd, runs, watchers, panels, fire }) => {
  watchers[0].error(Error('watch error')); assert.ok(watchers[0].closed);
  fs.writeFileSync(path.join(runs, 'late.run.json'), JSON.stringify({ id: 'late', cwd, started: new Date().toISOString(), status: 'running' })); fire(15000); assert.strictEqual(panels.length, 1);
}));

test('ask and end notifications are delivered once across refreshes', () => harness(({ cwd, runs, warnings, fire }) => {
  const logs = path.join(cwd, 'build', 'logs'); fs.mkdirSync(logs, { recursive: true }); const run = { id: 'notify', cwd, started: new Date().toISOString(), status: 'running' }; const file = path.join(runs, 'notify.run.json'); fs.writeFileSync(file, JSON.stringify(run));
  fs.writeFileSync(path.join(logs, 'notify.ask'), 'Need answer\n'); fire(15000); fire(2000); assert.strictEqual(warnings.filter((w) => w.includes('waiting')).length, 1);
  fs.writeFileSync(file, JSON.stringify({ ...run, status: 'exit 1', ended: new Date().toISOString() })); fire(2000); fire(15000); assert.strictEqual(warnings.filter((w) => w.includes('finished')).length, 1);
}, { notify: 'all' }));

test('ghost claude boundary, liveness, registry freshness and safe id', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ghost-boundary-')); const prior = process.env.AGENT_RUNS_DIR; const oldNow = Date.now;
  process.env.AGENT_RUNS_DIR = dir; const now = 1800000000000; Date.now = () => now;
  try {
    const log = path.join(dir, 'log'); const file = path.join(dir, 'claude-boundary.run.json'); fs.writeFileSync(log, ''); fs.writeFileSync(file, '{}');
    const run = { id: 'claude-boundary', pid: 0, status: 'running', cwd: dir, log, started: new Date(now - 4000000).toISOString() };
    const set = (f, time) => fs.utimesSync(f, new Date(time), new Date(time));
    set(log, now - 1800000); set(file, now - 1799999); assert.strictEqual(runstate.state(run).status, 'running');
    set(file, now - 1800000); assert.strictEqual(runstate.state(run).status, 'done');
    assert.strictEqual(runstate.state({ ...run, pid: process.pid }).status, 'running');
    assert.strictEqual(runstate.state({ ...run, runner: 99999999 }).status, 'stale');
    fs.writeFileSync(path.join(dir, 'other.run.json'), '{}'); set(path.join(dir, 'other.run.json'), now - 1800000);
    assert.strictEqual(runstate.state({ ...run, id: 'other' }).status, 'running');
    assert.strictEqual(runstate.state({ ...run, id: 'claude-../../outside' }).status, 'running');
  } finally { Date.now = oldNow; if (prior === undefined) delete process.env.AGENT_RUNS_DIR; else process.env.AGENT_RUNS_DIR = prior; fs.rmSync(dir, { recursive: true, force: true }); }
});

test('deepcode lookup cached retries missing sessions and rediscovers rotated file', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'deepcache-retry-')); const prior = process.env.HOME; const oldNow = Date.now; let now = Date.now(); process.env.HOME = root; Date.now = () => now;
  const run = { id: 'retry-cache', cwd: '/retry-cache', started: new Date(now - 1000).toISOString(), status: 'running', agent: 'deepcode' };
  const dir = path.join(root, '.deepcode', 'projects', '-retry-cache'); fs.mkdirSync(dir, { recursive: true });
  const original = fs.readdirSync; let calls = 0; fs.readdirSync = function(...args) { calls++; return original.apply(this, args); };
  try {
    runstate.state(run); const first = calls; runstate.state(run); assert.strictEqual(calls, first);
    now += 14999; runstate.state(run); assert.strictEqual(calls, first);
    fs.writeFileSync(path.join(dir, 'first.jsonl'), '{}\n'); now++; runstate.state(run); assert.ok(calls > first);
    const found = calls; runstate.state(run); assert.strictEqual(calls, found);
    fs.unlinkSync(path.join(dir, 'first.jsonl')); fs.writeFileSync(path.join(dir, 'second.jsonl'), '{}\n'); runstate.state(run); assert.ok(calls > found);
  } finally { fs.readdirSync = original; Date.now = oldNow; if (prior === undefined) delete process.env.HOME; else process.env.HOME = prior; fs.rmSync(root, { recursive: true, force: true }); }
});

test('stale run discovered by fallback opens a tab', () => harness(({ cwd, runs, panels, fire }) => {
  fs.writeFileSync(path.join(runs, 'dead.run.json'), JSON.stringify({ id: 'dead', cwd, runner: 99999999, started: new Date().toISOString(), status: 'running' })); fire(15000); assert.strictEqual(panels.length, 1);
}));
