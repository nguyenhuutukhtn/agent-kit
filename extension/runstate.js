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
const { createAgyFormatter } = require('./format_agy.js');
// The Office bubble uses the same sanitiser/60-char cap, so the action text cannot drift from it.
// scene.js is dependency-free, so this is not a cycle.
const { shortText } = require('./scene.js');

const RUNS_DIR = process.env.AGENT_RUNS_DIR || path.join(os.homedir(), '.agent-runs');
function runsDir() { return process.env.AGENT_RUNS_DIR || RUNS_DIR; }

function workerLabel(run) {
  run = run || {};
  const agent = typeof run.agent === 'string' && run.agent ? run.agent : 'unknown';
  const launcher = typeof run.launcher === 'string' && run.launcher ? run.launcher : agent;
  const model = typeof run.model === 'string' && run.model ? run.model : '';
  if (model) return launcher + '/' + model;
  const provider = typeof run.provider === 'string' && run.provider ? run.provider : '';
  const defaults = { codex: 'openai', 'agent-codex': 'openai', deepcode: 'deepseek', 'agent-deepseek': 'deepseek', qwen: 'qwen', 'agent-qwen': 'qwen', agy: 'google', 'agent-agy': 'google' };
  return launcher + (provider && provider !== defaults[launcher] ? '@' + provider : '');
}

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
  if (agent === 'agy') return createAgyFormatter();
  return (line) => { const row = formatLine(line); return row ? [row] : []; };
}

// One-line "what is it doing now": the newest command/file edit in the tail, or a pending question.
// Read-only shell verbs get their own icon, so a glance separates a search from a write.
const READ_COMMAND_RE = /^(cat|sed|head|tail|grep|rg|ls|find|wc|bat|fd|tree|stat|file|du|pwd|git diff|git show|git log|git status|npm ls|pnpm ls)\b/;
// Tools whose whole job is reading. deepcode/qwen/claude rows name the tool, not a shell verb, so the
// verb regex alone never matched them (a deepseek worker that grepped all day showed the write icon).
const READ_TOOLS = new Set(['read', 'grep', 'glob', 'read_file', 'grep_search', 'search', 'list_directory', 'list_files', 'view', 'view_file', 'read_many_files', 'web_fetch', 'webfetch']);
const EDIT_TOOLS = new Set(['edit', 'write', 'multiedit', 'notebookedit', 'apply_patch', 'str_replace_editor', 'write_file', 'edit_file']);

function toolHead(text) {
  // `$ tool {json}` -> { name, args }: args is the parsed object when the tail is JSON, else null.
  const body = String(text || '').replace(/^\$\s*/, '');
  const space = body.search(/\s/);
  const name = (space < 0 ? body : body.slice(0, space)).replace(/[^\w.-]/g, '');
  const rest = space < 0 ? '' : body.slice(space + 1).trim();
  let args = null;
  if (rest[0] === '{') { try { const parsed = JSON.parse(rest); if (parsed && typeof parsed === 'object') args = parsed; } catch (e) { args = null; } }
  // Formatters clip long arguments (`…`), so the JSON may not parse: the verb is still at the start of the value.
  if (!args && rest[0] === '{') {
    const clipped = /"(command|cmd|script|shell_command)"\s*:\s*"((?:[^"\\]|\\.)*)/.exec(rest);
    if (clipped) args = { [clipped[1]]: clipped[2] };
  }
  return { name, args, rest };
}

function commandOf(args) {
  if (!args) return '';
  for (const key of ['command', 'cmd', 'script', 'shell_command']) {
    const value = args[key];
    if (typeof value === 'string' && value.trim()) return value.trim();
    if (Array.isArray(value) && value.length && typeof value[0] === 'string') return value.join(' ').trim();
  }
  return '';
}

// A read-only tool keeps the read icon even when it reports an edit-shaped kind (some agents wrap every
// tool call as `cmd`); the command inside `$ shell {json}` is the one the verb regex must judge. Anything
// that is neither a known read/edit tool nor a shell wrapper falls back to `run`.
function actionKind(text) {
  const head = toolHead(text);
  const tool = head.name.toLowerCase() || '';
  const command = commandOf(head.args) || (head.args ? '' : head.rest);
  if (tool === 'shell' || tool === 'run_shell_command' || tool === 'bash' || tool === 'exec' || tool === 'terminal') {
    return READ_COMMAND_RE.test(command) ? 'read' : 'run';
  }
  if (READ_TOOLS.has(tool)) return 'read';
  if (EDIT_TOOLS.has(tool)) return 'edit';
  return READ_COMMAND_RE.test(String(text || '').replace(/^\$\s*/, '').trim()) ? 'read' : 'run';
}

// One pass over the tail: every line is formatted once and both the last `say` step and the newest
// cmd/edit row come out of the same row list (the office polls every 2 s; two passes doubled the cost).
function analyseTail(text, agent) {
  let say = '', found = null;
  const fn = formatter(agent);
  for (const line of String(text || '').split(/\r?\n/)) {
    let rows;
    try { rows = fn(line) || []; } catch (e) { continue; }
    for (const row of rows) {
      if (!row) continue;
      if (row.kind === 'say') { say = String(row.text || ''); continue; }
      if (row.kind === 'edit') found = { kind: 'edit', text: String(row.text || '') };
      else if (row.kind === 'cmd') found = { kind: actionKind(row.text), text: String(row.text || '') };
    }
  }
  return { lastStep: say.length > 60 ? say.slice(0, 59) + '…' : say, action: found };
}

function lastStep(text, agent) { return analyseTail(text, agent).lastStep; }

function lastAction(text, agent) { return analyseTail(text, agent).action; }

function actionOf(text, agent, ask) {
  if (ask) return { kind: 'ask', text: shortText(ask, 60) };
  const found = lastAction(text, agent);
  return found ? { kind: found.kind, text: shortText(found.text, 60) } : null;
}

// Registry cap minutes are written by agent-run; anything that is not a positive finite number (or a
// numeric string) is \"unknown\". `Number(true)` would otherwise turn a hand-edited `true` into `1m`.
function capMinutesOf(run) {
  const raw = run && run.capMinutes;
  const value = typeof raw === 'string' && /^\s*\d+(?:\.\d+)?\s*$/.test(raw) ? Number(raw) : raw;
  return typeof value === 'number' && Number.isFinite(value) && value > 0 ? value : null;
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

const sessionCache = new Map();
function cachedDeepcodeFile(run) {
  const key = JSON.stringify([run.id, run.started, run.cwd]);
  const now = Date.now();
  for (const [oldKey, entry] of sessionCache) if (now - entry.used > 60 * 60 * 1000) sessionCache.delete(oldKey);
  const cached = sessionCache.get(key);
  if (cached) {
    cached.used = now;
    if (cached.file) {
      try { if (fs.statSync(cached.file).isFile()) return cached.file; } catch (e) {}
      sessionCache.delete(key);
    } else if (now - cached.checked < 15000) return null;
  }
  const file = deepcodeFile(run);
  sessionCache.set(key, { file, checked: now, used: now });
  return file;
}

function ghostEnded(run) {
  if (run.status !== 'running' || !/^claude-[A-Za-z0-9._-]+$/.test(String(run.id || '')) ||
      (Number(run.pid) > 0 && isPidAlive(run.pid)) || (Number(run.runner) > 0 && isPidAlive(run.runner))) return null;
  let registryTime;
  try { registryTime = fs.statSync(path.join(runsDir(), run.id + '.run.json')).mtimeMs; } catch (e) { return null; }
  let logTime = 0;
  if (run.log) try { logTime = fs.statSync(run.log).mtimeMs; } catch (e) {}
  const last = Math.max(registryTime, logTime);
  return Date.now() - last >= 30 * 60 * 1000 ? new Date(last).toISOString() : null;
}

function state(run, options) {
  options = options || {};
  const liveHolder = run.status === 'running' && typeof run.holder !== 'boolean' && Number(run.holder) > 0 && isPidAlive(run.holder);
  const deadRunner = !liveHolder && run.status === 'running' && Number(run.runner) > 0 && !isPidAlive(run.runner);
  const ghostEnd = deadRunner || liveHolder ? null : ghostEnded(run);
  const status = ghostEnd ? 'done' : deadRunner ? 'stale' : run.status;
  const root = String(run.cwd || '');
  const start = new Date(run.started).getTime();
  const end = liveHolder ? Date.now() : run.ended ? new Date(run.ended).getTime() : ghostEnd ? new Date(ghostEnd).getTime() : Date.now();
  const recent = status === 'running' || (run.ended && Date.now() - end < 60000);
  const eligible = recent && (!options.workspaceRoots || inWorkspace(root, options.workspaceRoots));
  let text = eligible && run.log ? readTailSafeRepoLog(run.log, root, 64 * 1024) : null;
  const sessionFile = eligible && (run.agent === 'deepcode' || run.agent === 'glm') && cachedDeepcodeFile(run);
  if (sessionFile) { const session = readTailRegular(sessionFile, 64 * 1024); if (session !== null) text = (text || '') + '\n' + session; }
  const killed = String(run.status || '').indexOf('killed:') === 0 ? String(run.status).slice(7).trim() : null;
  const ask = eligible ? pendingAsk(root, run.id) : null;
  const tail = analyseTail(text, run.agent);
  return { id: run.id, agent: run.agent, launcher: typeof run.launcher === 'string' ? run.launcher : null, provider: typeof run.provider === 'string' ? run.provider : null, label: workerLabel(run), sessionId: typeof run.sessionId === 'string' ? run.sessionId : null, log: typeof run.log === 'string' ? run.log : null, role: roleOf(run), cwd: run.cwd, pid: run.pid, runner: run.runner, status, started: run.started,
    ended: liveHolder ? null : run.ended || ghostEnd || null, elapsedMs: Math.max(0, end - start), lastStep: tail.lastStep,
    model: typeof run.model === 'string' && run.model ? run.model : null,
    effort: typeof run.effort === 'string' && run.effort ? run.effort : null,
    capMinutes: capMinutesOf(run),
    action: !eligible ? null : ask ? { kind: 'ask', text: shortText(ask, 60) } : tail.action ? { kind: tail.action.kind, text: shortText(tail.action.text, 60) } : null,
    pendingAsk: ask, killed,
    closed: typeof run.closed === 'string' && run.closed ? run.closed : null };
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
  return names.map((f) => readRegistry(path.join(runsDir(), f))).filter(Boolean).map((run) => { const result = state(run, options); if (options && options.onRun) options.onRun(run, result); return result; });
}

function sameRun(prev, next) { return !!prev && !!next && prev.id === next.id && prev.started === next.started; }

function diff(prev, next) {
  const events = [];
  if (next && next.pendingAsk && (!prev || prev.pendingAsk !== next.pendingAsk)) events.push({ type: 'ask', run: next, question: next.pendingAsk });
  if (next && next.status !== 'running' && (!prev || prev.status === 'running')) events.push({ type: 'end', run: next, result: next.killed ? 'killed: ' + next.killed : next.status });
  return events;
}

module.exports = { RUNS_DIR, readRuns, readRegistry, state, roleOf, workerLabel, diff, sameRun, pendingAsk, analyseTail, lastStep, lastAction, actionOf, actionKind, capMinutesOf, isSafeRepoLogPath, readSafeRepoLog, deepcodeFile, isPidAlive };
