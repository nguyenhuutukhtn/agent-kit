import { useState } from "react";
import { Pressable, Text, View } from "react-native";
import type { Chain, Run } from "../shared/agentkit";
import { STATUS, TYPE, ago } from "./status";
import { Tag } from "./ui";
import type { UI } from "./ui";

const ROLES = [
  { key: "pm", emoji: "🧭", name: "PM", job: "Plans, writes briefs, decides", fg: "#6D28D9", bg: "#F1EAFE" },
  { key: "dev", emoji: "💻", name: "Developer", job: "Writes the code", fg: "#1D4ED8", bg: "#E8EEFD" },
  { key: "test", emoji: "🧪", name: "Tester", job: "Runs the checks", fg: "#0F766E", bg: "#DDF4EF" },
  { key: "review", emoji: "🔍", name: "Reviewer", job: "AI from another vendor", fg: "#C2410C", bg: "#FDEDE3" },
  { key: "done", emoji: "✅", name: "Shipped", job: "A human merges", fg: "#166534", bg: "#E7F4EC" },
] as const;

const SHORT: Record<string, string> = { pm: "PM", dev: "Dev", test: "Test", review: "Review", done: "Shipped" };
const AGENT_NAME: Record<string, string> = { codex: "Codex", agy: "Antigravity", deepcode: "DeepSeek", deepseek: "DeepSeek", opencode: "DeepSeek", claude: "Claude", qwen: "Qwen", muse: "Muse" };
const agentName = (a?: string | null) => (a ? AGENT_NAME[a] || a : "");

/** Pipeline node (0 PM .. 4 Shipped) where a chain is now, and whether it is stopped for a decision. */
function position(ch: Chain): { at: number; stop: number | null } {
  if (ch.kind === "ready") return { at: 4, stop: null };
  if (ch.kind === "running") return { at: ch.step >= 4 ? 1 : Math.max(1, ch.step), stop: null };
  return { at: 0, stop: Math.min(3, Math.max(1, ch.step >= 4 ? 3 : ch.step)) };
}

function Pipeline({ ui, ch }: { ui: UI; ch: Chain }) {
  const c = ui.theme.colors, { at, stop } = position(ch), live = ch.kind === "running";
  const furthest = stop ?? at;
  return <View style={{ flexDirection: "row", alignItems: "flex-start" }}>
    {ROLES.map((r, i) => {
      const current = i === at, halted = stop === i;
      const passed = !current && !halted && (at === 4 || i < furthest);
      const lit = current || passed || halted;
      const ring = halted ? STATUS["needs-pm"].fg : lit ? r.fg : c.border;
      const who = i === 1 ? agentName(ch.coder) : i === 3 ? agentName(ch.reviewer) : i === 0 ? "You + AI" : "";
      const size = ui.compact ? (current ? 32 : 26) : current ? 40 : 32;
      return <View key={r.key} style={{ flex: 1, alignItems: "center", gap: 4 }}>
        <View style={{ flexDirection: "row", alignItems: "center", width: "100%" }}>
          <View style={{ flex: 1, height: 3, backgroundColor: i === 0 ? "transparent" : i <= furthest ? r.fg : c.border }} />
          <View style={{ width: size, height: size, borderRadius: size / 2, backgroundColor: lit ? r.bg : c.surface2, borderWidth: current || halted ? 3 : 1.5, borderColor: ring, alignItems: "center", justifyContent: "center", opacity: lit ? 1 : 0.4 }}>
            <Text style={{ fontSize: current ? 18 : 14 }}>{halted ? "⚠️" : r.emoji}</Text>
          </View>
          <View style={{ flex: 1, height: 3, backgroundColor: i === 4 ? "transparent" : i + 1 <= furthest ? ROLES[i + 1].fg : c.border }} />
        </View>
        <Text numberOfLines={1} style={{ fontSize: ui.compact ? 10 : TYPE.xs, fontWeight: current ? "700" : "500", color: current ? r.fg : halted ? STATUS["needs-pm"].fg : c.foregroundMuted }}>{current && stop !== null ? "PM decides" : `${current && live ? "● " : ""}${SHORT[r.key]}`}</Text>
        {!!who && <Text numberOfLines={1} style={{ fontSize: ui.compact ? 9 : 11, color: c.foregroundMuted }}>{who}</Text>}
      </View>;
    })}
  </View>;
}

function Hours({ ui, hours }: { ui: UI; hours: number[] }) {
  const c = ui.theme.colors, max = Math.max(1, ...hours);
  return <View style={{ backgroundColor: c.surface1, borderWidth: 1, borderColor: c.border, borderRadius: 14, padding: 14, gap: 8 }}>
    <Text style={{ fontSize: TYPE.sm, fontWeight: "600", color: c.foreground }}>🕒 Agent runs by hour of day · last 30 days</Text>
    <View style={{ flexDirection: "row", alignItems: "flex-end", height: 64, gap: 3 }}>
      {hours.map((n, h) => <View key={h} style={{ flex: 1, height: Math.max(3, (n / max) * 64), borderRadius: 3, backgroundColor: h < 7 || h >= 21 ? "#4338CA" : "#60A5FA", opacity: n ? 1 : 0.25 }} />)}
    </View>
    <View style={{ flexDirection: "row", justifyContent: "space-between" }}>
      {["00h", "06h", "12h", "18h", "23h"].map(t => <Text key={t} style={{ fontSize: 11, color: c.foregroundMuted }}>{t}</Text>)}
    </View>
  </View>;
}

export function TeamBoard({ ui, chains, runs, hours, now, open, stats, feed }: { ui: UI; chains: Chain[]; runs: Run[]; hours?: number[]; now: number; open: (id: string) => void; stats?: { shipped: number; first_pass: number | null }; feed?: { at: string; kind: string; text: string; id: string | null; repo: string | null }[] }) {
  const c = ui.theme.colors;
  const [all, setAll] = useState(false);
  const running = chains.filter(ch => ch.kind === "running");
  const count = (key: string) => key === "pm" ? chains.filter(ch => ch.kind === "needs-pm" || ch.kind === "failed").length + runs.filter(r => r.waiting).length
    : key === "done" ? chains.filter(ch => ch.kind === "ready").length
    : running.filter(ch => ROLES[position(ch).at].key === key).length;
  const order = [...chains].sort((a, b) => Number(b.kind === "running") - Number(a.kind === "running"));
  const shown = all ? order : order.slice(0, 6);
  const repos = new Set(chains.map(ch => ch.repo).filter(Boolean)).size;

  return <View style={{ gap: 12 }}>
    <View style={{ borderRadius: 18, padding: 18, gap: 6, backgroundColor: "#111827" }}>
      <Text style={{ fontSize: 24, fontWeight: "800", color: "#FFFFFF" }}>🏢 AI Engineering Department</Text>
      <Text style={{ fontSize: TYPE.sm, color: "#C7D2FE" }}>{`1 human lead · AI PM, developers, testers, reviewers · ${repos} projects`}</Text>
      <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 8, marginTop: 6 }}>
        {[`⚡ ${running.length} tasks in progress`, `✅ ${count("done")} shipped (7 days)`, ...(stats?.first_pass != null ? [`🎯 ${stats.first_pass}% passed review first time`] : []), `🌙 Runs unattended, controlled from the phone`].map(t =>
          <View key={t} style={{ paddingHorizontal: 10, height: 28, borderRadius: 14, backgroundColor: "rgba(255,255,255,0.12)", justifyContent: "center" }}><Text style={{ fontSize: TYPE.xs, fontWeight: "600", color: "#FFFFFF" }}>{t}</Text></View>)}
      </View>
    </View>

    <View style={{ flexDirection: "row", gap: 6 }}>
      {ROLES.map(r => <View key={r.key} style={{ flex: 1, minWidth: 0, borderRadius: 14, paddingVertical: 10, paddingHorizontal: 4, alignItems: "center", gap: 2, backgroundColor: r.bg, borderWidth: 1, borderColor: r.fg + "55" }}>
        <Text style={{ fontSize: ui.compact ? 18 : 22 }}>{r.emoji}</Text>
        <Text style={{ fontSize: ui.compact ? 20 : 26, fontWeight: "800", color: r.fg }}>{count(r.key)}</Text>
        <Text numberOfLines={1} adjustsFontSizeToFit style={{ fontSize: ui.compact ? 11 : 13, fontWeight: "700", color: r.fg }}>{ui.compact ? SHORT[r.key] : r.name}</Text>
        {!ui.compact && <Text numberOfLines={2} style={{ fontSize: 11, lineHeight: 14, textAlign: "center", color: r.fg }}>{r.job}</Text>}
      </View>)}
    </View>

    <Text style={{ fontSize: TYPE.sm, fontWeight: "700", letterSpacing: 0.6, color: c.foreground }}>TASKS ON THE BOARD</Text>
    {shown.map(ch => {
      const s = STATUS[ch.kind];
      return <Pressable key={ch.id} accessibilityRole="button" accessibilityLabel={`Open ${ch.id}`} onPress={() => open(ch.id)}
        style={{ backgroundColor: c.surface1, borderRadius: 14, borderWidth: 1, borderColor: c.border, borderLeftWidth: 6, borderLeftColor: s.fg, padding: 14, gap: 10 }}>
        <View style={{ flexDirection: "row", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
          <Text style={{ fontSize: TYPE.md, fontWeight: "700", color: c.foreground }}>{ch.id}</Text>
          {ch.repo && <Tag ui={ui} text={ch.repo} />}
          <View style={{ flexGrow: 1 }} />
          <View style={{ height: 24, paddingHorizontal: 10, borderRadius: 12, backgroundColor: s.bg, justifyContent: "center" }}><Text style={{ fontSize: TYPE.xs, fontWeight: "700", color: s.fg }}>{s.label}</Text></View>
        </View>
        {!!ch.title && <Text numberOfLines={2} style={{ fontSize: TYPE.sm, lineHeight: 20, color: c.foreground }}>{`📋 ${ch.title}`}</Text>}
        <Pipeline ui={ui} ch={ch} />
        <Text style={{ fontSize: 12, color: c.foregroundMuted }}>{[ch.detail || ch.label, ago(ch.phase_started || ch.started, now) && `${ago(ch.phase_started || ch.started, now)} ago`].filter(Boolean).join(" · ")}</Text>
      </Pressable>;
    })}
    {order.length > 6 && <Pressable accessibilityRole="button" onPress={() => setAll(!all)} style={{ minHeight: 44, alignItems: "center", justifyContent: "center", borderRadius: 12, backgroundColor: c.surface2 }}>
      <Text style={{ fontSize: TYPE.sm, fontWeight: "600", color: c.foreground }}>{all ? "Show fewer" : `Show all ${order.length} tasks`}</Text>
    </Pressable>}
    {feed && feed.length > 0 && <View style={{ gap: 8 }}>
      <Text style={{ fontSize: TYPE.sm, fontWeight: "700", letterSpacing: 0.6, color: c.foreground }}>📡 TEAM ACTIVITY</Text>
      <View style={{ backgroundColor: "#0B1220", borderRadius: 14, padding: 12, gap: 6 }}>
        {feed.slice(0, 12).map((e, i) => {
          const icon = ({ code: "💻", review: "🔍", fix: "🔧", ok: "✔️", warn: "⚠️", ready: "✅", pm: "🧭" } as Record<string, string>)[e.kind] || "•";
          const color = ({ ready: "#86EFAC", pm: "#FCD34D", warn: "#FCA5A5", review: "#FDBA74" } as Record<string, string>)[e.kind] || "#E5E7EB";
          const t = new Date(e.at), hm = `${String(t.getHours()).padStart(2, "0")}:${String(t.getMinutes()).padStart(2, "0")}`;
          return <Pressable key={i} disabled={!e.id} onPress={() => e.id && open(e.id)} style={{ flexDirection: "row", gap: 8, alignItems: "flex-start" }}>
            <Text style={{ fontSize: 12, color: "#64748B", width: 64 }}>{`${ago(e.at, now)} · ${hm}`}</Text>
            <Text style={{ fontSize: 13 }}>{icon}</Text>
            <Text style={{ flex: 1, fontSize: 13, lineHeight: 18, color }}>{e.text}{e.repo ? <Text style={{ color: "#64748B" }}>{`  ${e.repo}`}</Text> : null}</Text>
          </Pressable>;
        })}
      </View>
    </View>}
    {hours && hours.some(Boolean) && <Hours ui={ui} hours={hours} />}
  </View>;
}
