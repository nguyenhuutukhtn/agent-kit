'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');

test('extension reads detached run records without losing stale state', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'detach-consumer-'));
  const prior = process.env.AGENT_RUNS_DIR;
  process.env.AGENT_RUNS_DIR = root;
  try {
    const logs = path.join(root, 'build', 'logs');
    fs.mkdirSync(logs, { recursive: true });
    const make = (id, extra) => {
      const run = Object.assign({
        id,
        agent: 'codex',
        launcher: 'agent-codex',
        cwd: root,
        started: new Date().toISOString(),
        status: 'running',
        log: path.join(logs, id + '.log'),
        attached: false
      }, extra || {});
      fs.writeFileSync(path.join(root, id + '.run.json'), JSON.stringify(run));
      fs.writeFileSync(run.log, '');
      return run;
    };
    const live = make('DETACH-LIVE', { pid: process.pid, runner: process.pid });
    const dead = make('DETACH-DEAD', { pid: 99999999, runner: 99999999 });
    const rs = require('../extension/runstate.js');
    const seen = Object.fromEntries(rs.readRuns().map((run) => [run.id, run.status]));
    assert.strictEqual(seen['DETACH-LIVE'], 'running');
    assert.strictEqual(seen['DETACH-DEAD'], 'stale');
    assert.strictEqual(rs.state(live).status, 'running');
    assert.strictEqual(rs.state(dead).status, 'stale');
  } finally {
    if (prior === undefined) delete process.env.AGENT_RUNS_DIR;
    else process.env.AGENT_RUNS_DIR = prior;
    fs.rmSync(root, { recursive: true, force: true });
  }
});
