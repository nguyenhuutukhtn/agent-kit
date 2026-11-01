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
    qc: { items: [run('failed', 'repo-a', 'qc', { status: 'killed: cap', ended: new Date().toISOString() })] }
  }));
  assert.deepStrictEqual(model.rooms.map((x) => x.id), ['repo-a', 'repo-b']);
  assert.deepStrictEqual(model.rooms[0].pm.map((x) => x.tag), ['PM']);
  assert.deepStrictEqual(model.rooms[0].clusters.coding.people.map((x) => x.id), ['code-a']);
  assert.deepStrictEqual(model.rooms[0].clusters.review.people.map((x) => x.id), ['review-a']);
  assert.deepStrictEqual(model.rooms[1].clusters.research.people.map((x) => x.id), ['research-b']);
  assert.strictEqual(model.rooms[0].clusters.qc.failed, true); assert.strictEqual(model.rooms[0].clusters.qc.people[0].failed, true);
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

test('scene seats are stable when a run is added, removed, or earlier-started', () => {
  const first = [run('a', 'r', null, { started: '2026-01-01' }), run('b', 'r', null, { started: '2026-01-02' })];
  const seats = (items) => new Map(scene.buildScene(desks({ coding: { items } })).rooms[0].clusters.coding.people.map((x) => [x.id, x.seat]));
  const before = seats(first.concat(run('c', 'r', null, { started: '2026-01-03' })));
  const afterRemove = seats(first);
  const afterEarlier = seats(first.concat(run('z', 'r', null, { started: '2025-01-01' })));
  assert.deepStrictEqual(afterRemove.get('a'), before.get('a')); assert.deepStrictEqual(afterRemove.get('b'), before.get('b'));
  assert.deepStrictEqual(afterEarlier.get('a'), before.get('a')); assert.deepStrictEqual(afterEarlier.get('b'), before.get('b'));
});

test('seat per person and empty cluster', () => {
  const model = scene.buildScene(desks({ coding: { items: [run('a', 'r'), run('b', 'r')] } }));
  const cluster = model.rooms[0].clusters.coding;
  assert.strictEqual(cluster.people.length, 2);
  assert.strictEqual(cluster.seats.length, 2);
  assert.deepStrictEqual(model.rooms[0].clusters.review.seats, []);
  assert.strictEqual('hasDesk' in cluster, false);
  for (const person of cluster.people) assert.ok(cluster.seats.some((seat) => seat.x === person.seat.x && seat.z === person.seat.z));
});

test('pm desk is always present', () => {
  const model = scene.buildScene(desks({ coding: { items: [run('a', 'r')] } }));
  assert.deepStrictEqual(model.rooms[0].pm, []);
});

test('failed render', () => {
  const model = scene.buildScene(desks({ coding: { items: [run('bad', 'r', null, { status: 'killed', ended: new Date().toISOString() })] } }));
  const person = model.rooms[0].clusters.coding.people[0];
  assert.strictEqual(person.failed, true); assert.strictEqual(person.pose, 'idle'); assert.deepStrictEqual(model.statusStrip, { asking: 0, working: 0, failed: 1 });
});

test('waiting bubble is truncated', () => {
  const question = 'q'.repeat(80);
  const model = scene.buildScene(desks({ coding: { items: [run('ask', 'r', null, { pendingAsk: question })] } }));
  const person = model.rooms[0].clusters.coding.people[0];
  assert.strictEqual(person.pose, 'raiseHand');
  assert.strictEqual(person.bubble.length, 60);
  assert.match(person.bubble, /…$/);
});

test('status strip counts cap rendered people and ignore stale asks', () => {
  const capped = scene.buildScene(desks({ coding: { items: Array.from({ length: 6 }, (_, i) => run('work-' + i, 'r')) } }));
  assert.deepStrictEqual(capped.statusStrip, { asking: 0, working: 4, failed: 0 });
  const model = scene.buildScene(desks({
    pm: { items: [{ repo: 'r', state: 'waiting-user', pendingAsk: 'help' }] },
    coding: { items: [run('work', 'r')] },
    review: { items: [run('bad', 'r', null, { status: 'killed', ended: new Date().toISOString() })] }
  }));
  assert.deepStrictEqual(model.statusStrip, { asking: 1, working: 1, failed: 1 });
});

test('action optional', () => {
  const plain = scene.buildScene(desks({ coding: { items: [run('plain', 'r')] } })).rooms[0].clusters.coding.people[0];
  const action = scene.buildScene(desks({ coding: { items: [run('action', 'r', null, { action: { kind: 'edit', text: 'Editing scene.js' } })] } })).rooms[0].clusters.coding.people[0];
  const unknown = scene.buildScene(desks({ coding: { items: [run('unknown', 'r', null, { action: { kind: 'dance', text: 'secret' } })] } })).rooms[0].clusters.coding.people[0];
  assert.strictEqual(plain.action, null); assert.strictEqual(unknown.action, null);
  assert.deepStrictEqual(action.action, { kind: 'edit', text: 'Editing scene.js' });
});

test('remaining seat stays and vacated seat is reusable', () => {
  const now = Date.parse('2026-01-01T00:00:00Z');
  const first = scene.buildScene(desks({ coding: { items: [run('persist-a', 'persist-r'), run('persist-b', 'persist-r')] } }), now);
  const second = scene.buildScene(desks({ coding: { items: [run('persist-b', 'persist-r')] } }), now);
  assert.deepStrictEqual(second.rooms[0].clusters.coding.people[0].seat, first.rooms[0].clusters.coding.people.find((item) => item.id === 'persist-b').seat);
  assert.strictEqual(second.rooms[0].clusters.coding.seats.length, 1);
  const third = scene.buildScene(desks({ coding: { items: [run('persist-b', 'persist-r'), run('persist-c', 'persist-r')] } }), now);
  assert.strictEqual(new Set(third.rooms[0].clusters.coding.people.map((item) => item.seat.x + ':' + item.seat.z)).size, 2);
});

test('working PM is working and PM seats are unique with overflow', () => {
  const items = Array.from({ length: 6 }, (_, index) => ({ id: 'pm-' + index, repo: 'pm-r', state: 'working' }));
  const model = scene.buildScene(desks({ pm: { items } })); const room = model.rooms[0];
  assert.strictEqual(room.pm[0].state, 'working'); assert.strictEqual(room.pm[0].pose, 'work');
  assert.strictEqual(room.pm.length, 4); assert.strictEqual(room.pmOverflow, 2);
  assert.strictEqual(new Set(room.pm.map((item) => item.seat.x + ':' + item.seat.z)).size, 4);
  assert.deepStrictEqual(model.statusStrip, { asking: 0, working: 4, failed: 0 });
});

test('finished is omitted and failed persists until opened', () => {
  const now = Date.parse('2026-01-01T00:10:00Z');
  const finished = { id: 'finished-fix', repo: 'finish-r', status: 'done', ended: '2026-01-01T00:09:30Z' };
  assert.strictEqual(scene.buildScene(desks({ coding: { items: [finished] } }), now).rooms.length, 0);
  const failed = { id: 'failed-fix', repo: 'failed-r', status: 'killed', ended: '2026-01-01T00:09:00Z' };
  assert.strictEqual(scene.buildScene(desks({ coding: { items: [failed] } }), now).statusStrip.failed, 1);
  scene.openRun(failed.id);
  assert.strictEqual(scene.buildScene(desks({ coding: { items: [failed] } }), now).rooms.length, 0);
});

test('strip counts drawn people and failed-only room', () => {
  const items = Array.from({ length: 6 }, (_, i) => run('drawn-' + i, 'draw-r'));
  const failed = { id: 'only-failed', repo: 'failed-only-r', status: 'killed', ended: new Date().toISOString() };
  const model = scene.buildScene(desks({ coding: { items }, review: { items: [failed] } }));
  assert.strictEqual(model.rooms.find((room) => room.id === 'failed-only-r').clusters.review.people[0].failed, true);
  assert.strictEqual(model.statusStrip.working, 4);
  assert.strictEqual(model.statusStrip.failed, 1);
});

test('failed runs are prioritised into four unique visible seats', () => {
  const now = Date.parse('2026-01-01T01:00:00Z');
  const active = Array.from({ length: 4 }, (_, index) => run('active-' + index, 'busy-r', null, { started: '2026-01-01T00:0' + index + ':00Z' }));
  const failed = run('failed-last', 'busy-r', null, { status: 'killed', ended: '2026-01-01T00:59:00Z', started: '2025-01-01T00:00:00Z', pendingAsk: 'stale' });
  const cluster = scene.buildScene(desks({ coding: { items: active.concat(failed) } }), now).rooms[0].clusters.coding;
  assert.ok(cluster.people.some((item) => item.id === 'failed-last' && item.pose === 'idle' && item.state === 'failed'));
  assert.strictEqual(cluster.overflow, 1);
  assert.strictEqual(new Set(cluster.people.map((item) => item.seat.x + ':' + item.seat.z)).size, 4);
});

test('ended pending ask is not rendered as waiting', () => {
  const ended = run('ended-ask', 'r', null, { status: 'done', ended: new Date().toISOString(), pendingAsk: 'stale question' });
  const model = scene.buildScene(desks({ coding: { items: [ended] } }));
  assert.strictEqual(model.rooms.length, 0); assert.deepStrictEqual(model.statusStrip, { asking: 0, working: 0, failed: 0 });
});

test('tag line and tooltip truncation data', () => {
  const model = scene.buildScene(desks({ coding: { items: [run('tag-fix', 'tag-r', null, { elapsedMs: 480000, capMinutes: 10, action: { kind: 'ask', text: 'x'.repeat(100) } })] } }));
  const person = model.rooms[0].clusters.coding.people[0];
  assert.strictEqual(person.tagColour, '#f0883e');
  assert.strictEqual(person.action.kind, 'ask');
  assert.match(fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8'), /slice\(0, 60\)/);
});

test('status chip cycles with the current index', () => {
  const html = extension.officeHtml3d('n', 'csp', 'bundle.js');
  assert.match(html, /office3dFocus\(kind,cycles\[kind\]\);cycles\[kind\]=/);
});

test('scene caps rooms and seats', () => {
  const many = Array.from({ length: 8 }, (_, i) => run('r' + i, 'repo-' + i));
  let model = scene.buildScene(desks({ coding: { items: many } })); assert.strictEqual(model.rooms.length, 6); assert.strictEqual(model.overflowRooms, 2);
  model = scene.buildScene(desks({ coding: { items: Array.from({ length: 6 }, (_, i) => run('x' + i, 'r')) } }));
  assert.strictEqual(model.rooms[0].clusters.coding.people.length, 4); assert.strictEqual(model.rooms[0].clusters.coding.overflow, 2);
});

test('scene key changes only on visible change', () => {
  const input = desks({ coding: { items: [run('a', 'r', null, { elapsedMs: 1 })] } });
  const one = scene.buildScene(input, 1); input[1].items[0].elapsedMs = 2001; const two = scene.buildScene(input, 999); assert.strictEqual(one.key, two.key);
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

test('seat transform aligns an animated hip to the measured chair surface', () => {
  assert.deepStrictEqual(scene.seatTransform({ x: 4, y: 0.87, z: 2 }, { x: 0.2, y: 0.55, z: -0.1 }), { x: 3.8, y: 0.31999999999999995, z: 2.1 });
});

test('seat hip placement completes with a fake animated character', () => {
  const fake = { position: { x: 1, y: 0, z: 2 }, angle: null };
  const result = scene.placeSeatedCharacter({
    face(angle) { fake.angle = angle; },
    hip() { return { x: fake.position.x + 0.2, y: fake.position.y + 0.55, z: fake.position.z - 0.1 }; },
    move(delta) { fake.position.x += delta.x; fake.position.y += delta.y; fake.position.z += delta.z; }
  }, { centre: { x: 4, y: 0.87, z: 3 }, facing: { x: 0, z: -1 } });
  assert.strictEqual(result.angle, Math.PI);
  assert.deepStrictEqual(fake.position, { x: 3.8, y: 0.31999999999999995, z: 3.1 });
});

test('camera framing looks from the three-quarter front at the box centre', () => {
  const frame = scene.cameraFrame({ min: { x: -6.5, y: 0, z: -5 }, max: { x: 21.5, y: 4.8, z: 8 } }, 1.6, 48, false);
  assert.deepStrictEqual(frame.target, { x: 7.5, y: 2.4, z: 1.5 });
  assert.ok(frame.position.x > frame.target.x && frame.position.y > frame.target.y && frame.position.z < frame.target.z);
  const look = { x: frame.target.x - frame.position.x, y: frame.target.y - frame.position.y, z: frame.target.z - frame.position.z };
  assert.ok(Math.abs((frame.position.x + look.x) - frame.target.x) < 1e-9);
  assert.ok(Math.abs((frame.position.y + look.y) - frame.target.y) < 1e-9);
  assert.ok(Math.abs((frame.position.z + look.z) - frame.target.z) < 1e-9);
});

test('renderer readiness becomes true after a successful scene swap', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.strictEqual((source.match(/window\.office3dReady = false/g) || []).length, 1);
  assert.match(source, /world\.add\(candidate\.root\)[\s\S]*window\.office3dReady = true/);
  assert.doesNotMatch(source, /requestRebuild\(model\) \{[\s\S]{0,160}office3dReady = false/);
  assert.match(source, /catch\(\(error\) => \{ console\.error\('office3d rebuild failed', error\)/);
  assert.doesNotMatch(source, /window\.office3dReady = true;\s*$/);
});

test('renderer frames only when room set changes and focus uses world coordinates', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.match(source, /nextRoomSet !== currentRoomSet\) frameContent/);
  assert.match(source, /target\.parent\.localToWorld\(localPoint\)/);
  assert.match(source, /cameraFlight = null; controls\.enabled = true; disposeState/);
});

test('PM renderer uses both seat x and z and failed uses idle clip', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.match(source, /deskX = person\.seat\.x, deskZ = -3\.5 \+ person\.seat\.z/);
  assert.doesNotMatch(source, /typists|UpperArmL|finished/);
  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/media/assets/manifest.json'), 'utf8'));
  assert.ok(manifest.models.character.clips.idle);
});

test('status strip contains exactly asking working and failed chips', () => {
  const html = extension.officeHtml3d('n', 'csp', 'bundle.js');
  assert.match(html, /\['asking','working','failed'\]/); assert.doesNotMatch(html, /Vừa xong|finished/);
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
  assert.deepStrictEqual(scene.assetPlan(manifest), { desk: 'kenney/desk.glb', chair: 'kenney/chairDesk.glb', computer: 'kenney/computerScreen.glb', plant: 'kenney/pottedPlant.glb', board: null, character: 'character.glb' });
  assert.strictEqual(scene.assetPlan({ models: { desk: { file: 42 } } }).desk, null);
});

test('assetPlacement defaults', () => {
  assert.deepStrictEqual(scene.assetPlacement({}).desk, { scale: 0.8, offset: [0, 0, 0], rotationY: 0 });
});

test('assetPlacement accepts valid values', () => {
  assert.deepStrictEqual(scene.assetPlacement({ models: { desk: { scale: 2.4, offset: [1, 2, 3], rotationY: 0.5 } } }).desk, { scale: 2.4, offset: [1, 2, 3], rotationY: 0.5 });
});

test('assetPlacement invalid fields fall back independently', () => {
  const value = scene.assetPlacement({ models: { desk: { scale: 0, offset: [1, 2], rotationY: 'bad' }, chair: { scale: 2, offset: [1, 2, 3], rotationY: -1 } } });
  assert.deepStrictEqual(value.desk, { scale: 0.8, offset: [0, 0, 0], rotationY: 0 });
  assert.deepStrictEqual(value.chair, { scale: 2, offset: [1, 2, 3], rotationY: -1 });
});

test('manifest files exist and every Kenney model is referenced', () => {
  const assetDir = path.join(__dirname, '../extension/media/assets');
  const manifest = JSON.parse(fs.readFileSync(path.join(assetDir, 'manifest.json'), 'utf8'));
  const referenced = new Set(Object.values(manifest.models).map((entry) => entry.file));
  for (const entry of Object.values(manifest.models)) assert.ok(fs.existsSync(path.join(assetDir, entry.file)));
  for (const name of fs.readdirSync(path.join(assetDir, 'kenney'))) if (name.endsWith('.glb')) assert.ok(referenced.has('kenney/' + name));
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

test('office3d build is reproducible', async (t) => {
  let build;
  try { build = require('../office3d/build.js'); }
  catch (error) {
    if (error && error.code === 'MODULE_NOT_FOUND' && /(?:^|[\\/])esbuild|Cannot find module ['"]esbuild['"]/.test(error.message || '')) { t.skip('esbuild not installed (cd office3d && npm install)'); return; }
    throw error;
  }
  const out = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'office3d-')), 'bundle.js'); await build(out);
  // Compare hashes: deepStrictEqual on two ~700 KB buffers builds a multi-GB diff when they differ.
  const sha = (file) => require('crypto').createHash('sha256').update(fs.readFileSync(file)).digest('hex');
  assert.strictEqual(sha(out), sha(path.join(__dirname, '../extension/media/office3d.js')), 'extension/media/office3d.js is stale: run (cd office3d && node build.js)');
});

test('3d toggle checks the synchronous loaded flag, not async scene readiness', () => {
  const fs = require('node:fs');
  const ext = fs.readFileSync(require('node:path').join(__dirname, '..', 'extension', 'extension.js'), 'utf8');
  const main = fs.readFileSync(require('node:path').join(__dirname, '..', 'office3d', 'src', 'main.js'), 'utf8');
  assert.match(ext, /script\.onload=\(\)=>\{if\(!window\.office3dLoaded\)failed\(\)\}/);
  assert.match(main, /^window\.office3dLoaded = true;/m);
});
