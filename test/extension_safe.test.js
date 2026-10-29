'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { isSafeRepoLogPath } = require('../extension/extension.js');

test('extension repository log safety rejects symlinks and hardlinks', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'extension-safe-'));
  const logs = path.join(root, 'build', 'logs');
  fs.mkdirSync(logs, { recursive: true });
  const regular = path.join(logs, 'regular.log');
  fs.writeFileSync(regular, 'regular\n');
  assert.strictEqual(isSafeRepoLogPath(regular, root), true);

  const target = path.join(root, 'outside');
  fs.writeFileSync(target, 'secret\n');
  const symlink = path.join(logs, 'symlink.log');
  fs.symlinkSync(target, symlink);
  assert.strictEqual(isSafeRepoLogPath(symlink, root), false);

  const hardlink = path.join(logs, 'hardlink.log');
  fs.linkSync(target, hardlink);
  assert.strictEqual(isSafeRepoLogPath(hardlink, root), false);
});
