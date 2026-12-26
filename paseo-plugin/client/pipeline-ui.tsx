import { openExternalUrl } from "@getpaseo/plugin/client";
import { Icon } from "@getpaseo/plugin/client/ui";
import { Pressable, Text, View } from "react-native";
import type { Pipeline, Stage } from "../shared/agentkit";
import { ICON } from "./icons";
import { duration, isHaltEdge, accountText, pipLabel, span, stepRows } from "./pipeline";
import type { PipSlot, PipStatus, PipelineView, Pr, StepRow } from "./pipeline";
import { DANGER_TEXT, NOTE_TEXT, ON_STATUS, RING, STATUS, TYPE } from "./status";
import { Btn, MONO } from "./ui";
import type { UI } from "./ui";
import type { Kind } from "../shared/agentkit";

const FILL: Record<Exclude<PipStatus, "skipped" | "pending">, [string, typeof ICON.check]> = {
  pass: [STATUS.ready.fg, ICON.check], running: [STATUS.running.fg, ICON.running], held: [STATUS["needs-answer"].fg, ICON.chat],
  "needs-pm": [STATUS["needs-pm"].fg, ICON.alert], fail: [STATUS.failed.fg, ICON.cross],
};
const PR = { bg: "#F5F3FF", border: "#C4B5FD", fg: "#5B21B6" };

function Dot({ ui, status, size, icon }: { ui: UI; status: PipStatus; size: number; icon: number }) {
  const c = ui.theme.colors;
  if (status === "skipped") return <View style={{ width: size, height: size, alignItems: "center", justifyContent: "center", ...(size > 16 ? { borderRadius: size / 2, borderWidth: 1.5, borderStyle: "dashed", borderColor: RING, backgroundColor: c.surface1 } : {}) }}>
    {size > 16 ? <Icon icon={ICON.skip} size={icon} color={RING} /> : <View style={{ width: 12, height: 12, borderRadius: 6, borderWidth: 1.5, borderStyle: "dashed", borderColor: RING }} />}</View>;
  if (status === "pending") return <View style={{ width: size, height: size, borderRadius: size / 2, borderWidth: size > 16 ? 2 : 1.5, borderColor: RING, backgroundColor: c.surface1 }} />;
  const [bg, glyph] = FILL[status];
  return <View style={{ width: size, height: size, borderRadius: size / 2, backgroundColor: bg, alignItems: "center", justifyContent: "center" }}><Icon icon={glyph} size={icon} color={ON_STATUS} /></View>;
}

export function Pill({ ui, text, tone = "neutral", mono }: { ui: UI; text: string; tone?: "neutral" | "warn" | "loop"; mono?: boolean }) {
  const c = ui.theme.colors;
  const [bg, fg] = tone === "warn" ? [STATUS["needs-pm"].bg, STATUS["needs-pm"].fg] : tone === "loop" ? [STATUS.running.bg, STATUS.running.fg] : [c.surface2, c.foregroundMuted];
  return <View style={{ height: 20, paddingHorizontal: 6, borderRadius: 5, backgroundColor: bg, justifyContent: "center", maxWidth: "100%" }}><Text numberOfLines={1} style={{ fontSize: TYPE.xs, fontWeight: "600", color: fg, fontFamily: mono ? MONO : undefined }}>{text}</Text></View>;
}
export function PrPill({ pr }: { pr: Pr }) {
  return <View style={{ height: 22, paddingHorizontal: 8, borderRadius: 11, backgroundColor: PR.bg, justifyContent: "center" }}><Text style={{ fontSize: TYPE.xs, fontWeight: "600", color: PR.fg }}>{pr.short}</Text></View>;
}
export function PrLink({ pr, text }: { pr: Pr; text: string }) {
  return <Pressable accessibilityRole="link" accessibilityLabel={`Open ${pr.url}`} onPress={() => void openExternalUrl(pr.url)} style={{ minHeight: 44, marginTop: 4, paddingHorizontal: 12, borderRadius: 10, backgroundColor: PR.bg, borderWidth: 1, borderColor: PR.border, flexDirection: "row", alignItems: "center", gap: 8 }}>
    <Text numberOfLines={2} style={{ flexShrink: 1, fontSize: TYPE.sm, fontWeight: "600", color: PR.fg }}>{text}</Text></Pressable>;
}

export function Pips({ ui, slots }: { ui: UI; slots: PipSlot[] }) {
  const c = ui.theme.colors;
  const edge = (prev: PipStatus | undefined) => <View style={{ height: 2, flex: 1, minWidth: 6, maxWidth: 20, backgroundColor: prev === "pass" ? STATUS.ready.border : c.border }} />;
  return <View accessible accessibilityLabel={pipLabel(slots)} style={{ flexDirection: "row", alignItems: "center", height: 24 }}>
    {slots.map((s, i) => {
      const last = i > 0 ? slots[i - 1] : null;
      const prev = last ? (last.kind === "single" ? last.pip.status : [last.test?.status, last.review?.status].every(x => x === "pass" || x === undefined) ? "pass" : undefined) : undefined;
      return <View key={i} style={{ flexDirection: "row", alignItems: "center", flex: i < slots.length - 1 ? 1 : undefined }}>
        {i > 0 && edge(prev)}
        {s.kind === "single" ? <Dot ui={ui} status={s.pip.status} size={16} icon={10} />
          : <View style={{ height: 24, paddingHorizontal: 6, borderRadius: 8, borderWidth: 1, borderColor: c.border, backgroundColor: c.surface0, flexDirection: "row", alignItems: "center", gap: 4 }}>
            {s.test && <Dot ui={ui} status={s.test.status} size={16} icon={10} />}
            {s.test && s.review && <Text style={{ fontSize: 9, color: RING }}>/</Text>}
            {s.review && <Dot ui={ui} status={s.review.status} size={16} icon={10} />}
          </View>}
      </View>;
    })}
  </View>;
}

// Active-stage focus block: Now line, model/account + edge line, micro-pip strip.
export function Focus({ ui, view }: { ui: UI; view: PipelineView }) {
  const c = ui.theme.colors;
  return <View style={{ gap: 6 }}>
    {view.now !== "" && <Text style={{ fontSize: TYPE.sm, fontWeight: "600", lineHeight: 20, color: c.foreground }}>{view.now}</Text>}
    {view.modelLine !== "" && <Text style={{ fontSize: TYPE.sm, lineHeight: 20, color: c.foregroundMuted, flexShrink: 1 }}>{view.modelLine}</Text>}
    <Pips ui={ui} slots={view.slots} />
  </View>;
}

function Callout({ ui, kind, text }: { ui: UI; kind: Kind; text: string }) {
  const s = STATUS[kind];
  return <View style={{ marginTop: 6, padding: 10, borderRadius: 10, backgroundColor: s.bg, borderWidth: 1, borderColor: s.border }}>
    <Text selectable style={{ fontSize: TYPE.sm, lineHeight: 20, color: kind === "failed" ? DANGER_TEXT : NOTE_TEXT }}>{text}</Text></View>;
}
function Question({ ui, text, onAnswer }: { ui: UI; text: string; onAnswer?: () => void }) {
  const a = STATUS["needs-answer"];
  return <View style={{ marginTop: 6, padding: 12, borderRadius: 12, backgroundColor: a.bg, borderWidth: 1, borderColor: a.border, gap: 10 }}>
    <Text selectable style={{ fontSize: TYPE.sm, lineHeight: 20, color: NOTE_TEXT }}>{text}</Text>
    {onAnswer && <Btn ui={ui} label="Read and answer" variant="primary" onPress={onAnswer} />}</View>;
}

function Badges({ ui, st }: { ui: UI; st: Stage }) {
  const edge = (st.edge || "").trim();
  if (!((st.attempt || 0) > 1) && !edge) return null;
  return <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 6 }}>
    {(st.attempt || 0) > 1 && <Pill ui={ui} tone="loop" text={`attempt ${st.attempt}`} />}
    {edge !== "" && <Pill ui={ui} mono tone={isHaltEdge(edge) ? "warn" : "neutral"} text={edge} />}
  </View>;
}

function Node({ ui, status }: { ui: UI; status: PipStatus }) { return <Dot ui={ui} status={status} size={24} icon={status === "skipped" ? 12 : 14} />; }

function Single({ ui, st, status, last, now, kind, reason, onAnswer }: { ui: UI; st: Stage; status: PipStatus; last: boolean; now: number; kind: Kind; reason: string; onAnswer?: () => void }) {
  const c = ui.theme.colors, quiet = status === "pending" || status === "skipped";
  const who = accountText(st), when = span(st, status), dur = duration(st, status, now);
  const pr = st.name === "pr" ? prUrl(st) : null;
  return <View style={{ flexDirection: "row", gap: 12 }}>
    <View style={{ alignItems: "center" }}><Node ui={ui} status={status} />{!last && <View style={{ width: 2, flexGrow: 1, minHeight: 18, backgroundColor: status === "pass" ? STATUS.ready.border : c.border }} />}</View>
    <View style={{ flex: 1, minWidth: 0, gap: 4, paddingBottom: last ? 0 : 14 }}>
      <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }}>
        <Text style={{ flexShrink: 1, fontSize: TYPE.md, fontWeight: "600", color: quiet ? c.foregroundMuted : c.foreground }}>{st.name}</Text>
        {dur !== "" && <Text style={{ marginLeft: "auto", fontSize: TYPE.xs, color: c.foregroundMuted }}>{dur}</Text>}
      </View>
      {who !== "" && <Text style={{ fontSize: TYPE.sm, color: c.foregroundMuted }}>{who}</Text>}
      {when !== "" && <Text style={{ fontFamily: MONO, fontSize: TYPE.xs, color: c.foregroundMuted }}>{when}</Text>}
      <Badges ui={ui} st={st} />
      {status === "held" && !!st.question && <Question ui={ui} text={st.question} onAnswer={onAnswer} />}
      {status === "needs-pm" && st.status === "held" && <Text style={{ fontSize: TYPE.sm, fontWeight: "600", color: STATUS["needs-pm"].fg }}>Waiting for PM</Text>}
      {(status === "needs-pm" || status === "fail") && (reason !== "" || st.status === "held") && <Callout ui={ui} kind={kind === "needs-pm" ? "needs-pm" : "failed"} text={reason !== "" ? reason : "This stage is on hold. The PM must act on it; nothing to answer here."} />}
      {pr && <PrLink pr={pr} text={`${pr.label} · Open ›`} />}
    </View>
  </View>;
}
import { prFromUrl } from "./pipeline";
const prUrl = (st: Stage) => prFromUrl(st.url);

function Branch({ ui, st, status }: { ui: UI; st: Stage; status: PipStatus }) {
  const c = ui.theme.colors, who = accountText(st), when = span(st, status), dur = duration(st, status, Date.now());
  const border = status === "running" ? STATUS.running.border : status === "held" || status === "needs-pm" ? STATUS["needs-pm"].border : status === "fail" ? STATUS.failed.border : c.border;
  return <View style={{ flex: 1, minWidth: 0, padding: 10, borderRadius: 10, borderWidth: 1, borderColor: border, backgroundColor: c.surface0, gap: 4 }}>
    <View style={{ flexDirection: "row", alignItems: "center", gap: 6 }}>
      <Node ui={ui} status={status} />
      <Text numberOfLines={1} style={{ flexShrink: 1, fontSize: TYPE.sm, fontWeight: "600", color: status === "pending" || status === "skipped" ? c.foregroundMuted : c.foreground }}>{st.name}</Text>
      {dur !== "" && <Text style={{ marginLeft: "auto", fontSize: TYPE.xs, color: c.foregroundMuted }}>{dur}</Text>}
    </View>
    {who !== "" && <Text numberOfLines={2} style={{ fontSize: TYPE.xs, lineHeight: 16, color: c.foregroundMuted }}>{who}</Text>}
    {when !== "" && <Text style={{ fontFamily: MONO, fontSize: TYPE.xs, lineHeight: 16, color: c.foregroundMuted }}>{when}</Text>}
    <Badges ui={ui} st={st} />
  </View>;
}

// Fork/join rail (12 px): the stem sits under the node column (11 px), branches meet the column centers (25% / 75%).
function Rail({ color, top }: { color: string; top: boolean }) {
  const line = { position: "absolute", backgroundColor: color } as const;
  const edge = top ? { top: 0 } : { bottom: 0 };
  return <View style={{ height: 12, marginVertical: 0 }}>
    <View style={{ ...line, left: 11, top: 0, bottom: 0, width: 2 }} />
    <View style={{ ...line, ...edge, left: 11, right: "25%", height: 2 }} />
    <View style={{ ...line, left: "25%", top: 0, bottom: 0, width: 2 }} />
    <View style={{ ...line, right: "25%", top: 0, bottom: 0, width: 2 }} />
  </View>;
}

export function Stepper({ ui, pipeline, kind, now, reason, onAnswer }: { ui: UI; pipeline: Pipeline; kind: Kind; now: number; reason: string; onAnswer?: () => void }) {
  const c = ui.theme.colors;
  const rows: StepRow[] = stepRows(pipeline, kind);
  return <View style={{ padding: ui.compact ? 14 : 16, backgroundColor: c.surface1, borderWidth: 1, borderColor: c.border, borderRadius: 14 }}>
    {rows.map((r, i) => {
      const last = i === rows.length - 1;
      if (r.kind === "single") return <Single key={r.stage.name} ui={ui} st={r.stage} status={r.status} last={last} now={now} kind={kind} reason={reason} onAnswer={onAnswer} />;
      const breakout = [[r.test, r.ts], [r.review, r.rs]].filter(([st, s]) => s === "held" || ((s === "needs-pm" || s === "fail") && (reason !== "" || (st as Stage).reason || (st as Stage).status === "held"))) as [Stage, PipStatus][];
      const prev = i > 0 ? rows[i - 1] : null, ok = STATUS.ready.border;
      return <View key="fork" style={{ gap: 8, paddingBottom: last ? 0 : 2 }}>
        {prev && <Rail top color={prev.kind === "single" && prev.status === "pass" ? ok : c.border} />}
        <View style={{ flexDirection: "row", gap: 8 }}><Branch ui={ui} st={r.test} status={r.ts} /><Branch ui={ui} st={r.review} status={r.rs} /></View>
        {breakout.map(([st, s]) => <View key={st.name}>
          <Text style={{ fontSize: TYPE.xs, fontWeight: "600", color: c.foregroundMuted }}>{`${st.name} · ${s === "held" ? "Needs your answer" : st.status === "held" ? "Waiting for PM" : "Failed"}`}</Text>
          {s === "held" ? (st.question ? <Question ui={ui} text={st.question} onAnswer={onAnswer} /> : null) : <Callout ui={ui} kind={kind === "needs-pm" ? "needs-pm" : "failed"} text={reason || st.reason || "This stage is on hold. The PM must act on it; nothing to answer here."} />}
        </View>)}
        {!last && <Rail top={false} color={r.ts === "pass" && r.rs === "pass" ? ok : c.border} />}
      </View>;
    })}
  </View>;
}
