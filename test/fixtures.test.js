'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { formatLine } = require('../extension/format.js');
const { formatRow } = require('../extension/format_deepcode.js');
const { formatQwen } = require('../extension/format_qwen.js');

const fx = (n) => fs.readFileSync(path.join(__dirname, 'fixtures', n), 'utf8').split('\n').filter(Boolean);

test('codex fixture (real AM-T1 run)', () => {
  const out = fx('codex-AM-T1.log').map(formatLine).filter(Boolean);
  assert.ok(out.filter((x) => x.kind === 'cmd').length >= 1);
  assert.ok(out.some((x) => x.kind === 'edit' && x.text.includes('AM-T1.summary.md')));
  assert.ok(out.some((x) => x.kind === 'say' && x.text === '💬 done'));
  assert.ok(out.some((x) => x.kind === 'info' && x.text.includes('77356')));
});

test('codex reasoning item -> think', () => {
  const r = formatLine(JSON.stringify({ type: 'item.completed', item: { type: 'reasoning', text: 'planning the change' } }));
  assert.deepStrictEqual(r, { kind: 'think', text: '💭 planning the change' });
});

test('deepcode fixture (real AM-T2 session, system rows removed)', () => {
  const rows = fx('deepcode-session.jsonl');
  assert.ok(rows.every((l) => JSON.parse(l).role !== 'system'));
  const out = rows.flatMap(formatRow);
  assert.ok(out.filter((x) => x.kind === 'think').length >= 1);
  assert.ok(out.filter((x) => x.kind === 'cmd').length >= 5);
  assert.deepStrictEqual(out[out.length - 1], { kind: 'say', text: '💬 done' });
});

test('deepcode: system and user rows are hidden', () => {
  assert.deepStrictEqual(formatRow({ role: 'system', content: 'secret prompt' }), []);
  assert.deepStrictEqual(formatRow(JSON.stringify({ role: 'user', content: 'task' })), []);
});

test('deepcode: tool error marker, bad input never throws', () => {
  assert.strictEqual(formatRow({ role: 'tool', meta: { resultMd: 'Error: nope\nmore' } })[0].kind, 'error');
  assert.strictEqual(formatRow({ role: 'tool', meta: { resultMd: 'fine\nmore' } })[0].text, 'fine');
  for (const x of ['{bad', '', 'null', '[]', { role: 'assistant' }, { role: 'tool' }]) assert.doesNotThrow(() => formatRow(x));
});

test('qwen: tolerant stream-json', () => {
  const j = (o) => JSON.stringify(o);
  const out = [
    j({ type: 'assistant', message: { content: [{ type: 'thinking', thinking: 'hm' }, { type: 'tool_use', name: 'shell', input: { cmd: 'ls' } }, { type: 'text', text: 'ok' }] } }),
    j({ type: 'user', message: { content: [{ type: 'tool_result', content: 'file.txt' }] } }),
    j({ type: 'mystery', foo: 'bar' }), 'plain line', '{bad',
  ].flatMap(formatQwen);
  assert.deepStrictEqual(out.map((x) => x.kind), ['think', 'cmd', 'say', 'info', 'info', 'raw', 'raw']);
});

const TR = path.join(__dirname, 'fixtures', 'claude-subagent.jsonl');
test('claude transcript fixture (real subagent)', { skip: !fs.existsSync(TR) && 'fixtures/claude-subagent.jsonl missing: copy it (see README)' }, () => {
  const { formatClaude } = require('../extension/format_claude.js');
  const out = fx('claude-subagent.jsonl').flatMap(formatClaude);
  assert.ok(out.some((x) => x.kind === 'think' || x.kind === 'say'));
  assert.ok(out.some((x) => x.kind === 'cmd'));
  assert.strictEqual(out[out.length - 1].kind, 'say'); // final report
});

test('claude formatter: synthetic rows, tolerant', () => {
  const { formatClaude } = require('../extension/format_claude.js');
  const j = (type, content) => JSON.stringify({ type, message: { content } });
  const out = [
    j('assistant', [{ type: 'thinking', thinking: 'hmm' }, { type: 'tool_use', name: 'Edit', input: { file_path: '/a.kt' } }, { type: 'text', text: 'ok' }]),
    j('user', [{ type: 'tool_result', content: 'boom\nmore', is_error: true }]),
    j('assistant', [{ type: 'thinking', thinking: '' }]), '{"type":"attachment"}', '{bad', '',
  ].flatMap(formatClaude);
  assert.deepStrictEqual(out.map((x) => x.kind), ['think', 'edit', 'say', 'error']);
});
