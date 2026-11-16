import { Icon } from "@getpaseo/plugin/client/ui";
import { useState } from "react";
import { Pressable, Text, View } from "react-native";
import { ICON } from "./icons";
import { STATUS, RING, TYPE, cap, quotaLevel, resetText } from "./status";
import type { QEntry, QRow } from "./status";
import { Btn, Row } from "./ui";
import type { UI } from "./ui";

const oneLine = (text: unknown) => String(text ?? "").replace(/\s+/g, " ").trim().slice(0, 120);

function QuotaLine({ ui, r, label, onRetry, hint }: { ui: UI; r: QRow; label?: string; onRetry: () => void; hint?: string }) {
  const c = ui.theme.colors;
  const level = quotaLevel(r.remaining, r.balance_usd);
  const tone = level === "low" || level === "error" ? STATUS.failed.fg : level === "warn" ? STATUS["needs-pm"].fg : c.foreground;
  const muted = { fontSize: TYPE.sm, color: c.foregroundMuted };
  const pct = typeof r.remaining === "number" ? Math.max(0, Math.min(100, r.remaining)) : null;
  const title = <Text style={{ fontSize: TYPE.sm, fontWeight: "600", color: c.foreground }}>{cap(r.pool)}</Text>;
  if (level === "na") return <View style={{ paddingVertical: 12, flexDirection: "row", alignItems: "center", gap: 8 }}>{title}<Text style={[muted, { flex: 1, textAlign: "right" }]}>Pay per use · no quota API</Text></View>;
  if (level === "error") return <View style={{ paddingVertical: 10, gap: 6 }}>
    <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }}><Icon icon={ICON.warn} size={16} color={tone} />{title}<Text style={{ marginLeft: "auto", fontSize: TYPE.sm, fontWeight: "600", color: tone }}>Check failed</Text></View>
    <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }}><Text numberOfLines={1} style={[muted, { flex: 1 }]}>{oneLine(r.reset) || "No reason given"}</Text><Btn ui={ui} label="Retry" onPress={onRetry} /></View>
  </View>;
  const value = r.balance_usd !== undefined ? `$${r.balance_usd.toFixed(2)}` : pct !== null ? `${r.remaining}% left` : String(r.remaining ?? "n/a");
  const reset = resetText(r.reset);
  const sub = [level === "low" ? "Low" : "", hint || "", reset].filter(Boolean).join(" · ");
  return <View style={{ paddingVertical: 10, gap: 6 }}>
    <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }}>
      {(level === "low" || level === "warn") && <Icon icon={ICON.warn} size={16} color={tone} />}
      {title}
      <Text style={muted}>{label ?? (r.balance_usd !== undefined ? "balance" : [r.window, r.account].filter(v => v && v !== "-").join(" · "))}</Text>
      <Text style={{ marginLeft: "auto", fontSize: TYPE.sm, fontWeight: "600", color: tone }}>{value}</Text>
    </View>
    {pct !== null && <View style={{ height: 6, borderRadius: 3, backgroundColor: c.surface2 }}><View style={{ width: `${pct}%`, height: 6, borderRadius: 3, backgroundColor: level === "ok" ? c.foregroundMuted : tone }} /></View>}
    {sub !== "" && <Text style={muted}>{sub}</Text>}
  </View>;
}

export function QuotaList({ ui, entries, onRetry }: { ui: UI; entries: QEntry[]; onRetry: () => void }) {
  const c = ui.theme.colors;
  const [open, setOpen] = useState<Record<string, boolean>>({});
  const [all, setAll] = useState(false);
  const shown = all ? entries : entries.slice(0, 3);
  const windows = entries.reduce((n, e) => n + (e.members ? e.members.length : 1), 0);
  return <>
    <View style={{ backgroundColor: c.surface1, borderWidth: 1, borderColor: c.border, borderRadius: 14, paddingHorizontal: 14, paddingVertical: 4 }}>
      {shown.map((e, i) => {
        const key = `${e.row.pool}${e.row.account}${e.row.window}${i}`, last = i === shown.length - 1;
        if (!e.members || (e.accounts ?? 0) < 2) return <Row key={key} ui={ui} last={last}><QuotaLine ui={ui} r={e.row} onRetry={onRetry} /></Row>;
        const expanded = !!open[e.row.pool];
        return <Row key={key} ui={ui} last={last}>
          <Pressable accessibilityRole="button" accessibilityState={{ expanded }} accessibilityLabel={`${cap(e.row.pool)}, ${e.accounts} accounts`} onPress={() => setOpen({ ...open, [e.row.pool]: !expanded })} style={{ minHeight: 44 }}>
            <QuotaLine ui={ui} r={e.row} onRetry={onRetry} label={[e.row.window, e.row.account].join(" · ")} hint={`${e.accounts} accounts · best shown`} />
            <View style={{ position: "absolute", right: 0, bottom: 8 }}><Icon icon={ICON.chevron} size={16} color={RING} /></View>
          </Pressable>
          {expanded && <View style={{ paddingLeft: 12, borderLeftWidth: 2, borderLeftColor: c.border, marginBottom: 6 }}>
            {e.members.map((m, j) => <QuotaLine key={`${m.account}${m.window}${j}`} ui={ui} r={m} onRetry={onRetry} label={`${m.window} · ${m.account}`} />)}
          </View>}
        </Row>;
      })}
    </View>
    {entries.length > 3 && <Btn ui={ui} label={all ? "Show fewer" : `All ${windows} quota windows`} onPress={() => setAll(!all)} />}
  </>;
}
