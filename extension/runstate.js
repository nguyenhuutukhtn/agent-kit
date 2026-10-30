'use strict';

// Pure Node run-state reader; no vscode dependency.
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { formatLine } = require('./format.js');
const { formatRow } = require('./format_deepcode.js');
const { formatQwen } = require('./format_qwen.js');
const { formatClaude } = require('./format_claude.js');

const RUNS_DIR = process.env.AGENT_RUNS_DIR || path.join(os.homedir(), '.agent-runs');
function runsDir() { return process.env.AGENT_RUNS_DIR || RUNS_DIR; }

function isSafeRepoLogPath(file, root) {
  const logs = path.join(root, 'build', 'logs');
  if (path.dirname(file) !== logs || !path.basename(file)) return false;
  try {
    const build = fs.lstatSync(path.join(root, 'build'));
    const dir = fs.lstatSync(logs);
    const entry = fs.lstatSync(file);
    return build.isDirectory() && dir.isDirectory() && entry.isFile() &&
      !build.isSymbolicLink() && !dir.isSymbolicLink() && !entry.isSymbolicLink() && entry.nlink === 1;
  } catch (e) { return false; }
}

function readSafeRepoLog(file, root) {
  if (!isSafeRepoLogPath(file, root)) return null;
  let fd;
  try {
    fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    const stat = fs.fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1) return null;
    return fs.readFileSync(fd, 'utf8');
  } catch (e) { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch (e) {} }
}

function readTailSafeRepoLog(file, root, limit) {
  if (!isSafeRepoLogPath(file, root)) return null;
  let fd;
  try {
    fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    const stat = fs.fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1) return null;
    const amount = Math.min(limit, stat.size);
    const buffer = Buffer.alloc(amount);
    fs.readSync(fd, buffer, 0, amount, stat.size - amount);
    return buffer.toString('utf8');
  } catch (e) { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch (e) {} }
}

function readTailRegular(file, limit) {
  let fd;
  try {
    fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    const stat = fs.fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1) return null;
    const amount = Math.min(limit, stat.size);
    const buffer = Buffer.alloc(amount);
    fs.readSync(fd, buffer, 0, amount, stat.size - amount);
    return buffer.toString('utf8');
  } catch (e) { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch (e) {} }
}

function readFirstLineRegular(file, limit) {
  let fd;
  try {
    fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    const stat = fs.fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1) return null;
    const amount = Math.min(limit, stat.size);
    const buffer = Buffer.alloc(amount);
    fs.readSync(fd, buffer, 0, amount, 0);
    return buffer.toString('utf8').split(/\r?\n/, 1)[0];
  } catch (e) { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch (e) {} }
}

function readRegular(file) {
  let fd;
  try {
    fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    const stat = fs.fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1) return null;
    return fs.readFileSync(fd, 'utf8');
  } catch (e) { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch (e) {} }
}

function readRegistry(file) {
  const text = readRegular(file);
  if (!text) return null;
  try { const run = JSON.parse(text); return run && run.id ? run : null; } catch (e) { return null; }
}

function deepcodeDirs(run) {
  const cwd = String(run.cwd || '');
  const hash = crypto.createHash('sha256').update(cwd).digest('hex').slice(0, 16);
  return [path.join(os.homedir(), '.deepcode', 'projects', cwd.replace(/\//g, '-')),
    path.join(os.homedir(), '.deepcode', 'projects', path.basename(cwd) + '-' + hash)];
}

function deepcodeFile(run) {
  const since = new Date(run.started).getTime();
  let best = null;
  const tried = new Set();
  for (const dir of deepcodeDirs(run)) {
    let names;
    try { names = fs.readdirSync(dir); } catch (e) { continue; }
    for (const name of names) {
      if (!name.endsWith('.jsonl')) continue;
      const file = path.join(dir, name);
      if (tried.has(file)) continue;
      tried.add(file);
      try {
        const stat = fs.statSync(file);
        if (!stat.isFile()) continue;
        let firstTime = 0;
        const first = readFirstLineRegular(file, 64 * 1024);
        try {
          const row = JSON.parse((first || '').split('\n', 1)[0]);
          firstTime = new Date(row.createTime || row.updateTime || 0).getTime();
        } catch (e) {}
        const score = firstTime >= since ? 2 : (stat.mtimeMs >= since ? 1 : 0);
        if (!score) continue;
        if (!best || score > best.score || stat.mtimeMs > best.mtime) best = { file, score, mtime: stat.mtimeMs };
      } catch (e) { /* one failed file must not abort the scan */ }
    }
  }
  return best && best.file;
}

function formatter(agent) {
  if (agent === 'deepcode' || agent === 'glm') return formatRow;
  if (agent === 'qwen') return formatQwen;
  if (agent === 'claude') return formatClaude;
  return (line) => { const row = formatLine(line); return row ? [row] : []; };
}

function lastStep(text, agent) {
  let last = '';
  const fn = formatter(agent);
  for (const line of String(text || '').split(/\r?\n/)) {
    try { for (const row of fn(line) || []) if (row && row.kind === 'say') last = String(row.text || ''); } catch (e) {}
  }
  return last.length > 60 ? last.slice(0, 59) + '…' : last;
}

function pendingAsk(root, id) {
  const askPath = path.join(root, 'build', 'logs', id + '.ask');
  const ask = readSafeRepoLog(askPath, root);
  if (ask === null) return null;
  const answerPath = path.join(root, 'build', 'logs', id + '.answer');
  const answer = readSafeRepoLog(answerPath, root);
  let askTime = 0, answerTime = 0;
  try { askTime = fs.statSync(askPath).mtimeMs; } catch (e) {}
  if (answer !== null) try { answerTime = fs.statSync(answerPath).mtimeMs; } catch (e) {}
  if (askTime <= answerTime) return null;
  return ask.split(/\r?\n/).filter(Boolean).pop() || null;
}

function inWorkspace(cwd, roots) {
  return roots.some((root) => cwd === root || cwd.startsWith(root.endsWith(path.sep) ? root : root + path.sep));
}

function state(run, options) {
  options = options || {};
  const deadRunner = run.status === 'running' && Number(run.runner) > 0 && !isPidAlive(run.runner);
  const status = deadRunner ? 'stale' : run.status;
  const root = String(run.cwd || '');
  const start = new Date(run.started).getTime();
  const end = run.ended ? new Date(run.ended).getTime() : Date.now();
  const recent = status === 'running' || (run.ended && Date.now() - end < 60000);
  const eligible = recent && (!options.workspaceRoots || inWorkspace(root, options.workspaceRoots));
  let text = eligible && run.log ? readTailSafeRepoLog(run.log, root, 64 * 1024) : null;
  const sessionFile = eligible && (run.agent === 'deepcode' || run.agent === 'glm') && deepcodeFile(run);
  if (sessionFile) { const session = readTailRegular(sessionFile, 64 * 1024); if (session !== null) text = (text || '') + '\n' + session; }
  const killed = String(run.status || '').indexOf('killed:') === 0 ? String(run.status).slice(7).trim() : null;
  return { id: run.id, agent: run.agent, role: roleOf(run), cwd: run.cwd, pid: run.pid, runner: run.runner, status, started: run.started,
    ended: run.ended || null, elapsedMs: Math.max(0, end - start), lastStep: lastStep(text, run.agent),
    pendingAsk: eligible ? pendingAsk(root, run.id) : null, killed };
}

function isPidAlive(pid) {
  if (!(Number(pid) > 0)) return true;
  try { process.kill(Number(pid), 0); return true; } catch (e) { return e.code === 'EPERM'; }
}

function roleOf(run) {
  const explicit = run && run.role;
  if (explicit === 'coding' || explicit === 'review' || explicit === 'qc' || explicit === 'research') return explicit;
  const id = String((run && run.id) || '');
  if (/(?:-R\d*|-R\d+[A-Za-z]|-rv\d*|-rv\d+[A-Za-z]|-DS|-review)$/i.test(id)) return 'review';
  if (/(?:-qc|-test)$/i.test(id)) return 'qc';
  if (String((run && run.agent) || '').toLowerCase() === 'claude') return 'research';
  return 'coding';
}

function readRuns(options) {
  let names = [];
  try { names = fs.readdirSync(runsDir()).filter((f) => f.endsWith('.run.json')); } catch (e) {}
  return names.map((f) => readRegistry(path.join(runsDir(), f))).filter(Boolean).map((run) => state(run, options));
}

function sameRun(prev, next) { return !!prev && !!next && prev.id === next.id && prev.started === next.started; }

function diff(prev, next) {
  const events = [];
  if (next && next.pendingAsk && (!prev || prev.pendingAsk !== next.pendingAsk)) events.push({ type: 'ask', run: next, question: next.pendingAsk });
  if (next && next.status !== 'running' && (!prev || prev.status === 'running')) events.push({ type: 'end', run: next, result: next.killed ? 'killed: ' + next.killed : next.status });
  return events;
}

module.exports = { RUNS_DIR, readRuns, readRegistry, state, roleOf, diff, sameRun, pendingAsk, lastStep, isSafeRepoLogPath, readSafeRepoLog, deepcodeFile, isPidAlive };
