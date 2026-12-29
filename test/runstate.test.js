'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const childProcess = require('child_process');

const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), 'runstate-'));
const make = (root, id, status, extra) => {
  const dir = path.join(root, 'build', 'logs'); fs.mkdirSync(dir, { recursive: true });
  const run = Object.assign({ id, agent: 'codex', cwd: root, started: '2026-10-29T00:00:00+0000', status, log: path.join(dir, id + '.log') }, extra || {});
  fs.writeFileSync(path.join(root, id + '.run.json'), JSON.stringify(run));
  return { dir, run };
};

test('workerLabel includes launcher/model and only appends non-default provider without a model', () => {
  const rs = require('../extension/runstate.js');
  assert.strictEqual(rs.workerLabel({ agent: 'codex', launcher: 'agent-codex', model: 'minimax-m3.1' }), 'agent-codex/minimax-m3.1');
  assert.strictEqual(rs.workerLabel({ agent: 'deepcode' }), 'deepcode');
  assert.strictEqual(rs.workerLabel({ agent: 'codex', launcher: 'agent-codex', provider: 'vercel' }), 'agent-codex@vercel');
  assert.strictEqual(rs.workerLabel({ agent: 'codex', launcher: 'agent-codex', model: 'gpt-5', provider: 'vercel' }), 'agent-codex/gpt-5');
});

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

test('holder protects running records and ignores old end times', () => {
  const rs = require('../extension/runstate.js');
  const base = { id: 'H', status: 'running', cwd: process.cwd(), started: new Date(Date.now() - 10000).toISOString(), ended: new Date(Date.now() - 9000).toISOString(), runner: 99999999 };
  const live = rs.state({ ...base, holder: process.pid });
  assert.strictEqual(live.status, 'running');
  assert.strictEqual(live.ended, null);
  assert.ok(live.elapsedMs >= 9000);
  assert.strictEqual(rs.state({ ...base, holder: 99999999 }).status, 'stale');
  assert.strictEqual(rs.state({ ...base, status: 'exit 0', holder: process.pid }).status, 'exit 0');
});

test('shell and node derive the same status', () => {
  const root = tmp(); process.env.AGENT_RUNS_DIR = root;
  const cases = [
    ['PAR-LIVE', 'running', process.pid],
    ['PAR-DEAD', 'running', 99999999],
    ['PAR-NONE', 'running', undefined],
    ['PAR-EXIT', 'exit 0', 99999999],
    ['PAR-STR-DEAD', 'running', '99999999'],
    ['PAR-STR-JUNK', 'running', 'abc'],
    ['H-LIVE', 'running', 99999999, process.pid],
    ['H-DEAD', 'running', 99999999, 99999999],
    ['H-STRING', 'running', 99999999, String(process.pid)],
    ['H-FLOAT', 'running', 99999999, process.pid + 0.5],
    ['H-HUGE', 'running', 99999999, 1e20],
    ['H-HUGE-STRING', 'running', 99999999, '1e20'],
    ['H-FINAL', 'exit 0', 99999999, process.pid]
  ];
  const rs = require('../extension/runstate.js');
  const script = path.join(__dirname, '..', 'lib', 'runstatus.py');
  for (const [id, status, runner, holder] of cases) {
    const made = make(root, id, status, { ...(runner === undefined ? {} : { runner }), ...(holder === undefined ? {} : { holder }) });
    const result = childProcess.spawnSync('python3', [script, id], { env: Object.assign({}, process.env, { AGENT_RUNS_DIR: root }), encoding: 'utf8' });
    assert.strictEqual(result.status, 0, result.error && result.error.message);
    const shell = result.stdout.trim();
    assert.strictEqual(shell, id + ' ' + rs.state(made.run).status);
  }
});

// Registry model/effort/capMinutes must reach the Office person unchanged; a registry written before the
// keys existed must still produce a scene, with nulls instead of undefined holes.
test('registry model effort capMinutes pass through, old registry without keys', () => {
  const root = tmp(); process.env.AGENT_RUNS_DIR = root;
  const a = make(root, 'FIELDS', 'running', { model: 'deepseek-v4.1-flash', effort: 'high', capMinutes: 45 });
  fs.writeFileSync(path.join(a.dir, 'FIELDS.log'), '');
  const old = make(root, 'OLD', 'running');
  fs.writeFileSync(path.join(old.dir, 'OLD.log'), '');
  const rs = require('../extension/runstate.js');
  const byId = new Map(rs.readRuns().map((x) => [x.id, x]));
  assert.strictEqual(byId.get('FIELDS').model, 'deepseek-v4.1-flash');
  assert.strictEqual(byId.get('FIELDS').effort, 'high');
  assert.strictEqual(byId.get('FIELDS').capMinutes, 45);
  assert.deepStrictEqual([byId.get('OLD').model, byId.get('OLD').effort, byId.get('OLD').capMinutes], [null, null, null]);
  assert.strictEqual(byId.get('OLD').action, null);
});

test('action mapping: cmd run, read-only cmd read, edit, pending ask', () => {
  const root = tmp(); process.env.AGENT_RUNS_DIR = root;
  const line = (item) => JSON.stringify({ type: 'item.completed', item });
  const a = make(root, 'ACT-CMD', 'running');
  fs.writeFileSync(path.join(a.dir, 'ACT-CMD.log'), line({ type: 'command_execution', command: 'npm test', exit_code: 0 }) + '\n');
  const r = make(root, 'ACT-READ', 'running');
  fs.writeFileSync(path.join(r.dir, 'ACT-READ.log'), line({ type: 'command_execution', command: 'rg -n openRun extension/scene.js', exit_code: 0 }) + '\n');
  const e = make(root, 'ACT-EDIT', 'running');
  fs.writeFileSync(path.join(e.dir, 'ACT-EDIT.log'), line({ type: 'file_change', changes: [{ path: 'extension/scene.js', kind: 'update' }] }) + '\n');
  const q = make(root, 'ACT-ASK', 'running');
  fs.writeFileSync(path.join(q.dir, 'ACT-ASK.log'), line({ type: 'command_execution', command: 'ls', exit_code: 0 }) + '\n');
  fs.writeFileSync(path.join(q.dir, 'ACT-ASK.ask'), 'which branch?\n');
  const rs = require('../extension/runstate.js');
  const byId = new Map(rs.readRuns().map((x) => [x.id, x]));
  assert.strictEqual(byId.get('ACT-CMD').action.kind, 'run');
  assert.match(byId.get('ACT-CMD').action.text, /npm test/);
  assert.strictEqual(byId.get('ACT-READ').action.kind, 'read');
  assert.strictEqual(byId.get('ACT-EDIT').action.kind, 'edit');
  assert.match(byId.get('ACT-EDIT').action.text, /scene\.js/);
  // A question outranks the last command: the bubble is what the user must answer.
  assert.deepStrictEqual(byId.get('ACT-ASK').action, { kind: 'ask', text: 'which branch?' });
  // Same sanitiser/60-char cap as the bubble.
  assert.strictEqual(byId.get('ACT-ASK').action.text.length <= 60, true);
});

// Read detection has to work for every agent, not just codex: deepcode/qwen/claude rows carry the tool
// name (`$ shell {json}`, `$ run_shell_command {json}`, `$ Read /tmp/x`) instead of a leading shell verb.
test('read detection covers deepcode, qwen and claude rows with the real formatters', () => {
  const rs = require('../extension/runstate.js');
  const deepcode = (command) => JSON.stringify({ role: 'assistant', content: '', messageParams: { tool_calls: [{ function: { name: 'shell', arguments: JSON.stringify({ command }) } }] } });
  const qwen = (name, input) => JSON.stringify({ type: 'assistant', message: { content: [{ type: 'tool_use', name, input }] } });
  const claude = (name, input) => JSON.stringify({ type: 'assistant', message: { content: [{ type: 'tool_use', name, input }] } });
  const kindOf = (line, agent) => rs.analyseTail(line, agent).action;
  // deepcode/glm: the verb lives inside the parsed `command` argument.
  assert.strictEqual(kindOf(deepcode('cat README.md'), 'deepcode').kind, 'read');
  assert.strictEqual(kindOf(deepcode('rg -n foo .'), 'glm').kind, 'read');
  assert.strictEqual(kindOf(deepcode('npm test'), 'deepcode').kind, 'run');
  // qwen: `$ run_shell_command {json}` takes the same parsed-command path.
  assert.strictEqual(kindOf(qwen('run_shell_command', { command: 'rg -n foo .' }), 'qwen').kind, 'read');
  assert.strictEqual(kindOf(qwen('run_shell_command', { command: 'npm test' }), 'qwen').kind, 'run');
  // Long arguments are clipped by the formatters (`…`), so the JSON no longer parses: the verb still decides.
  const longPath = 'a/very/long/path/'.repeat(20) + 'file.txt';
  assert.strictEqual(kindOf(deepcode('cat ' + longPath), 'deepcode').kind, 'read');
  assert.strictEqual(kindOf(deepcode('npm test -- ' + longPath), 'deepcode').kind, 'run');
  assert.strictEqual(kindOf(qwen('run_shell_command', { command: 'cat ' + longPath }), 'qwen').kind, 'read');
  // claude: read-only tool names map to read, editors to edit, Bash judges its own command.
  assert.strictEqual(kindOf(claude('Read', { file_path: '/tmp/x' }), 'claude').kind, 'read');
  assert.strictEqual(kindOf(claude('Grep', { pattern: 'openRun' }), 'claude').kind, 'read');
  assert.strictEqual(kindOf(claude('Bash', { command: 'rg -n foo .' }), 'claude').kind, 'read');
  assert.strictEqual(kindOf(claude('Bash', { command: 'npm test' }), 'claude').kind, 'run');
  assert.strictEqual(kindOf(claude('Edit', { file_path: '/tmp/y' }), 'claude').kind, 'edit');
  // Codex keeps working: the plain `$ verb …` form is judged by the verb regex.
  assert.strictEqual(rs.actionKind('$ ls -la'), 'read');
  assert.strictEqual(rs.actionKind('$ npm run build'), 'run');
});

test('capMinutes rejects non-numeric registry values', () => {
  const rs = require('../extension/runstate.js');
  for (const value of [true, false, 'abc', -5, 0, '', null, undefined, NaN, Infinity, [], {}]) {
    assert.strictEqual(rs.capMinutesOf({ capMinutes: value }), null, 'capMinutes ' + JSON.stringify(value));
  }
  assert.strictEqual(rs.capMinutesOf({ capMinutes: 45 }), 45);
  assert.strictEqual(rs.capMinutesOf({ capMinutes: 0.5 }), 0.5);
  assert.strictEqual(rs.capMinutesOf({ capMinutes: '30' }), 30);
  assert.strictEqual(rs.capMinutesOf({ capMinutes: ' 30 ' }), 30);
  assert.strictEqual(rs.capMinutesOf({}), null);
  assert.strictEqual(rs.capMinutesOf(null), null);
});

test('analyseTail formats the tail once and state() agrees with it', () => {
  const root = tmp(); process.env.AGENT_RUNS_DIR = root;
  const scene = require('../extension/scene.js');
  const line = (item) => JSON.stringify({ type: 'item.completed', item });
  const a = make(root, 'ONE-PASS', 'running');
  const text = line({ type: 'agent_message', text: 'working on it' }) + '\n' + line({ type: 'command_execution', command: 'rg -n openRun extension/scene.js', exit_code: 0 }) + '\n';
  fs.writeFileSync(path.join(a.dir, 'ONE-PASS.log'), text);
  const rs = require('../extension/runstate.js');
  // One row list feeds both values: no second formatter pass over the 64 KB tail.
  const tail = rs.analyseTail(text, 'codex');
  assert.strictEqual(tail.lastStep, '💬 working on it');
  assert.deepStrictEqual([tail.action.kind, tail.action.text], ['read', '$ rg -n openRun extension/scene.js → exit 0']);
  const state = rs.state(a.run);
  assert.strictEqual(state.lastStep, tail.lastStep);
  assert.deepStrictEqual(state.action, { kind: 'read', text: scene.shortText(tail.action.text, 60) });
  // An ineligible run still reports no action at all.
  assert.strictEqual(rs.state(Object.assign({}, a.run, { status: 'killed: cap', ended: '2020-01-01T00:00:00Z' })).action, null);
});

test('action text is sanitised and capped like the Office bubble', () => {
  const rs = require('../extension/runstate.js');
  const scene = require('../extension/scene.js');
  const long = 'x'.repeat(200);
  const action = rs.actionOf(JSON.stringify({ type: 'item.completed', item: { type: 'command_execution', command: 'echo a\nb\u0007' + long } }) + '\n', 'codex', null);
  assert.strictEqual(action.kind, 'run');
  assert.strictEqual(action.text.length, 60);
  assert.strictEqual(action.text, scene.shortText(action.text, 60));
  assert.doesNotMatch(action.text, /[\u0000-\u001f\u007f]/);
  assert.strictEqual(rs.capMinutesOf({ capMinutes: 0 }), null);
  assert.strictEqual(rs.capMinutesOf({ capMinutes: '30' }), 30);
});


test('registry archive directory is not read by readRuns', () => {
  const rs = require('../extension/runstate.js');
  const root = tmp(); const prior = process.env.AGENT_RUNS_DIR; process.env.AGENT_RUNS_DIR = root;
  try {
    fs.mkdirSync(path.join(root, 'archive'));
    fs.writeFileSync(path.join(root, 'archive', 'old.run.json'), JSON.stringify({ id: 'old', status: 'exit 0' }));
    fs.writeFileSync(path.join(root, 'live.run.json'), JSON.stringify({ id: 'live', status: 'exit 0' }));
    assert.deepStrictEqual(rs.readRuns().map((run) => run.id), ['live']);
  } finally { if (prior === undefined) delete process.env.AGENT_RUNS_DIR; else process.env.AGENT_RUNS_DIR = prior; fs.rmSync(root, { recursive: true, force: true }); }
});

test('closed run passes closed', () => {
  const root = tmp(); const prior = process.env.AGENT_RUNS_DIR; process.env.AGENT_RUNS_DIR = root;
  try {
    const a = make(root, 'K1', 'killed: cap', { ended: new Date().toISOString() });
    fs.writeFileSync(path.join(a.dir, 'K1.log'), '');
    const rs = require('../extension/runstate.js');
    assert.strictEqual(rs.state(a.run).closed, null);
    const record = JSON.parse(fs.readFileSync(path.join(root, 'K1.run.json'), 'utf8'));
    record.closed = '2026-11-10T10:00:00+07:00';
    fs.writeFileSync(path.join(root, 'K1.run.json'), JSON.stringify(record));
    const closedRun = rs.readRuns()[0];
    assert.strictEqual(closedRun.closed, '2026-11-10T10:00:00+07:00');
    assert.strictEqual(rs.state(Object.assign({}, a.run, { closed: 1 })).closed, null);
  } finally { if (prior === undefined) delete process.env.AGENT_RUNS_DIR; else process.env.AGENT_RUNS_DIR = prior; fs.rmSync(root, { recursive: true, force: true }); }
});

test('run.json attached boolean from detached workers keeps extension stale state', () => {
  const root = tmp(); const prior = process.env.AGENT_RUNS_DIR; process.env.AGENT_RUNS_DIR = root;
  try {
    const live = make(root, 'QC-LIVE', 'running', { attached: false, pid: process.pid, runner: process.pid });
    const dead = make(root, 'QC-DEAD', 'running', { attached: true, pid: 99999999, runner: 99999999 });
    fs.writeFileSync(path.join(live.dir, 'QC-LIVE.log'), '');
    fs.writeFileSync(path.join(dead.dir, 'QC-DEAD.log'), '');
    const rs = require('../extension/runstate.js');
    const seen = Object.fromEntries(rs.readRuns().map((run) => [run.id, run.status]));
    assert.strictEqual(seen['QC-LIVE'], 'running');
    assert.strictEqual(seen['QC-DEAD'], 'stale');
    assert.strictEqual(rs.state(Object.assign({}, live.run, { attached: true })).status, 'running');
    assert.strictEqual(rs.state(Object.assign({}, dead.run, { attached: false })).status, 'stale');
  } finally { if (prior === undefined) delete process.env.AGENT_RUNS_DIR; else process.env.AGENT_RUNS_DIR = prior; fs.rmSync(root, { recursive: true, force: true }); }
});

test('agy tail yields progress and a fresh formatter on each pass', () => {
  const rs = require('../extension/runstate.js');
  const text = [
    JSON.stringify({ event: 'step_update', step_update: { step_index: 0, state: 'DONE', step_type: 'agent_response', text_delta: 'working' } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 1, state: 'ACTIVE', step_type: 'tool', tool_name: 'run_command', tool_info: { parameters: { CommandLine: 'npm test' } } } })
  ].join('\n');
  const expected = { lastStep: '💬 working', action: { kind: 'run', text: '$ npm test' } };
  assert.deepStrictEqual(rs.analyseTail(text, 'agy'), expected);
  assert.deepStrictEqual(rs.analyseTail(text, 'agy'), expected);
  assert.deepStrictEqual(rs.analyseTail(JSON.stringify({ event: 'result', result: { response: 'working' } }), 'agy').lastStep, '💬 working');
});
