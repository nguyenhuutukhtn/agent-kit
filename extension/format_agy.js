'use strict';

function str(v) { return typeof v === 'string' ? v : v == null ? '' : String(v); }
function clip(s, n) { s = str(s).replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n) + '…' : s; }

function createAgyFormatter() {
  const buffers = new Map();
  const emitted = new Set();
  const exits = new Set();
  let responseText = '';
  let current;
  function say(text, out) {
    text = str(text).trim();
    if (text) { out.push({ kind: 'say', text: '💬 ' + text }); emitted.add(text); }
  }
  function flush(out) {
    for (const text of buffers.values()) say(text, out);
    buffers.clear();
  }
  return function fmt(line) {
    const out = [];
    try {
      line = str(line).replace(/\r$/, '');
      if (!line.trim()) return out;
      const trimmed = line.trim();
      let row;
      try { row = JSON.parse(trimmed); } catch (e) {
        if (trimmed[0] !== '{' && trimmed[0] !== '[') out.push({ kind: 'raw', text: line });
        return out;
      }
      if (!row || typeof row !== 'object') return out;
      if (row.event === 'init') {
        flush(out);
        current = undefined;
        responseText = '';
        emitted.clear();
        exits.clear();
        out.push({ kind: 'info', text: 'agy ' + str(row.init && row.init.model) });
      } else if (row.event === 'step_update' && row.step_update && typeof row.step_update === 'object') {
        const step = row.step_update;
        if (current !== undefined && step.step_index !== current) flush(out);
        current = step.step_index;
        if (step.step_type === 'agent_response') {
          const delta = str(step.text_delta);
          responseText += delta;
          const parts = (str(buffers.get(current)) + delta).split('\n');
          buffers.set(current, parts.pop());
          for (const part of parts) say(part, out);
          if (step.state === 'DONE') flush(out);
        } else if (step.step_type === 'tool') {
          const name = str(step.tool_name);
          const info = step.tool_info || {};
          const params = info.parameters || {};
          if (step.state === 'ACTIVE') {
            if (name === 'run_command') out.push({ kind: 'cmd', text: '$ ' + clip(params.CommandLine, 160) });
            else if (name === 'edit_file' || name === 'write_file') out.push({ kind: 'edit', text: '✎ ' + str(params.Path) });
            else if (name === 'read_file') {
              const range = params.StartLine == null ? '' : ':' + str(params.StartLine) + (params.EndLine == null ? '' : '-' + str(params.EndLine));
              out.push({ kind: 'info', text: 'read ' + str(params.Path) + range });
            } else out.push({ kind: 'cmd', text: '$ ' + name + ' ' + clip(JSON.stringify(params), 160) });
          } else if (step.state === 'ERROR') {
            const first = str(info.error && info.error.message).split('\n').find((s) => s.trim()) || '';
            out.push({ kind: 'error', text: '✗ ' + name + ': ' + clip(first, 160) });
          }
          if ((step.state === 'DONE' || step.state === 'ERROR') && !exits.has(step.step_index)) {
            const match = (str(info.output) + '\n' + str(info.error && info.error.message)).match(/Command exited with code\s+(\d+)/);
            if (match && Number(match[1]) !== 0) { out.push({ kind: 'error', text: 'exit ' + match[1] }); exits.add(step.step_index); }
          }
        }
      } else if (row.event === 'result') {
        flush(out);
        const result = row.result || {};
        out.push({ kind: 'info', text: 'done ' + str(result.status) + ' ' + str(result.num_turns) + ' turns ' + Math.round(Number(result.duration_seconds) || 0) + 's' });
        if (result.error) {
          const error = typeof result.error === 'string' ? result.error : clip(result.error.message || JSON.stringify(result.error), 160);
          out.push({ kind: 'error', text: error });
        }
        const response = str(result.response).trim();
        if (response && !emitted.has(response) && response !== responseText.trim()) say(response, out);
      }
    } catch (e) { /* Ignore malformed events. */ }
    return out;
  };
}

module.exports = { createAgyFormatter };
