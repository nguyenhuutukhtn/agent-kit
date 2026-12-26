import type { Kind, Pipeline, Stage } from "../shared/agentkit";
import { clock, took, ago } from "./status";

// Pure mapping from pipeline.json to what the overview cards and the detail stepper show. No React here.
export type PipStatus = "pass" | "running" | "held" | "needs-pm" | "fail" | "skipped" | "pending";
export type Pip = { name: string; status: PipStatus };
export type PipSlot = { kind: "single"; pip: Pip } | { kind: "fork"; test?: Pip; review?: Pip };
export type Pr = { url: string; label: string; short: string };
export type PipelineView = {
  now: string; modelLine: string; slots: PipSlot[]; fix: number; reason: string; pr: Pr | null;
  active: Stage[]; held: Stage | null; halted: Stage | null;
};

const FORK = new Set(["test", "review"]);
const STATUSES = new Set(["pending", "running", "pass", "fail", "held", "skipped"]);
const text = (v: string | null | undefined) => (v || "").trim();

export const stageStatus = (st: Stage, kind: Kind | null, halted: Stage | null): PipStatus => {
  if (st === halted) return kind === "needs-pm" ? "needs-pm" : "fail";
  // Harness hold: chain is NEEDS-PM and no run is waiting (callers pass "needs-answer" when one is), so the PM must act.
  if (st.status === "held" && kind === "needs-pm") return "needs-pm";
  if (st.status === "pm-fixed") return "pass"; // PM committed on the branch; the stage counts as done
  return STATUSES.has(st.status) ? (st.status as PipStatus) : "pending";
};
export function prFromUrl(url: string | null | undefined): Pr | null {
  const u = text(url);
  if (!u.startsWith("https://")) return null;
  const gh = u.match(/\/pull\/(\d+)/), gl = u.match(/\/merge_requests\/(\d+)/);
  if (gh) return { url: u, label: `PR #${gh[1]}`, short: `PR #${gh[1]}` };
  if (gl) return { url: u, label: `MR !${gl[1]}`, short: `MR !${gl[1]}` };
  return { url: u, label: "Open pull request", short: "PR" };
}
export function accountText(st: Stage): string {
  const model = [st.agent, st.model].map(text).filter(Boolean).join(" · ");
  const acc = text(st.account);
  return model && acc && acc !== "-" ? `${model} (${acc})` : model;
}
export const isHaltEdge = (edge: string | null | undefined) => /block|fail|halt|over|cap/i.test(text(edge));

export function haltedStage(p: Pipeline, kind: Kind | null): Stage | null {
  if (kind !== "needs-pm" && kind !== "failed") return null;
  const stages = p.stages;
  return stages.find(s => s.status === "fail") || stages.find(s => s.status === "running" || s.status === "held") || [...stages].reverse().find(s => s.status === "pass" && text(s.reason)) || null;
}
export function pipelineReason(p: Pipeline, halted: Stage | null): string {
  return text(p.reason) || text(halted?.reason);
}

// Order: code, verify, [test / review], quality?, check, pr?; `join` is implicit in the closing bracket.
export function pipSlots(p: Pipeline, kind: Kind | null, halted: Stage | null): PipSlot[] {
  const out: PipSlot[] = [];
  let fork: Extract<PipSlot, { kind: "fork" }> | null = null;
  for (const st of p.stages) {
    if (st.name === "join") continue;
    const pip: Pip = { name: st.name, status: stageStatus(st, kind, halted) };
    if (FORK.has(st.name)) {
      if (!fork) { fork = { kind: "fork" }; out.push(fork); }
      fork[st.name as "test" | "review"] = pip;
    } else out.push({ kind: "single", pip });
  }
  return out;
}
export const pipWord = (s: PipStatus) => ({ pass: "passed", running: "running", held: "waiting for answer", "needs-pm": "needs PM", fail: "failed", skipped: "skipped", pending: "pending" })[s];
export function pipLabel(slots: PipSlot[]): string {
  return slots.map(s => s.kind === "single" ? `${s.pip.name} ${pipWord(s.pip.status)}` : [s.test, s.review].filter((x): x is Pip => !!x).map(x => `${x.name} ${pipWord(x.status)}`).join(", ")).join(", ");
}

export function pipelineView(p: Pipeline | null | undefined, kind: Kind | null): PipelineView | null {
  if (!p || p.stages.length === 0) return null;
  const fix = Math.max(0, p.fix_rounds || 0);
  const halted = haltedStage(p, kind);
  const held = p.stages.find(s => s.status === "held") || null;
  let active = p.stages.filter(s => s.status === "running" || s.status === "held");
  if (active.length === 0 && halted) active = [halted];
  const names = active.map(s => s.name);
  const status = held ? "waiting for answer" : active.some(s => s.status === "running") ? "running" : "";
  const parallel = names.includes("test") && names.includes("review");
  let now: string;
  if (active.length === 0) now = fix ? `Fix #${fix}` : "";
  else {
    const stageName = parallel ? "test & review" : names[0];
    const attempt = Math.max(0, ...active.map(s => s.attempt || 0));
    if (fix) now = `Now: ${stageName} · Fix #${fix}${attempt > 1 ? ` (attempt ${attempt})` : ""}`;
    else {
      const other = !parallel && FORK.has(names[0]) ? p.stages.find(s => s.name === (names[0] === "review" ? "test" : "review") && s.status === "pass") : null;
      now = `Now: ${stageName}${status ? ` (${status})` : ""}${other ? ` · ${other.name} passed` : ""}`;
    }
  }
  const forkBoth = parallel ? active.filter(s => FORK.has(s.name)) : [];
  const edges = [...new Set(active.map(s => text(s.edge)).filter(Boolean))];
  const who = forkBoth.length === 2 ? forkBoth.map(s => `${s.name === "review" ? "rev" : s.name}: ${accountText(s)}`).filter(x => !x.endsWith(": ")).join(" · ") : active[0] ? accountText(active[0]) : "";
  const modelLine = [who, ...edges].filter(Boolean).join(" · ");
  const pr = prFromUrl(p.stages.find(s => s.name === "pr")?.url);
  return { now, modelLine, slots: pipSlots(p, kind, halted), fix, reason: pipelineReason(p, halted), pr, active, held, halted };
}

// Rows for the Detail stepper: single rows and one fork (a lone branch renders as a single row).
export type StepRow = { kind: "single"; stage: Stage; status: PipStatus } | { kind: "fork"; test: Stage; review: Stage; ts: PipStatus; rs: PipStatus };
export function stepRows(p: Pipeline, kind: Kind | null): StepRow[] {
  const halted = haltedStage(p, kind), out: StepRow[] = [];
  const test = p.stages.find(s => s.name === "test"), review = p.stages.find(s => s.name === "review");
  let placed = false;
  for (const st of p.stages) {
    if (FORK.has(st.name) && test && review) {
      if (!placed) out.push({ kind: "fork", test, review, ts: stageStatus(test, kind, halted), rs: stageStatus(review, kind, halted) });
      placed = true;
    } else out.push({ kind: "single", stage: st, status: stageStatus(st, kind, halted) });
  }
  return out;
}
export function duration(st: Stage, status: PipStatus, now: number): string {
  if (status === "pending") return "pending";
  if (status === "skipped") return "skipped";
  return st.ended ? took(st.started ?? null, st.ended) : st.started ? ago(st.started, now) : "";
}
export function span(st: Stage, status: PipStatus): string {
  const a = clock(st.started ?? null);
  if (!a) return "";
  const b = clock(st.ended ?? null);
  return `${a}–${b || (status === "running" || status === "held" ? "now" : "")}`.replace(/–$/, "");
}
// RECENT row: line 2 tail, e.g. "Needs PM · quality [quality-block]".
export function recentLine(p: Pipeline | null | undefined, kind: Kind, label: string): { head: string; pr: Pr | null; reason: string } {
  const v = pipelineView(p, kind);
  if (!v) return { head: label, pr: null, reason: "" };
  const st = v.halted;
  const head = kind === "needs-pm" || kind === "failed" ? [label, st ? `${st.name}${text(st.edge) ? ` [${text(st.edge)}]` : ""}` : ""].filter(Boolean).join(" · ") : label;
  return { head, pr: kind === "ready" ? v.pr : null, reason: kind === "needs-pm" || kind === "failed" ? v.reason : "" };
}
