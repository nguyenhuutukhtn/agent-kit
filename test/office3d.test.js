'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const vm = require('vm');
const scene = require('../extension/scene.js');
const extension = require('../extension/extension.js');

const roles = ['pm', 'coding', 'review', 'qc', 'research', 'user'];
function desks(items) { return roles.map((id) => Object.assign({ id, state: 'idle', items: [] }, items[id] || {})); }
function run(id, repo, role, extra) { return Object.assign({ id, repo, agent: 'codex', status: 'running', started: '2026-01-01T00:00:00Z', role }, extra); }

test('scene groups people by repo and role', () => {
  const model = scene.buildScene(desks({
    pm: { items: [{ repo: 'repo-a', state: 'working' }] },
    coding: { items: [run('code-a', 'repo-a'), run('code-b', 'repo-b')] },
    review: { items: [run('review-a', 'repo-a')] }, research: { items: [run('research-b', 'repo-b')] },
    qc: { items: [run('failed', 'repo-a', 'qc', { status: 'killed: cap', ended: '2026-01-01T00:01:00Z' })] }
  }));
  assert.deepStrictEqual(model.rooms.map((x) => x.id), ['repo-a', 'repo-b']);
  assert.deepStrictEqual(model.rooms[0].pm.map((x) => x.tag), ['PM']);
  assert.deepStrictEqual(model.rooms[0].clusters.coding.people.map((x) => x.id), ['code-a']);
  assert.deepStrictEqual(model.rooms[0].clusters.review.people.map((x) => x.id), ['review-a']);
  assert.deepStrictEqual(model.rooms[1].clusters.research.people.map((x) => x.id), ['research-b']);
  assert.strictEqual(model.rooms[0].clusters.qc.failed, true); assert.strictEqual(model.rooms[0].clusters.qc.people.length, 0);
});

test('scene shows live work only', () => {
  const model = scene.buildScene(desks({ pm: { items: [{ repo: 'r', state: 'idle' }, { repo: 'p', state: 'waiting-user' }] }, coding: { items: [run('live', 'r'), run('done', 'r', null, { status: 'done', ended: 'x' }), run('killed', 'r', null, { status: 'killed', ended: 'x' })] } }));
  assert.deepStrictEqual(model.rooms.flatMap((x) => x.pm.concat(x.clusters.coding.people)).map((x) => x.tag).sort(), ['PM', 'live']);
});

test('scene raises hands for asks and waiting PMs', () => {
  const model = scene.buildScene(desks({ pm: { items: [{ repo: 'r', state: 'waiting-user' }] }, coding: { items: [run('ask', 'r', null, { pendingAsk: 'yes' }), run('work', 'r')] } }));
  assert.strictEqual(model.rooms[0].pm[0].pose, 'raiseHand'); assert.deepStrictEqual(model.rooms[0].clusters.coding.people.map((x) => x.pose), ['raiseHand', 'work']);
});

test('scene colours by agent', () => {
  const agents = ['codex', 'deepseek', 'qwen', 'glm', 'claude', 'unknown'];
  const expected = ['#3fb950', '#3794ff', '#a371f7', '#f0883e', '#d97757', '#8b949e'];
  const model = scene.buildScene(desks({ pm: { items: [{ repo: 'r0', state: 'working' }] }, coding: { items: agents.slice(0, 4).map((agent, i) => run(String(i), 'r' + i, null, { agent })) }, review: { items: agents.slice(4).map((agent, i) => run(String(i + 4), 'r' + (i + 4), null, { agent })) } }));
  assert.strictEqual(model.rooms.find((x) => x.id === 'r0').pm[0].colour, '#e3b341');
  assert.deepStrictEqual(model.rooms.filter((x) => /^r\d/.test(x.id)).map((x) => (x.clusters.coding.people[0] || x.clusters.review.people[0]).colour), expected);
});

test('scene seats are stable when a run is added', () => {
  const first = [run('a', 'r', null, { started: '2026-01-01' }), run('b', 'r', null, { started: '2026-01-02' })];
  const before = scene.buildScene(desks({ coding: { items: first } })).rooms[0].clusters.coding.people.map((x) => x.id);
  const after = scene.buildScene(desks({ coding: { items: first.concat(run('c', 'r', null, { started: '2026-01-03' })) } })).rooms[0].clusters.coding.people.map((x) => x.id);
  assert.deepStrictEqual(after.slice(0, before.length), before);
});

test('scene caps rooms and seats', () => {
  const many = Array.from({ length: 8 }, (_, i) => run('r' + i, 'repo-' + i));
  let model = scene.buildScene(desks({ coding: { items: many } })); assert.strictEqual(model.rooms.length, 6); assert.strictEqual(model.overflowRooms, 2);
  model = scene.buildScene(desks({ coding: { items: Array.from({ length: 6 }, (_, i) => run('x' + i, 'r')) } }));
  assert.strictEqual(model.rooms[0].clusters.coding.people.length, 4); assert.strictEqual(model.rooms[0].clusters.coding.overflow, 2);
});

test('scene key changes only on visible change', () => {
  const input = desks({ coding: { items: [run('a', 'r', null, { elapsedMs: 1 })] } });
  const one = scene.buildScene(input, 1); const two = scene.buildScene(input, 999); assert.strictEqual(one.key, two.key);
  input[1].items[0].pendingAsk = 'question'; assert.notStrictEqual(one.key, scene.buildScene(input, 999).key);
});

test('scene lobby board counts running and asking per agent', () => {
  const model = scene.buildScene(desks({ coding: { items: [run('a', 'r'), run('b', 'r', null, { pendingAsk: 'q' })] }, review: { items: [run('d', 'r', null, { agent: 'deepseek' })] }, user: { state: 'waiting-user', items: [{ title: 'x' }] } }));
  assert.deepStrictEqual(model.lobby, { board: [{ agent: 'codex', running: 2, asking: 1 }, { agent: 'deepseek', running: 1, asking: 0 }], user: { waiting: true, count: 1 } });
});

test('framePolicy skips hidden and caps at 30 fps', () => {
  assert.strictEqual(scene.framePolicy({ visible: false, dirty: true }), 'skip'); assert.strictEqual(scene.framePolicy({ visible: true, dirty: true }), 'render');
  assert.strictEqual(scene.framePolicy({ visible: true, animating: true, lastFrameAt: 0, now: 20 }), 'skip'); assert.strictEqual(scene.framePolicy({ visible: true, animating: true, lastFrameAt: 0, now: 34 }), 'render');
  assert.strictEqual(scene.framePolicy({ visible: true, animating: false, dirty: false }), 'skip');
});

test('officeHtml3d CSP allows only webview sources', () => {
  const html = extension.officeHtml3d('nonce', 'vscode-resource:', 'bundle.js');
  assert.match(html, /script-src vscode-resource: 'nonce-nonce'/); assert.match(html, /connect-src vscode-resource: blob:/); assert.match(html, /img-src vscode-resource: blob:/);
  assert.doesNotMatch(html, /https?:\/\//); assert.doesNotMatch(html, /unsafe-eval|script-src[^;]*unsafe-inline/);
});

test('officeHtml3d falls back to 2D without WebGL', () => {
  const html = extension.officeHtml3d('n', 'csp', 'bundle.js'); const scripts = Array.from(html.matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)).map((x) => x[1]).filter(Boolean);
  const elements = new Map(); function element(tag) { return { tag, style: {}, children: [], appendChild(x) { this.children.push(x); }, set textContent(x) { this._text = x; this.children = []; }, get textContent() { return this._text || ''; }, getContext() { return null; }, addEventListener() {} }; }
  for (const id of ['office3d', 'office2d', 'mode3d', 'mode2d', 'bundle']) elements.set(id, element(id));
  const messages = []; const listeners = {}; const document = { getElementById: (id) => elements.get(id), createElement: element };
  vm.runInNewContext(scripts.join('\n'), { document, window: { addEventListener(type, fn) { listeners[type] = fn; } }, acquireVsCodeApi() { return { postMessage(x) { messages.push(x); }, getState() { return {}; }, setState() {} }; } });
  listeners.message({ data: { type: 'office', desks: [{ id: 'coding', icon: 'x', title: 'Coding', state: 'working', items: [{ id: 'A', repo: 'r' }] }] } });
  assert.strictEqual(elements.get('office2d').style.display, 'block'); assert.strictEqual(elements.get('office2d').children.length, 1); assert.strictEqual(messages[0].type, 'ready');
});

test('assetPlan returns null for absent furniture keys', () => {
  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/media/assets/manifest.json'), 'utf8'));
  assert.deepStrictEqual(scene.assetPlan(manifest), { desk: null, chair: null, computer: null, plant: null, board: null, character: 'character.glb' });
  assert.strictEqual(scene.assetPlan({ models: { desk: { file: 42 } } }).desk, null);
});

test('office3d bundle is committed, local, and within budget', () => {
  const bundle = path.join(__dirname, '../extension/media/office3d.js'); assert.ok(fs.statSync(bundle).size <= 900 * 1024);
  const text = fs.readFileSync(bundle, 'utf8'); assert.doesNotMatch(text, /cdn/i);
  for (const remote of [/\bimport\s*\(\s*['"]https?:\/\//i, /\bimportScripts\s*\(\s*['"]https?:\/\//i, /\bfetch\s*\(\s*['"]https?:\/\//i, /\b(?:script\.)?src\s*=\s*['"]https?:\/\//i]) assert.doesNotMatch(text, remote);
  assert.match(text, /Copyright 2010-2026 Three\.js Authors[\s\S]*SPDX-License-Identifier: MIT/);
  const assetDir = path.join(__dirname, '../extension/media/assets'); const manifest = JSON.parse(fs.readFileSync(path.join(assetDir, 'manifest.json')));
  let size = 0; for (const name of fs.readdirSync(assetDir)) size += fs.statSync(path.join(assetDir, name)).size; assert.ok(size <= 6 * 1024 * 1024);
  for (const value of Object.values(manifest.models)) assert.ok(fs.existsSync(path.join(assetDir, value.file)));
  for (const key of ['desk', 'chair', 'computer', 'plant', 'board']) assert.doesNotThrow(() => manifest.models[key]);
});

test('office3d build is reproducible', (t) => {
  let build;
  try { build = require('../office3d/build.js'); }
  catch (error) {
    if (error && error.code === 'MODULE_NOT_FOUND' && /(?:^|[\\/])esbuild|Cannot find module ['"]esbuild['"]/.test(error.message || '')) { t.skip('esbuild not installed (cd office3d && npm install)'); return; }
    throw error;
  }
  const out = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'office3d-')), 'bundle.js'); build(out);
  assert.deepStrictEqual(fs.readFileSync(out), fs.readFileSync(path.join(__dirname, '../extension/media/office3d.js')));
});
