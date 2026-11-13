'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { readChains, chainLabel, inWorkspace } = require('../extension/chains.js');

test('chain records filter live processes, recent endings, and malformed files', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'chains-'));
  const now = Date.now();
  const started = new Date(now - 125000).toISOString();
  try {
    assert.deepEqual(readChains({ dir, now }), []);
    fs.mkdirSync(path.join(dir, 'chains'));
    const put = (id, fields) => fs.writeFileSync(path.join(dir, 'chains', id + '.json'), JSON.stringify({ id, root: '/repo', started, ...fields }));
    put('live', { state: 'running', pid: 12, roots: ['/other', '/workspace/repo'], phase: 'verify', phase_detail: 'echo\nhi\x1b\t', phase_started: new Date(now - 1000).toISOString() });
    put('dead', { state: 'running', pid: 13 });
    put('invalid-pid', { state: 'running', pid: 0 });
    put('ready', { state: 'READY' });
    put('failed', { state: 'NEEDS-PM: failed' });
    fs.writeFileSync(path.join(dir, 'chains', 'bad.json'), '{');
    fs.writeFileSync(path.join(dir, 'chains', 'null.json'), 'null');
    const alive = (pid) => pid === 12;
    const records = readChains({ dir, now, alive });
    assert.deepEqual(records.map((r) => r.id).sort(), ['failed', 'live', 'ready']);
    const live = records.find((r) => r.id === 'live');
    assert.deepEqual(live.roots, ['/other', '/workspace/repo']);
    assert.equal(inWorkspace(live, ['/workspace']), true);
    assert.equal(inWorkspace(live, ['/repo']), true);
    assert.equal(inWorkspace(live, ['/work']), false);
    assert.equal(inWorkspace({ root: '/workspace-other' }, ['/workspace']), false);
    assert.equal(inWorkspace({ root: '/workspace/repo' }, []), false);
    assert.equal(live.elapsedMs, 125000);
    assert.equal(live.phaseMs, now - 1000);
    assert.equal(chainLabel(live), 'chain verify · 2m · echo hi  ');
    assert.equal(chainLabel({ phase: 'coding', elapsedMs: 59000 }), 'chain coding · 0m');
    assert.equal(chainLabel({ phase: 'verify', elapsedMs: 0, detail: 'a\r\nb\x7f' }), 'chain verify · 0m · a  b ');
    for (const id of ['ready', 'failed']) fs.utimesSync(path.join(dir, 'chains', id + '.json'), new Date(now - 60000), new Date(now - 60000));
    assert.deepEqual(readChains({ dir, now, alive }).map((r) => r.id), ['live']);
    assert.deepEqual(readChains({ dir, now, alive: () => false }), []);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});
