import type { PluginScreenProps, PluginOpenScreenInput } from "@getpaseo/plugin/client";
import { useRpc } from "@getpaseo/plugin/client";
import { Markdown, ScrollView, TextInput, useToast } from "@getpaseo/plugin/client/ui";
import { useMutation, useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { Pressable, Text, View } from "react-native";
import { snapshotRpc, detailRpc, quotaRpc, answerRpc } from "../shared/agentkit";

function age(date: string | null) { if (!date) return ""; const n = Math.max(0, Math.floor((Date.now() - Date.parse(date)) / 60000)); return Number.isFinite(n) ? (n < 60 ? `${n}m ago` : `${Math.floor(n / 60)}h ago`) : date; }
export function Main({ theme, layout, openScreen }: PluginScreenProps & { openScreen: (input: PluginOpenScreenInput) => void }) {
  const snapshot = useRpc(snapshotRpc), quota = useRpc(quotaRpc), answer = useRpc(answerRpc);
  const data = useQuery({ queryKey: ["agentkit", "snapshot"], queryFn: () => snapshot({}), refetchInterval: 5000, refetchIntervalInBackground: false, retry: 1 });
  const q = useQuery({ queryKey: ["agentkit", "quota"], queryFn: () => quota({}), refetchInterval: 300000, refetchIntervalInBackground: false, retry: 1 });
  const toast = useToast();
  const [texts, setTexts] = useState<Record<string, string>>({});
  const send = useMutation({ mutationFn: answer, onSuccess: () => { toast.show("Answer sent", { variant: "success" }); void data.refetch(); }, onError: (error) => toast.error(error.message) });
  const text = { color: theme.colors.foreground }, muted = { color: theme.colors.foregroundMuted };
  const pad = layout.compact ? 12 : 20;
  const row = { paddingVertical: layout.compact ? 8 : 12 };
  const button = { padding: layout.compact ? 8 : 12, backgroundColor: theme.colors.accent };
  const open = (id: string) => openScreen({ screenId: "detail", params: { id } });
  return <ScrollView style={{ flex: 1, backgroundColor: theme.colors.surface0 }} contentContainerStyle={{ padding: pad, gap: pad }}>
    <Text style={text}>Waiting for you</Text>
    {data.data?.runs.filter(r => r.waiting).map(r => <View key={r.id} style={row}>
      <Text style={text}>{r.id} · {r.agent} / {r.model}</Text><Text style={text}>{r.question}</Text>
      <TextInput accessibilityLabel={`Answer ${r.id}`} value={texts[r.id] || ""} onChangeText={value => setTexts({ ...texts, [r.id]: value })} style={{ ...text, backgroundColor: theme.colors.surface1, padding: pad }} />
      <Pressable style={button} onPress={() => send.mutate({ id: r.id, text: texts[r.id] || "" })}><Text style={{ color: theme.colors.accentForeground }}>Send</Text></Pressable>
    </View>)}
    <Text style={text}>Chains</Text>
    {data.data?.chains.map(c => <Pressable key={c.id} style={row} onPress={() => open(c.id)}><Text style={text}>{c.id} · {c.state}</Text><Text style={muted}>{c.phase} {c.phase_detail} · {age(c.started)}</Text></Pressable>)}
    <Text style={text}>Runs</Text>
    {data.data?.runs.length === 0 && <Text style={muted}>No live or recent runs</Text>}
    {data.data?.runs.map(r => <Pressable key={r.id} style={row} onPress={() => open(r.id)}><Text style={text}>{r.id} · {r.agent} / {r.model} / {r.account}</Text><Text style={muted}>{r.status} · {age(r.started)}</Text></Pressable>)}
    {data.error && <Text style={text}>{data.error.message}</Text>}
    <Text style={text}>Quota</Text>
    <Pressable style={button} onPress={() => void q.refetch()}><Text style={{ color: theme.colors.accentForeground }}>Refresh</Text></Pressable>
    {q.data?.quota.map((r, i) => <Text key={i} style={text}>{r.pool} / {r.account} / {r.window}: {typeof r.remaining === "number" ? `${r.remaining}%` : r.remaining}{r.balance_usd !== undefined ? ` $${r.balance_usd.toFixed(2)}` : ""} · {r.reset}</Text>)}
    {(q.error || q.data?.error) && <Text style={text}>{q.error?.message || q.data?.error}</Text>}
  </ScrollView>;
}
export function Detail({ theme, layout, params }: PluginScreenProps) {
  const detail = useRpc(detailRpc);
  const id = typeof params.id === "string" ? params.id : "";
  const data = useQuery({ queryKey: ["agentkit", "detail", id], queryFn: () => detail({ id }), enabled: !!id });
  return <ScrollView style={{ flex: 1, backgroundColor: theme.colors.surface0 }} contentContainerStyle={{ padding: layout.compact ? 12 : 20, gap: layout.compact ? 12 : 20 }}>
    <Text style={{ color: theme.colors.foreground }}>{id}</Text>
    {data.data?.summary && <Markdown>{data.data.summary}</Markdown>}
    {data.data?.log_note && <Text style={{ color: theme.colors.foreground }}>{data.data.log_note}</Text>}
    {data.data?.log_tail && <ScrollView horizontal><Text selectable style={{ color: theme.colors.foreground, fontFamily: "monospace" }}>{data.data.log_tail}</Text></ScrollView>}
    {data.error && <Text style={{ color: theme.colors.foreground }}>{data.error.message}</Text>}
  </ScrollView>;
}
