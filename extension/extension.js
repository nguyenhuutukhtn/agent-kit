'use strict';
// Agent Monitor 0.2: one live panel per run registered by agent-run in ~/.agent-runs, in the window whose
// workspace contains run.cwd. Sources: run.log (codex/qwen/raw), plus the deepcode session file for deepcode.
const fs = require('fs');
const os = require('os');
const path = require('path');
const childProcess = require('child_process');
const { formatLine } = require('./format.js');
const { formatRow } = require('./format_deepcode.js');
const { formatQwen } = require('./format_qwen.js');
const { formatClaude } = require('./format_claude.js');
const { createAgyFormatter } = require('./format_agy.js');
const { parseBrief } = require('./brief.js');
const runstate = require('./runstate.js');
const office = require('./office.js');
const chains = require('./chains.js');
const scene = require('./scene.js');

const STALE_MS = 10 * 60 * 1000;
const RUNS_DIR = process.env.AGENT_RUNS_DIR || path.join(os.homedir(), '.agent-runs');

function pollRun(current, raw) {
  if (!current || (current.status !== 'running' && current.status !== 'stale') || !raw) return null;
  const next = Object.assign({}, raw, runstate.state(raw));
  return next.status !== current.status || (next.ended || null) !== (current.ended || null) ? next : null;
}

function safeFile(root, operation, args, input) {
  const localHelper = path.join(__dirname, '..', 'lib', 'safefile.py');
  const helper = fs.existsSync(localHelper) ? localHelper
    : (process.env.AGENT_KIT_LIB
      ? path.join(process.env.AGENT_KIT_LIB, 'safefile.py')
      : path.join(os.homedir(), '.local', 'share', 'agent-kit', 'lib', 'safefile.py'));
  const result = childProcess.spawnSync('python3', [helper, '--root', root, operation].concat(args), {
    input, encoding: null
  });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    const error = new Error((result.stderr || Buffer.from('safe file operation failed')).toString().trim());
    error.code = result.status;
    throw error;
  }
  return result.stdout || Buffer.alloc(0);
}

function isRepoLog(file, root) {
  const expected = path.join(root, 'build', 'logs');
  return path.dirname(file) === expected;
}

function isSafeRepoLogPath(file, root) {
  const logs = path.join(root, 'build', 'logs');
  if (path.dirname(file) !== logs || path.basename(file) === '') return false;
  try {
    const buildStat = fs.lstatSync(path.join(root, 'build'));
    const logsStat = fs.lstatSync(logs);
    const fileStat = fs.lstatSync(file);
    return buildStat.isDirectory() && logsStat.isDirectory() && fileStat.isFile() &&
      buildStat.isSymbolicLink() === false && logsStat.isSymbolicLink() === false &&
      fileStat.isSymbolicLink() === false && fileStat.nlink === 1;
  } catch (e) {
    return false;
  }
}

function readSafeRepoLog(file, root) {
  if (!isSafeRepoLogPath(file, root)) return null;
  let fd;
  try {
    fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    const metadata = fs.fstatSync(fd);
    if (!metadata.isFile() || metadata.nlink !== 1) return null;
    return fs.readFileSync(fd, 'utf8');
  } catch (e) {
    return null;
  } finally {
    if (fd !== undefined) try { fs.closeSync(fd); } catch (e) { /* ignore */ }
  }
}

// Incremental line reader: poll(onLines) reads what was appended since the last call.
class Tail {
  constructor(getFile, fmt, root) { this.getFile = getFile; this.fmt = fmt; this.root = root; this.offset = 0; this.rest = ''; this.file = null; }
  poll(emit, flush) {
    const f = this.getFile();
    if (!f) return;
    if (f !== this.file) { this.file = f; this.offset = 0; this.rest = ''; }
    let fd;
    try {
      if (this.root && isRepoLog(f, this.root)) {
        if (!isSafeRepoLogPath(f, this.root)) return;
        fd = fs.openSync(f, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
        const metadata = fs.fstatSync(fd);
        if (!metadata.isFile() || metadata.nlink !== 1) throw new Error('unsafe repository log file');
      } else {
        fd = fs.openSync(f, 'r');
      }
      const size = fs.fstatSync(fd).size;
      if (size < this.offset) { this.offset = 0; this.rest = ''; }
      if (size > this.offset) {
        const buf = Buffer.alloc(size - this.offset);
        fs.readSync(fd, buf, 0, buf.length, this.offset);
        this.offset = size;
        const parts = (this.rest + buf.toString('utf8')).split('\n');
        this.rest = parts.pop(); // partial last line waits for its newline
        this.lines(parts, emit);
      }
      if (flush && this.rest) { const r = this.rest; this.rest = ''; this.lines([r], emit); }
    } catch (e) { /* file not there yet */ }
    finally { if (fd !== undefined) try { fs.closeSync(fd); } catch (e) { /* ignore */ } }
  }
  lines(parts, emit) {
    const out = [];
    for (const l of parts) {
      let r;
      try { r = this.fmt(l); } catch (e) { r = [{ kind: 'raw', text: l }]; }
      for (const x of r || []) if (x) out.push(x);
    }
    if (out.length) emit(out);
  }
}

const one = (fn) => (l) => { const f = fn(l); return f ? [f] : []; };

// Newest deepcode session file started at/after the run (legacy and hashed folders).
function deepcodeFile(run) {
  const cwd = String(run.cwd);
  const hash = require('crypto').createHash('sha256').update(cwd).digest('hex').slice(0, 16);
  const dirs = [path.join(os.homedir(), '.deepcode', 'projects', cwd.replace(/\//g, '-')),
    path.join(os.homedir(), '.deepcode', 'projects', path.basename(cwd) + '-' + hash)];
  const since = new Date(run.started).getTime() - 5000;
  let best = null;
  for (const dir of dirs) {
    let names;
    try { names = fs.readdirSync(dir); } catch (e) { continue; }
    for (const f of names) {
      if (!f.endsWith('.jsonl')) continue;
      const p = path.join(dir, f);
      let st;
      try { st = fs.statSync(p); } catch (e) { continue; }
      if (Math.max(st.birthtimeMs, st.mtimeMs) < since) continue;
      if (!best || st.mtimeMs > best.m) best = { p, m: st.mtimeMs };
    }
  }
  return best && best.p;
}

function sourcesFor(run) {
  const log = () => run.log;
  if (run.agent === 'deepcode' || run.agent === 'glm') {
    let found = null;
    return [new Tail(() => {
      if (!found) found = deepcodeFile(run);
      else try { if (fs.statSync(found).mtimeMs < new Date(run.started).getTime()) found = deepcodeFile(run); } catch (e) { found = deepcodeFile(run); }
      return found;
    }, formatRow), new Tail(log, one(formatLine), run.cwd)];
  }
  if (run.agent === 'qwen') return [new Tail(log, formatQwen, run.cwd)];
  if (run.agent === 'claude') return [new Tail(log, formatClaude, run.cwd)];
  if (run.agent === 'agy') return [new Tail(log, createAgyFormatter(), run.cwd)];
  return [new Tail(log, one(formatLine), run.cwd)];
}

function inWorkspace(vscode, cwd) {
  const c = String(cwd || '');
  return (vscode.workspace.workspaceFolders || []).some((f) => {
    const p = f.uri.fsPath;
    return c === p || c.startsWith(p.endsWith(path.sep) ? p : p + path.sep);
  });
}

function activate(context) {
  const vscode = require('vscode');
  try { fs.mkdirSync(RUNS_DIR, { recursive: true }); } catch (e) { /* ignore */ }
  const panels = new Map(); // id -> {panel, setRun, dispose}
  const observedRuns = new Map();
  const startedAt = Date.now();
  const statusItems = new Map();
  const previous = new Map();
  const seenEvents = new Set((context.globalState && context.globalState.get('agentMonitor.events')) || []);

  function rememberEvent(key) {
    seenEvents.add(key);
    if (context.globalState) context.globalState.update('agentMonitor.events', Array.from(seenEvents).slice(-200));
  }

  function openStatusRun(run) {
    const raw = runstate.readRegistry(path.join(runstate.RUNS_DIR, run.id + '.run.json'));
    openPanel(raw || run, false);
  }

  function refreshStatus(initial, scanInitial) {
    const entries = [];
    const runs = runstate.readRuns({ workspaceRoots: (vscode.workspace.workspaceFolders || []).map((f) => f.uri.fsPath),
      onRun(raw, state) { entries.push({ raw, state }); } }).filter((r) => inWorkspace(vscode, r.cwd));
    scanRuns(entries, scanInitial);
    const now = Date.now();
    for (const run of runs) {
      const old = previous.get(run.id);
      if (!initial) {
        for (const event of runstate.diff(old, run)) {
          const key = run.id + run.started + event.type;
          if (seenEvents.has(key)) continue;
          rememberEvent(key);
          const action = 'Open tab';
          if (event.type === 'ask' && (notifyMode === 'all' || notifyMode === 'asks'))
            vscode.window.showWarningMessage(run.id + ' is waiting: ' + event.question, action).then((choice) => { if (choice === action) openStatusRun(run); });
          if (event.type === 'end' && notifyMode === 'all') {
            const bad = run.status !== 'exit 0' && run.status !== 'done';
            if (bad) {
              const message = run.killed ? run.id + ' killed: ' + run.killed : run.id + ' finished: ' + run.status;
              vscode.window.showWarningMessage(message, action).then((choice) => { if (choice === action) openStatusRun(run); });
            }
          }
        }
      }
      previous.set(run.id, run);
      if (run.status === 'running' || (run.ended && now - new Date(run.ended).getTime() < 60000)) {
        let item = statusItems.get(run.id);
        if (!item) {
          item = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 50);
          item.command = { command: 'agentMonitor.openStatusRun', title: 'Open agent run', arguments: [run] };
          statusItems.set(run.id, item);
        }
        const elapsed = Math.floor(run.elapsedMs / 60000);
        item.text = (run.pendingAsk ? '$(question)' : '$(sync~spin)') + ' ' + run.id + ' · ' + runstate.workerLabel(run) + ' · ' + elapsed + 'm · ' + (run.lastStep || '');
        item.tooltip = run.pendingAsk || run.status;
        item.show();
      } else if (statusItems.has(run.id)) { statusItems.get(run.id).dispose(); statusItems.delete(run.id); }
    }
    const chainRecords = chains.readChains().filter((chain) => chains.inWorkspace(chain,
      (vscode.workspace.workspaceFolders || []).map((f) => f.uri.fsPath)));
    const chainKeys = new Set();
    for (const chain of chainRecords) {
      const key = 'chain:' + chain.id;
      chainKeys.add(key);
      let item = statusItems.get(key);
      if (!item) {
        item = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 49);
        statusItems.set(key, item);
      }
      const running = chain.state === 'running';
      const icon = running ? '$(sync~spin)' : chain.state.startsWith('READY') ? '$(check)' : '$(warning)';
      item.text = icon + ' ' + chain.id + ' · ' + (running ? chains.chainLabel(chain) : chain.state);
      item.tooltip = chain.state + (chain.detail ? ' · ' + chain.detail : '');
      item.show();
    }
    for (const [id, item] of statusItems) if (!runs.some((r) => r.id === id) && !chainKeys.has(id)) { item.dispose(); statusItems.delete(id); }
    return runs.some((r) => r.status === 'running') || chainRecords.some((chain) => chain.state === 'running');
  }
  let notifyMode = 'all';
  try { notifyMode = vscode.workspace.getConfiguration('agentMonitor').get('notify', 'all'); } catch (e) {}
  context.subscriptions.push(vscode.commands.registerCommand('agentMonitor.openStatusRun', (run) => openStatusRun(run)));
  context.subscriptions.push({ dispose() { for (const item of statusItems.values()) item.dispose(); } });
  let statusTimer = null;
  let watchTimer = null;
  let statusDisposed = false;
  let live = false;
  function scheduleStatus(initial, scanInitial) {
    if (statusDisposed) return;
    clearTimeout(statusTimer);
    try { live = refreshStatus(initial, scanInitial); }
    catch (e) { /* retry on the next tick */ }
    finally {
      if (!statusDisposed) statusTimer = setTimeout(() => scheduleStatus(false, false), live ? 2000 : 15000);
    }
  }
  let registryWatch = null;
  try {
    registryWatch = fs.watch(RUNS_DIR, (event, name) => {
      if (name && !String(name).endsWith('.run.json')) return;
      clearTimeout(watchTimer);
      watchTimer = setTimeout(() => { watchTimer = null; scheduleStatus(false, false); }, 200);
    });
    registryWatch.on('error', () => { if (registryWatch) registryWatch.close(); registryWatch = null; });
  } catch (e) { /* polling remains the fallback */ }
  context.subscriptions.push({ dispose() { statusDisposed = true; clearTimeout(statusTimer); clearTimeout(watchTimer); if (registryWatch) registryWatch.close(); } });
  scheduleStatus(true, true);

  function readRun(file) {
    try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch (e) { return null; }
  }

  function onRunFile(uri, initial, suppliedRun, suppliedState) {
    const run = suppliedRun || readRun(uri.fsPath);
    if (!run || !run.id || !inWorkspace(vscode, run.cwd)) return;
    const normalized = Object.assign({}, run, suppliedState || runstate.state(run));
    const existing = panels.get(run.id);
    if (existing) { existing.setRun(normalized); observedRuns.set(run.id, run.started); return; }
    if (normalized.status !== 'running' && normalized.status !== 'stale') return;
    if (initial) {
      const age = startedAt - new Date(run.started).getTime();
      if (!(age < STALE_MS)) return;
    }
    openPanel(normalized, true);
    observedRuns.set(run.id, run.started);
  }

  function openPanel(run, preserveFocus) {
    const existing = panels.get(run.id);
    if (existing) { existing.panel.reveal(undefined, preserveFocus); existing.setRun(run); return; }
    const panel = vscode.window.createWebviewPanel(
      'agentMonitor', panelTitle(run),
      { viewColumn: vscode.ViewColumn.Beside, preserveFocus },
      { enableScripts: true, retainContextWhenHidden: true });
    const nonce = require('crypto').randomBytes(16).toString('hex');
    panel.webview.html = html(nonce, panel.webview.cspSource, !!run.readonly);

    let current = run;
    let ready = false;
    const queue = [];
    const post = (m) => { if (ready) panel.webview.postMessage(m); else queue.push(m); };
    if (run.brief) {
      const briefText = readSafeRepoLog(run.brief, run.cwd);
      if (briefText !== null) try { post({ type: 'brief', brief: parseBrief(briefText) }); } catch (e) { /* unavailable */ }
    }
    let sources = sourcesFor(run);
    const emit = (lines) => post({ type: 'lines', lines });
    const readNew = (flush) => { for (const s of sources) s.poll(emit, flush); };

    function setRun(r) {
      const reused = !runstate.sameRun(current, r);
      const previousStatus = current.status;
      const logChanged = current.log !== r.log;
      if ((reused || logChanged) && watcher) { watcher.close(); watcher = null; }
      current = r;
      if (reused) {
        sources = sourcesFor(r);
        post({ type: 'reset', started: r.started });
        if (r.brief) { const briefText = readSafeRepoLog(r.brief, r.cwd); if (briefText !== null) try { post({ type: 'brief', brief: parseBrief(briefText) }); } catch (e) {} }
      }
      post({ type: 'run', run: r });
      if ((reused || r.status !== previousStatus) && r.status !== 'running' && r.status !== 'stale') readNew(true);
      if (reused || logChanged || r.status !== previousStatus) configureTab();
    }

    let watcher = null;
    let poll = null;
    let tabDisposed = false;
    function configureTab() {
      clearTimeout(poll); poll = null;
      if (watcher && (tabDisposed || current.status !== 'running')) { watcher.close(); watcher = null; }
      if (tabDisposed) return;
      if (current.status !== 'running' && current.status !== 'stale') {
        poll = setTimeout(() => { poll = null; if (!tabDisposed) readNew(true); }, 1000);
        return;
      }
      if (!watcher && current.status === 'running' && current.log && isSafeRepoLogPath(current.log, current.cwd)) {
        try { watcher = fs.watch(current.log, () => readNew(false)); } catch (e) { watcher = null; }
      }
      poll = setTimeout(() => {
        readNew(false);
        const raw = readRun(path.join(RUNS_DIR, current.id + '.run.json'));
        const next = pollRun(current, raw);
        if (next) setRun(next); else configureTab();
      }, current.status === 'stale' ? 15000 : 1000);
    }
    readNew(current.status !== 'running' && current.status !== 'stale');
    configureTab();

    panel.webview.onDidReceiveMessage((m) => {
      if (m.type === 'ready') {
        ready = true;
        panel.webview.postMessage({ type: 'run', run: current });
        while (queue.length) panel.webview.postMessage(queue.shift());
      } else if (m.type === 'tell' && typeof m.text === 'string' && m.text.trim()) {
        const d = new Date();
        const hh = String(d.getHours()).padStart(2, '0');
        const mm = String(d.getMinutes()).padStart(2, '0');
        try {
          safeFile(current.cwd, 'append', [`${current.id}.pm`], `${hh}:${mm} ${m.text.trim()}\n`);
          post({ type: 'lines', lines: [{ kind: 'pm', text: '📨 ' + m.text.trim() }] });
        } catch (e) {
          vscode.window.showErrorMessage('Agent Monitor: cannot write .pm file: ' + e.message);
        }
      }
    });

    const entry = { panel, setRun, dispose() { tabDisposed = true; if (watcher) watcher.close(); clearTimeout(poll); } };
    panel.onDidDispose(() => { entry.dispose(); panels.delete(run.id); });
    panels.set(run.id, entry);
  }

  const watcher = vscode.workspace.createFileSystemWatcher(new vscode.RelativePattern(vscode.Uri.file(RUNS_DIR), '*.run.json'));
  watcher.onDidCreate((u) => onRunFile(u, false));
  watcher.onDidChange((u) => onRunFile(u, false));
  context.subscriptions.push(watcher, { dispose() { for (const p of panels.values()) p.dispose(); } });

  // The status read supplies this scan so each tick reads the registry only once.
  function scanRuns(entries, initial) {
    for (const entry of entries) {
      const raw = entry.raw;
      if (observedRuns.get(raw.id) === raw.started) continue;
      onRunFile(null, !!initial, raw, entry.state);
    }
  }

  context.subscriptions.push(vscode.commands.registerCommand('agentMonitor.openRun', async () => {
    let files = [];
    try { files = fs.readdirSync(RUNS_DIR).filter((f) => f.endsWith('.run.json')); } catch (e) { /* none */ }
    const items = files.map((f) => {
      const p = path.join(RUNS_DIR, f);
      const run = readRun(p);
      return run && inWorkspace(vscode, run.cwd)
        ? { label: run.id, description: `${runstate.workerLabel(run)} · ${run.status}`, detail: run.started, run, mtime: fs.statSync(p).mtimeMs } : null;
    }).filter(Boolean).sort((a, b) => b.mtime - a.mtime);
    if (!items.length) { vscode.window.showInformationMessage('No agent runs found for this workspace.'); return; }
    const pick = await vscode.window.showQuickPick(items, { placeHolder: 'Open agent run' });
    if (pick) openPanel(pick.run, false);
  }));

  // The office uses one model/cache for its editor panel and sidebar view.
  const officeViews = new Set();
  let officePanel = null;
  let officeModel = [];
  const prCache = new Map();
  let officeRefreshing = false;
  function officeVisible() { return !!(officePanel && officePanel.visible) || Array.from(officeViews).some((v) => v.visible); }
  // Seat slots and dismissed failures are module state shared by every office surface: clear them only when
  // the last one goes away, otherwise closing the panel re-seats the still-open sidebar view from scratch.
  function resetOfficeSceneIfGone() { if (!officePanel && !officeViews.size) scene.resetSceneState(); }
  function officePost(message) {
    if (officePanel && officePanel.visible) officePanel.webview.postMessage(message);
    for (const view of officeViews) if (view.visible) view.webview.postMessage(message);
  }
  function getPr(repo, done) {
    const old = prCache.get(repo); if (old && Date.now() - old.time < 60000) return done(old.value);
    const child = childProcess.execFile('gh', ['pr', 'list', '--author', '@me', '--state', 'open', '--json', 'number,title,url'], { cwd: repo, timeout: 10000 }, (error, stdout) => {
      let value; try { value = error ? [{ title: 'PRs unavailable (' + path.basename(repo) + ')' }] : JSON.parse(stdout); } catch (e) { value = [{ title: 'PRs unavailable (' + path.basename(repo) + ')' }]; }
      prCache.set(repo, { time: Date.now(), value }); done(value);
    });
    if (child && child.stdin) child.stdin.end();
  }
  function officePrKey(rows) { return JSON.stringify(rows); }
  function refreshOffice() {
    if (!officeVisible() || officeRefreshing) return;
    officeRefreshing = true;
    let runs; let pmStates; let userTurn; let repos; let chainRecords;
    let syncReady = false; let syncPrKey;
    try {
      chainRecords = chains.readChains();
      runs = runstate.readRuns(); pmStates = office.readPmStates(); userTurn = office.readUserTurn();
      repos = office.prRepos((vscode.workspace.workspaceFolders || []).map((f) => f.uri.fsPath), runs, pmStates, userTurn);
      const cachedPrs = [];
      for (const repo of repos) { const cached = prCache.get(repo); if (cached) cached.value.forEach((x) => cachedPrs.push(Object.assign({}, x, { cwd: repo, repo: path.basename(repo) }))); }
      const now = Date.now();
      officeModel = office.buildOffice({ runs, chains: chainRecords, pmStates, userTurn, prs: cachedPrs, now });
      officePost({ type: 'office', desks: officeModel, scene: scene.buildScene(officeModel, now) });
      syncPrKey = officePrKey(cachedPrs);
      syncReady = true;
    } catch (e) { return; }
    finally { if (!syncReady) officeRefreshing = false; }
    let i = 0; const prs = [];
    const finish = () => { try { if (officePrKey(prs) !== syncPrKey) { const now = Date.now(); officeModel = office.buildOffice({ runs, chains: chainRecords, pmStates, userTurn, prs, now }); officePost({ type: 'office', desks: officeModel, scene: scene.buildScene(officeModel, now) }); } } finally { officeRefreshing = false; } };
    const next = () => {
      if (i >= repos.length) { finish(); return; }
      const repo = repos[i++];
      try { getPr(repo, (rows) => { try { rows.forEach((x) => prs.push(Object.assign({}, x, { cwd: repo, repo: path.basename(repo) }))); next(); } catch (e) { officeRefreshing = false; } }); } catch (e) { officeRefreshing = false; }
    };
    next();
  }
  function officePanelOpen() {
    if (officePanel) { officePanel.reveal(undefined, false); return; }
    const media = vscode.Uri.joinPath(context.extensionUri, 'media');
    officePanel = vscode.window.createWebviewPanel('agentMonitor.office', 'Agent Office', vscode.ViewColumn.Beside, { enableScripts: true, retainContextWhenHidden: true, localResourceRoots: [media] });
    const bundleUri = officePanel.webview.asWebviewUri(vscode.Uri.joinPath(media, 'office3d.js'));
    officePanel.webview.html = officeHtml3d(require('crypto').randomBytes(16).toString('hex'), officePanel.webview.cspSource, bundleUri);
    officePanel.onDidDispose(() => { officePanel = null; resetOfficeSceneIfGone(); });
    officePanel.webview.onDidReceiveMessage((m) => officeMessage(m, officePanel));
    officePanel.onDidChangeViewState(() => { officePanel.webview.postMessage({ type: 'visible', value: officePanel.visible }); refreshOffice(); }); refreshOffice();
  }
  function officeMessage(message, target) {
    if (!message || typeof message !== 'object') return;
    if (message.type === 'ready') { target.webview.postMessage({ type: 'office', desks: officeModel, scene: scene.buildScene(officeModel, Date.now()) }); return; }
    if (message.type === 'run') { const run = officeModel.reduce((a, d) => a.concat(d.items || []), []).find((x) => x.id === message.id); if (run) { scene.openRun(message.id, run, undefined, message.state); openStatusRun(run); refreshOffice(); } }
    if (message.type === 'url') { const item = officeModel.reduce((a, d) => a.concat(d.items || []), []).find((x) => x.url === message.url); if (item) { const uri = vscode.Uri.parse(item.url); if (uri.scheme === 'http' || uri.scheme === 'https') vscode.env.openExternal(uri); } }
  }
  context.subscriptions.push(vscode.commands.registerCommand('agentMonitor.openOffice', officePanelOpen));
  const officeStatus = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 40); officeStatus.text = '🏢 Office'; officeStatus.command = 'agentMonitor.openOffice'; officeStatus.tooltip = 'Agent Office'; officeStatus.show(); context.subscriptions.push(officeStatus);
  const provider = { resolveWebviewView(view) { officeViews.add(view); view.webview.options = { enableScripts: true }; view.webview.html = officeHtml(require('crypto').randomBytes(16).toString('hex'), view.webview.cspSource); view.webview.onDidReceiveMessage((m) => officeMessage(m, view)); view.onDidDispose(() => { officeViews.delete(view); resetOfficeSceneIfGone(); }); view.onDidChangeVisibility(() => refreshOffice()); refreshOffice(); } };
  context.subscriptions.push(vscode.window.registerWebviewViewProvider('agentMonitor.office', provider));
  const officePoll = setInterval(refreshOffice, 2000); context.subscriptions.push({ dispose() { clearInterval(officePoll); } });
}

function officeHtml(nonce, cspSource) {
  return `<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src ${cspSource} 'nonce-${nonce}'; script-src 'nonce-${nonce}';"><style nonce="${nonce}">body{font-family:var(--vscode-font-family);color:var(--vscode-foreground);padding:8px}.desk{border:1px solid var(--vscode-panel-border);border-radius:6px;padding:8px;margin:0 0 8px}.title{font-weight:bold}.state{float:right;border-radius:4px;padding:1px 5px}.working{color:#3794ff}.asking,.waiting-user{color:#cca700}.failed{color:#f14c4c}.idle{color:var(--vscode-descriptionForeground)}button{display:block;border:0;background:none;color:inherit;text-align:left;padding:2px 0;cursor:pointer;width:100%;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}</style></head><body><main id="office"></main><script nonce="${nonce}">const api=acquireVsCodeApi(),box=document.getElementById('office');let model=[];function draw(ds){model=ds||[];box.textContent='';for(const d of model){const el=document.createElement('section');el.className='desk';const h=document.createElement('div');h.className='title';h.textContent=d.icon+' '+d.title;const s=document.createElement('span');s.className='state '+d.state;s.textContent=d.state;h.appendChild(s);el.appendChild(h);for(const x of (d.items||[]).slice(0,5)){const b=document.createElement('button');b.textContent=x.id?(x.id+' · '+(x.repo||'')+' · '+Math.floor((x.elapsedMs||0)/60000)+'m · '+(x.pendingAsk||x.lastStep||x.status||'')):(x.number?'#'+x.number+' '+x.title:(x.title||x.body||''));if(x.id)b.onclick=()=>api.postMessage({type:'run',id:x.id});else if(x.url)b.onclick=()=>api.postMessage({type:'url',url:x.url});el.appendChild(b)}box.appendChild(el)}}window.addEventListener('message',e=>{if(e.data&&e.data.type==='office')draw(e.data.desks)});api.postMessage({type:'ready'});</script></body></html>`;
}

function officeHtml3d(nonce, cspSource, bundleUri) {
  return `<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src ${cspSource} 'nonce-${nonce}'; script-src ${cspSource} 'nonce-${nonce}'; connect-src ${cspSource} blob:; img-src ${cspSource} blob:;"><style nonce="${nonce}">html,body{margin:0;width:100%;height:100%;overflow:hidden;background:#18202b;font-family:var(--vscode-font-family);color:var(--vscode-foreground)}#office3d{display:block;width:100%;height:100%}#office2d{display:none;overflow:auto;box-sizing:border-box;height:100%;padding:42px 8px 8px;background:var(--vscode-editor-background)}#switch{position:fixed;z-index:4;top:8px;right:8px;padding:3px;border-radius:6px;background:rgba(10,15,22,.78)}#switch button{border:0;border-radius:4px;padding:4px 8px;background:transparent;color:#dcecff;cursor:pointer}#switch button.active{background:#3794ff}#status-strip{position:fixed;z-index:3;top:8px;left:8px;display:flex;gap:5px}.chip{border:0;border-radius:14px;padding:5px 9px;background:rgba(10,15,22,.86);color:#dcecff;cursor:pointer}.chip.dim{opacity:.42;cursor:default}.ask{color:#ffd866}.work{color:#67b7ff}.done{color:#56d364}.bad{color:#ff777d}.desk{border:1px solid var(--vscode-panel-border);border-radius:6px;padding:8px;margin:0 0 8px}.title{font-weight:bold}.state{float:right;border-radius:4px;padding:1px 5px}.working{color:#3794ff}.asking,.waiting-user{color:#cca700}.failed{color:#f14c4c}.idle{color:var(--vscode-descriptionForeground)}#office2d button{display:block;border:0;background:none;color:inherit;text-align:left;padding:2px 0;cursor:pointer;width:100%;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}</style></head><body><div id="switch"><button id="mode3d">3D</button><button id="mode2d">2D</button></div><div id="status-strip"></div><canvas id="office3d"></canvas><main id="office2d"></main><script nonce="${nonce}">const api=acquireVsCodeApi(),box=document.getElementById('office2d'),canvas=document.getElementById('office3d'),three=document.getElementById('mode3d'),two=document.getElementById('mode2d'),strip=document.getElementById('status-strip')||{style:{},textContent:'',appendChild(){}};window.officeApi=api;let model=[],sceneModel=null,cycles={asking:0,working:0,finished:0,failed:0};const labels={asking:'Cần bạn',working:'Đang làm',finished:'Vừa xong',failed:'Lỗi'},classes={asking:'ask',working:'work',finished:'done',failed:'bad'};function draw(ds){model=ds||[];box.textContent='';for(const d of model){const el=document.createElement('section');el.className='desk';const h=document.createElement('div');h.className='title';h.textContent=d.icon+' '+d.title;const s=document.createElement('span');s.className='state '+d.state;s.textContent=d.state;h.appendChild(s);el.appendChild(h);for(const x of (d.items||[]).slice(0,5)){const b=document.createElement('button');b.textContent=x.id?(x.id+' · '+(x.repo||'')+' · '+Math.floor((x.elapsedMs||0)/60000)+'m · '+(x.pendingAsk||x.lastStep||x.status||'')):(x.number?'#'+x.number+' '+x.title:(x.title||x.body||''));if(x.id)b.onclick=()=>api.postMessage({type:'run',id:x.id});else if(x.url)b.onclick=()=>api.postMessage({type:'url',url:x.url});el.appendChild(b)}box.appendChild(el)}}function drawStrip(s){strip.textContent='';const counts=(s&&s.statusStrip)||{};for(const kind of ['asking','working','finished','failed']){const b=document.createElement('button');b.className='chip '+classes[kind]+(counts[kind]?'':' dim');b.textContent=labels[kind]+' '+(counts[kind]||0);b.onclick=()=>{if(counts[kind]&&window.office3dFocus){window.office3dFocus(kind,cycles[kind]);cycles[kind]=(cycles[kind]+1)%(counts[kind]);}};strip.appendChild(b)}}let available=false;try{const probe=document.createElement('canvas');available=!!(probe.getContext('webgl2')||probe.getContext('webgl'))}catch(e){}const saved=api.getState()||{};function mode(value){const use3d=value==='3d'&&available;canvas.style.display=use3d?'block':'none';box.style.display=use3d?'none':'block';strip.style.display=use3d?'flex':'none';three.className=use3d?'active':'';two.className=use3d?'':'active';if(use3d&&window.office3dRefresh)window.office3dRefresh()}function failed(){available=false;three.disabled=true;mode('2d')}three.onclick=()=>{api.setState({mode:'3d'});mode('3d')};two.onclick=()=>{api.setState({mode:'2d'});mode('2d')};window.addEventListener('message',e=>{if(e.data&&e.data.type==='office'){draw(e.data.desks);sceneModel=e.data.scene;window.officeScene=sceneModel;drawStrip(sceneModel)}});if(available){const script=document.createElement('script');script.nonce='${nonce}';script.src='${bundleUri}';script.onerror=failed;script.onload=()=>{if(!window.office3dLoaded)failed()};window.addEventListener('error',e=>{if(e.filename===script.src)failed()});document.body.appendChild(script)}else three.disabled=true;mode(saved.mode||'3d');api.postMessage({type:'ready'});</script></body></html>`;
}

function panelTitle(run) {
  return run.readonly ? `claude ${String(run.id).replace(/^claude-/, '')}` : `agent ${run.id} · ${runstate.workerLabel(run)}`;
}

function html(nonce, cspSource, readonly) {
  return `<!DOCTYPE html>
<html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src ${cspSource} 'nonce-${nonce}'; script-src 'nonce-${nonce}';">
<style nonce="${nonce}">
  body { margin:0; padding:0; display:flex; flex-direction:column; height:100vh; font-family:var(--vscode-font-family); color:var(--vscode-foreground); background:var(--vscode-editor-background); }
  #head { padding:6px 10px; border-bottom:1px solid var(--vscode-panel-border); display:flex; gap:12px; align-items:center; flex-wrap:wrap; }
  #status { font-weight:bold; }
  #status.running { color:var(--vscode-charts-yellow, #cca700); }
  #status.ok { color:var(--vscode-charts-green, #388a34); }
  #status.bad { color:var(--vscode-charts-red, #f14c4c); }
  #log { flex:1; overflow-y:auto; padding:6px 10px; font-family:var(--vscode-editor-font-family); font-size:var(--vscode-editor-font-size); }
  #jump { display:none; align-self:center; margin:3px; }
  #brief { margin:8px 10px 0; max-height:40vh; overflow-y:auto; flex-shrink:0; }
  #brief .meta { opacity:.65; font-size:.9em; white-space:pre-wrap; }
  #brief h4 { margin:8px 0 2px; }
  #brief pre { margin:0; white-space:pre-wrap; font:inherit; }
  .l { white-space:pre-wrap; word-break:break-word; margin:1px 0; }
  .think { opacity:.6; font-style:italic; }
  .say { color:var(--vscode-charts-blue, #3794ff); font-weight:bold; }
  .cmd { color:var(--vscode-terminal-ansiCyan, #11a8cd); }
  .edit { color:var(--vscode-charts-green, #388a34); }
  .info { opacity:.7; }
  .error { color:var(--vscode-errorForeground, #f14c4c); font-weight:bold; }
  .pm { color:var(--vscode-charts-purple, #b180d7); }
  #tell { padding:6px 10px; border-top:1px solid var(--vscode-panel-border); }
  #tell input { width:100%; box-sizing:border-box; padding:5px; color:var(--vscode-input-foreground); background:var(--vscode-input-background); border:1px solid var(--vscode-input-border, transparent); }
</style></head>
<body>
<div id="head"><span id="rid"></span><span id="agent"></span><span id="elapsed"></span><span id="status" class="running"></span></div>
<div id="brief"></div>
<div id="log"></div>
<button id="jump">↓ 0 new lines</button>
${readonly ? '' : '<div id="tell"><input id="msg" placeholder="Nhắn PM" autocomplete="off"></div>'}
<script nonce="${nonce}">
  const vscode = acquireVsCodeApi();
  const log = document.getElementById('log');
  const $ = (id) => document.getElementById(id);
  let run = null, stick = true, newLines = 0;
  const jump = $('jump');
  log.addEventListener('scroll', () => { stick = log.scrollTop + log.clientHeight >= log.scrollHeight - 20; if (stick) { newLines = 0; jump.style.display = 'none'; } });
  jump.addEventListener('click', () => { stick = true; log.scrollTop = log.scrollHeight; newLines = 0; jump.style.display = 'none'; });
  function fmt(ms) { const s = Math.max(0, Math.floor(ms / 1000)); const m = Math.floor(s / 60); return m + 'm ' + String(s % 60).padStart(2, '0') + 's'; }
  function tick() {
    if (!run) return;
    const end = run.ended ? new Date(run.ended).getTime() : Date.now();
    $('elapsed').textContent = fmt(end - new Date(run.started).getTime());
  }
  setInterval(tick, 1000);
  function setRun(r) {
    run = r;
    $('rid').textContent = r.id; $('agent').textContent = r.label || r.agent;
    const st = $('status'); st.textContent = r.status;
    st.className = r.status === 'running' ? 'running' : (r.status === 'exit 0' || r.status === 'done') ? 'ok' : 'bad';
    tick();
  }
  function setBrief(b) { const box = $('brief'); box.textContent = ''; const details = document.createElement('details'); details.open = true; const summary = document.createElement('summary'); summary.textContent = b.title; details.appendChild(summary); const meta = document.createElement('div'); meta.className = 'meta'; meta.textContent = (b.meta || []).join('\\n'); details.appendChild(meta); for (const pair of [['Goal', b.goal], ['Acceptance', b.acceptance], ['Out of scope', b.outOfScope]]) { const h = document.createElement('h4'); h.textContent = pair[0]; details.appendChild(h); const pre = document.createElement('pre'); pre.textContent = pair[1] || ''; details.appendChild(pre); } box.appendChild(details); }
  window.addEventListener('message', (e) => {
    const m = e.data;
    if (m.type === 'run') setRun(m.run);
    else if (m.type === 'reset') {
      log.textContent = '';
      const marker = document.createElement('div'); marker.className = 'l info'; marker.textContent = '— new run · ' + m.started + ' —'; log.appendChild(marker);
      newLines = 0; jump.style.display = 'none';
      if (stick) log.scrollTop = log.scrollHeight;
    }
    else if (m.type === 'brief') setBrief(m.brief);
    else if (m.type === 'lines') {
      for (const l of m.lines) {
        const d = document.createElement('div');
        d.className = 'l ' + l.kind;
        d.textContent = l.text;
        log.appendChild(d);
      }
      if (stick) log.scrollTop = log.scrollHeight;
      else { newLines += m.lines.length; jump.textContent = '↓ ' + newLines + ' new lines'; jump.style.display = 'block'; }
    }
  });
  if ($('msg')) $('msg').addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.isComposing && e.keyCode !== 229 && e.target.value.trim()) { vscode.postMessage({ type: 'tell', text: e.target.value }); e.target.value = ''; }
  });
  vscode.postMessage({ type: 'ready' });
</script></body></html>`;
}

function deactivate() {}

module.exports = { activate, deactivate, html, officeHtml, officeHtml3d, panelTitle, isSafeRepoLogPath, pollRun };
