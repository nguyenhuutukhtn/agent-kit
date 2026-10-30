'use strict';

const ROLES = ['coding', 'review', 'qc', 'research'];
const COLOURS = {
  codex: '#3fb950', deepseek: '#3794ff', qwen: '#a371f7', glm: '#f0883e',
  claude: '#d97757', pm: '#e3b341'
};
const ASSET_KEYS = ['desk', 'chair', 'computer', 'plant', 'board', 'character'];

function assetPlan(manifest) {
  const models = manifest && manifest.models && typeof manifest.models === 'object' ? manifest.models : {};
  const plan = {};
  for (const key of ASSET_KEYS) {
    const entry = models[key];
    plan[key] = entry && typeof entry.file === 'string' ? entry.file : null;
  }
  return plan;
}

function person(item, kind) {
  const agent = kind === 'pm' ? 'pm' : String(item.agent || 'other').toLowerCase();
  return {
    id: kind === 'pm' ? 'pm:' + String(item.repo || '(unknown)') : item.id,
    kind,
    agent,
    colour: COLOURS[agent] || '#8b949e',
    tag: kind === 'pm' ? 'PM' : item.id,
    pose: item.pendingAsk || item.state === 'waiting-user' ? 'raiseHand' : 'work'
  };
}

function time(value) {
  const n = new Date(value || 0).getTime();
  return Number.isFinite(n) ? n : 0;
}

function isFailure(item) {
  return item.status !== 'running' && !!item.ended && !['done', 'exit 0'].includes(item.status);
}

function buildScene(desks, now) {
  void now;
  const list = Array.isArray(desks) ? desks : [];
  const byId = new Map(list.map((desk) => [desk.id, desk]));
  const roomMap = new Map();
  function room(repo) {
    if (!roomMap.has(repo)) {
      const clusters = {};
      for (const role of ROLES) clusters[role] = { people: [], overflow: 0, failed: false };
      roomMap.set(repo, { id: repo, pm: [], clusters });
    }
    return roomMap.get(repo);
  }

  const pmDesk = byId.get('pm') || { items: [] };
  for (const item of pmDesk.items || []) {
    if (item && (item.state === 'working' || item.state === 'waiting-user')) room(String(item.repo || '(unknown)')).pm.push(person(item, 'pm'));
  }

  for (const role of ROLES) {
    const desk = byId.get(role) || { items: [] };
    const groups = new Map();
    for (const item of desk.items || []) {
      if (!item) continue;
      const repo = String(item.repo || '(unknown)');
      if (!groups.has(repo)) groups.set(repo, []);
      if (item.status === 'running') groups.get(repo).push(item);
    }
    for (const [repo, items] of groups) {
      const cluster = room(repo).clusters[role];
      items.sort((a, b) => time(a.started) - time(b.started) || String(a.id).localeCompare(String(b.id)));
      cluster.people = items.slice(0, 4).map((item) => person(item, 'run'));
      cluster.overflow = Math.max(0, items.length - 4);
    }
  }

  for (const role of ROLES) for (const item of (byId.get(role) || { items: [] }).items || []) {
    const repo = String(item && item.repo || '(unknown)');
    if (item && isFailure(item) && roomMap.has(repo)) roomMap.get(repo).clusters[role].failed = true;
  }

  const allRooms = Array.from(roomMap.values()).filter((entry) => entry.pm.length || ROLES.some((role) => entry.clusters[role].people.length)).sort((a, b) => a.id.localeCompare(b.id));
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
  const output = {
    rooms,
    overflowRooms: Math.max(0, allRooms.length - 6),
    lobby: {
      board: Array.from(counts.values()).sort((a, b) => a.agent.localeCompare(b.agent)),
      user: { waiting: user.state === 'waiting-user', count: (user.items || []).length }
    }
  };
  output.key = JSON.stringify(output);
  return output;
}

function framePolicy(input) {
  input = input || {};
  if (!input.visible) return 'skip';
  if (input.dirty) return 'render';
  if (input.animating && input.now - input.lastFrameAt >= 1000 / 30) return 'render';
  return 'skip';
}

module.exports = { assetPlan, buildScene, framePolicy };
