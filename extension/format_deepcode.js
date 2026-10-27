'use strict';
// Pure formatter for one deepcode session-file row: formatRow(line|obj) -> [{kind, text}, ...]
// Rows: {role, content, messageParams:{reasoning_content, tool_calls[]}, meta:{function, resultMd}}.
// system/user rows are hidden.

const ERR_RE = /^\s*(error|failed|fail|exception|traceback|denied|✗|❌)/i;

function str(v) {
  return typeof v === 'string' ? v : v == null ? '' : String(v);
}

function clip(s, n) {
  s = str(s).replace(/\s+/g, ' ').trim();
  return s.length > n ? s.slice(0, n) + '…' : s;
}

function callText(fn) {
  fn = fn || {};
  return '$ ' + str(fn.name) + ' ' + clip(fn.arguments, 160);
}

function isError(row, first) {
  if (ERR_RE.test(first)) return true;
  return /"ok"\s*:\s*false/.test(str(row.content).slice(0, 80));
}

function formatRow(input) {
  let row = input;
  if (typeof input === 'string') {
    if (input.trim() === '') return [];
    try { row = JSON.parse(input); } catch (e) { return [{ kind: 'raw', text: input }]; }
  }
  if (!row || typeof row !== 'object') return [];
  const out = [];
  try {
    const mp = row.messageParams || {};
    if (row.role === 'assistant') {
      if (mp.reasoning_content) out.push({ kind: 'think', text: '💭 ' + clip(mp.reasoning_content, 200) });
      for (const tc of Array.isArray(mp.tool_calls) ? mp.tool_calls : []) {
        out.push({ kind: 'cmd', text: callText(tc && tc.function) });
      }
      if (str(row.content).trim()) out.push({ kind: 'say', text: '💬 ' + str(row.content).trim() });
    } else if (row.role === 'tool') {
      const meta = row.meta || {};
      const first = str(meta.resultMd != null ? meta.resultMd : row.content).split('\n').find((l) => l.trim()) || '';
      out.push({ kind: isError(row, first) ? 'error' : 'info', text: clip(first, 160) });
    }
  } catch (e) {
    return [{ kind: 'raw', text: str(typeof input === 'string' ? input : JSON.stringify(input)) }];
  }
  return out;
}

module.exports = { formatRow };
