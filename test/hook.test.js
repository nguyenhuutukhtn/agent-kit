'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync: rawSpawnSync } = require('child_process');
const vm = require('vm');

const HOOK = path.join(__dirname, '..', 'hooks', 'claude-subagent.sh');
const spawnSync = (command, args, options) => {
  const result = rawSpawnSync(command, args, Object.assign({}, options, { timeout: 5000 }));
  assert.notStrictEqual(result.error && result.error.code, 'ETIMEDOUT', command + ' exceeded 5 s');
  return result;
};
const fx = (n) => fs.readFileSync(path.join(__dirname, 'fixtures', n), 'utf8');
const guardedSpawn = (script, dir, input, extraEnv = {}) => new Promise((resolve, reject) => {
  const child = spawn('bash', [script], { detached: true, env: Object.assign({}, process.env, { AGENT_RUNS_DIR: dir, AGENT_KIT_SESSION_REAP: '0' }, extraEnv) });
  let stdout = ''; let stderr = ''; let fired = false;
  const timer = setTimeout(() => { fired = true; try { process.kill(-child.pid, 'SIGKILL'); } catch (e) {} }, 5000);
  child.stdout.on('data', (x) => { stdout += x; }); child.stderr.on('data', (x) => { stderr += x; });
  child.on('error', reject); child.on('close', (code) => { clearTimeout(timer); if (fired) reject(new Error(path.basename(script) + ' exceeded 5 s')); else resolve({ status: code, stdout, stderr }); });
  child.stdin.end(input);
});
const run = (dir, input) => guardedSpawn(HOOK, dir, input);
const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), 'hook-'));
const realUserTurn = path.join(os.homedir(), '.agent-runs', 'user-turn.json');
const runPm = (dir, input) => guardedSpawn(path.join(__dirname, '..', 'hooks', 'claude-pm.sh'), dir, input);
const openStdin = (script, dir) => new Promise((resolve, reject) => {
  const child = spawn('bash', [script], { detached: true, env: Object.assign({}, process.env, { AGENT_RUNS_DIR: dir, AGENT_KIT_SESSION_REAP: '0' }) });
  let settled = false;
  const finish = (error, code) => {
    if (settled) return;
    settled = true; clearTimeout(timer); child.stdin.destroy();
    if (error) reject(error); else resolve(code);
  };
  const timer = setTimeout(() => {
    try { process.kill(-child.pid, 'SIGKILL'); } catch (e) {}
    finish(new Error(path.basename(script) + ' exceeded 5 s'));
  }, 5000);
  child.on('error', (error) => finish(error)); child.on('close', (code) => finish(null, code));
});
const chunkedStdin = async (script, dir, input) => {
  const child = spawn('bash', [script], { detached: true, env: Object.assign({}, process.env, { AGENT_RUNS_DIR: dir, AGENT_KIT_SESSION_REAP: '0' }) });
  const closed = new Promise((resolve, reject) => {
    const timer = setTimeout(() => { try { process.kill(-child.pid, 'SIGKILL'); } catch (e) {} reject(new Error('chunked stdin exceeded 5 s')); }, 5000);
    child.on('error', reject); child.on('close', (code) => { clearTimeout(timer); resolve(code); });
  });
  const first = Math.floor(input.length / 3); const second = Math.floor(input.length * 2 / 3);
  child.stdin.write(input.slice(0, first));
  await new Promise((resolve) => setTimeout(resolve, 800));
  child.stdin.write(input.slice(first, second));
  await new Promise((resolve) => setTimeout(resolve, 800));
  child.stdin.end(input.slice(second));
  return closed;
};

test('PostToolUse then SubagentStop with real payloads', async () => {
  const dir = tmp();
  const post = JSON.parse(fx('hook-PostToolUse.json'));
  const r = await run(dir, fx('hook-PostToolUse.json'));
  assert.strictEqual(r.status, 0); assert.strictEqual(r.stdout + r.stderr, '');
  const file = path.join(dir, 'claude-' + post.tool_response.agentId.slice(0, 8) + '.run.json');
  let d = JSON.parse(fs.readFileSync(file, 'utf8'));
  assert.deepStrictEqual([d.agent, d.readonly, d.status, d.cwd, d.log], ['claude', true, 'running', post.cwd, post.tool_response.outputFile]);
  assert.strictEqual(d.sessionId, post.session_id);
  const stop = JSON.parse(fx('hook-SubagentStop.json'));
  assert.strictEqual((await run(dir, fx('hook-SubagentStop.json'))).status, 0);
  d = JSON.parse(fs.readFileSync(file, 'utf8'));
  assert.strictEqual(d.status, 'done'); assert.ok(d.ended); assert.strictEqual(d.log, stop.agent_transcript_path); assert.strictEqual(d.sessionId, stop.session_id);
});

test('other tools are ignored', async () => {
  const dir = tmp();
  const bash = JSON.stringify({ hook_event_name: 'PostToolUse', tool_name: 'Bash', cwd: '/x', tool_response: {} });
  assert.strictEqual((await run(dir, bash)).status, 0);
  assert.deepStrictEqual(fs.readdirSync(dir), []);
});

test('sync Agent call: SubagentStop skips a missing transcript and records an existing transcript with sessionId', async () => {
  const dir = tmp();
  const post = JSON.parse(fx('hook-PostToolUse.json'));
  post.tool_response = { status: 'completed', content: [{ type: 'text', text: 'done' }] };
  const r1 = await run(dir, JSON.stringify(post));
  assert.strictEqual(r1.status, 0); assert.strictEqual(r1.stdout + r1.stderr, '');
  assert.deepStrictEqual(fs.readdirSync(dir), []);
  const stop = JSON.parse(fx('hook-SubagentStop.json'));
  assert.strictEqual((await run(dir, JSON.stringify(stop))).status, 0);
  assert.deepStrictEqual(fs.readdirSync(dir), []);
  stop.agent_transcript_path = path.join(dir, 'subagent.jsonl'); fs.writeFileSync(stop.agent_transcript_path, '{}\n');
  assert.strictEqual((await run(dir, JSON.stringify(stop))).status, 0);
  const d = JSON.parse(fs.readFileSync(path.join(dir, 'claude-' + stop.agent_id.slice(0, 8) + '.run.json'), 'utf8'));
  assert.deepStrictEqual([d.status, d.readonly, d.cwd, d.log], ['done', true, stop.cwd, stop.agent_transcript_path]);
  assert.ok(d.ended); assert.strictEqual(d.sessionId, stop.session_id);
});

test('missing cwd falls back to the hook process cwd (tab is not lost)', async () => {
  const dir = tmp();
  const post = JSON.parse(fx('hook-PostToolUse.json')); delete post.cwd;
  assert.strictEqual((await run(dir, JSON.stringify(post))).status, 0);
  const f = fs.readdirSync(dir).find((n) => n.endsWith('.run.json'));
  assert.strictEqual(JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')).cwd, process.cwd());
  const stop = JSON.parse(fx('hook-SubagentStop.json')); delete stop.cwd;
  const dir2 = tmp();
  stop.agent_transcript_path = path.join(dir2, 'subagent.jsonl'); fs.writeFileSync(stop.agent_transcript_path, '{}\n');
  await run(dir2, JSON.stringify(stop));
  assert.ok(fs.readdirSync(dir2).some((n) => n.endsWith('.run.json')));
  assert.strictEqual(fs.existsSync(path.join(dir2, 'hook-errors.log')), false);
});

test('readonly run: title "claude <id>" and no input box; normal run keeps both', () => {
  const { html, panelTitle } = require('../extension/extension.js');
  assert.strictEqual(panelTitle({ id: 'claude-a1e5da27', agent: 'claude', readonly: true }), 'claude a1e5da27');
  assert.strictEqual(panelTitle({ id: 'T1', agent: 'codex' }), 'agent T1 · codex');
  assert.ok(!html('n', 'csp', true).includes('id="msg"'));
  assert.ok(html('n', 'csp', false).includes('id="msg"'));
});

test('webview script parses (a syntax error leaves every tab blank)', () => {
  const { html } = require('../extension/extension.js');
  for (const ro of [true, false]) {
    const script = html('n', 'csp', ro).match(/<script[^>]*>([\s\S]*)<\/script>/)[1];
    assert.doesNotThrow(() => new Function(script));
  }
});

test('webview script runs and posts ready', () => {
  const { html } = require('../extension/extension.js');
  const script = html('n', 'csp', false).match(/<script[^>]*>([\s\S]*)<\/script>/)[1];
  const posted = [];
  const nodes = {};
  const node = (id) => nodes[id] || (nodes[id] = { id, textContent: '', value: '', addEventListener() {}, appendChild() {} });
  const context = { acquireVsCodeApi: () => ({ postMessage: (m) => posted.push(m) }), document: { getElementById: node, createElement: () => node('new') }, window: { addEventListener() {} }, setInterval() {} };
  vm.runInNewContext(script, context);
  assert.strictEqual(JSON.stringify(posted), JSON.stringify([{ type: 'ready' }])); // vm objects come from another realm
});

test('malformed stdin: exit 0, silent, no run file, one error line', async () => {
  const dir = tmp();
  const r = await run(dir, '{not json');
  assert.strictEqual(r.status, 0); assert.strictEqual(r.stdout + r.stderr, '');
  assert.deepStrictEqual(fs.readdirSync(dir), ['hook-errors.log']);
  assert.strictEqual(fs.readFileSync(path.join(dir, 'hook-errors.log'), 'utf8').trim().split('\n').length, 1);
});

test('stdin that stays open is bounded and leaves no child', async () => {
  const subDir = tmp(); const pmDir = tmp();
  assert.strictEqual(await openStdin(HOOK, subDir), 0);
  assert.strictEqual(await openStdin(path.join(__dirname, '..', 'hooks', 'claude-pm.sh'), pmDir), 0);
  assert.strictEqual(await openStdin(path.join(__dirname, '..', 'hooks', 'claude-pm-wait.sh'), tmp()), 0);
  assert.strictEqual(fs.readFileSync(path.join(subDir, 'hook-errors.log'), 'utf8').trim().split('\n').length, 1);
  assert.strictEqual(fs.readFileSync(path.join(pmDir, 'hook-errors.log'), 'utf8').trim().split('\n').length, 1);
});

test('stdin idle timeout resets for three chunks 0.8 seconds apart', async () => {
  const dir = tmp(); const payload = fx('hook-PostToolUse.json'); const post = JSON.parse(payload);
  assert.strictEqual(await chunkedStdin(HOOK, dir, payload), 0);
  assert.ok(fs.existsSync(path.join(dir, 'claude-' + post.tool_response.agentId.slice(0, 8) + '.run.json')));
});

test('guardedSpawn timeout kills the whole detached process group', async () => {
  const dir = tmp(); const script = path.join(dir, 'blocking-hook.sh'); const pidFile = path.join(dir, 'child.pid');
  fs.writeFileSync(script, '#!/usr/bin/env bash\nsleep 30 &\nprintf "%s" "$!" >"' + pidFile + '"\nwait\n');
  await assert.rejects(guardedSpawn(script, dir, ''), /exceeded 5 s/);
  const childPid = Number(fs.readFileSync(pidFile, 'utf8'));
  let gone = false;
  for (let i = 0; i < 20; i++) {
    try { process.kill(childPid, 0); } catch (e) { if (e.code === 'ESRCH') { gone = true; break; } throw e; }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.strictEqual(gone, true);
});

test('install-hooks: idempotent, keeps existing keys, backup once, remove-sample', () => {
  const dir = tmp(); const s = path.join(dir, 'settings.json');
  const orig = { permissions: { allow: ['Bash(ls)'] }, hooks: { PostToolUse: [{ matcher: 'Bash', hooks: [{ type: 'command', command: 'echo x' }] }] } };
  fs.writeFileSync(s, JSON.stringify(orig));
  const ih = (...a) => spawnSync('bash', [path.join(__dirname, '..', 'bin', 'agent-kit'), 'install-hooks', '--settings', s, ...a], { encoding: 'utf8' });
  assert.strictEqual(ih().status, 0);
  const once = fs.readFileSync(s, 'utf8');
  assert.match(ih().stdout, /no change/);
  assert.strictEqual(fs.readFileSync(s, 'utf8'), once);
  const d = JSON.parse(once);
  assert.deepStrictEqual(d.permissions, orig.permissions);
  assert.strictEqual(d.hooks.PostToolUse.length, 3); assert.ok(d.hooks.SubagentStop);
  assert.strictEqual(d.hooks.SessionEnd.flatMap((g) => g.hooks).filter((h) => h.command.includes('claude-pm.sh')).length, 1);
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(s + '.bak-agent-kit', 'utf8')), orig);
  assert.doesNotMatch(ih('--sample').stdout, /backup:/); // backup already existed
  ih('--remove-sample');
  assert.strictEqual(JSON.parse(fs.readFileSync(s, 'utf8')).hooks.PostToolUse.length, 3);
});

test('install-hooks: quoted path, --settings without value, backup message only when written', () => {
  const kit = fs.mkdtempSync(path.join(os.tmpdir(), 'kit dir '));
  fs.cpSync(path.join(__dirname, '..', 'hooks'), path.join(kit, 'hooks'), { recursive: true });
  const dir = tmp(); const s = path.join(dir, 'settings.json');
  const py = (...a) => spawnSync('python3', [path.join(kit, 'hooks', 'install_hooks.py'), ...a], { encoding: 'utf8' });
  const r = py('--sample', '--settings', s); // settings.json does not exist yet
  assert.strictEqual(r.status, 0); assert.doesNotMatch(r.stdout, /backup:/);
  const cmd = JSON.parse(fs.readFileSync(s, 'utf8')).hooks.SubagentStop[0].hooks[0].command;
  assert.ok(cmd.startsWith("bash '" + kit)); assert.ok(cmd.endsWith("dump-sample.sh' SubagentStop"));
  const e = py('--settings');
  assert.strictEqual(e.status, 2); assert.doesNotMatch(e.stderr, /Traceback/);
});

test('claude-pm mirrors prompt/stop state, ignores active stop, and clears matching turns', async () => {
  const dir = tmp(); const cwd = '/repo/one'; const state = path.join(dir, 'pm-abcdef12.state.json');
  fs.writeFileSync(path.join(dir, 'user-turn.json'), JSON.stringify([{ cwd, title: 'remove' }, { cwd: '/repo/two', title: 'keep' }]));
  let r = await runPm(dir, JSON.stringify({ hook_event_name: 'UserPromptSubmit', session_id: 'abcdef123456', cwd }));
  assert.strictEqual(r.status, 0); assert.strictEqual(r.stdout + r.stderr, ''); assert.strictEqual(JSON.parse(fs.readFileSync(state)).state, 'working');
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(path.join(dir, 'user-turn.json'))).map((x) => x.title), ['keep']);
  r = await runPm(dir, JSON.stringify({ hook_event_name: 'Stop', session_id: 'abcdef123456', cwd }));
  assert.strictEqual(r.status, 0); assert.strictEqual(JSON.parse(fs.readFileSync(state)).state, 'waiting-user');
  const before = fs.readFileSync(state, 'utf8');
  await runPm(dir, JSON.stringify({ hook_event_name: 'Stop', session_id: 'abcdef123456', cwd, stop_hook_active: true }));
  assert.strictEqual(fs.readFileSync(state, 'utf8'), before);
});

test('claude-pm normalizes a subdirectory cwd before state and queue matching', async () => {
  const dir = tmp(); const repo = fs.mkdtempSync(path.join(os.tmpdir(), 'hook-repo-')); const sub = path.join(repo, 'sub'); fs.mkdirSync(sub);
  assert.strictEqual(spawnSync('git', ['init', '-q', repo], { encoding: 'utf8' }).status, 0);
  fs.writeFileSync(path.join(dir, 'user-turn.json'), JSON.stringify([{ cwd: repo, title: 'remove' }]));
  await runPm(dir, JSON.stringify({ hook_event_name: 'UserPromptSubmit', session_id: 'normal12more', cwd: sub }));
  assert.strictEqual(JSON.parse(fs.readFileSync(path.join(dir, 'pm-normal12.state.json'))).cwd, repo);
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(path.join(dir, 'user-turn.json'))), []);
});

test('claude-pm rejects unsafe truncated session ids', async () => {
  const dir = tmp(); const outside = path.join(path.dirname(dir), 'x.state.json');
  await runPm(dir, JSON.stringify({ hook_event_name: 'Stop', session_id: '../../x', cwd: '/repo' }));
  assert.deepStrictEqual(fs.readdirSync(dir), []); assert.strictEqual(fs.existsSync(outside), false);
});

test('claude-pm malformed stdin is silent and exits zero', async () => {
  const r = await runPm(tmp(), '{bad');
  assert.strictEqual(r.status, 0); assert.strictEqual(r.stdout + r.stderr, '');
});

test('SessionEnd removes only the matching PM state', async () => {
  const dir = tmp();
  fs.writeFileSync(path.join(dir, 'pm-abcdef12.state.json'), '{}');
  fs.writeFileSync(path.join(dir, 'pm-other123.state.json'), '{}');
  const r = await runPm(dir, JSON.stringify({ hook_event_name: 'SessionEnd', session_id: 'abcdef123456' }));
  assert.strictEqual(r.status, 0);
  assert.strictEqual(fs.existsSync(path.join(dir, 'pm-abcdef12.state.json')), false);
  assert.strictEqual(fs.existsSync(path.join(dir, 'pm-other123.state.json')), true);
});

test('install-hooks adds one claude-pm entry for each PM event including SessionEnd', () => {
  const dir = tmp(); const settings = path.join(dir, 'settings.json'); const installer = path.join(__dirname, '..', 'hooks', 'install_hooks.py');
  for (let i = 0; i < 2; i++) assert.strictEqual(spawnSync('python3', [installer, '--settings', settings], { encoding: 'utf8' }).status, 0);
  const hooks = JSON.parse(fs.readFileSync(settings, 'utf8')).hooks;
  for (const event of ['UserPromptSubmit', 'Stop', 'SessionEnd']) assert.strictEqual(hooks[event].flatMap((g) => g.hooks).filter((h) => h.command.includes('claude-pm.sh')).length, 1);
  assert.strictEqual(hooks.Stop.flatMap((g) => g.hooks).filter((h) => h.command.includes('claude-pm-wait.sh')).length, 1);
});

test('install-hooks refuses a real install when claude-pm is missing', () => {
  const kit = fs.mkdtempSync(path.join(os.tmpdir(), 'kit-no-pm-')); const hooks = path.join(kit, 'hooks');
  fs.cpSync(path.join(__dirname, '..', 'hooks'), hooks, { recursive: true }); fs.unlinkSync(path.join(hooks, 'claude-pm.sh'));
  const result = spawnSync('python3', [path.join(hooks, 'install_hooks.py'), '--settings', path.join(kit, 'settings.json')], { encoding: 'utf8' });
  assert.notStrictEqual(result.status, 0); assert.match(result.stderr, /claude-pm\.sh does not exist/);
});

test('hook tests do not leak temp-directory items into the real user-turn registry', () => {
  let items = []; try { items = JSON.parse(fs.readFileSync(realUserTurn, 'utf8')); } catch (e) {}
  const suitePrefix = path.join(os.tmpdir(), 'hook-');
  assert.ok(!items.some((x) => x && typeof x.cwd === 'string' && x.cwd.startsWith(suitePrefix)));
});

test('read guard denies unbounded large text and worker logs, and fails open', async () => {
  const root = tmp(); const outside = tmp(); const sub = path.join(root, 'sub');
  fs.writeFileSync(path.join(root, '.agent-kit.toml'), ''); fs.mkdirSync(sub);
  const large = path.join(root, 'large.txt'); const small = path.join(root, 'small.txt'); const png = path.join(root, 'image.png');
  fs.writeFileSync(large, Buffer.alloc(20 * 1024));
  fs.writeFileSync(small, Buffer.alloc(10 * 1024)); fs.writeFileSync(png, Buffer.alloc(20 * 1024));
  const logs = path.join(root, 'build', 'logs'); fs.mkdirSync(logs, { recursive: true });
  const log = path.join(logs, 'X.log'); const chain = path.join(logs, 'X.chain.md');
  fs.writeFileSync(log, 'log'); fs.writeFileSync(chain, 'chain');
  const payload = { hook_event_name: 'PreToolUse', tool_name: 'Read', cwd: root, tool_input: { file_path: large } };
  const script = path.join(__dirname, '..', 'hooks', 'claude-read-guard.sh');
  const check = async (p, env = {}, reason = null) => {
    const r = await guardedSpawn(script, root, typeof p === 'string' ? p : JSON.stringify(p), env);
    assert.strictEqual(r.status, 0); assert.strictEqual(r.stderr, '');
    if (reason) {
      const decision = JSON.parse(r.stdout).hookSpecificOutput;
      assert.strictEqual(decision.hookEventName, 'PreToolUse'); assert.strictEqual(decision.permissionDecision, 'deny');
      assert.match(decision.permissionDecisionReason, reason);
    } else assert.strictEqual(r.stdout, '');
  };
  const withInput = (input) => ({ ...payload, tool_input: { ...payload.tool_input, ...input } });
  await check(payload, {}, /offset\/limit.*grep.*agent-task ci.*agent-task check/);
  await check(withInput({ limit: 10 })); await check(withInput({ offset: 1 }));
  await check(withInput({ file_path: small }));
  await check(withInput({ file_path: small }), { AGENT_KIT_READ_GUARD_BYTES: '4096' }, /offset\/limit/);
  await check(withInput({ file_path: png }));
  await check(withInput({ file_path: log, offset: 1 }), {}, /agent-status/);
  await check(withInput({ file_path: log }), {}, /agent-status/);
  await check(withInput({ file_path: chain }));
  await check({ ...payload, cwd: outside }); await check({ ...payload, cwd: sub }, {}, /offset\/limit/);
  await check({ ...payload, tool_name: 'Bash' }); await check(payload, { AGENT_KIT_READ_GUARD: '0' });
  if (spawnSync('ffmpeg', ['-version']).status === 0 && spawnSync('ffprobe', ['-version']).status === 0) {
    const cache = path.join(root, 'cache');
    for (const [size, expectOutput] of [['2000x1000', true], ['800x400', false]]) {
      const image = path.join(root, size + '.png');
      const make = spawnSync('ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'color=red:s=' + size, '-frames:v', '1', '-threads', '1', image], { encoding: 'utf8' });
      assert.strictEqual(make.status, 0, make.stderr);
      const result = await guardedSpawn(script, root, JSON.stringify(withInput({ file_path: image })), { AGENT_KIT_CACHE: cache });
      assert.strictEqual(result.status, 0); assert.strictEqual(result.stderr, '');
      if (!expectOutput) { assert.strictEqual(result.stdout, ''); continue; }
      const out = JSON.parse(result.stdout).hookSpecificOutput;
      assert.strictEqual(out.permissionDecision, 'allow'); assert.ok(out.updatedInput.file_path.startsWith(cache + path.sep));
      const probe = spawnSync('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height', '-of', 'csv=p=0', out.updatedInput.file_path], { encoding: 'utf8' });
      assert.strictEqual(probe.stdout.trim(), '1280,640');
    }
  }
  await check('{bad'); await check(withInput({ file_path: path.join(root, 'missing') }));
});

test('install-hooks adds exactly one Read and launch guard on repeated installs', () => {
  const dir = tmp(); const settings = path.join(dir, 'settings.json'); const installer = path.join(__dirname, '..', 'hooks', 'install_hooks.py');
  for (let i = 0; i < 2; i++) {
    assert.strictEqual(spawnSync('python3', [installer, '--settings', settings], { encoding: 'utf8' }).status, 0);
    const hooks = JSON.parse(fs.readFileSync(settings, 'utf8')).hooks;
    assert.ok(hooks.PostToolUse.some(g => g.hooks.some(h => /claude-pm-guard\.sh/.test(h.command))));
    const groups = hooks.PreToolUse;
    const read = groups.filter(g => g.matcher === 'Read');
    assert.strictEqual(read.length, 1); assert.strictEqual(read[0].hooks.length, 1); assert.match(read[0].hooks[0].command, /claude-read-guard\.sh/);
    const bash = groups.filter(g => g.matcher === 'Bash' && g.hooks.some(h => /claude-pm-guard\.sh/.test(h.command)));
    assert.strictEqual(bash.length, 1); assert.strictEqual(bash[0].hooks.length, 1);
  }
});

test('Codex shell read guard limits simple reads and exempts workers', async () => {
  const root = tmp(); const outside = tmp();
  fs.writeFileSync(path.join(root, '.agent-kit.toml'), '');
  fs.writeFileSync(path.join(root, 'big.txt'), Buffer.alloc(20000));
  fs.writeFileSync(path.join(root, 'small.txt'), 'small');
  fs.mkdirSync(path.join(root, 'build', 'logs'), { recursive: true });
  fs.writeFileSync(path.join(root, 'build', 'logs', 'X.log'), 'log');
  const transcript = path.join(root, 'session.jsonl');
  fs.writeFileSync(transcript, JSON.stringify({ payload: { source: 'exec' } }) + '\n');
  const script = path.join(__dirname, '..', 'hooks', 'codex-read-guard.sh');
  const payload = { hook_event_name: 'PreToolUse', tool_name: 'Bash', cwd: root, tool_input: { command: 'cat big.txt' } };
  const check = async (p, deny = false, env = {}) => {
    const r = await guardedSpawn(script, root, typeof p === 'string' ? p : JSON.stringify(p), env);
    assert.strictEqual(r.status, 0); assert.strictEqual(r.stderr, '');
    if (deny) assert.strictEqual(JSON.parse(r.stdout).hookSpecificOutput.permissionDecision, 'deny');
    else assert.strictEqual(r.stdout, '');
  };
  const cmd = (command) => ({ ...payload, tool_input: { command } });
  for (const c of ['cat big.txt', 'less big.txt', 'bat big.txt', 'more big.txt', 'nl big.txt', 'tac big.txt', '/bin/cat big.txt', '/usr/bin/less big.txt', 'cat build/logs/X.log', 'cat build/logs/*.log']) await check(cmd(c), true);
  await check(cmd('cat ~/big.txt'), true, { HOME: root });
  await check(cmd('cat $GUARD_TEST_FILE'), false, { GUARD_TEST_FILE: 'big.txt' });
  for (const c of ['cat small.txt', 'cat big.txt | head', "sed -n '1,40p' big.txt", 'grep -n x big.txt']) await check(cmd(c));
  await check({ ...payload, cwd: outside }); await check(payload, false, { AGENT_KIT_READ_GUARD: '0' });
  await check({ ...payload, transcript_path: transcript }); await check({ ...payload, tool_name: 'Read' }); await check('{bad');
});

test('Codex hook installer merges, backs up and is idempotent', () => {
  const dir = tmp(); const file = path.join(dir, 'hooks.json');
  const install = (...args) => spawnSync('bash', [path.join(__dirname, '..', 'bin', 'agent-kit'), 'install-hooks', '--codex', '--hooks-file', file, ...args], { encoding: 'utf8' });
  assert.strictEqual(install().status, 0);
  assert.match(install().stdout, /no change/);
  const original = { other: true, hooks: { PreToolUse: [{ matcher: 'Other', hooks: [{ type: 'command', command: 'echo x' }] }] } };
  fs.writeFileSync(file, JSON.stringify(original));
  assert.match(install().stdout, /Trust.*Codex/);
  const once = fs.readFileSync(file, 'utf8'); const data = JSON.parse(once);
  assert.deepStrictEqual(data.hooks.PreToolUse[0], original.hooks.PreToolUse[0]);
  assert.strictEqual(data.hooks.PreToolUse[1].matcher, 'Bash');
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(file + '.bak-agent-kit')), original);
  assert.match(install().stdout, /no change/); assert.strictEqual(fs.readFileSync(file, 'utf8'), once);
  for (const args of [['--settings', 'x'], ['--sample'], ['--remove-sample']]) {
    const result = install(...args); assert.strictEqual(result.status, 2); assert.match(result.stderr, /usage:/);
  }
  const noPath = spawnSync('python3', [path.join(__dirname, '..', 'hooks', 'install_hooks.py'), '--codex', '--hooks-file'], { encoding: 'utf8' });
  assert.strictEqual(noPath.status, 2); assert.match(noPath.stderr, /usage:/);
  const missing = tmp(); const hooks = path.join(missing, 'hooks');
  fs.cpSync(path.join(__dirname, '..', 'hooks'), hooks, { recursive: true });
  fs.unlinkSync(path.join(hooks, 'codex-read-guard.sh'));
  const target = path.join(missing, 'hooks.json');
  const result = spawnSync('python3', [path.join(hooks, 'install_hooks.py'), '--codex', '--hooks-file', target], { encoding: 'utf8' });
  assert.notStrictEqual(result.status, 0); assert.match(result.stderr, /codex-read-guard\.sh does not exist/);
  assert.strictEqual(fs.existsSync(target), false);
});

test('Stop wait hook names an unwatched NEEDS-PM chain and is silent when a wait is alive', async () => {
  const dir = tmp(); const repo = fs.realpathSync(tmp()); const chains = path.join(dir, 'chains'); fs.mkdirSync(chains);
  fs.writeFileSync(path.join(chains, 'LOST.json'), JSON.stringify({ id: 'LOST', state: 'NEEDS-PM: verify failed', root: repo }));
  fs.writeFileSync(path.join(chains, 'HELDX.json'), JSON.stringify({ id: 'HELDX', state: 'HELD: question', root: repo }));
  fs.writeFileSync(path.join(chains, 'RUNX.json'), JSON.stringify({ id: 'RUNX', state: 'running', root: repo, pid: process.pid }));
  const hook = path.join(__dirname, '..', 'hooks', 'claude-pm-wait.sh');
  const input = JSON.stringify({ hook_event_name: 'Stop', session_id: 'abcdef123456', cwd: repo });
  const first = await guardedSpawn(hook, dir, input);
  assert.strictEqual(first.status, 0); assert.match(JSON.parse(first.stdout).systemMessage, /LOST.*HELDX|HELDX.*LOST/); assert.match(JSON.parse(first.stdout).systemMessage, /RUNX/);
  const fake = path.join(repo, 'agent-chain'); fs.writeFileSync(fake, '#!/bin/bash\nsleep 30\n'); fs.chmodSync(fake, 0o755);
  const waiter = spawn(fake, ['--wait', '--all', '--new'], { cwd: repo, stdio: 'ignore' });
  try {
    for (let i = 0; i < 100; i++) { const r = spawnSync('pgrep', ['-f', fake]); if (r.status === 0) break; await new Promise((resolve) => setTimeout(resolve, 50)); }
    const second = await guardedSpawn(hook, dir, input);
    assert.strictEqual(second.status, 0); assert.strictEqual(second.stdout, '');
  } finally { waiter.kill(); }
});

test('PostToolUse guard hands the unwatched-chain reminder to the model, rate-limited, silent with a waiter or no open chains', async () => {
  const dir = tmp(); const repo = fs.realpathSync(tmp()); const chains = path.join(dir, 'chains'); fs.mkdirSync(chains);
  fs.writeFileSync(path.join(repo, '.agent-kit.toml'), '');
  const hook = path.join(__dirname, '..', 'hooks', 'claude-pm-guard.sh');
  const input = JSON.stringify({ hook_event_name: 'PostToolUse', tool_name: 'Bash', tool_input: { command: 'ls' }, session_id: 'abcdef123456', cwd: repo });
  assert.strictEqual((await guardedSpawn(hook, dir, input)).stdout, ''); // no open chains
  fs.writeFileSync(path.join(chains, 'LOST.json'), JSON.stringify({ id: 'LOST', state: 'NEEDS-PM: verify failed', root: repo }));
  const first = await guardedSpawn(hook, dir, input);
  assert.strictEqual(first.status, 0); assert.match(JSON.parse(first.stdout).hookSpecificOutput.additionalContext, /no agent-chain --wait is alive.*LOST/);
  assert.strictEqual((await guardedSpawn(hook, dir, input)).stdout, ''); // rate-limited
  const stop = await guardedSpawn(path.join(__dirname, '..', 'hooks', 'claude-pm-wait.sh'), dir, JSON.stringify({ hook_event_name: 'Stop', session_id: 'abcdef123456', cwd: repo }));
  assert.ok(JSON.parse(stop.stdout).systemMessage); assert.ok(!('decision' in JSON.parse(stop.stdout)));
  const dir2 = tmp(); fs.mkdirSync(path.join(dir2, 'chains')); fs.writeFileSync(path.join(dir2, 'chains', 'LOST.json'), JSON.stringify({ id: 'LOST', state: 'NEEDS-PM: x', root: repo }));
  const fake = path.join(repo, 'agent-chain'); fs.writeFileSync(fake, '#!/bin/bash\nsleep 30\n'); fs.chmodSync(fake, 0o755);
  const waiter = spawn(fake, ['--wait', '--all', '--new'], { cwd: repo, stdio: 'ignore' });
  try {
    for (let i = 0; i < 100; i++) { if (spawnSync('pgrep', ['-f', fake]).status === 0) break; await new Promise((r) => setTimeout(r, 50)); }
    assert.strictEqual((await guardedSpawn(hook, dir2, input)).stdout, '');
  } finally { waiter.kill(); }
});
