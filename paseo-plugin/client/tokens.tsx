import type { RpcOutput } from "@getpaseo/plugin";
import { useState } from "react";
import { Pressable, Text, View } from "react-native";
import { tokensRpc } from "../shared/agentkit";
import type { TokenBucket } from "../shared/agentkit";
import { ago, TYPE } from "./status";
import { Banner, Card, Head, Row } from "./ui";
import type { UI } from "./ui";

type Period = "day" | "week" | "month";
const amount = (n: number) => n < 10000 ? Math.round(n).toLocaleString("en-US") : n < 1000000 ? `${(n / 1000).toFixed(1)}k` : n < 1000000000 ? `${(n / 1000000).toFixed(2)}M` : `${(n / 1000000000).toFixed(2)}B`;
const total = (v: { input: number; output: number }) => v.input + v.output;
const share = (n: number, d: number) => !d ? "0%" : n / d < 0.01 && n > 0 ? "<1%" : `${Math.round(100 * n / d)}%`;

export function TokensSection({ ui, data, loading, error, retry, repo, selectRepo, now }: { ui: UI; data?: RpcOutput<typeof tokensRpc>; loading: boolean; error: unknown; retry: () => void; repo: string | null; selectRepo: (name: string) => void; now: number }) {
  const [period, setPeriod] = useState<Period>("week"), [selected, setSelected] = useState<string | null>(null);
  const c = ui.theme.colors, muted = { fontSize: TYPE.xs, color: c.foregroundMuted };
  const rows = data?.series[period] ?? [];
  const index = Math.max(0, rows.findIndex(row => row.key === selected));
  const chosen = selected && rows.some(row => row.key === selected) ? index : rows.length - 1;
  const value = (b: TokenBucket) => repo ? b.projects.find(p => p.name === repo) ?? { input: 0, output: 0, cached: 0, requests: 0 } : b;
  const bucket = rows[chosen], current = bucket && value(bucket), previous = chosen > 0 ? value(rows[chosen - 1]) : null;
  const max = Math.max(1, ...rows.map(b => total(value(b))));
  const hasData = data && Object.values(data.series).some(series => series.some(b => b.projects.length));
  const projects = bucket?.projects ?? [], rest = projects.slice(5), sumRest = rest.reduce((n, p) => n + total(p), 0);
  return <View style={{ gap: 10 }}>
    <Head ui={ui} title="Tokens" right={data ? <Text style={muted}>{`updated ${ago(data.generated, now)} ago`}</Text> : undefined} />
    {!!error && <Banner ui={ui} text="Tokens could not be loaded." action="Retry" onAction={retry} />}
    {loading && <Card ui={ui}>{["45%", "80%", "65%"].map(w => <View key={w} style={{ width: w as `${number}%`, height: 12, borderRadius: 6, backgroundColor: c.surface2 }} />)}</Card>}
    {data && !hasData && <Text style={muted}>No usage recorded yet.</Text>}
    {data && hasData && bucket && current && <>
      <View style={{ flexDirection: "row", height: 44, borderRadius: 10, backgroundColor: c.surface1 }}>{(["day", "week", "month"] as Period[]).map(p => <Pressable key={p} accessibilityRole="button" accessibilityState={{ selected: p === period }} onPress={() => { setPeriod(p); setSelected(null); }} style={{ flex: 1, alignItems: "center", justifyContent: "center", borderRadius: 10, backgroundColor: p === period ? c.surface2 : c.surface1 }}><Text style={{ color: c.foreground, fontSize: TYPE.sm }}>{p[0].toUpperCase() + p.slice(1)}</Text></Pressable>)}</View>
      <Card ui={ui}>
        <Text style={muted}>{chosen === rows.length - 1 ? (period === "day" ? "Today" : `This ${period}`) : bucket.label}</Text>
        <Text style={{ fontSize: TYPE.xl, fontWeight: "700", color: c.foreground }}>{`${amount(total(current))} tokens`}</Text>
        <Text style={muted}>{`in ${amount(current.input)} · out ${amount(current.output)} · ${amount(current.requests)} req · ${share(current.cached, current.input)} cached`}</Text>
        {previous && <Text style={muted}>{`${period === "day" ? "yesterday" : `last ${period}`} ${amount(total(previous))}${total(previous) ? `  ${total(current) >= total(previous) ? "▲" : "▼"} ${Math.round(Math.abs(total(current) - total(previous)) / total(previous) * 100)}%` : ""}`}</Text>}
        <View style={{ height: 85, flexDirection: "row", alignItems: "flex-end", gap: 4 }}>{rows.map((b, i) => <Pressable key={b.key} accessibilityRole="button" accessibilityLabel={b.label} accessibilityState={{ selected: i === chosen }} onPress={() => setSelected(selected === b.key ? null : b.key)} style={{ flex: 1, height: 85, justifyContent: "flex-end" }}><View style={{ height: Math.max(2, 85 * total(value(b)) / max), backgroundColor: i === chosen ? c.accent : c.foregroundMuted, borderRadius: 3 }} /></Pressable>)}</View>
        <View style={{ flexDirection: "row", justifyContent: "space-between" }}>{[0, Math.floor((rows.length - 1) / 2), rows.length - 1].map(i => <Text key={i} style={muted}>{rows[i].label}</Text>)}</View>
      </Card>
      {!repo && <><Text style={{ fontSize: TYPE.sm, fontWeight: "600", color: c.foreground }}>By project</Text>{!projects.length ? <Text style={muted}>No worker runs in this period.</Text> : <View>{projects.slice(0, 5).map((p, i) => <Row key={p.name} ui={ui} last={i === projects.length - 1 && !rest.length}><Pressable accessibilityRole="button" onPress={() => selectRepo(p.name)} style={{ minHeight: 44, flexDirection: "row", alignItems: "center", gap: 8 }}><Text style={{ flex: 2, color: c.foreground, fontSize: TYPE.sm }} numberOfLines={1}>{p.name}</Text><Text style={{ color: c.foreground, fontSize: TYPE.sm }}>{amount(total(p))}</Text><View style={{ flex: 1, height: 6, borderRadius: 3, backgroundColor: c.surface1 }}><View style={{ width: `${total(bucket) ? Math.min(100, total(p) / total(bucket) * 100) : 0}%`, height: 6, borderRadius: 3, backgroundColor: c.accent }} /></View><Text style={muted}>{share(total(p), total(bucket))}</Text></Pressable></Row>)}{rest.length > 0 && <Text style={muted}>{`other (${rest.length})  ${amount(sumRest)}  ${share(sumRest, total(bucket))}`}</Text>}</View>}</>}
    </>}
    {!!data?.skipped && <Text style={muted}>{`${data.skipped} ${data.skipped === 1 ? "line" : "lines"} skipped`}</Text>}
  </View>;
}
