import type { Kind } from "../shared/agentkit";

// The five status colors are fixed: each is paired with an icon and text, never color alone.
export const STATUS: Record<Kind, { fg: string; bg: string; border: string; label: string }> = {
  running: { fg: "#1D4ED8", bg: "#E8EEFD", border: "#C7D5F8", label: "Running" },
  ready: { fg: "#166534", bg: "#E7F4EC", border: "#CFE6D7", label: "Ready" },
  "needs-answer": { fg: "#92400E", bg: "#FDF1DC", border: "#F0D9AE", label: "Needs your answer" },
  "needs-pm": { fg: "#92400E", bg: "#FDF1DC", border: "#F0D9AE", label: "Needs PM decision" },
  failed: { fg: "#B91C1C", bg: "#FDECEC", border: "#F5C6C6", label: "Failed" },
};
export const RING = "#8A8A85";
export const DANGER_TEXT = "#7F1D1D", NOTE_TEXT = "#5C2A06", ON_STATUS = "#FFFFFF";
export const LOG = { bg: "#1C1C1A", fg: "#E8E8E3" };
export const TYPE = { xs: 12, sm: 14, md: 16, lg: 18, xl: 20 } as const;
export const STEPS = ["Code", "Verify", "Review", "Fix"] as const;

export function ago(date: string | number | null | undefined, now = Date.now()): string {
  const ms = typeof date === "number" ? date : date ? Date.parse(date) : NaN;
  if (!Number.isFinite(ms)) return "";
  const s = Math.max(0, Math.floor((now - ms) / 1000));
  if (s < 60) return `${s}s`;
  if (s < 3600) return `${Math.floor(s / 60)}m`;
  if (s < 86400) return `${Math.floor(s / 3600)}h`;
  return `${Math.floor(s / 86400)}d`;
}
export function clock(date: string | null): string {
  const d = date ? new Date(date) : null;
  return d && Number.isFinite(d.getTime()) ? `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}` : "";
}
export function took(from: string | null, to: string | null): string {
  const a = from ? Date.parse(from) : NaN, b = to ? Date.parse(to) : NaN;
  return Number.isFinite(a) && Number.isFinite(b) && b >= a ? ago(a, b) : "";
}

const DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
export function resetText(reset: string | number | null): string {
  if (reset === null || reset === "") return "";
  let ms = NaN;
  if (typeof reset === "number") ms = reset > 1e12 ? reset : reset * 1000;
  else if (/^\d{4}-\d\d-\d\d/.test(reset)) ms = Date.parse(reset);
  if (!Number.isFinite(ms)) return "";
  const d = new Date(ms), now = new Date();
  const hm = clock(d.toISOString());
  const sameDay = d.toDateString() === now.toDateString();
  const next = new Date(now.getTime() + 86400000).toDateString() === d.toDateString();
  return `Resets ${sameDay ? "today" : next ? "tomorrow" : DAYS[d.getDay()]} ${hm}`;
}

export type QuotaLevel = "error" | "low" | "warn" | "ok" | "na";
export type QRow = { pool: string; account: string; window: string; remaining: number | string | null; reset: string | number | null; balance_usd?: number };
export function quotaLevel(remaining: number | string | null, balance: number | undefined): QuotaLevel {
  if (balance !== undefined) return balance < 1 ? "warn" : "ok";
  if (remaining === "error") return "error";
  if (remaining === "n/a") return "na";
  if (typeof remaining !== "number") return "ok";
  return remaining < 15 ? "low" : remaining < 40 ? "warn" : "ok";
}
const RANK: Record<QuotaLevel, number> = { low: 0, error: 1, warn: 2, ok: 3, na: 4 };
const value = (r: QRow) => (r.balance_usd !== undefined ? r.balance_usd : typeof r.remaining === "number" ? r.remaining : 101);
const resetMs = (r: QRow) => { const t = typeof r.reset === "number" ? (r.reset > 1e12 ? r.reset : r.reset * 1000) : Date.parse(String(r.reset)); return Number.isFinite(t) ? t : Infinity; };
const levelOf = (r: QRow) => quotaLevel(r.remaining, r.balance_usd);
/** One entry per row; all accounts of an agy pool collapse into one entry led by its best account. */
export type QEntry = { row: QRow; members?: QRow[]; accounts?: number };
export function buildQuota(rows: QRow[]): QEntry[] {
  const entries: QEntry[] = [], groups = new Map<string, QRow[]>();
  for (const r of rows) {
    if (r.pool.startsWith("agy") && r.account && r.account !== "-" && typeof r.remaining === "number") {
      const list = groups.get(r.pool) || [];
      if (!list.length) entries.push({ row: r, members: list });
      list.push(r);
      groups.set(r.pool, list);
    } else entries.push({ row: r });
  }
  for (const e of entries) {
    if (!e.members) continue;
    const byAccount = new Map<string, QRow>();
    for (const r of e.members) { // an account is as full as its tightest window
      const cur = byAccount.get(r.account);
      if (!cur || value(r) < value(cur) || (value(r) === value(cur) && resetMs(r) < resetMs(cur))) byAccount.set(r.account, r);
    }
    const best = [...byAccount.values()].sort((a, b) => value(b) - value(a) || resetMs(a) - resetMs(b))[0];
    e.row = best;
    e.accounts = byAccount.size;
  }
  return entries.sort((a, b) => RANK[levelOf(a.row)] - RANK[levelOf(b.row)] || value(a.row) - value(b.row));
}
export type Problem = { schema: boolean; line: string };
// One line, at most 160 chars, never raw JSON. A parse failure means the host CLI is older than the plugin.
export function describeError(error: { name?: string; message?: string } | null | undefined): Problem {
  const message = (error?.message || "").replace(/\s+/g, " ").trim();
  const schema = error?.name === "ZodError" || /^[\[{]/.test(message) || /invalid_type|invalid_union|ZodError|unrecognized_keys|expected .* received/i.test(message);
  if (schema) return { schema: true, line: "agent-kit on the host is older than this plugin. Run install.sh, then Retry." };
  const line = /^[\[{]/.test(message) ? "" : message;
  return { schema: false, line: line.length > 160 ? `${line.slice(0, 157)}...` : line };
}
export const cap = (text: string) => (text ? text[0].toUpperCase() + text.slice(1) : text);
