'use strict';

const ROLES = ['coding', 'review', 'qc', 'research'];
const COLOURS = {
  codex: '#3fb950', deepseek: '#3794ff', qwen: '#a371f7', glm: '#f0883e',
  claude: '#d97757', pm: '#e3b341'
};
const ASSET_KEYS = ['desk', 'chair', 'computer', 'keyboard', 'mouse', 'plant', 'board', 'character'];
const CHARACTER_BONES = ['UpperArmL', 'LowerArmL', 'UpperArmR', 'LowerArmR'];
function raiseHandTrack(name) { return /(?:UpperArm|LowerArm)R(?:\.|$)/.test(String(name || '')); }
const SEATS = [{ x: -1.45, z: 0 }, { x: 1.45, z: 0 }, { x: -1.45, z: 2.15 }, { x: 1.45, z: 2.15 }];
const FINISH_LINGER_MS = 60 * 1000;
const SEAT_GRACE_MS = 10 * 1000;
const OPENED_TTL_MS = 30 * 60 * 1000;
const ROOM_LAYOUT = Object.freeze({
  deskWidth: 1.76, deskDepth: 1.34,
  chairWidth: 1.06, chairDepth: 1.15,
  personWidth: 0.90, personDepth: 0.90,
  stationPitchX: 2.10, stationPitchZ: 2.75,
  clusterPitchX: 4.20, pmZ: -4.00,
  chairGap: 0.04, floorMargin: 0.52
});
// scope:id -> { index, seen }: the seat index a run id holds and when it was last seen on a desk.
const seatSlots = new Map();
// id -> last time the run was clicked or drawn: dismissed failures and their eviction clock.
const openedRuns = new Map();
// Slot/scene retention bounds, so a long-lived panel cannot grow either map without limit.
const MAX_SEATS = 512;
const MAX_OPENED = 256;

function boundMaps(now, present) {
  // Nothing expires during a build, so trim here: oldest slots first, but a seat whose id is present in
  // this build is never evicted — buildScene binds before seatsFor draws, so dropping it would re-pack a
  // person onto a different chair mid-session.
  const live = present instanceof Set ? present : new Set(present || []);
  if (seatSlots.size > MAX_SEATS) {
    const absent = Array.from(seatSlots.entries())
      .filter(([, slot]) => !live.has(String(slot.id)))
      .sort((a, b) => a[1].seen - b[1].seen);
    const excess = seatSlots.size - MAX_SEATS;
    for (const [key] of absent.slice(0, excess)) seatSlots.delete(key);
  }
  if (openedRuns.size > MAX_OPENED) {
    const ordered = Array.from(openedRuns.entries()).sort((a, b) => a[1] - b[1]);
    for (const [id] of ordered.slice(0, openedRuns.size - MAX_OPENED)) openedRuns.delete(id);
  }
}

function assetPlan(manifest) {
  const models = manifest && manifest.models && typeof manifest.models === 'object' ? manifest.models : {};
  const plan = {};
  for (const key of ASSET_KEYS) {
    const entry = models[key];
    plan[key] = entry && typeof entry.file === 'string' ? entry.file : null;
  }
  return plan;
}

function assetPlacement(manifest) {
  const models = manifest && manifest.models && typeof manifest.models === 'object' ? manifest.models : {};
  const placement = {};
  for (const key of ASSET_KEYS) {
    const entry = models[key] && typeof models[key] === 'object' ? models[key] : {};
    const scale = typeof entry.scale === 'number' && Number.isFinite(entry.scale) && entry.scale > 0 ? entry.scale : 0.8;
    const offset = Array.isArray(entry.offset) && entry.offset.length === 3 && entry.offset.every((value) => typeof value === 'number' && Number.isFinite(value)) ? entry.offset.slice() : [0, 0, 0];
    const rotationY = typeof entry.rotationY === 'number' && Number.isFinite(entry.rotationY) ? entry.rotationY : 0;
    placement[key] = { scale, offset, rotationY };
  }
  return placement;
}

// One sanitiser for every untrusted text sink (bubble, tooltip): control characters and line
// breaks become spaces so a multi-line ask cannot blow up the fixed-height canvas sprites.
function sanitizeText(value) {
  return String(value == null ? '' : value)
    .replace(/[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028\u2029\u202a-\u202e]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}

function shortText(value, limit) {
  const text = sanitizeText(value);
  return text.length > limit ? text.slice(0, Math.max(0, limit - 1)) + '\u2026' : text;
}

function bubbleSizing(value, measuredWidths) {
  const text = shortText(value, 60) || 'Waiting for you';
  const lines = []; let remaining = text;
  while (remaining && lines.length < 2) {
    if (remaining.length <= 30) { lines.push(remaining); break; }
    let cut = remaining.lastIndexOf(' ', 30); if (cut < 1) cut = 30;
    lines.push(remaining.slice(0, cut)); remaining = remaining.slice(cut).trim();
  }
  const chars = Math.max.apply(null, lines.map((line) => line.length));
  const widths = Array.isArray(measuredWidths) && measuredWidths.length === lines.length ? measuredWidths : lines.map((line) => line.length * 22);
  const canvasWidth = Math.max(128, Math.ceil(Math.max.apply(null, widths) + 48)), canvasHeight = lines.length * 52 + 32;
  const width = Math.min(1.8, 0.35 + chars * 0.055), height = width * canvasHeight / canvasWidth;
  return { text, lines, width, height, canvasWidth, canvasHeight, aspect: canvasWidth / canvasHeight };
}

// Pure animation plans. The renderer supplies the manifest values, so tests and WebGL use exactly the
// same amplitudes, frequency and frozen Sitting frame.
function typingPose(seconds, index, typing) {
  typing = typing || {};
  const upper = Number.isFinite(Number(typing.upper)) ? Number(typing.upper) : 0.10;
  const lower = Number.isFinite(Number(typing.lower)) ? Number(typing.lower) : 0.14;
  const head = Number.isFinite(Number(typing.head)) ? Number(typing.head) : 0.035;
  const hz = Number.isFinite(Number(typing.hz)) ? Number(typing.hz) : 2.2;
  const phaseStep = Number.isFinite(Number(typing.phaseStep)) ? Number(typing.phaseStep) : 1.1;
  const wave = Math.sin(Number(seconds || 0) * Math.PI * 2 * hz + Number(index || 0) * phaseStep);
  const bend = Math.cos(Number(seconds || 0) * Math.PI * 2 * hz + Number(index || 0) * phaseStep);
  return {
    left: { upper: wave * upper, lower: bend * lower },
    right: { upper: -wave * upper, lower: -bend * lower },
    head: wave * head
  };
}

function applyTypingReach(THREE, root, typing) {
  if (!THREE || !root || typeof root.traverse !== 'function') throw new TypeError('THREE and character root required');
  const reach = typing && typing.reach || {}; const nodes = {};
  root.traverse((node) => { if (Object.prototype.hasOwnProperty.call(reach, node.name)) nodes[node.name] = node; });
  for (const name of Object.keys(reach)) {
    const node = nodes[name], value = reach[name];
    if (!node || !Array.isArray(value) || value.length !== 3) continue;
    node.quaternion.multiply(new THREE.Quaternion().setFromEuler(new THREE.Euler(Number(value[0]) || 0, Number(value[1]) || 0, Number(value[2]) || 0, 'XYZ')));
  }
  root.updateWorldMatrix(true, true);
  return nodes;
}

function boxBounds(value) {
  value = value || {};
  if (value.min && value.max) return { minX: Number(value.min.x), maxX: Number(value.max.x), minZ: Number(value.min.z), maxZ: Number(value.max.z) };
  if (Number.isFinite(Number(value.minX)) && Number.isFinite(Number(value.maxX)) && Number.isFinite(Number(value.minZ)) && Number.isFinite(Number(value.maxZ))) return value;
  const x = Number(value.x || 0), z = Number(value.z || 0), width = Number(value.width || 0), depth = Number(value.depth || 0);
  return { minX: x - width / 2, maxX: x + width / 2, minZ: z - depth / 2, maxZ: z + depth / 2 };
}

function localBounds(THREE, object, parent) {
  if (!THREE || !object || !parent) throw new TypeError('THREE, object and parent required');
  parent.updateWorldMatrix(true, true); object.updateWorldMatrix(true, true);
  const inverse = new THREE.Matrix4().copy(parent.matrixWorld).invert(), bounds = new THREE.Box3(), corner = new THREE.Vector3(), matrix = new THREE.Matrix4();
  object.traverse((node) => {
    if (!node.isMesh || !node.geometry) return;
    if (!node.geometry.boundingBox) node.geometry.computeBoundingBox();
    const box = node.geometry.boundingBox; if (!box) return;
    matrix.multiplyMatrices(inverse, node.matrixWorld);
    for (const x of [box.min.x, box.max.x]) for (const y of [box.min.y, box.max.y]) for (const z of [box.min.z, box.max.z]) bounds.expandByPoint(corner.set(x, y, z).applyMatrix4(matrix));
  });
  return bounds;
}

// Accessory coordinates are pure and expressed in the same room space as the desk and seat. The small
// gap is the only spacing constant; model dimensions come from the measured, manifest-scaled footprints.
function deskAccessoryPlacement(input) {
  input = input || {};
  const desk = boxBounds(input.deskFootprint), monitor = boxBounds(input.monitorFootprint);
  const keyboard = boxBounds(input.keyboardFootprint || { width: 0.67728, depth: 0.28366 });
  const mouse = boxBounds(input.mouseFootprint || { width: 0.11928, depth: 0.20425 });
  const gap = Number.isFinite(Number(input.gap)) ? Number(input.gap) : 0.03;
  const seatX = Number(input.seatX || 0);
  const keyboardX = Math.max(desk.minX + (keyboard.maxX - keyboard.minX) / 2, Math.min(seatX, desk.maxX - (keyboard.maxX - keyboard.minX) / 2));
  const chairEdgeGap = Math.max(0.06, Math.min(0.15, Number(input.chairEdgeGap) || 0.06));
  const keyboardDepth = keyboard.maxZ - keyboard.minZ;
  const chairSideZ = desk.maxZ - chairEdgeGap - keyboardDepth / 2;
  const monitorSideZ = monitor.maxZ + gap + keyboardDepth / 2;
  const keyboardZ = Math.max(chairSideZ, monitorSideZ);
  const mouseX = keyboardX + (keyboard.maxX - keyboard.minX) / 2 + gap + (mouse.maxX - mouse.minX) / 2;
  const mouseZ = keyboardZ;
  return {
    keyboard: { x: keyboardX, y: Number(input.deskTopHeight || 0), z: keyboardZ },
    mouse: { x: mouseX, y: Number(input.deskTopHeight || 0), z: mouseZ },
    desk, monitor, keyboardBounds: keyboard, mouseBounds: mouse, chairEdgeGap
  };
}

function workClipState(duration, character) {
  character = character || {};
  const ratio = Math.max(0.9, Math.min(1, Number(character.workTime) || 0.98));
  return { clip: character.clips && character.clips.work || 'Sitting', time: Math.max(0, Number(duration) || 0) * ratio, ratio, timeScale: 0 };
}

function footprint(kind, stationId, x, z, width, depth, extra) {
  return Object.assign({
    kind, stationId, x, z, width, depth,
    minX: x - width / 2, maxX: x + width / 2,
    minZ: z - depth / 2, maxZ: z + depth / 2
  }, extra || {});
}

function seatIndex(seat) {
  seat = seat || {};
  const exact = SEATS.findIndex((item) => item.x === seat.x && item.z === seat.z);
  return exact < 0 ? 0 : exact;
}

function personSpot(person, station) {
  if (!station || !station.chair) throw new TypeError('station with chair required');
  return { x: station.chair.x, z: station.chair.z, seated: true, pose: person && person.pose || 'work' };
}

// DOM-free room geometry. Every returned coordinate is in room world space; the renderer only adds the
// room-grid translation. Stations own their desk/chair/person footprints, making collision tests direct.
function layoutRoom(room) {
  room = room || {}; const footprints = []; const clusters = {}; const allStations = [];
  const d = ROOM_LAYOUT;
  function station(id, group, role, person, index, deskX, deskZ, seat) {
    const chairZ = deskZ + d.deskDepth / 2 + d.chairDepth / 2 + d.chairGap;
    const desk = footprint('desk', id, deskX, deskZ, d.deskWidth, d.deskDepth, { group, role });
    const chair = footprint('chair', id, deskX, chairZ, d.chairWidth, d.chairDepth, { group, role });
    const entry = { id, group, role, index, seat, person: person || null, desk, chair };
    const spot = personSpot(person, entry);
    entry.personSpot = footprint('person', id, spot.x, spot.z, d.personWidth, d.personDepth, { group, role, seated: spot.seated });
    entry.footprints = [desk, chair, entry.personSpot]; footprints.push(...entry.footprints); allStations.push(entry); return entry;
  }
  for (let roleIndex = 0; roleIndex < ROLES.length; roleIndex++) {
    const role = ROLES[roleIndex], cluster = room.clusters && room.clusters[role] || {};
    const seats = cluster.desks && cluster.desks.length ? cluster.desks : cluster.seats || [];
    const originX = (roleIndex - (ROLES.length - 1) / 2) * d.clusterPitchX;
    const stations = seats.map((seat) => {
      const index = seatIndex(seat), x = originX + (index % 2 ? 0.5 : -0.5) * d.stationPitchX;
      const z = Math.floor(index / 2) * d.stationPitchZ;
      const person = (cluster.people || []).find((item) => item.seat && item.seat.x === seat.x && item.seat.z === seat.z);
      return station(role + ':' + index, 'cluster', role, person, index, x, z, seat);
    });
    clusters[role] = {
      role, origin: { x: originX, z: 0 }, stations,
      floorLabel: footprint('floorLabel', 'label:' + role, originX, -1.25, 2.8, 0.7, { group: 'label', role })
    };
    footprints.push(clusters[role].floorLabel);
  }
  const pmPeople = Array.isArray(room.pm) ? room.pm : [];
  const pm = pmPeople.map((person, index) => {
    const x = (index - (pmPeople.length - 1) / 2) * d.stationPitchX;
    return station('pm:' + index, 'pm', 'pm', person, index, x, d.pmZ, person.seat);
  });
  const boundsItems = footprints;
  let extentX = 1, extentZ = 1;
  for (const item of boundsItems) { extentX = Math.max(extentX, Math.abs(item.minX), Math.abs(item.maxX)); extentZ = Math.max(extentZ, Math.abs(item.minZ), Math.abs(item.maxZ)); }
  const halfWidth = Math.ceil((extentX + d.floorMargin) * 10) / 10;
  const halfDepth = Math.ceil((extentZ + d.floorMargin) * 10) / 10;
  const floor = { minX: -halfWidth, maxX: halfWidth, minZ: -halfDepth, maxZ: halfDepth, width: halfWidth * 2, depth: halfDepth * 2, centre: { x: 0, z: 0 } };
  return { floor, footprints, stations: allStations, clusters, pm, pitches: { stationX: d.stationPitchX, stationZ: d.stationPitchZ, clusterX: d.clusterPitchX, pmZ: d.pmZ } };
}

function roomGrid(floors) {
  const list = (floors || []).map((item) => item && item.floor || item).filter(Boolean);
  const width = Math.max(1, ...list.map((floor) => Number(floor.width) || 0));
  const depth = Math.max(1, ...list.map((floor) => Number(floor.depth) || 0));
  const columns = Math.min(2, Math.max(1, list.length)); const rows = Math.max(1, Math.ceil(list.length / 2));
  const positions = list.map((floor, index) => ({ x: index % 2 * (width + 2), z: Math.floor(index / 2) * (depth + 2) }));
  return { width, depth, columns, rows, positions, minX: -width / 2, maxX: (columns - 1) * (width + 2) + width / 2, minZ: -depth / 2, maxZ: (rows - 1) * (depth + 2) + depth / 2 };
}

function lobbyLayout(floors) {
  const grid = roomGrid(floors); const gap = 0.75, depth = 4.6, width = 6.4;
  const centre = { x: (grid.minX + grid.maxX) / 2, z: grid.maxZ + gap + depth / 2 };
  return {
    grid, gap,
    floor: { x: centre.x, z: centre.z, width, depth, minX: centre.x - width / 2, maxX: centre.x + width / 2, minZ: centre.z - depth / 2, maxZ: centre.z + depth / 2 },
    board: { x: centre.x, z: centre.z + depth / 2 - 0.08, width: 5.4, height: 3.4 }
  };
}

function seatEntries(prefix) {
  const entries = [];
  for (const [key, slot] of seatSlots.entries()) {
    if (key.indexOf(prefix) !== 0) continue;
    entries.push({ id: key.slice(prefix.length), index: slot.index, seen: slot.seen });
  }
  return entries;
}

function retainedSeats(scope) {
  return seatEntries(scope + ':')
    .slice()
    .sort((a, b) => a.index - b.index)
    .map((entry) => SEATS[entry.index])
    .filter(Boolean);
}

function seatsFor(scope, ids, now, retain) {
  const prefix = scope + ':';
  const at = Number.isFinite(Number(now)) ? Number(now) : Date.now();
  const active = new Set(ids.map(String));
  // Ids the caller still wants a desk for (e.g. a run that finished 2 min ago and is still listed).
  const kept = retain ? new Set(Array.from(retain, String)) : active;
  for (const entry of seatEntries(prefix)) {
    if (kept.has(entry.id)) { seatSlots.get(prefix + entry.id).seen = at; continue; }
    // A vacated seat keeps its desk for a grace period (>= 2 refreshes) before the slot is reusable.
    if (at - entry.seen > SEAT_GRACE_MS) seatSlots.delete(prefix + entry.id);
  }
  // Seats held by this scope (drawn, retained, or still inside the grace period) are never re-packed.
  const held = new Set(seatEntries(prefix).map((entry) => entry.index));
  for (const id of ids.map(String)) {
    const key = prefix + id;
    if (seatSlots.has(key)) continue;
    let index = SEATS.findIndex((seat, candidate) => !held.has(candidate));
    if (index < 0) {
      // Every seat is taken: give up the oldest vacated one. Prefer a slot nobody is listed for, but a
      // listed-but-empty desk is still evictable — a scene build must never throw because of history.
      const vacated = seatEntries(prefix).filter((entry) => !active.has(entry.id));
      const spare = vacated.filter((entry) => !kept.has(entry.id));
      const victim = (spare.length ? spare : vacated).sort((a, b) => a.seen - b.seen)[0];
      if (victim) { index = victim.index; seatSlots.delete(prefix + victim.id); held.delete(index); }
    }
    if (index < 0) throw new Error('visible office people exceed available seats');
    seatSlots.set(key, { index, seen: at, id: String(id) }); held.add(index);
  }
  return new Map(ids.map((id) => [String(id), SEATS[seatSlots.get(prefix + String(id)).index]]));
}

// Second tag line: `agent · model · effort · 12m / 45m`. Kept out of `person()` so the renderer can rebuild
// it from a fresh poll without rebuilding the scene (the elapsed time ticks every 2 s).
function tagLine(person) {
  person = person || {};
  const elapsed = Math.floor(Number(person.elapsedMs || 0) / 60000);
  const cap = person.capMinutes || person.capMin;
  const label = person.label || person.agent;
  return [label, person.model && String(label).indexOf(person.model) < 0 ? person.model : '', person.effort].filter(Boolean).join(' · ')
    + ' · ' + elapsed + 'm' + (cap ? ' / ' + cap + 'm' : '');
}

// Tooltip: cap the action text first (that is the part that matters), then prefix the tag, so a long
// command does not lose its tail to the tag prefix. One sanitiser for both halves, like the bubble.
function actionTooltip(person) {
  person = person || {};
  const action = person.action && typeof person.action.text === 'string' ? shortText(person.action.text, 60) : '';
  return action ? shortText(String(person.tag == null ? '' : person.tag) + ' · ' + action, 120) : '';
}

// Pure in-place patch plan: for the people already drawn, what the next poll must rewrite on their
// sprites — the action glyph, the tooltip, and the tag's live second line/colour. No DOM or three.js,
// so the renderer wiring and the tests share one implementation.
function actionPatch(model, people) {
  const next = new Map();
  for (const room of (model && model.rooms) || []) {
    const list = (room.pm || []).concat(...Object.values((room && room.clusters) || {})
      .map((cluster) => (cluster && cluster.people) || []));
    for (const person of list) if (person && person.id != null) next.set(String(person.id), person);
  }
  const patch = [];
  for (const drawn of Array.isArray(people) ? people : []) {
    if (!drawn || drawn.id == null) continue;
    const person = next.get(String(drawn.id));
    if (!person) continue;
    patch.push({
      id: drawn.id,
      person,
      kind: person.action && person.action.kind ? person.action.kind : null,
      tooltip: actionTooltip(person),
      tagText: tagLine(person),
      tagColour: person.tagColour || person.colour || '#8b949e'
    });
  }
  return patch;
}

function person(item, kind, seat, failed, finished) {
  const agent = kind === 'pm' ? 'pm' : String(item.agent || 'other').toLowerCase();
  const live = kind === 'pm' ? item.state === 'working' || item.state === 'waiting-user' : item.status === 'running';
  const waiting = !failed && !finished && live && !!(item.pendingAsk || item.state === 'waiting-user');
  const action = item.action && typeof item.action === 'object' && ['run', 'edit', 'read', 'ask'].includes(item.action.kind)
    ? { kind: item.action.kind, text: typeof item.action.text === 'string' ? item.action.text : '' } : null;
  const cap = item.capMinutes || item.capMin;
  const elapsed = Number(item.elapsedMs || 0) / 60000;
  return {
    id: kind === 'pm' ? 'pm:' + String(item.id || item.started || item.repo || '(unknown)') : item.id,
    kind,
    agent,
    label: kind === 'pm' ? 'pm' : item.label || item.agent,
    colour: COLOURS[agent] || '#8b949e',
    tagColour: waiting ? '#ffd866' : cap && elapsed >= cap * 0.8 ? '#f0883e' : COLOURS[agent] || '#8b949e',
    tag: kind === 'pm' ? 'PM' : item.id,
    pose: failed ? 'idle' : waiting ? 'raiseHand' : 'work',
    state: failed ? 'failed' : finished ? 'finished' : waiting ? 'asking' : 'working',
    failed: !!failed,
    finished: !!finished,
    elapsedMs: item.elapsedMs,
    model: item.model,
    effort: item.effort,
    capMinutes: item.capMinutes || item.capMin,
    seat: seat || { x: 0, z: 0 },
    bubble: waiting ? shortText(item.pendingAsk || 'Waiting for you', 60) : null,
    action
  };
}

function time(value) {
  const n = new Date(value || 0).getTime();
  return Number.isFinite(n) ? n : 0;
}

// A closed run is handled bookkeeping: `agent-task close` marked it, so it never counts as a failure.
// It reads as finished, which keeps it in the scene only as long as any other finished run lingers.
function isFailure(item) {
  return !isClosed(item) && item.status !== 'running' && !!item.ended && !['done', 'exit 0'].includes(item.status);
}

function isClosed(item) {
  return !!(item && typeof item.closed === 'string' && item.closed);
}

function isFinished(item) {
  if (item.status === 'running' || !item.ended) return false;
  return isClosed(item) || ['done', 'exit 0'].includes(item.status);
}

function within(value, now, limit) {
  const ended = time(value);
  if (ended <= 0) return false;
  if (!Number.isFinite(Number(now))) return true;
  return Number(now) - ended <= limit;
}

function recentFailure(item, now) {
  return isFailure(item) && within(item.ended, now, 30 * 60 * 1000);
}

// A finished run keeps its person (green check + green monitor) for ~60 s, then only its desk stays.
function recentFinish(item, now) {
  return isFinished(item) && within(item.ended, now, FINISH_LINGER_MS);
}

function pruneOpenedRuns(present, now) {
  for (const [id, seen] of Array.from(openedRuns.entries())) {
    if (present.has(id)) { openedRuns.set(id, now); continue; }
    if (now - seen > OPENED_TTL_MS) openedRuns.delete(id);
  }
}

function buildScene(desks, now) {
  now = Number.isFinite(Number(now)) ? Number(now) : Date.now();
  const list = Array.isArray(desks) ? desks : [];
  const byId = new Map(list.map((desk) => [desk.id, desk]));
  const present = new Set();
  for (const desk of list) for (const item of desk.items || []) if (item && item.id) present.add(String(item.id));
  pruneOpenedRuns(present, now);
  // Seat keys this build will ask for: run ids plus PM keys (PM state files often carry no id).
  const seatKeys = new Set(present);
  ((byId.get('pm') || {}).items || []).forEach((item, index) => { if (item) seatKeys.add(String(item.id || item.started || String(item.repo || '(unknown)') + ':' + index)); });
  boundMaps(now, seatKeys);
  const roomMap = new Map();
  function room(repo) {
    if (!roomMap.has(repo)) {
      const clusters = {};
      for (const role of ROLES) clusters[role] = { people: [], seats: [], desks: [], overflow: 0, failed: false, finished: false };
      roomMap.set(repo, { id: repo, pm: [], pmDesk: true, clusters });
    }
    return roomMap.get(repo);
  }

  const pmDesk = byId.get('pm') || { items: [] };
  const pmGroups = new Map();
  for (let index = 0; index < (pmDesk.items || []).length; index++) {
    const item = pmDesk.items[index]; if (!item || (item.state !== 'working' && item.state !== 'waiting-user')) continue;
    const repo = String(item.repo || '(unknown)'); if (!pmGroups.has(repo)) pmGroups.set(repo, []);
    pmGroups.get(repo).push({ item, key: String(item.id || item.started || repo + ':' + index) });
  }
  for (const [repo, entries] of pmGroups) {
    const visible = entries.slice(0, 4); const seats = seatsFor('pm:' + repo, visible.map((entry) => entry.key), now); const entry = room(repo);
    entry.pm = visible.map(({ item, key }) => person(item, 'pm', seats.get(key), false, false)); entry.pmOverflow = Math.max(0, entries.length - visible.length);
  }

  for (const role of ROLES) {
    const desk = byId.get(role) || { items: [] };
    const repos = new Set(); const listed = new Map(); const draw = new Map();
    for (const item of desk.items || []) {
      if (!item) continue;
      const repo = String(item.repo || '(unknown)');
      repos.add(repo);
      if (!listed.has(repo)) listed.set(repo, []);
      if (!draw.has(repo)) draw.set(repo, []);
      // Still listed on the desk (running, or ended less than 10 min ago): its desk+chair must stay drawn
      // even after the person left, which is the "desks persist, people leave" rule.
      if (item.id) listed.get(repo).push(String(item.id));
      const failed = !openedRuns.has(String(item.id)) && recentFailure(item, now);
      if (item.status === 'running' || failed || recentFinish(item, now)) draw.get(repo).push(item);
    }
    for (const repo of repos) {
      const items = draw.get(repo).slice();
      const cluster = room(repo).clusters[role];
      // Attention first (failure), then live work, then people who just finished.
      const rank = (item) => recentFailure(item, now) && !openedRuns.has(String(item.id)) ? 0 : item.status === 'running' ? 1 : 2;
      items.sort((a, b) => rank(a) - rank(b)
        || (rank(a) === 0 ? time(b.ended) - time(a.ended) : rank(a) === 2 ? time(b.ended) - time(a.ended) : time(a.started) - time(b.started))
        || String(a.id).localeCompare(String(b.id)));
      const visible = items.slice(0, 4); const seats = seatsFor(role + ':' + repo, visible.map((item) => item.id), now, listed.get(repo));
      cluster.people = visible.map((item) => {
        const failed = !openedRuns.has(String(item.id)) && recentFailure(item, now);
        return person(item, 'run', seats.get(String(item.id)), failed, !failed && recentFinish(item, now));
      });
      cluster.seats = cluster.people.map((item) => item.seat);
      // Desks outlive their person (finished ~60 s ago, or the run is just still listed).
      cluster.desks = retainedSeats(role + ':' + repo);
      cluster.overflow = Math.max(0, items.length - 4);
      cluster.failed = cluster.people.some((item) => item.failed);
      cluster.finished = cluster.people.some((item) => item.finished);
    }
  }

  // A room stays on screen while it has people OR a desk somebody already sat at (desks persist, people
  // leave), so a cluster that was used never silently loses its furniture.
  const allRooms = Array.from(roomMap.values())
    .filter((entry) => entry.pm.length || ROLES.some((role) => entry.clusters[role].people.length || entry.clusters[role].desks.length))
    .sort((a, b) => a.id.localeCompare(b.id));
  const rooms = allRooms.slice(0, 6);
  for (const entry of rooms) entry.pmDesk = entry.pm.length > 0;
  const running = [];
  for (const role of ROLES) for (const item of (byId.get(role) || { items: [] }).items || []) if (item && item.status === 'running') running.push(item);
  const counts = new Map();
  for (const item of running) {
    const agent = String(item.agent || 'other').toLowerCase();
    if (!counts.has(agent)) counts.set(agent, { agent, running: 0, asking: 0 });
    const row = counts.get(agent); row.running++; if (item.pendingAsk) row.asking++;
  }
  const user = byId.get('user') || { state: 'idle', items: [] };
  let asking = 0, working = 0, finished = 0, failed = 0;
  for (const room of rooms) {
    for (const item of room.pm.concat(ROLES.flatMap((role) => room.clusters[role].people))) {
      if (item.state === 'failed') failed++;
      else if (item.state === 'finished') finished++;
      else if (item.state === 'asking') asking++;
      else working++;
    }
  }
  const statusStrip = { asking, working, finished, failed };
  const output = {
    rooms,
    overflowRooms: Math.max(0, allRooms.length - 6),
    lobby: {
      board: Array.from(counts.values()).sort((a, b) => a.agent.localeCompare(b.agent)),
      user: { waiting: user.state === 'waiting-user', count: (user.items || []).length }
    },
    statusStrip
  };
  // The renderer rebuilds the 3D scene only when this key changes. Elapsed time ticks every poll and the
  // action/tooltip changes several times a minute, so both are updated in place instead of rebuilding.
  // tagColour turns orange at 80 % of the cap as the clock moves, so it is patched in place too.
  output.key = JSON.stringify(output, (key, value) => key === 'elapsedMs' || key === 'action' || key === 'tagColour' ? undefined : value);
  return output;
}

function framePolicy(input) {
  input = input || {};
  if (!input.visible) return 'skip';
  if (input.dirty) return 'render';
  if (input.focused !== false && input.now - input.lastFrameAt >= 1000 / 15 && input.animating) return 'render';
  return 'skip';
}

function renderGate(input) {
  input = input || {};
  return !!input.built || !!input.framed;
}

function mixerIsAnimating(mixer) {
  return !!(mixer && mixer.officeAnimating);
}

function chairSeatLayout(THREE, chair, desk) {
  if (!THREE || !chair || !desk) throw new TypeError('THREE, chair and desk required');
  chair.updateWorldMatrix(true, true); desk.updateWorldMatrix(true, true);
  const bounds = new THREE.Box3().setFromObject(chair), centre = bounds.getCenter(new THREE.Vector3()), size = bounds.getSize(new THREE.Vector3());
  const deskCentre = new THREE.Box3().setFromObject(desk).getCenter(new THREE.Vector3()); const facing = deskCentre.sub(centre).setY(0).normalize();
  const probe = centre.clone().addScaledVector(facing, size.z * 0.16); probe.y = bounds.max.y + 0.2;
  const hits = new THREE.Raycaster(probe, new THREE.Vector3(0, -1, 0), 0, size.y + 0.4).intersectObject(chair, true);
  const seatHit = hits.find((hit) => hit.point.y < bounds.max.y - size.y * 0.18);
  return { centre: new THREE.Vector3(centre.x, seatHit ? seatHit.point.y : bounds.min.y + size.y * 0.58, centre.z), facing };
}

function seatTransform(seat, hip) {
  seat = seat || {}; hip = hip || {};
  return {
    x: Number(seat.x || 0) - Number(hip.x || 0),
    y: Number(seat.y || 0) - Number(hip.y || 0),
    z: Number(seat.z || 0) - Number(hip.z || 0)
  };
}

function placeSeatedCharacter(character, layout) {
  if (!character || typeof character.face !== 'function' || typeof character.hip !== 'function' || typeof character.move !== 'function') throw new TypeError('invalid seated character adapter');
  if (!layout || !layout.centre || !layout.facing) throw new TypeError('invalid chair layout');
  const angle = Math.atan2(Number(layout.facing.x || 0), Number(layout.facing.z || 0));
  character.face(angle);
  const move = seatTransform(layout.centre, character.hip());
  character.move(move);
  return { angle, move };
}

function cameraFrame(bounds, aspect, fovDegrees, close) {
  if (!bounds || !bounds.min || !bounds.max) throw new TypeError('invalid frame bounds');
  const min = bounds.min, max = bounds.max;
  const target = { x: (Number(min.x) + Number(max.x)) / 2, y: (Number(min.y) + Number(max.y)) / 2, z: (Number(min.z) + Number(max.z)) / 2 };
  const width = Math.max(1, Number(max.x) - Number(min.x)), height = Math.max(1, Number(max.y) - Number(min.y)), depth = Math.max(1, Number(max.z) - Number(min.z));
  const vertical = Math.max(0.1, Number(fovDegrees || 48)) * Math.PI / 180; const ratio = Math.max(0.1, Number(aspect || 1));
  const horizontal = 2 * Math.atan(Math.tan(vertical / 2) * ratio);
  const distance = Math.max(width / (2 * Math.tan(horizontal / 2)), height / (2 * Math.tan(vertical / 2)), depth / (2 * Math.tan(vertical / 2))) * (close ? 1.05 : 1.15);
  const direction = { x: 0.65, y: 0.55, z: -1 }; const length = Math.hypot(direction.x, direction.y, direction.z);
  const position = { x: target.x + direction.x / length * distance, y: target.y + direction.y / length * distance, z: target.z + direction.z / length * distance };
  return { position, target, distance };
}

// Clicking a run dismisses its failure only when the state the user was looking at was already failed, so
// a run the user watched while it ran can still show its red monitor and count in "Lỗi" later on.
// `drawnState` is what the renderer drew for that person (its own copy of the last posted scene), so a
// click can never dismiss a failure the next poll invents before it is drawn. Without it (2D list, older
// callers) the run object itself decides.
function openRun(id, run, now, drawnState) {
  if (!id) return;
  const drawn = drawnState == null || drawnState === '' ? null : String(drawnState);
  if (drawn) { if (drawn !== 'failed' || (run && !isFailure(run))) return; }
  else if (run && !isFailure(run)) return;
  openedRuns.set(String(id), Number.isFinite(Number(now)) ? Number(now) : Date.now());
}

// The office panel owns this state: clear it when the panel goes away instead of leaking ids.
function resetSceneState() { seatSlots.clear(); openedRuns.clear(); }

module.exports = {
  assetPlan, assetPlacement, buildScene, framePolicy, renderGate, openRun, resetSceneState, sanitizeText, shortText,
  seatTransform, placeSeatedCharacter, cameraFrame, typingPose, applyTypingReach, workClipState, layoutRoom, roomGrid, lobbyLayout, personSpot,
  tagLine, actionTooltip, actionPatch, ROOM_LAYOUT, ASSET_KEYS, CHARACTER_BONES, raiseHandTrack,
  deskAccessoryPlacement, bubbleSizing, mixerIsAnimating, chairSeatLayout, localBounds
};
