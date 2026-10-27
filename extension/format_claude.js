'use strict';
// Formatter for Claude subagent transcript JSONL: formatClaude(line) -> [{kind, text}, ...]. Unknown rows hidden.
function str(v) { return typeof v === 'string' ? v : v == null ? '' : String(v); }
function clip(s, n) { s = str(s).replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n) + '…' : s; }

function summary(input) {
  input = input || {};
  const main = input.command || input.file_path || input.path || input.pattern || input.query || input.url;
  return main ? str(main) : JSON.stringify(input);
}

function formatClaude(line) {
  line = str(line).trim();
  if (!line || line[0] !== '{') return [];
  let row;
  try { row = JSON.parse(line); } catch (e) { return []; }
  const msg = row && row.message;
  if (!msg || (row.type !== 'assistant' && row.type !== 'user') || !Array.isArray(msg.content)) return [];
  const out = [];
  try {
    for (const b of msg.content) {
      if (!b || typeof b !== 'object') continue;
      if (b.type === 'thinking' && str(b.thinking).trim()) out.push({ kind: 'think', text: '💭 ' + clip(b.thinking, 200) });
      else if (row.type === 'assistant' && b.type === 'text' && str(b.text).trim()) out.push({ kind: 'say', text: '💬 ' + str(b.text).trim() });
      else if (row.type === 'assistant' && b.type === 'tool_use') {
        const inp = b.input || {};
        if (b.name === 'SubagentHandback') out.push({ kind: 'say', text: '💬 ' + str(inp.message).trim() });
        else if (b.name === 'Edit' || b.name === 'Write' || b.name === 'NotebookEdit') out.push({ kind: 'edit', text: '✎ ' + str(inp.file_path || inp.notebook_path) });
        else out.push({ kind: 'cmd', text: '$ ' + str(b.name) + ' ' + clip(summary(inp), 160) });
      } else if (row.type === 'user' && b.type === 'tool_result') {
        const c = Array.isArray(b.content) ? b.content.map((x) => str(x && x.text)).join('\n') : str(b.content);
        const first = c.split('\n').find((l) => l.trim()) || '';
        if (/^\{"success":true,"message":"Report delivered/.test(first)) continue; // SubagentHandback ack
        out.push({ kind: b.is_error ? 'error' : 'info', text: clip(first, 160) });
      }
    }
  } catch (e) { return out; }
  return out;
}

module.exports = { formatClaude };
