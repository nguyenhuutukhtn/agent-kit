'use strict';
// Untested (qwen was not installed when written): tolerant formatter for `qwen -p … --output-format stream-json`.
// formatQwen(line) -> [{kind, text}, ...]. Handles Claude-style stream-json (type system/assistant/user/result with
// message.content blocks text/thinking/tool_use/tool_result); anything unknown becomes a compact info line.
const { formatLine } = require('./format.js');

function str(v) {
  return typeof v === 'string' ? v : v == null ? '' : String(v);
}

function clip(s, n) {
  s = str(s).replace(/\s+/g, ' ').trim();
  return s.length > n ? s.slice(0, n) + '…' : s;
}

function blocks(content, role) {
  const out = [];
  if (typeof content === 'string') return content.trim() && role === 'assistant' ? [{ kind: 'say', text: '💬 ' + content.trim() }] : out;
  for (const b of Array.isArray(content) ? content : []) {
    if (!b || typeof b !== 'object') continue;
    if (b.type === 'thinking') out.push({ kind: 'think', text: '💭 ' + clip(b.thinking || b.text, 200) });
    else if (b.type === 'text' && role === 'assistant') out.push({ kind: 'say', text: '💬 ' + str(b.text).trim() });
    else if (b.type === 'tool_use') out.push({ kind: 'cmd', text: '$ ' + str(b.name) + ' ' + clip(JSON.stringify(b.input || {}), 160) });
    else if (b.type === 'tool_result') {
      const c = Array.isArray(b.content) ? b.content.map((x) => str(x && x.text)).join(' ') : str(b.content);
      out.push({ kind: b.is_error ? 'error' : 'info', text: clip(c, 160) });
    }
  }
  return out;
}

function formatQwen(line) {
  line = str(line).replace(/\r?\n$/, '');
  if (line.trim() === '') return [];
  let obj = null;
  if (line.trimStart()[0] === '{') { try { obj = JSON.parse(line); } catch (e) { obj = null; } }
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) {
    const f = formatLine(line);
    return f ? [f] : [];
  }
  try {
    if (obj.type === 'assistant' || obj.type === 'user') {
      const r = blocks(obj.message && obj.message.content, obj.type);
      return r;
    }
    if (obj.type === 'system') return [];
    if (obj.type === 'result') {
      return [{ kind: obj.is_error ? 'error' : 'info', text: 'result ' + clip(obj.result || obj.subtype || '', 200) }];
    }
    const f = formatLine(line);
    return f ? [f] : [];
  } catch (e) {
    return [{ kind: 'raw', text: line }];
  }
}

module.exports = { formatQwen };
