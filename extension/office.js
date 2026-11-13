'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const childProcess = require('child_process');
const runstate = require('./runstate.js');

const DAY = 24 * 60 * 60 * 1000;
const PM_MAX_AGE = 2 * 60 * 60 * 1000;
const repoRoots = new Map();
const officeRepoNames = new Map();
function directory() { return process.env.AGENT_RUNS_DIR || path.join(os.homedir(), '.agent-runs'); }
function jsonFile(file, fallback) { try { const value = JSON.parse(fs.readFileSync(file, 'utf8')); return value; } catch (e) { return fallback; } }
function readPmStates() {
  let names = []; try { names = fs.readdirSync(directory()); } catch (e) { return []; }
  return names.filter((n) => /^pm-.*\.state\.json$/.test(n)).map((n) => jsonFile(path.join(directory(), n), null)).filter((x) => x && typeof x === 'object');
}
function readUserTurn() { const x = jsonFile(path.join(directory(), 'user-turn.json'), []); return Array.isArray(x) ? x.filter((v) => v && typeof v === 'object') : []; }
function repoName(cwd) { return path.basename(String(cwd || '').replace(/[\\/]$/, '')) || '(unknown)'; }
function repo(cwd) {
  if (!cwd) return '(unknown)';
  if (officeRepoNames.has(cwd)) return officeRepoNames.get(cwd);
  try {
    const common = childProcess.execFileSync('git', ['rev-parse', '--git-common-dir'], { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 2000, killSignal: 'SIGKILL' }).trim();
    if (common) {
      const commonDir = path.resolve(cwd, common);
      if (path.basename(commonDir) === '.git') {
        const name = path.basename(path.dirname(commonDir)) || repoName(cwd);
        if (officeRepoNames.size >= 200) officeRepoNames.clear();
        officeRepoNames.set(cwd, name);
        return name;
      }
    }
  } catch (e) {}
  return repoName(cwd);
}
function runItem(run, now, repoOf) {
  const elapsed = run.ended ? now - new Date(run.ended).getTime() : now - new Date(run.started).getTime();
  return Object.assign({}, run, { repo: repoOf(run.cwd), label: runstate.workerLabel(run), elapsedMs: Math.max(0, elapsed) });
}
function transcriptExists(run) {
  try { return typeof run.log === 'string' && fs.statSync(run.log).isFile(); } catch (e) { return false; }
}
function buildOffice(input) {
  input = input || {}; const now = input.now || Date.now(); const runs = Array.isArray(input.runs) ? input.runs : [];
  const failedRepos = new Map();
  const repoOf = typeof input.repoOf === 'function' ? input.repoOf : (cwd) => {
    if (failedRepos.has(cwd)) return failedRepos.get(cwd);
    const result = repo(cwd);
    if (!officeRepoNames.has(cwd) && cwd) failedRepos.set(cwd, result);
    return result;
  };
  const desks = ['pm', 'coding', 'review', 'qc', 'research'].map((id) => ({ id, title: id === 'pm' ? 'PM' : id === 'review' ? 'Review' : id === 'qc' ? 'QC' : id[0].toUpperCase() + id.slice(1), icon: id === 'pm' ? '🧭' : id === 'coding' ? '💻' : id === 'review' ? '🔎' : id === 'qc' ? '🧪' : '📚', state: 'idle', items: [] }));
  const pm = (input.pmStates || []).filter((s) => s && s.updated && now - new Date(s.updated).getTime() < PM_MAX_AGE);
  const attributedRuns = runs.flatMap((run) => {
    if (run.agent !== 'claude' || !run.sessionId) return [run];
    const ownPm = pm.find((state) => state.session === run.sessionId);
    if (ownPm) return [run];
    return !pm.some((state) => state.session && state.cwd === run.cwd) && transcriptExists(run) ? [run] : [];
  });
  for (const desk of desks.slice(1)) {
    const items = attributedRuns.filter((r) => runstate.roleOf(r) === desk.id && (r.status === 'running' || (r.ended && now - new Date(r.ended).getTime() < 10 * 60 * 1000))).map((r) => runItem(r, now, repoOf)).sort((a, b) => new Date(b.ended || b.started) - new Date(a.ended || a.started));
    desk.items = items;
    const running = items.filter((r) => r.status === 'running');
    if (running.some((r) => r.pendingAsk)) desk.state = 'asking';
    else if (running.length) desk.state = 'working';
    else if (items.length && !items[0].closed && (items[0].killed || !['done', 'exit 0'].includes(items[0].status))) desk.state = 'failed';
  }
  const qc = desks.find((desk) => desk.id === 'qc');
  for (const chain of (input.chains || [])) {
    if (chain.state !== 'running' || runs.some((run) => run.status === 'running' && (run.id === chain.id || run.id.startsWith(chain.id + '-')))) continue;
    qc.items.push({ id: chain.id, kind: 'chain', repo: repoOf(chain.root), label: 'chain ' + chain.phase,
      lastStep: chain.detail, status: 'running', elapsedMs: chain.elapsedMs });
    if (qc.state === 'idle') qc.state = 'working';
  }
  desks[0].items = pm.map((s) => {
    const itemRepo = repoOf(s.cwd); const age = Math.max(0, now - new Date(s.updated).getTime()); const state = age > 30 * 60 * 1000 ? 'idle' : s.state;
    return Object.assign({}, s, { repo: itemRepo, state, title: itemRepo + ' · ' + state + ' · ' + Math.floor(age / 60000) + 'm ago' });
  });
  desks[0].state = desks[0].items.some((x) => x.state === 'waiting-user') ? 'waiting-user' : desks[0].items.some((x) => x.state === 'working') ? 'working' : 'idle';
  const notices = (Array.isArray(input.userTurn) ? input.userTurn : []).filter((x) => x.time && now - new Date(x.time).getTime() < DAY).sort((a, b) => new Date(b.time) - new Date(a.time));
  const seenNotices = new Set();
  const turns = notices.filter((x) => { const key = String(x.title || '') + '\0' + String(x.url || ''); if (seenNotices.has(key)) return false; seenNotices.add(key); return true; });
  const prs = Array.isArray(input.prs) ? input.prs : [];
  desks.push({ id: 'user', title: 'User', icon: '👤', state: turns.length || prs.length ? 'waiting-user' : 'idle', items: turns.slice(0, 3).concat(prs).slice(0, 5).map((x) => Object.assign({}, x, { repo: repoOf(x.cwd) })) });
  return desks;
}
function resolveRepo(cwd) {
  if (repoRoots.has(cwd)) return repoRoots.get(cwd);
  let root = cwd;
  try { root = childProcess.execFileSync('git', ['rev-parse', '--show-toplevel'], { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim(); } catch (e) {}
  repoRoots.set(cwd, root);
  return root;
}
function prRepos(workspaceRoots, runs, pmStates, userTurn, options) {
  options = options || {}; const now = options.now || Date.now(); const resolve = options.resolve || resolveRepo;
  const candidates = []; const add = (x) => { if (x) candidates.push(x); };
  (workspaceRoots || []).forEach(add);
  (runs || []).filter((x) => x.ended || x.started).filter((x) => now - new Date(x.ended || x.started).getTime() < DAY).forEach((x) => add(x.cwd));
  (pmStates || []).filter((x) => x.updated && now - new Date(x.updated).getTime() < DAY).forEach((x) => add(x.cwd));
  (userTurn || []).filter((x) => x.time && now - new Date(x.time).getTime() < DAY).forEach((x) => add(x.cwd));
  const out = []; const seen = new Set(); const rawSeen = new Set();
  for (const value of candidates) {
    if (rawSeen.has(value)) continue; rawSeen.add(value);
    const root = resolve(value);
    if (!root || seen.has(root)) continue; try { if (!fs.statSync(root).isDirectory()) continue; } catch (e) { continue; }
    seen.add(root); out.push(root); if (out.length === 8) break;
  }
  return out;
}
module.exports = { buildOffice, readPmStates, readUserTurn, prRepos };
