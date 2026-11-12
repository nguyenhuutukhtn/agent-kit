'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { createAgyFormatter } = require('../extension/format_agy.js');
const j = JSON.stringify;
const step = (index, state, type, extra = {}) => j({ event: 'step_update', step_update: { step_index: index, state, step_type: type, ...extra } });
const result = (extra = {}) => j({ event: 'result', result: { status: 'SUCCESS', num_turns: 2, duration_seconds: 3.6, ...extra } });

test('streamed deltas form complete lines and flush final delta', () => {
  const f = createAgyFormatter();
  assert.deepEqual(f(step(1, 'ACTIVE', 'agent_response', { text_delta: 'hel' })), []);
  assert.deepEqual(f(step(1, 'ACTIVE', 'agent_response', { text_delta: 'lo\n\nwor' })), [{ kind: 'say', text: '💬 hello' }]);
  assert.deepEqual(f(step(1, 'DONE', 'agent_response', { text_delta: 'ld' })), [{ kind: 'say', text: '💬 world' }]);
  assert.deepEqual(f(step(1, 'DONE', 'agent_response')), []);
});

test('interleaved step indices flush without merging', () => {
  const f = createAgyFormatter();
  assert.deepEqual(f(step(1, 'ACTIVE', 'agent_response', { text_delta: 'one' })), []);
  assert.deepEqual(f(step(2, 'ACTIVE', 'agent_response', { text_delta: 'two' })), [{ kind: 'say', text: '💬 one' }]);
  assert.deepEqual(f(step(1, 'DONE', 'agent_response', { text_delta: 'three' })), [{ kind: 'say', text: '💬 two' }, { kind: 'say', text: '💬 three' }]);
});

test('result flushes pending text and deduplicates response', () => {
  const f = createAgyFormatter();
  f(step(1, 'ACTIVE', 'agent_response', { text_delta: 'pending' }));
  assert.deepEqual(f(result({ response: 'pending' })), [{ kind: 'say', text: '💬 pending' }, { kind: 'info', text: 'done SUCCESS 2 turns 4s' }]);
  assert.deepEqual(createAgyFormatter()(result({ response: 'answer', error: 'failed' })), [{ kind: 'info', text: 'done SUCCESS 2 turns 4s' }, { kind: 'error', text: 'failed' }, { kind: 'say', text: '💬 answer' }]);
});

test('tool events summarize calls, failures, and exits', () => {
  const f = createAgyFormatter();
  const tool = (state, name, info) => f(step(1, state, 'tool', { tool_name: name, tool_info: info }));
  assert.deepEqual(tool('ACTIVE', 'run_command', { parameters: { CommandLine: 'x'.repeat(161) } }), [{ kind: 'cmd', text: '$ ' + 'x'.repeat(160) + '…' }]);
  assert.deepEqual(tool('ACTIVE', 'read_file', { parameters: { Path: 'file', StartLine: 2, EndLine: 9 } }), [{ kind: 'info', text: 'read file:2-9' }]);
  for (const name of ['edit_file', 'write_file']) assert.deepEqual(tool('ACTIVE', name, { parameters: { Path: 'file' } }), [{ kind: 'edit', text: '✎ file' }]);
  assert.deepEqual(tool('ACTIVE', 'other', { parameters: { a: 1 } }), [{ kind: 'cmd', text: '$ other {"a":1}' }]);
  assert.deepEqual(tool('DONE', 'run_command', { output: 'Command exited with code 0' }), []);
  assert.deepEqual(tool('DONE', 'run_command', { output: 'Command exited with code 12' }), [{ kind: 'error', text: 'exit 12' }]);
  assert.deepEqual(tool('DONE', 'read_file', { output: 'ok' }), []);
  assert.deepEqual(tool('ERROR', 'other', { error: { message: '\n' + 'x'.repeat(161) + '\nignored' } }), [{ kind: 'error', text: '✗ other: ' + 'x'.repeat(160) + '…' }]);
});

test('formatter instances are isolated and garbage is ignored', () => {
  const a = createAgyFormatter(), b = createAgyFormatter();
  a(step(1, 'ACTIVE', 'agent_response', { text_delta: 'private' }));
  assert.deepEqual(b(result()), [{ kind: 'info', text: 'done SUCCESS 2 turns 4s' }]);
  for (const input of ['', '{bad', '[bad', '{}', 'null', j({ event: 'unknown' }), step(1, 'DONE', 'unknown')]) assert.deepEqual(b(input), []);
  assert.deepEqual(b('error: interrupted'), [{ kind: 'raw', text: 'error: interrupted' }]);
  assert.deepEqual(b(j({ event: 'init', init: { model: 'm', tools: ['secret'] } })), [{ kind: 'info', text: 'agy m' }]);
});

test('real log fixture produces exact readable sequence', () => {
  const f = createAgyFormatter();
  const out = fs.readFileSync(path.join(__dirname, 'fixtures/agy/sample.log'), 'utf8').split('\n').flatMap(f);
  assert.deepEqual(out, [
    { kind: 'info', text: 'agy gemini-3.8-flash-high' },
    { kind: 'say', text: '💬 Hello world' },
    { kind: 'say', text: '💬 Next line' },
    { kind: 'cmd', text: '$ agent-ask AK-routing-docs --inbox' },
    { kind: 'info', text: 'read REPO/bin/agent-ask' },
    { kind: 'edit', text: '✎ REPO/docs/reports/AK-routing-docs.md' },
    { kind: 'cmd', text: '$ manage_task {"Action":"status","TaskId":"8d817d85-36b9-41f1-99d4-9cb9f9501d62/task-32"}' },
    { kind: 'edit', text: '✎ REPO/file' },
    { kind: 'error', text: '✗ read_file: missing' },
    { kind: 'error', text: 'exit 7' },
    { kind: 'raw', text: 'error: interrupted' },
    { kind: 'info', text: 'done SUCCESS 1 turns 3s' }
  ]);
  assert.ok(out.every((x) => !x.text.includes('step_update') && !x.text.includes('{"event"')));
});

test('init flushes interrupted text and resets resumed segment state', () => {
  const f = createAgyFormatter();
  const init = j({ event: 'init', init: { model: 'm' } });
  f(init);
  f(step(0, 'ACTIVE', 'agent_response', { text_delta: 'interrupted' }));
  assert.deepEqual(f(init), [{ kind: 'say', text: '💬 interrupted' }, { kind: 'info', text: 'agy m' }]);
  assert.deepEqual(f(step(0, 'DONE', 'agent_response', { text_delta: 'resumed' })), [{ kind: 'say', text: '💬 resumed' }]);
  assert.deepEqual(f(result({ response: 'resumed' })), [{ kind: 'info', text: 'done SUCCESS 2 turns 4s' }]);
});

test('each segment deduplicates its own result response', () => {
  const f = createAgyFormatter();
  const init = j({ event: 'init', init: { model: 'm' } });
  f(init);
  assert.deepEqual(f(step(0, 'DONE', 'agent_response', { text_delta: 'first' })), [{ kind: 'say', text: '💬 first' }]);
  f(result({ response: 'first' }));
  f(init);
  assert.deepEqual(f(step(0, 'DONE', 'agent_response', { text_delta: 'second' })), [{ kind: 'say', text: '💬 second' }]);
  assert.deepEqual(f(result({ response: 'second' })), [{ kind: 'info', text: 'done SUCCESS 2 turns 4s' }]);
});

test('read ranges require a start and preserve optional end', () => {
  const f = createAgyFormatter();
  const read = (params) => f(step(1, 'ACTIVE', 'tool', { tool_name: 'read_file', tool_info: { parameters: { Path: 'file', ...params } } }));
  assert.deepEqual(read({ StartLine: 3, EndLine: 8 }), [{ kind: 'info', text: 'read file:3-8' }]);
  assert.deepEqual(read({ StartLine: 3 }), [{ kind: 'info', text: 'read file:3' }]);
  assert.deepEqual(read({ EndLine: 8 }), [{ kind: 'info', text: 'read file' }]);
  assert.deepEqual(read({}), [{ kind: 'info', text: 'read file' }]);
});

test('object result errors use message or clipped JSON', () => {
  const f = createAgyFormatter();
  assert.deepEqual(f(result({ error: { message: 'failure', code: 1 } }))[1], { kind: 'error', text: 'failure' });
  assert.deepEqual(f(result({ error: { code: 2 } }))[1], { kind: 'error', text: '{"code":2}' });
  assert.deepEqual(f(result({ error: { data: 'x'.repeat(200) } }))[1], { kind: 'error', text: ('{"data":"' + 'x'.repeat(200) + '"}').slice(0, 160) + '…' });
});

test('raw preserves whitespace except a trailing carriage return', () => {
  const f = createAgyFormatter();
  assert.deepEqual(f('  error: interrupted  \r'), [{ kind: 'raw', text: '  error: interrupted  ' }]);
  assert.deepEqual(f('  \r'), []);
});

test('command error exit is emitted once per step from output or message', () => {
  const f = createAgyFormatter();
  const event = (index, state, info) => step(index, state, 'tool', { tool_name: 'run_command', tool_info: info });
  assert.deepEqual(f(event(1, 'ERROR', { error: { message: 'Command exited with code 7' } })), [{ kind: 'error', text: '✗ run_command: Command exited with code 7' }, { kind: 'error', text: 'exit 7' }]);
  assert.deepEqual(f(event(1, 'DONE', { output: 'Command exited with code 7' })), []);
  assert.deepEqual(f(event(2, 'ERROR', { output: 'Command exited with code 4', error: { message: 'failed' } })), [{ kind: 'error', text: '✗ run_command: failed' }, { kind: 'error', text: 'exit 4' }]);
  assert.deepEqual(f(step(3, 'DONE', 'tool', { tool_name: 'other', tool_info: { output: 'Command exited with code 3' } })), [{ kind: 'error', text: 'exit 3' }]);
});
