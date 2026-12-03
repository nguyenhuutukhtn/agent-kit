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
  if (!Number.isFinite(ms) || ms <= 0) return "";
  const d = new Date(ms), now = new Date();
  const hm = clock(d.toISOString());
  const sameDay = d.toDateString() === now.toDateString();
  const next = new Date(now.getTime() + 86400000).toDateString() === d.toDateString();
  return `Resets ${sameDay ? "today" : next ? "tomorrow" : DAYS[d.getDay()]} ${hm}`;
}

export type QuotaLevel = "error" | "low" | "warn" | "ok" | "na";
export type QRow = { pool: string; account: string; window: string; remaining: number | string | null; reset: string | number | null; balance_usd?: number; label?: string };
export function quotaLevel(remaining: number | string | null, balance: number | undefined): QuotaLevel {
  if (balance !== undefined) return balance < 1 ? "warn" : "ok";
  if (remaining === "error") return "error";
  if (remaining === "n/a") return "na";
  if (typeof remaining !== "number") return "ok";
  return remaining < 15 ? "low" : remaining < 40 ? "warn" : "ok";
}
export type QEntry = { title: string; rows: QRow[]; five?: QRow; week?: QRow; gemini?: QRow; claude?: QRow };
export type QSection = { title: string; entries: QEntry[] };
export const agyLowFive = (rows: QRow[]) => rows.filter(r => r.window === "5h" && typeof r.remaining === "number" && r.remaining < 40);
export function buildQuota(rows: QRow[]): QSection[] {
  const subscriptions = new Map<string, QEntry>(), agy = new Map<string, QEntry>(), pay = new Map<string, QEntry>();
  for (const r of rows) {
    if (r.pool === "codex" || r.pool === "claude") {
      const key = `${r.pool}:${r.account}`;
      const e = subscriptions.get(key) || { title: r.pool === "codex" ? "Codex" : `Claude · ${r.account === "-" ? "main" : r.account}`, rows: [] };
      e.rows.push(r); if (r.window === "5h") e.five = r; if (r.window === "weekly") e.week = r;
      subscriptions.set(key, e);
    } else if (r.pool.startsWith("agy")) {
      const e = agy.get(r.account) || { title: r.account === "-" ? "Antigravity" : r.label ? `${r.label} (${r.account})` : r.account, rows: [] };
      e.rows.push(r);
      agy.set(r.account, e);
    } else {
      if (r.pool !== "deploy" && !rows.some(x => x.pool === r.pool && (typeof x.remaining === "number" || x.balance_usd !== undefined || x.remaining === "error" || x.remaining === "not-logged-in"))) continue;
      const key = `${r.pool}:${r.account}`;
      const e = pay.get(key) || { title: r.pool === "deploy" ? "deploy.com · DeepSeek" : cap(r.pool), rows: [] };
      e.rows.push(r); pay.set(key, e);
    }
  }
  const defaultEntry = agy.get("default");
  const defaultLabel = defaultEntry?.rows.find(r => r.label)?.label;
  if (defaultEntry && defaultLabel) {
    const named = [...agy.entries()].find(([account, e]) => account !== "default" && account !== "-" && e.rows.some(r => r.label === defaultLabel));
    if (named) {
      const existing = named[1].rows;
      named[1].rows = [...existing, ...defaultEntry.rows.filter(r => !existing.some(x => x.pool === r.pool && x.window === r.window))];
      agy.delete("default");
    }
  }
  for (const e of agy.values()) {
    for (const r of e.rows) {
      if (r.window === "weekly" || r.remaining === "error" || r.remaining === "not-logged-in") {
        const field = r.pool === "agy-gemini" ? "gemini" : "claude";
        if (!e[field]) e[field] = r;
      }
    }
  }
  const score = (r?: QRow) => typeof r?.remaining === "number" ? r.remaining : -Infinity;
  return [
    { title: "Subscriptions", entries: [...subscriptions.entries()].sort(([a], [b]) => (a.startsWith("codex:") ? 0 : a === "claude:-" ? 1 : 2) - (b.startsWith("codex:") ? 0 : b === "claude:-" ? 1 : 2) || a.localeCompare(b)).map(([, e]) => e) },
    { title: "Antigravity (week left)", entries: [...agy.values()].sort ( (a, b) => score(b.claude) - score(a.claude) || score(b.gemini) - score(a.gemini) || a.title.localeCompare(b.title)) },
    { title: "Pay as you go", entries: [...pay.values()] },
  ];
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
