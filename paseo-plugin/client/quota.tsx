import { Icon } from "@getpaseo/plugin/client/ui";
import { useState } from "react";
import { Pressable, Text, View } from "react-native";
import { ICON } from "./icons";
import { STATUS, TYPE, agyLowFive, quotaLevel, resetText } from "./status";
import type { QRow, QSection } from "./status";
import { Btn } from "./ui";
import type { UI } from "./ui";

function Cell({ ui, row }: { ui: UI; row?: QRow }) {
  const level = row ? quotaLevel(row.remaining, row.balance_usd) : "na";
  const color = level === "low" || level === "error" ? STATUS.failed.fg : level === "warn" ? STATUS["needs-pm"].fg : ui.theme.colors.foreground;
  const value = !row ? "—" : row.balance_usd !== undefined ? `$${row.balance_usd.toFixed(2)}` : typeof row.remaining === "number" ? `${row.remaining}%` : row.remaining === "error" ? "Check failed" : row.remaining === "not-logged-in" ? "Not logged in" : "—";
  return <View style={{ flexDirection: "row", alignItems: "center", justifyContent: "flex-end", flex: 1, minWidth: 0 }}><Text numberOfLines={2} style={{ fontSize: TYPE.xs, color, textAlign: "right" }}>{value}</Text>{(level === "warn" || level === "low" || level === "error") && <Icon icon={ICON.warn} size={12} color={color} />}</View>;
}

export function QuotaList({ ui, entries, onRetry }: { ui: UI; entries: QSection[]; onRetry: () => void }) {
  const c = ui.theme.colors;
  const [open, setOpen] = useState<Record<string, boolean>>({});
  return <View style={{ gap: 12 }}>{entries.filter(s => s.entries.length).map((section) => <View key={section.title} style={{ backgroundColor: c.surface1, borderWidth: 1, borderColor: c.border, borderRadius: 14, paddingHorizontal: 10 }}>
    <View style={{ flexDirection: "row", alignItems: "center", paddingVertical: 8 }}><Text style={{ flex: 2, fontSize: TYPE.xs, fontWeight: "700", color: c.foreground }}>{section.title.toUpperCase()}</Text>{(section.title === "Subscriptions" ? ["5h", "Week", "Resets"] : section.title === "Antigravity (week left)" ? ["Gemini", "Claude"] : []).map(h => <Text key={h} style={{ flex: 1, textAlign: "right", fontSize: TYPE.xs, color: c.foregroundMuted }}>{h}</Text>)}</View>
    {section.entries.map((e, i) => {
      const key = `${section.title}:${i}`, expanded = !!open[key];
      const errors = e.rows.filter(r => r.remaining === "error");
      const lowFive = section.title === "Antigravity (week left)" ? agyLowFive(e.rows) : [];
      return <View key={key} style={{ borderTopWidth: 1, borderTopColor: c.border }}>
        <Pressable accessibilityRole="button" accessibilityState={{ expanded }} onPress={() => setOpen({ ...open, [key]: !expanded })} style={{ minHeight: 44, flexDirection: "row", alignItems: "center", gap: 4 }}>
          <View style={{ flex: 2, minWidth: 0 }}><Text style={{ fontSize: TYPE.sm, color: c.foreground }} numberOfLines={2}>{e.title}</Text>{lowFive.map((r, j) => <Text key={j} style={{ fontSize: TYPE.xs, color: quotaLevel(r.remaining, undefined) === "low" ? STATUS.failed.fg : STATUS["needs-pm"].fg }}>{`${r.pool === "agy-gemini" ? "Gemini" : "Claude"} 5h ${r.remaining}% ⚠`}</Text>)}</View>
          {section.title === "Subscriptions" ? <><Cell ui={ui} row={e.five || e.rows.find(r => r.remaining === "error" || r.remaining === "not-logged-in")} /><Cell ui={ui} row={e.week} /><Text style={{ flex: 1, fontSize: TYPE.xs, color: c.foregroundMuted, textAlign: "right" }}>{resetText(e.week?.reset ?? null).replace(/^Resets /, "") || "—"}</Text></> : section.title === "Antigravity (week left)" ? <><Cell ui={ui} row={e.gemini} /><Cell ui={ui} row={e.claude} /></> : e.rows[0].pool === "deploy" && e.rows[0].remaining === "n/a" ? <Text style={{ flex: 2, textAlign: "right", fontSize: TYPE.xs, color: c.foregroundMuted }}>no balance API</Text> : <Cell ui={ui} row={e.rows[0]} />}
        </Pressable>
        {errors.length > 0 && <View style={{ flexDirection: "row", alignItems: "center", gap: 6 }}><View style={{ flex: 1 }}>{errors.map((r, j) => <Text key={j} numberOfLines={1} style={{ fontSize: TYPE.xs, color: c.foregroundMuted }}>{String(r.reset || "No reason given").replace(/\s+/g, " ").slice(0, 120)}</Text>)}</View><Btn ui={ui} label="Retry" onPress={onRetry} /></View>}
        {expanded && e.rows.map((r, j) => <View key={j} style={{ flexDirection: "row", paddingVertical: 4, gap: 4 }}><Text style={{ flex: 2, fontSize: TYPE.xs, color: c.foregroundMuted }}>{`${r.pool} · ${r.account} · ${r.window}${resetText(r.reset) ? ` · ${resetText(r.reset)}` : ""}`}</Text><Cell ui={ui} row={r} /></View>)}
      </View>;
    })}
  </View>)}</View>;
}
