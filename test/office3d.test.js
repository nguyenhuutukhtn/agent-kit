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
async function realGlb(file) {
  const THREE = await import('../office3d/node_modules/three/build/three.module.js');
  const { GLTFLoader } = await import('../office3d/node_modules/three/examples/jsm/loaders/GLTFLoader.js');
  const data = fs.readFileSync(path.join(__dirname, '..', file));
  const loader = new GLTFLoader();
  const gltf = await new Promise((resolve, reject) => loader.parse(data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength), '', resolve, reject));
  return { THREE, gltf };
}
function nodeNamed(root, name) { let found; root.traverse((node) => { if (!found && node.name === name) found = node; }); return found; }
function freezeAnimation(THREE, root, clip, time) {
  const mixer = new THREE.AnimationMixer(root); const action = mixer.clipAction(clip); action.play(); action.time = time; action.paused = true; mixer.update(0); root.updateWorldMatrix(true, true); return mixer;
}
function scaledCentredBounds(THREE, gltf, scale, yOffset) {
  const root = gltf.scene.clone(true); root.scale.setScalar(scale); root.updateMatrixWorld(true);
  const raw = new THREE.Box3().setFromObject(root), centre = raw.getCenter(new THREE.Vector3());
  root.position.set(-centre.x, -raw.min.y + (yOffset || 0), -centre.z); root.updateMatrixWorld(true);
  return { root, bounds: new THREE.Box3().setFromObject(root) };
}
function placedModel(THREE, gltf, placement, meshOffsets) {
  const object = gltf.scene.clone(true);
  object.traverse((node) => { const move = meshOffsets && meshOffsets[node.name]; if (move) node.position.add(new THREE.Vector3(move[0], move[1], move[2])); });
  object.scale.setScalar(placement.scale); object.updateWorldMatrix(true, true); const bounds = new THREE.Box3().setFromObject(object), centre = bounds.getCenter(new THREE.Vector3());
  object.position.set(-centre.x, -bounds.min.y, -centre.z); const root = new THREE.Group(); root.add(object); root.position.set(...(placement.offset || [0, 0, 0])); root.rotation.y = placement.rotationY || 0; return root;
}
async function realSeatedTypingFixture() {
  const characterAsset = await realGlb('extension/media/assets/character.glb'); const THREE = characterAsset.THREE;
  const [deskAsset, chairAsset, screenAsset, keyboardAsset] = await Promise.all(['desk.glb', 'chairDesk.glb', 'computerScreen.glb', 'computerKeyboard.glb'].map((file) => realGlb('extension/media/assets/kenney/' + file)));
  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/media/assets/manifest.json'), 'utf8')), models = manifest.models;
  const room = stressRoom(), slot = scene.layoutRoom(room).stations[0], group = new THREE.Group();
  const desk = placedModel(THREE, deskAsset.gltf, models.desk); desk.position.x += slot.desk.x; desk.position.z += slot.desk.z;
  const chair = placedModel(THREE, chairAsset.gltf, models.chair, models.chair.meshOffsets); chair.position.x += slot.chair.x; chair.position.z += slot.chair.z;
  const screen = placedModel(THREE, screenAsset.gltf, models.computer); screen.position.x += slot.desk.x; screen.position.z += slot.desk.z;
  group.add(desk, chair, screen); group.updateWorldMatrix(true, true);
  const keys = scaledCentredBounds(THREE, keyboardAsset.gltf, models.keyboard.scale), deskBounds = new THREE.Box3().setFromObject(desk), monitorBounds = new THREE.Box3().setFromObject(screen);
  const keyboard = scene.deskAccessoryPlacement({ deskTopHeight: deskBounds.max.y, deskFootprint: deskBounds, monitorFootprint: monitorBounds, keyboardFootprint: keys.bounds, seatX: slot.chair.x });
  const root = characterAsset.gltf.scene.clone(true); root.scale.setScalar(0.42); const sitting = THREE.AnimationClip.findByName(characterAsset.gltf.animations, models.character.clips.work);
  freezeAnimation(THREE, root, sitting, sitting.duration * models.character.workTime); scene.applyTypingReach(THREE, root, models.character.typing);
  root.position.set(slot.chair.x, 0, slot.chair.z); root.rotation.y = Math.PI; group.add(root); root.updateWorldMatrix(true, true);
  const seat = scene.chairSeatLayout(THREE, chair, desk);
  scene.placeSeatedCharacter({ face(angle) { root.rotation.y = angle; root.updateWorldMatrix(true, true); }, hip() { return nodeNamed(root, 'Hips').getWorldPosition(new THREE.Vector3()); }, move(delta) { root.position.add(delta); root.updateWorldMatrix(true, true); } }, seat);
  const bases = new Map(scene.CHARACTER_BONES.map((name) => [name, nodeNamed(root, name).quaternion.clone()]));
  return { THREE, root, bases, keyboard, keyboardBounds: keys.bounds, deskBounds, typing: models.character.typing };
}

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
  assert.strictEqual(person.failed, true); assert.strictEqual(person.finished, false); assert.strictEqual(person.pose, 'idle');
  assert.deepStrictEqual(model.statusStrip, { asking: 0, working: 0, finished: 0, failed: 1 });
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
  assert.deepStrictEqual(capped.statusStrip, { asking: 0, working: 4, finished: 0, failed: 0 });
  const model = scene.buildScene(desks({
    pm: { items: [{ repo: 'r', state: 'waiting-user', pendingAsk: 'help' }] },
    coding: { items: [run('work', 'r')] },
    review: { items: [run('bad', 'r', null, { status: 'killed', ended: new Date().toISOString() })] }
  }));
  assert.deepStrictEqual(model.statusStrip, { asking: 1, working: 1, finished: 0, failed: 1 });
});

test('action optional', () => {
  const plain = scene.buildScene(desks({ coding: { items: [run('plain', 'r')] } })).rooms[0].clusters.coding.people[0];
  const action = scene.buildScene(desks({ coding: { items: [run('action', 'r', null, { action: { kind: 'edit', text: 'Editing scene.js' } })] } })).rooms[0].clusters.coding.people[0];
  const unknown = scene.buildScene(desks({ coding: { items: [run('unknown', 'r', null, { action: { kind: 'dance', text: 'secret' } })] } })).rooms[0].clusters.coding.people[0];
  assert.strictEqual(plain.action, null); assert.strictEqual(unknown.action, null);
  assert.deepStrictEqual(action.action, { kind: 'edit', text: 'Editing scene.js' });
});

test('seat stays and seat persists for a grace period after its person leaves', () => {
  const now = Date.parse('2026-01-01T00:00:00Z');
  const seats = (items, at) => scene.buildScene(desks({ coding: { items } }), at).rooms[0].clusters.coding;
  const first = seats([run('persist-a', 'persist-r'), run('persist-b', 'persist-r')], now);
  // "seat stays": removing one person leaves the other on exactly their old chair.
  const second = seats([run('persist-b', 'persist-r')], now);
  assert.deepStrictEqual(second.people[0].seat, first.people.find((item) => item.id === 'persist-b').seat);
  assert.strictEqual(second.seats.length, 1);
  // "seat persists": the vacated desk is still drawn during the grace period, and a new arrival
  // is not silently packed onto it.
  assert.strictEqual(second.desks.length, 2);
  const third = seats([run('persist-b', 'persist-r'), run('persist-c', 'persist-r')], now + 2000);
  assert.strictEqual(new Set(third.people.map((item) => item.seat.x + ':' + item.seat.z)).size, 2);
  assert.ok(third.people.find((item) => item.id === 'persist-c'));
  // A grace period of at least two refreshes: 10 s later the free slot is genuinely reusable.
  const late = seats([run('persist-b', 'persist-r'), run('persist-c', 'persist-r')], now + 11000);
  assert.strictEqual(late.people.length, 2);
  assert.strictEqual(new Set(late.people.map((item) => item.seat.x + ':' + item.seat.z)).size, 2);
  assert.strictEqual(late.desks.length, 2);
});

test('a refreshed poll does not hand a gone person seat to a newcomer', () => {
  const now = Date.parse('2026-01-01T03:00:00Z');
  const first = scene.buildScene(desks({ coding: { items: [run('blip-a', 'blip-r'), run('blip-b', 'blip-r')] } }), now);
  const held = first.rooms[0].clusters.coding.people.find((item) => item.id === 'blip-a').seat;
  // One refresh where blip-a is momentarily absent must not renumber blip-b or give blip-a's chair away.
  const gap = scene.buildScene(desks({ coding: { items: [run('blip-b', 'blip-r')] } }), now + 2000);
  assert.deepStrictEqual(gap.rooms[0].clusters.coding.people[0].seat, first.rooms[0].clusters.coding.people.find((item) => item.id === 'blip-b').seat);
  const back = scene.buildScene(desks({ coding: { items: [run('blip-a', 'blip-r'), run('blip-b', 'blip-r'), run('blip-c', 'blip-r')] } }), now + 4000);
  assert.deepStrictEqual(back.rooms[0].clusters.coding.people.find((item) => item.id === 'blip-a').seat, held);
  assert.strictEqual(new Set(back.rooms[0].clusters.coding.people.map((item) => item.seat.x + ':' + item.seat.z)).size, 3);
});

test('two PMs get different seats and overflow is reported', () => {
  const items = Array.from({ length: 6 }, (_, index) => ({ id: 'pm-' + index, repo: 'pm-r', state: 'working' }));
  const model = scene.buildScene(desks({ pm: { items } })); const room = model.rooms[0];
  assert.strictEqual(room.pm[0].state, 'working'); assert.strictEqual(room.pm[0].pose, 'work');
  assert.strictEqual(room.pm.length, 4); assert.strictEqual(room.pmOverflow, 2);
  assert.strictEqual(new Set(room.pm.map((item) => item.seat.x + ':' + item.seat.z)).size, 4);
  assert.notDeepStrictEqual(room.pm[0].seat, room.pm[1].seat);
  assert.deepStrictEqual(model.statusStrip, { asking: 0, working: 4, finished: 0, failed: 0 });
});

test('just finished stays 60 seconds with a check then leaves, and failed persists', () => {
  const ended = '2026-01-01T00:09:30Z';
  const finished = { id: 'finished-fix', repo: 'finish-r', status: 'done', ended };
  const at = (ms) => Date.parse(ended) + ms;
  // Just finished: green check state for ~60 s, counted in its own strip chip.
  const live = scene.buildScene(desks({ coding: { items: [finished] } }), at(10000));
  const person = live.rooms[0].clusters.coding.people[0];
  assert.strictEqual(person.state, 'finished'); assert.strictEqual(person.finished, true);
  assert.strictEqual(person.pose, 'work'); assert.strictEqual(person.failed, false);
  assert.deepStrictEqual(live.statusStrip, { asking: 0, working: 0, finished: 1, failed: 0 });
  // ... then only the desk stays: the person is gone, the furniture is not re-packed away.
  const gone = scene.buildScene(desks({ coding: { items: [finished] } }), at(61000));
  assert.deepStrictEqual(gone.rooms[0].clusters.coding.people, []);
  assert.strictEqual(gone.rooms[0].clusters.coding.desks.length, 1);
  assert.deepStrictEqual(gone.statusStrip, { asking: 0, working: 0, finished: 0, failed: 0 });
  // "failed persists": a killed run shows until it is opened, and opening it clears the room.
  const failed = { id: 'failed-fix', repo: 'failed-r', status: 'killed', ended: '2026-01-01T00:09:00Z' };
  const now = Date.parse('2026-01-01T00:10:00Z');
  assert.strictEqual(scene.buildScene(desks({ coding: { items: [failed] } }), now).statusStrip.failed, 1);
  scene.openRun(failed.id, failed, now);
  const dismissed = scene.buildScene(desks({ coding: { items: [failed] } }), now);
  assert.deepStrictEqual(dismissed.rooms[0].clusters.coding.people, []);
  assert.strictEqual(dismissed.statusStrip.failed, 0);
});

test('a run clicked while running still shows its failure when it is later killed', () => {
  const now = Date.parse('2026-01-02T00:10:00Z');
  const running = run('clicked-running', 'click-r', null, { started: '2026-01-02T00:00:00Z' });
  // The user clicks the person while the run is still working: this must not dismiss anything.
  scene.openRun(running.id, running, now);
  assert.strictEqual(scene.buildScene(desks({ coding: { items: [running] } }), now).rooms.length, 1);
  const killed = Object.assign({}, running, { status: 'killed: cap', ended: '2026-01-02T00:09:00Z' });
  const model = scene.buildScene(desks({ coding: { items: [killed] } }), now);
  const person = model.rooms[0].clusters.coding.people[0];
  assert.strictEqual(person.failed, true);
  assert.deepStrictEqual(model.statusStrip, { asking: 0, working: 0, finished: 0, failed: 1 });
  // Only a click on the already-failed run dismisses it.
  scene.openRun(killed.id, killed, now);
  const dismissed = scene.buildScene(desks({ coding: { items: [killed] } }), now);
  assert.deepStrictEqual(dismissed.rooms[0].clusters.coding.people, []);
  assert.deepStrictEqual(dismissed.statusStrip, { asking: 0, working: 0, finished: 0, failed: 0 });
});

test('strip counts drawn people and failed-only room', () => {
  const now = Date.parse('2026-01-03T00:00:00Z');
  const items = Array.from({ length: 6 }, (_, i) => run('drawn-' + i, 'draw-r', null, { started: '2026-01-02T23:5' + i + ':00Z' }));
  const failed = { id: 'only-failed', repo: 'failed-only-r', status: 'killed', ended: '2026-01-02T23:59:00Z' };
  const model = scene.buildScene(desks({ coding: { items }, review: { items: [failed] } }), now);
  const onlyRoom = model.rooms.find((room) => room.id === 'failed-only-r');
  assert.strictEqual(onlyRoom.clusters.review.people[0].failed, true);
  assert.strictEqual(onlyRoom.clusters.review.people.length, 1);
  // Drawn people, not the six queued runs: the cluster cap is what the chips count.
  assert.strictEqual(model.rooms.find((room) => room.id === 'draw-r').clusters.coding.people.length, 4);
  assert.strictEqual(model.statusStrip.working, 4);
  assert.strictEqual(model.statusStrip.failed, 1);
  assert.strictEqual(model.statusStrip.finished, 0);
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
  const person = model.rooms[0].clusters.coding.people[0];
  // The run just finished, so it lingers as "Vừa xong" — never with a stale question bubble.
  assert.strictEqual(person.state, 'finished'); assert.strictEqual(person.pose, 'work'); assert.strictEqual(person.bubble, null);
  assert.deepStrictEqual(model.statusStrip, { asking: 0, working: 0, finished: 1, failed: 0 });
});

test('tag line and tooltip truncation share one sanitiser', () => {
  const model = scene.buildScene(desks({ coding: { items: [run('tag-fix', 'tag-r', null, { elapsedMs: 480000, capMinutes: 10, action: { kind: 'ask', text: 'x'.repeat(100) } })] } }));
  const person = model.rooms[0].clusters.coding.people[0];
  assert.strictEqual(person.tagColour, '#f0883e');
  assert.strictEqual(person.action.kind, 'ask');
  // tag line 2 without model/cap keeps its shape: agent · elapsed only.
  assert.deepStrictEqual([person.agent, person.model, person.capMinutes], ['codex', undefined, 10]);
  assert.strictEqual(scene.shortText('codex · ' + 'x'.repeat(100), 60).length, 60);
  assert.match(scene.shortText('codex · ' + 'x'.repeat(100), 60), /…$/);
  // Both untrusted sinks strip control characters/newlines before the cap; the renderer must use that helper.
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.match(source, /scenePolicy\.actionTooltip\(data\)/);
  assert.doesNotMatch(source, /replace\(\/\[\\u0000-\\u001f\\u007f\]\/g/);
  assert.strictEqual(scene.shortText('a\u0000b\nc', 60), 'a b c');
  assert.strictEqual(scene.sanitizeText('  x\u0007\ty  '), 'x y');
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

// Rebuild key ignores action: two scenes differing only in what the worker is doing must share a key, so the
// renderer patches the icon/tooltip in place instead of replaying every async furniture load.
test('rebuild key ignores action while the people keep their seats', () => {
  scene.resetSceneState();
  const input = desks({ coding: { items: [run('key-action', 'key-r', null, { model: 'deepseek-v4.1-flash', effort: 'high', capMinutes: 45, action: { kind: 'run', text: '$ npm test' } })] } });
  const first = scene.buildScene(input, 1000);
  input[1].items[0].action = { kind: 'read', text: '$ rg -n openRun extension/scene.js' };
  input[1].items[0].elapsedMs = 90000;
  const second = scene.buildScene(input, 9000);
  assert.strictEqual(second.key, first.key);
  // Same key means the renderer must not rebuild: it patches from the new model, on the same seat.
  assert.deepStrictEqual(second.rooms[0].clusters.coding.people[0].seat, first.rooms[0].clusters.coding.people[0].seat);
  assert.notDeepStrictEqual(second.rooms[0].clusters.coding.people[0].action, first.rooms[0].clusters.coding.people[0].action);
  scene.resetSceneState();
  // A visible change (a pending ask) still forces a rebuild.
  input[1].items[0].pendingAsk = 'ship it?';
  assert.notStrictEqual(scene.buildScene(input, 9000).key, first.key);
});

// The in-place patch is a pure plan (scene.actionPatch), so these assert behaviour, not source text. One
// regex smoke check below keeps the renderer wired to it.
test('action patch hides then shows the icon across null to run to null', () => {
  scene.resetSceneState();
  const path = (action) => scene.buildScene(desks({ coding: { items: [run('patch-null', 'patch-r', null, { action }) ] } }), 1000);
  const drawn = [{ id: 'patch-null' }];
  // null -> run: a run that starts acting after the build must gain an icon without a rebuild.
  const started = scene.actionPatch(path({ kind: 'run', text: '$ npm test' }), drawn);
  assert.strictEqual(started.length, 1);
  assert.strictEqual(started[0].kind, 'run');
  assert.match(started[0].tooltip, /patch-null · \$ npm test/);
  // run -> read: same key path, the glyph follows the newest row.
  assert.strictEqual(scene.actionPatch(path({ kind: 'read', text: '$ rg -n x .' }), drawn)[0].kind, 'read');
  // run -> null (the ask is answered and the run goes quiet): the icon must be hidden and the tooltip cleared.
  const ended = scene.actionPatch(path(null), drawn);
  assert.strictEqual(ended[0].kind, null);
  assert.strictEqual(ended[0].tooltip, '');
  scene.resetSceneState();
});

test('tag stays live while the rebuild key is equal: 40/45 min text and colour change', () => {
  scene.resetSceneState();
  const input = desks({ coding: { items: [run('live-tag', 'live-r', null, { agent: 'deepseek', model: 'deepseek-v4.1-flash', effort: 'high', capMinutes: 45, elapsedMs: 40 * 60000 })] } });
  const early = scene.buildScene(input, 1000);
  const person = early.rooms[0].clusters.coding.people[0];
  const before = scene.actionPatch(early, [person])[0];
  assert.strictEqual(before.tagText, 'deepseek · deepseek-v4.1-flash · high · 40m / 45m');
  assert.strictEqual(before.tagColour, '#f0883e');
  // Same key (only the clock moved), a fresh poll must still produce the new text and keep it orange.
  input[1].items[0].elapsedMs = 44 * 60000;
  const late = scene.buildScene(input, 9000);
  assert.strictEqual(late.key, early.key);
  const after = scene.actionPatch(late, [person])[0];
  assert.strictEqual(after.tagText, 'deepseek · deepseek-v4.1-flash · high · 44m / 45m');
  assert.notStrictEqual(after.tagText, before.tagText);
  assert.strictEqual(after.tagColour, '#f0883e');
  // Below 80 % of the cap the tag keeps the agent colour, so the colour transition is real.
  input[1].items[0].elapsedMs = 10 * 60000;
  const quietScene = scene.buildScene(input, 9000);
  const quiet = scene.actionPatch(quietScene, [person])[0];
  assert.strictEqual(quiet.tagColour, '#3794ff');
  assert.notStrictEqual(quiet.tagColour, after.tagColour);
  // Crossing 80 % of the cap (10 min -> 40 min) changes the colour without changing the rebuild key.
  assert.strictEqual(quietScene.key, early.key);
  scene.resetSceneState();
});

test('action patch is wired to the renderer and the tag sprites are redrawable', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  // Smoke check only; the behaviour is covered above and in scene.js.
  assert.match(source, /incoming\.key === currentKey\) \{ refreshActions\(incoming\); return; \}/);
  assert.match(source, /for \(const entry of scenePolicy\.actionPatch\(model, drawn\)\)/);
  assert.match(source, /tagCompact\) root\.userData\.tagCompact\.userData\.draw/);
  assert.match(source, /ACTION_GLYPHS = \{ run: '▶', edit: '✎', read: '●', ask: '\?' \}/);
  // The badge canvas is square and its glyph is not drawn into a wide bar.
  assert.match(source, /function actionSprite\(kind\) \{\s*const c = document\.createElement\('canvas'\); c\.width = 128; c\.height = 128;/);
  assert.match(source, /sprite\.scale\.set\(0\.45, 0\.45, 1\)/);
  assert.match(source, /offset: 0\.3, beside: \(\) => visibleTag\(object\)/);
});

test('tooltip caps the action text before prefixing the tag', () => {
  const long = 'x'.repeat(200);
  const person = { id: 'tip', tag: 'AK-1', action: { kind: 'run', text: long } };
  const tooltip = scene.actionTooltip(person);
  assert.ok(tooltip.startsWith('AK-1 · '), tooltip.slice(0, 20));
  assert.strictEqual(tooltip, 'AK-1 · ' + scene.shortText(long, 60));
  // 60 chars of action survive intact; only the prefix sits outside the cap.
  assert.strictEqual(scene.actionTooltip(person).length, 'AK-1 · '.length + 60);
  assert.match(tooltip, /…$/);
  assert.strictEqual(scene.actionTooltip({ tag: 'AK-1', action: null }), '');
});

test('scene lobby board counts running and asking per agent', () => {
  const model = scene.buildScene(desks({ coding: { items: [run('a', 'r'), run('b', 'r', null, { pendingAsk: 'q' })] }, review: { items: [run('d', 'r', null, { agent: 'deepseek' })] }, user: { state: 'waiting-user', items: [{ title: 'x' }] } }));
  assert.deepStrictEqual(model.lobby, { board: [{ agent: 'codex', running: 2, asking: 1 }, { agent: 'deepseek', running: 1, asking: 0 }], user: { waiting: true, count: 1 } });
});

test('frame budget caps animation at 15 fps and redraws when unfocused', () => {
  assert.strictEqual(scene.framePolicy({ visible: false, dirty: true }), 'skip');
  assert.strictEqual(scene.framePolicy({ visible: true, focused: false, dirty: true }), 'render');
  assert.strictEqual(scene.framePolicy({ visible: true, focused: false, animating: true, lastFrameAt: 0, now: 100 }), 'skip');
  assert.strictEqual(scene.framePolicy({ visible: true, focused: false, animating: true, lastFrameAt: 90, now: 100 }), 'skip');
  assert.strictEqual(scene.framePolicy({ visible: true, focused: true, animating: true, lastFrameAt: 90, now: 100 }), 'skip');
  assert.strictEqual(scene.framePolicy({ visible: true, focused: true, animating: true, lastFrameAt: 0, now: 100 }), 'render');
  assert.strictEqual(scene.framePolicy({ visible: true, focused: true, animating: true, lastFrameAt: 0, now: 34 }), 'skip');
  assert.strictEqual(scene.framePolicy({ visible: true, focused: true, animating: true, lastFrameAt: 0, now: 67 }), 'render');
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
  const bounds = { min: { x: -6.5, y: 0, z: -5 }, max: { x: 21.5, y: 4.8, z: 8 } };
  const frame = scene.cameraFrame(bounds, 1.6, 48, false), close = scene.cameraFrame(bounds, 1.6, 48, true);
  assert.deepStrictEqual(frame.target, { x: 7.5, y: 2.4, z: 1.5 });
  assert.ok(frame.position.x > frame.target.x && frame.position.y > frame.target.y && frame.position.z < frame.target.z);
  const look = { x: frame.target.x - frame.position.x, y: frame.target.y - frame.position.y, z: frame.target.z - frame.position.z };
  assert.ok(Math.abs((frame.position.x + look.x) - frame.target.x) < 1e-9);
  assert.ok(Math.abs((frame.position.y + look.y) - frame.target.y) < 1e-9);
  assert.ok(Math.abs((frame.position.z + look.z) - frame.target.z) < 1e-9);
  assert.ok(close.distance < frame.distance);
});

test('renderer readiness becomes true after a successful scene swap', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.strictEqual((source.match(/window\.office3dReady = false/g) || []).length, 1);
  assert.match(source, /world\.add\(candidate\.root\)[\s\S]*window\.office3dReady = true/);
  assert.doesNotMatch(source, /requestRebuild\(model\) \{[\s\S]{0,160}office3dReady = false/);
  assert.match(source, /catch\(\(error\) => \{ console\.error\('office3d rebuild failed', error\)/);
  assert.doesNotMatch(source, /window\.office3dReady = true;\s*$/);
});

test('renderer reframes on room-set, count or floor growth and focus uses world coordinates', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.match(source, /const gridGrew = grid\.width > currentGridWidth \|\| grid\.depth > currentGridDepth/);
  assert.match(source, /model\.rooms\.length > currentRoomCount \|\| gridGrew\)\) frameContent/);
  assert.match(source, /controls\.maxDistance = Math\.max\(controls\.minDistance, frame\.distance \* 1\.2\)/);
  assert.match(source, /target\.parent\.localToWorld\(localPoint\)/);
  assert.match(source, /cameraFlight = null; controls\.enabled = true; disposeState/);
});

test('working pose types with per-frame UpperArm and LowerArm motion only while working', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.match(source, /scenePolicy\.layoutRoom\(room\)/);
  // Working pose = frozen Sitting clip + procedural quaternion deltas driven each frame.
  assert.match(source, /TYPING_BONES = scenePolicy\.CHARACTER_BONES/);
  assert.deepStrictEqual(scene.CHARACTER_BONES, ['UpperArmL', 'LowerArmL', 'UpperArmR', 'LowerArmR']);
  assert.strictEqual(scene.raiseHandTrack('UpperArmR.quaternion'), true);
  assert.strictEqual(scene.raiseHandTrack('UpperArm.R.quaternion'), false);
  assert.match(source, /data\.pose === 'work' && data\.state === 'working'/);
  assert.match(source, /scenePolicy\.typingPose\(animationTime \/ 1000, typing\.offset, character\.typing\)/);
  assert.match(source, /node\.quaternion\.copy\(bone\.base\)\.multiply/);
  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/media/assets/manifest.json'), 'utf8'));
  assert.ok(manifest.models.character.clips.idle);
  assert.ok(manifest.models.character.clips.work);
});

test('just finished draws a green check and a green monitor', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.match(source, /data\.state === 'finished'[^\n]*finishedSprite\(\)/);
  assert.match(source, /sprite\.scale\.set\(0\.42, 0\.42, 1\)/);
  assert.match(source, /function screenState\(failed, finished\) \{ return failed \? 0xff3f47 : finished \? 0x56d364 : 0x55b8ff; \}/);
  assert.match(source, /const glow = new THREE\.PointLight\(0x3fd65f/);
  assert.match(source, /addDesk\(state, g, slot\.desk\.x, slot\.desk\.z, slot\.chair\.x, slot\.chair\.z, !!\(person && person\.failed\), !!\(person && person\.finished\)\)/);
});

function footprintOverlap(a, b) {
  return { x: Math.min(a.maxX, b.maxX) - Math.max(a.minX, b.minX), z: Math.min(a.maxZ, b.maxZ) - Math.max(a.minZ, b.minZ) };
}
function assertLayoutClear(layout) {
  for (const item of layout.footprints) {
    assert.ok(item.minX >= layout.floor.minX && item.maxX <= layout.floor.maxX && item.minZ >= layout.floor.minZ && item.maxZ <= layout.floor.maxZ, item.stationId + ' ' + item.kind + ' outside floor');
  }
  for (let i = 0; i < layout.footprints.length; i++) for (let j = i + 1; j < layout.footprints.length; j++) {
    const a = layout.footprints[i], b = layout.footprints[j]; if (a.stationId === b.stationId) continue;
    const overlap = footprintOverlap(a, b);
    assert.ok(overlap.x <= 0.02 || overlap.z <= 0.02, a.stationId + ' ' + a.kind + ' overlaps ' + b.stationId + ' ' + b.kind);
  }
}
function stressRoom() {
  const seats = [{ x: -1.45, z: 0 }, { x: 1.45, z: 0 }, { x: -1.45, z: 2.15 }, { x: 1.45, z: 2.15 }];
  const clusters = {};
  for (const role of ['coding', 'review', 'qc', 'research']) clusters[role] = { desks: seats, seats, people: seats.map((seat, index) => ({ id: role + index, pose: 'work', seat })) };
  return { id: 'stress', pm: seats.slice(0, 3).map((seat, index) => ({ id: 'pm' + index, pose: index ? 'work' : 'raiseHand', seat })), clusters };
}

test('layout has no overlapping footprints', () => {
  const busy = JSON.parse(fs.readFileSync(path.join(__dirname, '../office3d/fixtures/busy.json'), 'utf8'));
  for (const room of busy.rooms) assertLayoutClear(scene.layoutRoom(room));
  assertLayoutClear(scene.layoutRoom(stressRoom()));
});

test('layout keeps the PM band clear', () => {
  const layout = scene.layoutRoom(stressRoom());
  for (const pm of layout.pm) for (const cluster of Object.values(layout.clusters)) for (const station of cluster.stations) {
    for (const a of pm.footprints) for (const b of station.footprints) { const overlap = footprintOverlap(a, b); assert.ok(overlap.x <= 0.02 || overlap.z <= 0.02); }
  }
});

test('room grid uses the largest floor', () => {
  const small = scene.layoutRoom({ clusters: { coding: { desks: [], people: [] }, review: { desks: [], people: [] }, qc: { desks: [], people: [] }, research: { desks: [], people: [] } }, pm: [] });
  const large = scene.layoutRoom(stressRoom()), grid = scene.roomGrid([small, large]);
  assert.strictEqual(grid.width, large.floor.width); assert.strictEqual(grid.depth, large.floor.depth);
  assert.strictEqual(grid.positions[1].x - grid.positions[0].x, grid.width + 2);
  const firstMax = grid.positions[0].x + small.floor.width / 2, secondMin = grid.positions[1].x - large.floor.width / 2;
  assert.ok(secondMin - firstMax >= 2);
});

test('lobby sits on its own floor beyond the rooms', () => {
  const floors = [scene.layoutRoom(stressRoom()).floor, scene.layoutRoom({ clusters: {}, pm: [] }).floor];
  for (let count = 1; count <= 4; count++) {
    const used = Array.from({ length: count }, (_, index) => floors[index % floors.length]), plan = scene.lobbyLayout(used), grid = plan.grid;
    assert.ok(plan.floor.minZ - grid.maxZ >= 0.5); assert.ok(plan.board.x - plan.board.width / 2 >= plan.floor.minX && plan.board.x + plan.board.width / 2 <= plan.floor.maxX);
    assert.ok(Math.abs(plan.floor.x - (grid.minX + grid.maxX) / 2) < 0.01);
    for (let index = 0; index < used.length; index++) assert.ok(plan.floor.minZ - (grid.positions[index].z + used[index].depth / 2) >= 0.5);
  }
});

test('bubble width follows text', () => {
  const short = scene.bubbleSizing('hello'), long = scene.bubbleSizing('This question deliberately uses sixty characters to fill two rows!');
  assert.notStrictEqual(short.width, long.width); assert.ok(short.width <= 1.8 && long.width <= 1.8); assert.ok(short.lines.length <= 2 && long.lines.length <= 2);
  assert.deepStrictEqual(scene.bubbleSizing('q'.repeat(60)).lines.map((line) => line.length), [30, 30]);
  for (const item of [short, long]) assert.ok(Math.abs(item.aspect - item.width / item.height) / (item.width / item.height) <= 0.01);
});

test('idle office stops rendering', () => {
  assert.strictEqual(scene.framePolicy({ visible: true, dirty: false, animating: false, now: 100, lastFrameAt: 0 }), 'skip');
  assert.strictEqual(scene.mixerIsAnimating({ officeAnimating: false }), false);
  assert.strictEqual(scene.mixerIsAnimating({ officeAnimating: true }), true);
});

test('empty office renders once', () => {
  assert.strictEqual(scene.renderGate({ built: true, framed: false }), true);
  assert.strictEqual(scene.renderGate({ built: false, framed: false }), false);
  assert.strictEqual(scene.framePolicy({ visible: scene.renderGate({ built: true, framed: false }), dirty: true }), 'render');
});

test('renderer owns lamps and animation state without three private fields', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8'), policy = fs.readFileSync(path.join(__dirname, '../extension/scene.js'), 'utf8');
  assert.doesNotMatch(source, /failureLightPool/); assert.match(source, /failed && state\.failureLightCount < 2[^\n]*new THREE\.PointLight/);
  assert.match(source, /mixer\.officeAnimating = !station/); assert.doesNotMatch(policy, /mixer\._actions/);
  assert.match(source, /tag \? tag\.scale\.x \/ 2 : 0\) \+ bubble\.scale\.x \/ 2 \+ 0\.08/);
});

test('chair sits at the desk front', () => {
  const layout = scene.layoutRoom(stressRoom());
  for (const station of layout.stations) {
    const gap = station.chair.minZ - station.desk.maxZ;
    assert.ok(gap >= 0 && gap <= 0.1, station.id + ' gap ' + gap);
    assert.ok(footprintOverlap(station.chair, station.desk).z <= 0);
  }
});

test('raised hand stays seated', () => {
  const station = scene.layoutRoom(stressRoom()).pm[0]; const spot = scene.personSpot(station.person, station);
  assert.deepStrictEqual({ x: spot.x, z: spot.z, seated: spot.seated }, { x: station.chair.x, z: station.chair.z, seated: true });
});

test('no PM station without PM people', () => {
  const room = stressRoom(); room.pm = []; const layout = scene.layoutRoom(room);
  assert.deepStrictEqual(layout.pm, []); assert.ok(layout.stations.every((station) => station.group !== 'pm'));
});

test('typing arms alternate', () => {
  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/media/assets/manifest.json'), 'utf8'));
  const typing = manifest.models.character.typing;
  for (const seconds of [0.03, 0.09, 0.17, 0.24, 0.31]) {
    const pose = scene.typingPose(seconds, 0, typing);
    assert.ok(pose.left.upper * pose.right.upper < 0); assert.strictEqual(pose.left.upper, -pose.right.upper);
    assert.strictEqual(pose.left.lower, -pose.right.lower);
  }
  assert.ok(Math.abs(scene.typingPose(1 / (4 * typing.hz), 0, typing).left.upper - typing.upper) < 1e-12);
  assert.ok(Math.abs(scene.typingPose(0, 0, typing).left.lower - typing.lower) < 1e-12);
});

test('work clip is frozen', () => {
  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/media/assets/manifest.json'), 'utf8'));
  const plan = scene.workClipState(0.417, manifest.models.character);
  assert.strictEqual(plan.clip, manifest.models.character.clips.work); assert.ok(plan.ratio > 0.9 && plan.ratio <= 1); assert.strictEqual(plan.time, 0.417 * plan.ratio); assert.strictEqual(plan.timeScale, 0);
});

test('real character resolves every driven bone', async () => {
  const { gltf } = await realGlb('extension/media/assets/character.glb');
  for (const name of scene.CHARACTER_BONES) assert.ok(nodeNamed(gltf.scene, name), name);
});

function typeFixture(fixture, seconds) {
  const axis = new fixture.THREE.Vector3(1, 0, 0), q = new fixture.THREE.Quaternion(), pose = scene.typingPose(seconds, 0, fixture.typing);
  for (const name of scene.CHARACTER_BONES) { const bone = nodeNamed(fixture.root, name), side = /R$/.test(name) ? 'right' : 'left'; bone.quaternion.copy(fixture.bases.get(name)).multiply(q.setFromAxisAngle(axis, pose[side][name.indexOf('LowerArm') === 0 ? 'lower' : 'upper'])); }
  fixture.root.updateWorldMatrix(true, true);
  return ['Palm2R', 'Palm2L'].map((name) => nodeNamed(fixture.root, name).getWorldPosition(new fixture.THREE.Vector3()));
}

test('real seated hands rest on the keyboard', async () => {
  const fixture = await realSeatedTypingFixture(), width = fixture.keyboardBounds.max.x - fixture.keyboardBounds.min.x, depth = fixture.keyboardBounds.max.z - fixture.keyboardBounds.min.z;
  const limits = { minX: fixture.keyboard.keyboard.x - width / 2 - 0.12, maxX: fixture.keyboard.keyboard.x + width / 2 + 0.12, minZ: fixture.keyboard.keyboard.z - depth / 2 - 0.12, maxZ: fixture.keyboard.keyboard.z + depth / 2 + 0.12 };
  for (const phase of [0, 0.25, 0.5, 0.75]) for (const palm of typeFixture(fixture, phase / fixture.typing.hz)) {
    assert.ok(palm.y >= fixture.deskBounds.max.y - 0.02 && palm.y <= fixture.deskBounds.max.y + 0.18, 'palm y ' + palm.y);
    assert.ok(palm.x >= limits.minX && palm.x <= limits.maxX && palm.z >= limits.minZ && palm.z <= limits.maxZ, 'palm footprint ' + palm.toArray());
  }
});

test('real character typing moves the hands', async () => {
  const fixture = await realSeatedTypingFixture(), positions = [typeFixture(fixture, 0), typeFixture(fixture, 1 / (2 * fixture.typing.hz))];
  for (let i = 0; i < 2; i++) assert.ok(positions[0][i].distanceTo(positions[1][i]) >= 0.03, i ? 'Palm2L' : 'Palm2R');
});

test('real character raised hand lifts the right arm', async () => {
  const { THREE, gltf } = await realGlb('extension/media/assets/character.glb');
  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/media/assets/manifest.json'), 'utf8'));
  const sitting = THREE.AnimationClip.findByName(gltf.animations, 'Sitting'), wave = THREE.AnimationClip.findByName(gltf.animations, 'Wave');
  const rest = gltf.scene.clone(true); rest.scale.setScalar(0.42); freezeAnimation(THREE, rest, sitting, sitting.duration * manifest.models.character.workTime); const restY = nodeNamed(rest, 'Palm2R').getWorldPosition(new THREE.Vector3()).y;
  const raised = gltf.scene.clone(true); raised.scale.setScalar(0.42); const mixer = freezeAnimation(THREE, raised, sitting, sitting.duration * manifest.models.character.workTime);
  const tracks = wave.tracks.filter((track) => scene.raiseHandTrack(track.name)); assert.ok(tracks.length >= 2);
  const action = mixer.clipAction(new THREE.AnimationClip('RaisedHand.R', wave.duration, tracks)); action.play(); action.time = wave.duration * manifest.models.character.raiseHandTime; action.paused = true; mixer.update(0); raised.updateWorldMatrix(true, true);
  const raisedY = nodeNamed(raised, 'Palm2R').getWorldPosition(new THREE.Vector3()).y;
  assert.ok(raisedY - restY >= 0.15, String(raisedY - restY));
});

test('keyboard and mouse sit on the desk top in front of the monitor', async () => {
  const { THREE: three, gltf: deskGltf } = await realGlb('extension/media/assets/kenney/desk.glb');
  const monitor = await realGlb('extension/media/assets/kenney/computerScreen.glb'); const keyboard = await realGlb('extension/media/assets/kenney/computerKeyboard.glb'); const mouse = await realGlb('extension/media/assets/kenney/computerMouse.glb');
  const desk = scaledCentredBounds(three, deskGltf, 2.4), screen = scaledCentredBounds(three, monitor.gltf, 1.4, 0.91), keys = scaledCentredBounds(three, keyboard.gltf, 2.4), pointer = scaledCentredBounds(three, mouse.gltf, 2.4);
  const plan = scene.deskAccessoryPlacement({ deskTopHeight: desk.bounds.max.y, deskFootprint: desk.bounds, monitorFootprint: screen.bounds, keyboardFootprint: keys.bounds, mouseFootprint: pointer.bounds, seatX: 0 });
  function placed(bounds, position) { return new three.Box3().setFromPoints([bounds.min.clone().add(new three.Vector3(position.x, position.y, position.z)), bounds.max.clone().add(new three.Vector3(position.x, position.y, position.z))]); }
  const kb = placed(keys.bounds, plan.keyboard), ms = placed(pointer.bounds, plan.mouse), deskBox = desk.bounds, monitorBox = screen.bounds;
  for (const item of [kb, ms]) { assert.ok(item.min.x >= deskBox.min.x && item.max.x <= deskBox.max.x); assert.ok(item.min.z >= deskBox.min.z && item.max.z <= deskBox.max.z); assert.ok(Math.abs(item.min.y - deskBox.max.y) < 0.01); }
  assert.ok(kb.min.z > monitorBox.max.z && ms.min.z > monitorBox.max.z);
  assert.ok(kb.max.x < ms.min.x);
});

test('keyboard sits at the chair-side edge', async () => {
  const fixture = await realSeatedTypingFixture(), depth = fixture.keyboardBounds.max.z - fixture.keyboardBounds.min.z;
  const gap = fixture.deskBounds.max.z - (fixture.keyboard.keyboard.z + depth / 2);
  assert.ok(gap >= 0.06 && gap <= 0.15, String(gap));
});

test('fallback keyboard stays clear of the monitor', () => {
  const desk = { minX: -1.125, maxX: 1.125, minZ: -0.41, maxZ: 0.41 };
  const monitor = { minX: -0.36, maxX: 0.36, minZ: -0.04, maxZ: 0.04 };
  const keyboard = { minX: -0.34, maxX: 0.34, minZ: -0.14, maxZ: 0.14 };
  const plan = scene.deskAccessoryPlacement({ deskTopHeight: 0.72, deskFootprint: desk, monitorFootprint: monitor, keyboardFootprint: keyboard, seatX: 0 });
  const minZ = plan.keyboard.z + keyboard.minZ, maxZ = plan.keyboard.z + keyboard.maxZ;
  assert.ok(minZ >= monitor.maxZ + 0.03); assert.ok(maxZ <= desk.maxZ);
});

test('accessories stay on their desk in an offset room', async () => {
  const deskAsset = await realGlb('extension/media/assets/kenney/desk.glb'), THREE = deskAsset.THREE;
  const [screenAsset, keyboardAsset] = await Promise.all(['computerScreen.glb', 'computerKeyboard.glb'].map((file) => realGlb('extension/media/assets/kenney/' + file)));
  const models = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/media/assets/manifest.json'), 'utf8')).models;
  const room = new THREE.Group(); room.position.set(19.6, 0, 12.4);
  const desk = placedModel(THREE, deskAsset.gltf, models.desk); desk.position.set(-6.3, 0, 2.75);
  const screen = placedModel(THREE, screenAsset.gltf, models.computer); screen.position.set(-6.3, models.computer.offset[1], 2.75);
  room.add(desk, screen); room.updateWorldMatrix(true, true);
  const deskBounds = scene.localBounds(THREE, desk, room), monitorBounds = scene.localBounds(THREE, screen, room), keySource = scaledCentredBounds(THREE, keyboardAsset.gltf, models.keyboard.scale);
  const plan = scene.deskAccessoryPlacement({ deskTopHeight: deskBounds.max.y, deskFootprint: deskBounds, monitorFootprint: monitorBounds, keyboardFootprint: keySource.bounds, seatX: -6.3 });
  const keyboard = placedModel(THREE, keyboardAsset.gltf, models.keyboard); keyboard.position.set(plan.keyboard.x, plan.keyboard.y, plan.keyboard.z); room.add(keyboard);
  const placed = scene.localBounds(THREE, keyboard, room);
  assert.ok(placed.min.x >= deskBounds.min.x && placed.max.x <= deskBounds.max.x && placed.min.z >= deskBounds.min.z && placed.max.z <= deskBounds.max.z, JSON.stringify({ desk: deskBounds, keyboard: placed }));
});

test('status strip shows asking working just-finished and failed chips', () => {
  const html = extension.officeHtml3d('n', 'csp', 'bundle.js');
  assert.match(html, /\['asking','working','finished','failed'\]/);
  assert.match(html, /Vừa xong/);
  assert.match(html, /cycles=\{asking:0,working:0,finished:0,failed:0\}/);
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
  assert.deepStrictEqual(scene.assetPlan(manifest), { desk: 'kenney/desk.glb', chair: 'kenney/chairDesk.glb', computer: 'kenney/computerScreen.glb', keyboard: 'kenney/computerKeyboard.glb', mouse: 'kenney/computerMouse.glb', plant: 'kenney/pottedPlant.glb', board: null, character: 'character.glb' });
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

test('office3d fixtures use the shape the scene really emits', () => {
  const fixtures = path.join(__dirname, '../office3d/fixtures');
  // Build a scene that exercises every state the fixtures claim to carry, then require that no fixture key is
  // something buildScene cannot produce. Hard-coded key lists rot; this derives the allowed set from the scene.
  scene.resetSceneState();
  const at = Date.parse('2026-01-01T12:00:00Z');
  const ago = (ms) => new Date(at - ms).toISOString();
  const live = (id, extra) => Object.assign({
    id, status: 'running', started: ago(900000), cwd: '/tmp/shape-r', agent: 'codex', elapsedMs: 900000,
    model: 'gpt-5', effort: 'high', capMinutes: 60
  }, extra);
  const reference = scene.buildScene([
    { id: 'pm', items: [{ id: 'pm-shape', repo: 'shape-r', state: 'waiting-user', updated: ago(60000), cwd: '/tmp/shape-r' }] },
    { id: 'coding', items: [
      live('shape-run', { action: { kind: 'edit', text: 'src/x.ts' } }),
      live('shape-ask', { pendingAsk: 'which branch?', action: { kind: 'ask', text: 'q' } }),
      { id: 'shape-done', status: 'done', ended: ago(30000), started: ago(900000), cwd: '/tmp/shape-r', agent: 'claude' }
    ] },
    { id: 'review', items: [{ id: 'shape-bad', status: 'killed: cap', ended: ago(300000), started: ago(3600000), cwd: '/tmp/shape-r', agent: 'qwen' }] },
    { id: 'qc', items: [live('shape-qc')] },
    { id: 'research', items: [live('shape-research')] }
  ], at);
  scene.resetSceneState();
  const keys = (list) => new Set(list.flatMap((value) => Object.keys(value || {})));
  const people = (model) => model.rooms.flatMap((room) => room.pm.concat(...Object.values(room.clusters).map((cluster) => cluster.people)));
  const allowed = {
    model: new Set(Object.keys(reference)),
    room: keys(reference.rooms),
    cluster: keys(reference.rooms.flatMap((room) => Object.values(room.clusters))),
    person: keys(people(reference)),
    lobby: new Set(Object.keys(reference.lobby))
  };
  const check = (value, scope, where) => {
    for (const key of Object.keys(value)) assert.ok(allowed[scope].has(key), where + ' has ' + scope + '.' + key + ' which scene.buildScene never emits');
  };
  for (const name of ['busy', 'idle']) {
    const model = JSON.parse(fs.readFileSync(path.join(fixtures, name + '.json'), 'utf8'));
    assert.deepStrictEqual(Object.keys(model.statusStrip).sort(), ['asking', 'failed', 'finished', 'working']);
    assert.strictEqual('statusStrip' in model.lobby, false, name + '.json must not nest statusStrip under lobby');
    check(model, 'model', name + '.json');
    check(model.lobby, 'lobby', name + '.json lobby');
    for (const room of model.rooms) {
      assert.ok(Array.isArray(room.pm), 'room.pm is the PM list');
      assert.strictEqual(typeof room.pmDesk, 'boolean', 'room.pmDesk is what draws the empty PM desk');
      check(room, 'room', name + '.json room ' + room.id);
      for (const role of Object.keys(room.clusters)) {
        const cluster = room.clusters[role];
        assert.strictEqual('hasDesk' in cluster, false, 'stale hasDesk field in ' + name + '.json');
        assert.ok(Array.isArray(cluster.desks), 'cluster.desks is what the renderer builds desks from');
        check(cluster, 'cluster', name + '.json ' + room.id + '/' + role);
        for (const person of cluster.people) {
          check(person, 'person', name + '.json person ' + person.id);
          assert.ok(['work', 'raiseHand', 'idle'].includes(person.pose), 'unknown pose ' + person.pose);
          assert.ok(['working', 'asking', 'failed', 'finished'].includes(person.state), 'unknown state ' + person.state);
          assert.strictEqual(typeof person.finished, 'boolean');
          if (person.state === 'finished') { assert.strictEqual(person.finished, true); assert.strictEqual(person.failed, false); assert.strictEqual(person.pose, 'work'); }
          if (person.state === 'failed') assert.strictEqual(person.pose, 'idle');
        }
      }
    }
    // Every pose/state pair in the fixture must have a clip in the manifest, otherwise the person freezes.
    const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/media/assets/manifest.json'), 'utf8'));
    for (const person of people(model)) assert.ok(manifest.models.character.clips[person.pose], 'missing clip for pose ' + person.pose);
  }
  const busy = JSON.parse(fs.readFileSync(path.join(fixtures, 'busy.json'), 'utf8'));
  const busyPeople = busy.rooms.flatMap((room) => room.pm.concat(...Object.keys(room.clusters).map((role) => room.clusters[role].people)));
  assert.ok(busyPeople.some((person) => person.state === 'finished'), 'busy.json needs a just-finished person');
  assert.ok(busyPeople.some((person) => person.state === 'failed'), 'busy.json needs a failed person');
  assert.strictEqual(busy.statusStrip.finished, busyPeople.filter((person) => person.state === 'finished').length);
  // The strip counts exactly the people the fixture draws, the same rule scene.buildScene uses.
  for (const kind of ['asking', 'working', 'finished', 'failed']) {
    assert.strictEqual(busy.statusStrip[kind], busyPeople.filter((person) => person.state === kind).length, 'busy.json statusStrip.' + kind);
  }
});

test('shot sandbox guard also exits 2 when listen or chrome launch is denied', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/shot.mjs'), 'utf8');
  assert.match(source, /process\.env\.CODEX_SANDBOX/);
  assert.match(source, /code === 'EPERM' \|\| code === 'EACCES'/);
  assert.match(source, /server\.once\('error', reject\); server\.listen/);
  assert.match(source, /const HOST_ONLY = 'run on the host, not in a sandbox'/);
  assert.match(source, /if \(sandboxDenied\(error\)\) \{ console\.error\(HOST_ONLY\); process\.exit\(2\); \}/);
  // The broad "sandbox" wording is confined to the Chrome launch path: a real listen error under a path that
  // happens to contain "sandbox" must surface, not be reported as a sandbox hint.
  assert.doesNotMatch(source.match(/function sandboxDenied\(error\) \{[\s\S]*?\n\}/)[0], /\/sandbox\/i/);
  assert.match(source, /function launchDenied\(error\) \{ return sandboxDenied\(error\) \|\| \/sandbox\/i\.test/);
  // A successful bind drops the rejection listener so a later server error is not swallowed.
  assert.match(source, /server\.off\('error', listenReject\)/);
  // Chrome launch denial takes the same escape hatch instead of a stack trace.
  assert.match(source, /browser = await chromium\.launch\([\s\S]{0,240}\} catch \(error\) \{\s*server\.close\(\);\s*if \(launchDenied\(error\)\)/);
});

test('pagehide ignores bfcache, is re-entry safe, bumps the build and drops the GL context', () => {
  const source = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.match(source, /window\.addEventListener\('pagehide', \(event\) => \{\s*if \(\(event && event\.persisted\) \|\| window\.office3dDisposed\) return;/);
  assert.match(source, /window\.office3dDisposed = true; buildNumber\+\+;/);
  assert.match(source, /disposeState\(activeState\); disposeModelCache\(\); blobTexture\.dispose\(\); try \{ renderer\.dispose\(\); renderer\.forceContextLoss\(\); \} catch/);
  assert.match(source, /function disposeModelCache\(\)[\s\S]{0,700}modelCache\.clear\(\)/);
  assert.match(source, /loader\.load\([\s\S]{0,160}cachedGltfs\.push\(gltf\)/);
  assert.match(source, /node\.geometry\.dispose\(\)/);
  assert.match(source, /state\.typing\.length = 0/);
  // An in-flight rebuild must not add into the disposed renderer, and the frame loop must stop.
  assert.match(source, /async function rebuild\(model\) \{\s*if \(!model\) return; if \(window\.office3dDisposed\) return;/);
  assert.strictEqual((source.match(/ticket !== buildNumber \|\| window\.office3dDisposed/g) || []).length, 2);
  assert.match(source, /function animate\(now\) \{ if \(window\.office3dDisposed\) return; requestAnimationFrame\(animate\);/);
  assert.match(source, /focused: windowFocused/);
  assert.match(source, /addEventListener\('blur'/);
  assert.match(source, /addEventListener\('focus'/);
  assert.match(source, /antialias: false/);
});

test('seat slots keep a vacated id for a grace period and dismissal state is bounded', () => {
  const source = fs.readFileSync(path.join(__dirname, '../extension/scene.js'), 'utf8');
  assert.match(source, /const SEAT_GRACE_MS = 10 \* 1000/);
  assert.match(source, /const OPENED_TTL_MS = 30 \* 60 \* 1000/);
  assert.match(source, /at - entry\.seen > SEAT_GRACE_MS\) seatSlots\.delete/);
  assert.match(source, /pruneOpenedRuns\(present, now\)/);
  assert.match(source, /now - seen > OPENED_TTL_MS\) openedRuns\.delete\(id\)/);
  assert.match(source, /function resetSceneState\(\) \{ seatSlots\.clear\(\); openedRuns\.clear\(\); \}/);
  // Both maps also have a hard ceiling, so a panel open for days cannot grow them without limit.
  assert.match(source, /const MAX_SEATS = \d+/);
  assert.match(source, /const MAX_OPENED = \d+/);
  assert.match(source, /boundMaps\(now, seatKeys\);/);
  assert.match(source, /function boundMaps\(now, present\)/);
  // Behaviour: dismissed ids are capped, so a long-lived panel cannot remember clicks forever. The oldest
  // dismissal is dropped, which can only ever make a failure visible again — never hide a live one.
  scene.resetSceneState();
  const now = Date.parse('2026-03-01T00:00:00Z');
  const failed = (id) => ({ id, repo: 'cap-r', status: 'killed', ended: '2026-03-01T00:00:00Z' });
  const capped = Array.from({ length: 300 }, (unused, index) => failed('cap-' + index));
  for (let index = 0; index < capped.length; index++) scene.openRun(capped[index].id, capped[index], now + index);
  assert.strictEqual(scene.buildScene(desks({ coding: { items: capped } }), now + 400).statusStrip.failed, 4);
  // The ceiling only drops the oldest dismissals, and dropping one can only make that failure visible again.
  assert.strictEqual(scene.buildScene(desks({ coding: { items: capped.slice(0, 1) } }), now + 500).statusStrip.failed, 1);
  assert.strictEqual(scene.buildScene(desks({ coding: { items: capped.slice(-1) } }), now + 600).statusStrip.failed, 0);
  // Distinct timestamps (ids not on the board, so nothing refreshes them): the ceiling keeps the newest clicks.
  scene.resetSceneState();
  for (let index = 0; index < capped.length; index++) scene.openRun(capped[index].id, capped[index], now + index);
  scene.buildScene(desks({}), now + 400);
  assert.strictEqual(scene.buildScene(desks({ coding: { items: capped.slice(-1) } }), now + 500).statusStrip.failed, 0);
  assert.strictEqual(scene.buildScene(desks({ coding: { items: capped.slice(0, 1) } }), now + 600).statusStrip.failed, 1);
});

test('a desk stays after its person leaves while the run is still listed', () => {
  scene.resetSceneState();
  const now = Date.parse('2026-02-01T00:00:00Z');
  const run = (id, status, ended) => ({ id, repo: 'stay-r', status, started: '2026-02-01T00:00:00Z', ended });
  // A finished person lingers 60 s, then the person is gone but the desk must remain: the run is still on
  // the desk board (ended < 10 min), so the room does not collapse to nothing.
  const listed = desks({ coding: { items: [run('stay-a', 'done', '2026-02-01T00:00:00Z')] } });
  const live = scene.buildScene(listed, now + 10000);
  assert.strictEqual(live.rooms[0].clusters.coding.people.length, 1);
  const after = scene.buildScene(listed, now + 120000);
  assert.deepStrictEqual(after.rooms[0].clusters.coding.people, []);
  assert.strictEqual(after.rooms[0].clusters.coding.desks.length, 1);
  assert.deepStrictEqual(after.rooms[0].clusters.coding.desks[0], live.rooms[0].clusters.coding.seats[0]);
  // Once the run is gone from the board entirely, the room disappears with it.
  assert.deepStrictEqual(scene.buildScene(desks({ coding: { items: [] } }), now + 120000).rooms, []);
});

test('office panel passes the run and drawn state to openRun, and keeps state while an office surface lives', () => {
  const ext = fs.readFileSync(path.join(__dirname, '../extension/extension.js'), 'utf8');
  assert.match(ext, /scene\.openRun\(message\.id, run, undefined, message\.state\)/);
  // Reset only when no office surface remains: closing the panel must not re-seat the sidebar view.
  assert.doesNotMatch(ext, /scene\.openRun\(message\.id, run\);/);
  // The renderer reports the state it drew with the click, so the extension decides from the drawn scene.
  const main = fs.readFileSync(path.join(__dirname, '../office3d/src/main.js'), 'utf8');
  assert.match(main, /window\.officeApi\.postMessage\(\{ type: 'run', id: data\.id, state: data\.state \}\)/);
});

test('every cluster.desks entry is a real seat drawn for its own repo', () => {
  scene.resetSceneState();
  const now = Date.parse('2026-06-01T00:00:00Z');
  const seats = [{ x: -1.45, z: 0 }, { x: 1.45, z: 0 }, { x: -1.45, z: 2.15 }, { x: 1.45, z: 2.15 }];
  const isSeat = (seat) => seats.some((real) => real.x === seat.x && real.z === seat.z);
  const live = (id, repo, extra) => Object.assign({ id, repo, agent: 'codex', status: 'running', started: '2026-06-01T00:00:00Z' }, extra);
  const model = scene.buildScene([
    { id: 'pm', items: [{ id: 'pm-desks', repo: 'desk-r', state: 'working' }] },
    { id: 'coding', items: [
      live('desk-live-a', 'desk-r'), live('desk-live-b', 'desk-r'),
      live('desk-done', 'desk-r', { status: 'done', ended: '2026-06-01T00:00:30Z' })
    ] },
    { id: 'review', items: [live('desk-bad', 'desk-r', { status: 'killed', ended: '2026-06-01T00:00:30Z' })] },
    { id: 'qc', items: [live('desk-other', 'other-r')] }
  ], now);
  for (const room of model.rooms) {
    for (const role of Object.keys(room.clusters)) {
      const cluster = room.clusters[role];
      // The renderer builds one desk per cluster.desks entry and matches people to it by seat, so every desk
      // must be a seat on the grid this repo's people are seated on.
      for (const desk of cluster.desks) assert.ok(isSeat(desk), room.id + '/' + role + ' drew a desk off the seat grid: ' + JSON.stringify(desk));
      for (const seat of cluster.seats) assert.ok(cluster.desks.some((desk) => desk.x === seat.x && desk.z === seat.z), room.id + '/' + role + ' has a person without a desk');
      assert.strictEqual(new Set(cluster.desks.map((desk) => desk.x + ':' + desk.z)).size, cluster.desks.length, room.id + '/' + role + ' drew two desks on one seat');
    }
  }
  // A repo's desks come only from that repo: the other room's QC cluster stays empty.
  assert.strictEqual(model.rooms.find((room) => room.id === 'desk-r').clusters.qc.desks.length, 0);
  assert.strictEqual(model.rooms.find((room) => room.id === 'other-r').clusters.coding.desks.length, 0);
  assert.strictEqual(model.rooms.find((room) => room.id === 'other-r').clusters.qc.desks.length, 1);
  scene.resetSceneState();
});

test('a present seat whose run id is listed in this build survives the seat ceiling', () => {
  scene.resetSceneState();
  const now = Date.parse('2026-05-01T00:00:00Z');
  const target = { id: 'present-seat', repo: 'ceiling-r', agent: 'codex', status: 'running', started: '2026-01-01T00:00:00Z' };
  const newcomer = { id: 'newcomer-seat', repo: 'ceiling-r', agent: 'codex', status: 'running', started: '2025-01-01T00:00:00Z' };
  const first = scene.buildScene(desks({ coding: { items: [target] } }), now);
  const held = first.rooms[0].clusters.coding.people[0].seat;
  assert.deepStrictEqual(held, { x: -1.45, z: 0 });
  // Overflow the slot map far past its ceiling while the target id is still listed: nothing may be trimmed,
  // because every one of those ids is present in this build.
  const crowd = Array.from({ length: 600 }, (unused, index) => ({ id: 'crowd-' + index, repo: 'crowd-' + index, agent: 'codex', status: 'running', started: '2026-01-01T00:00:00Z' }));
  scene.buildScene(desks({ coding: { items: crowd.concat(target) } }), now + 1000);
  // The newcomer started earlier, so it sorts first: it only lands on seat 1 if the target still holds seat 0.
  const after = scene.buildScene(desks({ coding: { items: [newcomer, target] } }), now + 2000).rooms[0].clusters.coding;
  assert.deepStrictEqual(after.people.find((item) => item.id === 'present-seat').seat, held);
  assert.notDeepStrictEqual(after.people.find((item) => item.id === 'newcomer-seat').seat, held);
  scene.resetSceneState();
});

test('sanitiser strips C1 controls, zero-width marks, line separators and bidi overrides', () => {
  const cases = [
    { name: 'C1 control', text: 'a\u0085b', expected: 'a b' },
    { name: 'C1 range end', text: 'a\u009fb', expected: 'a b' },
    { name: 'zero-width space', text: 'a\u200bb', expected: 'a b' },
    { name: 'zero-width joiner run', text: 'a\u200d\u200eb', expected: 'a b' },
    { name: 'U+2028 line separator', text: 'a\u2028b', expected: 'a b' },
    { name: 'U+2029 paragraph separator', text: 'a\u2029b', expected: 'a b' },
    { name: 'bidi override', text: 'a\u202eb', expected: 'a b' },
    { name: 'bidi isolate range', text: 'a\u202ab\u202cb', expected: 'a b b' },
    { name: 'C0 control still stripped', text: 'a\u0007b', expected: 'a b' }
  ];
  for (const item of cases) {
    assert.strictEqual(scene.sanitizeText(item.text), item.expected, item.name + ' survives the sanitiser');
    // The 60-character cap counts sanitised text, so no hostile string can inflate the canvas sprite.
    assert.strictEqual(scene.shortText(item.text, 60), item.expected, item.name + ' in shortText');
  }
  // Ordinary text, accents included, is untouched.
  assert.strictEqual(scene.sanitizeText('Đang làm · vừa xong'), 'Đang làm · vừa xong');
});

test('a click with drawn state working does not dismiss a failure the next poll invents', () => {
  scene.resetSceneState();
  const now = Date.parse('2026-01-04T00:10:00Z');
  const running = run('poll-race', 'race-r');
  const killed = Object.assign({}, running, { status: 'killed: cap', ended: '2026-01-04T00:09:00Z' });
  // The person was drawn working; the run is killed inside the 2 s poll window and the click carries the drawn
  // state. The failure was never on screen, so it must still appear on the next build.
  scene.openRun(killed.id, killed, now, 'working');
  const model = scene.buildScene(desks({ coding: { items: [killed] } }), now);
  assert.strictEqual(model.rooms[0].clusters.coding.people[0].failed, true);
  assert.strictEqual(model.statusStrip.failed, 1);
  // Once the user really saw (and clicked) the red state, the click dismisses it.
  scene.openRun(killed.id, killed, now, 'failed');
  assert.strictEqual(scene.buildScene(desks({ coding: { items: [killed] } }), now).statusStrip.failed, 0);
  scene.resetSceneState();
});

test('office surface gate keeps seat and dismissal state while any office view lives', () => {
  const ext = fs.readFileSync(path.join(__dirname, '../extension/extension.js'), 'utf8');
  // Disposal is per webview but the seat/dismissal state is global: reset only when no office surface remains.
  assert.match(ext, /function resetOfficeSceneIfGone\(\) \{ if \(!officePanel && !officeViews\.size\) scene\.resetSceneState\(\); \}/);
  assert.match(ext, /officePanel\.onDidDispose\(\(\) => \{ officePanel = null; resetOfficeSceneIfGone\(\); \}\)/);
  // Closing a sidebar view must not clear state either while the panel is open.
  assert.match(ext, /view\.onDidDispose\(\(\) => \{ officeViews\.delete\(view\); resetOfficeSceneIfGone\(\); \}\)/);
  assert.doesNotMatch(ext, /onDidDispose\(\(\) => \{ (?:officePanel = null|officeViews\.delete\(view\)); scene\.resetSceneState\(\); \}\)/);
  // Behavioural half: the state that reset would destroy really does decide the drawn scene.
  scene.resetSceneState();
  const now = Date.parse('2026-07-01T00:00:00Z');
  const failed = { id: 'surface-bad', repo: 'surface-r', status: 'killed', ended: '2026-07-01T00:00:00Z' };
  scene.openRun(failed.id, failed, now, 'failed');
  assert.strictEqual(scene.buildScene(desks({ coding: { items: [failed] } }), now + 1000).statusStrip.failed, 0);
  scene.resetSceneState();
  assert.strictEqual(scene.buildScene(desks({ coding: { items: [failed] } }), now + 2000).statusStrip.failed, 1);
});

test('3d toggle checks the synchronous loaded flag, not async scene readiness', () => {
  const fs = require('node:fs');
  const ext = fs.readFileSync(require('node:path').join(__dirname, '..', 'extension', 'extension.js'), 'utf8');
  const main = fs.readFileSync(require('node:path').join(__dirname, '..', 'office3d', 'src', 'main.js'), 'utf8');
  assert.match(ext, /script\.onload=\(\)=>\{if\(!window\.office3dLoaded\)failed\(\)\}/);
  assert.match(main, /^window\.office3dLoaded = true;/m);
});

test('present seat: PM seats without run ids survive the seat ceiling', () => {
  scene.resetSceneState();
  const now = Date.parse('2026-04-01T00:00:00Z');
  const pm = (started) => ({ repo: 'pm-cap', state: 'working', started });
  const pms = [pm('2026-04-01T00:00:01Z'), pm('2026-04-01T00:00:02Z')];
  const seatOf = (model) => Object.fromEntries(model.rooms.find((room) => room.id === 'pm-cap').pm.map((p) => [p.id, JSON.stringify(p.seat)]));
  const before = seatOf(scene.buildScene(desks({ pm: { items: pms } }), now));
  // 2 PM slots + 128 x 4 crowd slots = 514: the ceiling (512) first trips at the start of the final build, where
  // the PM slots are the oldest but present (keyed by `started`, no run id) and must not be evicted.
  for (let k = 0; k < 128; k++) {
    const crowd = Array.from({ length: 4 }, (unused, index) => ({ id: 'crowd-' + k + '-' + index, repo: 'crowd-' + k, status: 'running', started: '2026-04-01T00:00:00Z' }));
    scene.buildScene(desks({ coding: { items: crowd } }), now + 1);
  }
  const after = seatOf(scene.buildScene(desks({ pm: { items: pms.slice().reverse() } }), now + 2));
  assert.deepStrictEqual(after, before);
});
