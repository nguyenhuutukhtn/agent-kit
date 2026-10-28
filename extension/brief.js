'use strict';
function parseBrief(markdown) {
  const lines = String(markdown || '').split(/\r?\n/), hi = lines.findIndex((x) => /^#\s+/.test(x));
  const out = { title: hi < 0 ? '' : lines[hi].replace(/^#\s+/, '').trim(), meta: [], goal: '', acceptance: '', outOfScope: '' };
  let i = hi < 0 ? 0 : hi + 1;
  while (i < lines.length && !/^##\s+/.test(lines[i])) { if (lines[i].trim()) out.meta.push(lines[i].trim()); i++; }
  for (let j = i; j < lines.length;) { const m = lines[j].match(/^##\s+(.+?)\s*$/); if (!m) { j++; continue; } const key = { Goal: 'goal', Acceptance: 'acceptance', 'Out of scope': 'outOfScope' }[m[1]]; let k = j + 1; while (k < lines.length && !/^##\s+/.test(lines[k])) k++; if (key) out[key] = lines.slice(j + 1, k).join('\n').trim(); j = k; }
  return out;
}
module.exports = { parseBrief };
