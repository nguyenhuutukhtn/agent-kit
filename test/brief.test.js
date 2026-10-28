'use strict';
const test = require('node:test'); const assert = require('node:assert'); const { parseBrief } = require('../extension/brief.js');
test('parses all sections', () => assert.deepStrictEqual(parseBrief('# T\nSuggested agent: codex\n\n## Goal\nDo\n## Acceptance\nPass\n## Out of scope\nNope'), { title: 'T', meta: ['Suggested agent: codex'], goal: 'Do', acceptance: 'Pass', outOfScope: 'Nope' }));
test('missing out of scope is empty', () => assert.strictEqual(parseBrief('# T\n## Goal\nG').outOfScope, ''));
test('script remains literal', () => assert.strictEqual(parseBrief('# T\n## Goal\n<script>x</script>').goal, '<script>x</script>'));
