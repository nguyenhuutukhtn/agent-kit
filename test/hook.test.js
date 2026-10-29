'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const vm = require('vm');

const HOOK = path.join(__dirname, '..', 'hooks', 'claude-subagent.sh');
const fx = (n) => fs.readFileSync(path.join(__dirname, 'fixtures', n), 'utf8');
const run = (dir, input) => spawnSync('bash', [HOOK], { input, env: Object.assign({}, process.env, { AGENT_RUNS_DIR: dir }), encoding: 'utf8' });
const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), 'hook-'));

test('PostToolUse then SubagentStop with real payloads', () => {
  const dir = tmp();
  const post = JSON.parse(fx('hook-PostToolUse.json'));
  const r = run(dir, fx('hook-PostToolUse.json'));
  assert.strictEqual(r.status, 0); assert.strictEqual(r.stdout + r.stderr, '');
  const file = path.join(dir, 'claude-' + post.tool_response.agentId.slice(0, 8) + '.run.json');
  let d = JSON.parse(fs.readFileSync(file, 'utf8'));
  assert.deepStrictEqual([d.agent, d.readonly, d.status, d.cwd, d.log], ['claude', true, 'running', post.cwd, post.tool_response.outputFile]);
  const stop = JSON.parse(fx('hook-SubagentStop.json'));
  assert.strictEqual(run(dir, fx('hook-SubagentStop.json')).status, 0);
  d = JSON.parse(fs.readFileSync(file, 'utf8'));
  assert.strictEqual(d.status, 'done'); assert.ok(d.ended); assert.strictEqual(d.log, stop.agent_transcript_path);
});

test('other tools are ignored', () => {
  const dir = tmp();
  const bash = JSON.stringify({ hook_event_name: 'PostToolUse', tool_name: 'Bash', cwd: '/x', tool_response: {} });
  assert.strictEqual(run(dir, bash).status, 0);
  assert.deepStrictEqual(fs.readdirSync(dir), []);
});

test('sync Agent call: PostToolUse without agentId is skipped, SubagentStop creates a finished run', () => {
  const dir = tmp();
  const post = JSON.parse(fx('hook-PostToolUse.json'));
  post.tool_response = { status: 'completed', content: [{ type: 'text', text: 'done' }] };
  const r1 = run(dir, JSON.stringify(post));
  assert.strictEqual(r1.status, 0); assert.strictEqual(r1.stdout + r1.stderr, '');
  assert.deepStrictEqual(fs.readdirSync(dir), []);
  const stop = JSON.parse(fx('hook-SubagentStop.json'));
  assert.strictEqual(run(dir, fx('hook-SubagentStop.json')).status, 0);
  const d = JSON.parse(fs.readFileSync(path.join(dir, 'claude-' + stop.agent_id.slice(0, 8) + '.run.json'), 'utf8'));
  assert.deepStrictEqual([d.status, d.readonly, d.cwd, d.log], ['done', true, stop.cwd, stop.agent_transcript_path]);
  assert.ok(d.ended);
});

test('missing cwd falls back to the hook process cwd (tab is not lost)', () => {
  const dir = tmp();
  const post = JSON.parse(fx('hook-PostToolUse.json')); delete post.cwd;
  assert.strictEqual(run(dir, JSON.stringify(post)).status, 0);
  const f = fs.readdirSync(dir).find((n) => n.endsWith('.run.json'));
  assert.strictEqual(JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')).cwd, process.cwd());
  const stop = JSON.parse(fx('hook-SubagentStop.json')); delete stop.cwd;
  const dir2 = tmp();
  run(dir2, JSON.stringify(stop));
  assert.ok(fs.readdirSync(dir2).some((n) => n.endsWith('.run.json')));
  assert.strictEqual(fs.existsSync(path.join(dir2, 'hook-errors.log')), false);
});

test('readonly run: title "claude <id>" and no input box; normal run keeps both', () => {
  const { html, panelTitle } = require('../extension/extension.js');
  assert.strictEqual(panelTitle({ id: 'claude-a1e5da27', agent: 'claude', readonly: true }), 'claude a1e5da27');
  assert.strictEqual(panelTitle({ id: 'T1', agent: 'codex' }), 'agent T1 · codex');
  assert.ok(!html('n', 'csp', true).includes('id="msg"'));
  assert.ok(html('n', 'csp', false).includes('id="msg"'));
});

test('webview script parses (a syntax error leaves every tab blank)', () => {
  const { html } = require('../extension/extension.js');
  for (const ro of [true, false]) {
    const script = html('n', 'csp', ro).match(/<script[^>]*>([\s\S]*)<\/script>/)[1];
    assert.doesNotThrow(() => new Function(script));
  }
});

test('webview script runs and posts ready', () => {
  const { html } = require('../extension/extension.js');
  const script = html('n', 'csp', false).match(/<script[^>]*>([\s\S]*)<\/script>/)[1];
  const posted = [];
  const nodes = {};
  const node = (id) => nodes[id] || (nodes[id] = { id, textContent: '', value: '', addEventListener() {}, appendChild() {} });
  const context = { acquireVsCodeApi: () => ({ postMessage: (m) => posted.push(m) }), document: { getElementById: node, createElement: () => node('new') }, window: { addEventListener() {} }, setInterval() {} };
  vm.runInNewContext(script, context);
  assert.strictEqual(JSON.stringify(posted), JSON.stringify([{ type: 'ready' }])); // vm objects come from another realm
});

test('malformed stdin: exit 0, silent, no run file, one error line', () => {
  const dir = tmp();
  const r = run(dir, '{not json');
  assert.strictEqual(r.status, 0); assert.strictEqual(r.stdout + r.stderr, '');
  assert.deepStrictEqual(fs.readdirSync(dir), ['hook-errors.log']);
  assert.strictEqual(fs.readFileSync(path.join(dir, 'hook-errors.log'), 'utf8').trim().split('\n').length, 1);
});

test('install-hooks: idempotent, keeps existing keys, backup once, remove-sample', () => {
  const dir = tmp(); const s = path.join(dir, 'settings.json');
  const orig = { permissions: { allow: ['Bash(ls)'] }, hooks: { PostToolUse: [{ matcher: 'Bash', hooks: [{ type: 'command', command: 'echo x' }] }] } };
  fs.writeFileSync(s, JSON.stringify(orig));
  const ih = (...a) => spawnSync('bash', [path.join(__dirname, '..', 'bin', 'agent-kit'), 'install-hooks', '--settings', s, ...a], { encoding: 'utf8' });
  assert.strictEqual(ih().status, 0);
  const once = fs.readFileSync(s, 'utf8');
  assert.match(ih().stdout, /no change/);
  assert.strictEqual(fs.readFileSync(s, 'utf8'), once);
  const d = JSON.parse(once);
  assert.deepStrictEqual(d.permissions, orig.permissions);
  assert.strictEqual(d.hooks.PostToolUse.length, 2); assert.ok(d.hooks.SubagentStop);
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(s + '.bak-agent-kit', 'utf8')), orig);
  assert.doesNotMatch(ih('--sample').stdout, /backup:/); // backup already existed
  ih('--remove-sample');
  assert.strictEqual(JSON.parse(fs.readFileSync(s, 'utf8')).hooks.PostToolUse.length, 2);
});

test('install-hooks: quoted path, --settings without value, backup message only when written', () => {
  const kit = fs.mkdtempSync(path.join(os.tmpdir(), 'kit dir '));
  fs.cpSync(path.join(__dirname, '..', 'hooks'), path.join(kit, 'hooks'), { recursive: true });
  const dir = tmp(); const s = path.join(dir, 'settings.json');
  const py = (...a) => spawnSync('python3', [path.join(kit, 'hooks', 'install_hooks.py'), ...a], { encoding: 'utf8' });
  const r = py('--sample', '--settings', s); // settings.json does not exist yet
  assert.strictEqual(r.status, 0); assert.doesNotMatch(r.stdout, /backup:/);
  const cmd = JSON.parse(fs.readFileSync(s, 'utf8')).hooks.SubagentStop[0].hooks[0].command;
  assert.ok(cmd.startsWith("bash '" + kit)); assert.ok(cmd.endsWith("dump-sample.sh' SubagentStop"));
  const e = py('--settings');
  assert.strictEqual(e.status, 2); assert.doesNotMatch(e.stderr, /Traceback/);
});
