'use strict';

const ROLES = ['coding', 'review', 'qc', 'research'];
const COLOURS = {
  codex: '#3fb950', deepseek: '#3794ff', qwen: '#a371f7', glm: '#f0883e',
  claude: '#d97757', pm: '#e3b341'
};
const ASSET_KEYS = ['desk', 'chair', 'computer', 'plant', 'board', 'character'];
const SEATS = [{ x: -1.45, z: 0 }, { x: 1.45, z: 0 }, { x: -1.45, z: 2.15 }, { x: 1.45, z: 2.15 }];
const seatSlots = new Map();
const openedRuns = new Set();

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

function shortText(value, limit) {
  const text = String(value || '');
  return text.length > limit ? text.slice(0, Math.max(0, limit - 1)) + '\u2026' : text;
}

function seatsFor(scope, ids) {
  const prefix = scope + ':';
  const active = new Set(ids.map(String));
  for (const key of Array.from(seatSlots.keys())) {
    if (key.indexOf(prefix) === 0 && !active.has(key.slice(prefix.length))) seatSlots.delete(key);
  }
  const used = new Set(ids.map((id) => seatSlots.get(prefix + String(id))).filter((index) => index != null));
  for (const id of ids) {
    const key = prefix + String(id);
    if (seatSlots.has(key)) continue;
    const index = SEATS.findIndex((seat, candidate) => !used.has(candidate));
    if (index < 0) throw new Error('visible office people exceed available seats');
    seatSlots.set(key, index); used.add(index);
  }
  return new Map(ids.map((id) => [String(id), SEATS[seatSlots.get(prefix + String(id))]]));
}

function person(item, kind, seat, failed) {
  const agent = kind === 'pm' ? 'pm' : String(item.agent || 'other').toLowerCase();
  const live = kind === 'pm' ? item.state === 'working' || item.state === 'waiting-user' : item.status === 'running';
  const waiting = live && !!(item.pendingAsk || item.state === 'waiting-user');
  const action = item.action && typeof item.action === 'object' && ['run', 'edit', 'read', 'ask'].includes(item.action.kind)
    ? { kind: item.action.kind, text: typeof item.action.text === 'string' ? item.action.text : '' } : null;
  const cap = item.capMinutes || item.capMin;
  const elapsed = Number(item.elapsedMs || 0) / 60000;
  return {
    id: kind === 'pm' ? 'pm:' + String(item.id || item.started || item.repo || '(unknown)') : item.id,
    kind,
    agent,
    colour: COLOURS[agent] || '#8b949e',
    tagColour: waiting ? '#ffd866' : cap && elapsed >= cap * 0.8 ? '#f0883e' : COLOURS[agent] || '#8b949e',
    tag: kind === 'pm' ? 'PM' : item.id,
    pose: failed ? 'idle' : waiting ? 'raiseHand' : 'work',
    state: failed ? 'failed' : waiting ? 'asking' : 'working',
    failed: !!failed,
    elapsedMs: item.elapsedMs,
    model: item.model,
    effort: item.effort,
    capMinutes: item.capMinutes || item.capMin,
    seat: seat || { x: 0, z: 0 },
    bubble: waiting && !failed ? shortText(item.pendingAsk || 'Waiting for you', 60) : null,
    action
  };
}

function time(value) {
  const n = new Date(value || 0).getTime();
  return Number.isFinite(n) ? n : 0;
}

function isFailure(item) {
  return item.status !== 'running' && !!item.ended && !['done', 'exit 0'].includes(item.status);
}

function recentFailure(item, now) {
  if (!isFailure(item)) return false;
  const ended = time(item.ended);
  if (ended <= 0) return false;
  if (!Number.isFinite(Number(now))) return true;
  return Number(now) - ended <= 30 * 60 * 1000;
}

function buildScene(desks, now) {
  now = Number.isFinite(Number(now)) ? Number(now) : Date.now();
  const list = Array.isArray(desks) ? desks : [];
  const byId = new Map(list.map((desk) => [desk.id, desk]));
  const roomMap = new Map();
  function room(repo) {
    if (!roomMap.has(repo)) {
      const clusters = {};
      for (const role of ROLES) clusters[role] = { people: [], seats: [], overflow: 0, failed: false };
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
    const visible = entries.slice(0, 4); const seats = seatsFor('pm:' + repo, visible.map((entry) => entry.key)); const entry = room(repo);
    entry.pm = visible.map(({ item, key }) => person(item, 'pm', seats.get(key), false)); entry.pmOverflow = Math.max(0, entries.length - visible.length);
  }

  for (const role of ROLES) {
    const desk = byId.get(role) || { items: [] };
    const groups = new Map();
    for (const item of desk.items || []) {
      if (!item) continue;
      const repo = String(item.repo || '(unknown)');
      if (!groups.has(repo)) groups.set(repo, []);
      if (item.status === 'running' || (!openedRuns.has(String(item.id)) && recentFailure(item, now))) groups.get(repo).push(item);
    }
    for (const [repo, items] of groups) {
      if (!items.length) continue;
      const cluster = room(repo).clusters[role];
      items.sort((a, b) => Number(recentFailure(b, now)) - Number(recentFailure(a, now)) || (recentFailure(a, now) ? time(b.ended) - time(a.ended) : time(a.started) - time(b.started)) || String(a.id).localeCompare(String(b.id)));
      const visible = items.slice(0, 4); const seats = seatsFor(role + ':' + repo, visible.map((item) => item.id));
      cluster.people = visible.map((item) => person(item, 'run', seats.get(String(item.id)), recentFailure(item, now)));
      cluster.seats = cluster.people.map((item) => item.seat);
      cluster.overflow = Math.max(0, items.length - 4);
      cluster.failed = cluster.people.some((item) => item.failed);
    }
  }

  const allRooms = Array.from(roomMap.values()).filter((entry) => entry.pm.length || ROLES.some((role) => entry.clusters[role].people.length || entry.clusters[role].failed)).sort((a, b) => a.id.localeCompare(b.id));
  const rooms = allRooms.slice(0, 6);
  const running = [];
  for (const role of ROLES) for (const item of (byId.get(role) || { items: [] }).items || []) if (item && item.status === 'running') running.push(item);
  const counts = new Map();
  for (const item of running) {
    const agent = String(item.agent || 'other').toLowerCase();
    if (!counts.has(agent)) counts.set(agent, { agent, running: 0, asking: 0 });
    const row = counts.get(agent); row.running++; if (item.pendingAsk) row.asking++;
  }
  const user = byId.get('user') || { state: 'idle', items: [] };
  let asking = 0, working = 0, failed = 0;
  for (const room of rooms) {
    for (const item of room.pm.concat(ROLES.flatMap((role) => room.clusters[role].people))) {
      if (item.state === 'failed') failed++;
      else if (item.state === 'asking') asking++;
      else working++;
    }
  }
  const statusStrip = { asking, working, failed };
  const output = {
    rooms,
    overflowRooms: Math.max(0, allRooms.length - 6),
    lobby: {
      board: Array.from(counts.values()).sort((a, b) => a.agent.localeCompare(b.agent)),
      user: { waiting: user.state === 'waiting-user', count: (user.items || []).length }
    },
    statusStrip
  };
  output.key = JSON.stringify(output, (key, value) => key === 'elapsedMs' ? undefined : value);
  return output;
}

function framePolicy(input) {
  input = input || {};
  if (!input.visible) return 'skip';
  if (input.dirty) return 'render';
  if (input.animating && input.now - input.lastFrameAt >= 1000 / 30) return 'render';
  return 'skip';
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
  const distance = Math.max(width / (2 * Math.tan(horizontal / 2)), height / (2 * Math.tan(vertical / 2)), depth / (2 * Math.tan(vertical / 2))) * (close ? 1.28 : 1.4);
  const direction = { x: 0.65, y: 0.55, z: -1 }; const length = Math.hypot(direction.x, direction.y, direction.z);
  const position = { x: target.x + direction.x / length * distance, y: target.y + direction.y / length * distance, z: target.z + direction.z / length * distance };
  return { position, target };
}

function openRun(id) { if (id) openedRuns.add(String(id)); }

module.exports = { assetPlan, assetPlacement, buildScene, framePolicy, openRun, seatTransform, placeSeatedCharacter, cameraFrame };
