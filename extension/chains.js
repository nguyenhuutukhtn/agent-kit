'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');

function clean(value) { return typeof value === 'string' ? value.replace(/[\x00-\x1f\x7f-\x9f]/g, ' ').slice(0, 200) : ''; }
function processAlive(pid) {
  try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; }
}
function readChains(options = {}) {
  const dir = path.join(options.dir || process.env.AGENT_RUNS_DIR || path.join(os.homedir(), '.agent-runs'), 'chains');
  const now = options.now === undefined ? Date.now() : options.now;
  const alive = options.alive || processAlive;
  let names;
  try { names = fs.readdirSync(dir); } catch (e) { return []; }
  const result = [];
  for (const name of names.filter((name) => name.endsWith('.json'))) {
    try {
      const file = path.join(dir, name);
      const record = JSON.parse(fs.readFileSync(file, 'utf8'));
      if (!record || typeof record.id !== 'string' || typeof record.state !== 'string') continue;
      if (record.state === 'running') {
        if (!Number.isInteger(record.pid) || record.pid <= 0 || !alive(record.pid)) continue;
      } else if (now - fs.statSync(file).mtimeMs >= 60000) continue;
      const started = Date.parse(record.started);
      const phaseStarted = Date.parse(record.phase_started);
      const startedMs = Number.isFinite(started) ? started : now;
      const phaseMs = Number.isFinite(phaseStarted) ? phaseStarted : startedMs;
      result.push({ id: record.id, root: record.root, roots: record.roots, phase: clean(record.phase) || 'starting', detail: clean(record.phase_detail),
        state: record.state, startedMs, phaseMs, elapsedMs: Math.max(0, now - startedMs) });
    } catch (e) { /* Ignore records being removed or malformed. */ }
  }
  return result;
}
function chainLabel(chain) {
  const detail = clean(chain.detail);
  return 'chain ' + clean(chain.phase) + ' · ' + Math.floor(chain.elapsedMs / 60000) + 'm' + (detail ? ' · ' + detail : '');
}
function inWorkspace(chain, workspaceRoots) {
  const roots = [chain.root, ...(Array.isArray(chain.roots) ? chain.roots : [])];
  return roots.some((root) => typeof root === 'string' && root && workspaceRoots.some((workspace) =>
    root === workspace || root.startsWith(workspace.endsWith(path.sep) ? workspace : workspace + path.sep)));
}
module.exports = { readChains, chainLabel, inWorkspace };
