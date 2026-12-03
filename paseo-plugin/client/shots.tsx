import { useRpc } from "@getpaseo/plugin/client";
import { Modal } from "@getpaseo/plugin/client/ui";
import { useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { ActivityIndicator, Image, Pressable, Text, View } from "react-native";
import { imageRpc } from "../shared/agentkit";
import { TYPE } from "./status";
import type { UI } from "./ui";

function useShot(id: string, name: string) {
  const image = useRpc(imageRpc);
  return useQuery({ queryKey: ["agentkit", "image", id, name], queryFn: () => image({ id, name }), staleTime: Infinity, refetchInterval: false, retry: 1 });
}

function Thumb({ ui, id, name, width, onOpen }: { ui: UI; id: string; name: string; width: number; onOpen: () => void }) {
  const q = useShot(id, name), c = ui.theme.colors;
  return <Pressable accessibilityRole="button" accessibilityLabel={`Open screenshot ${name}`} onPress={onOpen} style={{ width, gap: 4 }}>
    <View style={{ width, height: Math.round(width * 0.65), borderRadius: 10, overflow: "hidden", backgroundColor: c.surface2, borderWidth: 1, borderColor: c.border, alignItems: "center", justifyContent: "center" }}>
      {q.data ? <Image source={{ uri: q.data.data }} style={{ width: "100%", height: "100%" }} resizeMode="cover" /> : q.isError ? <Text style={{ fontSize: 11, color: c.foregroundMuted }}>can't load</Text> : <ActivityIndicator />}
    </View>
    <Text numberOfLines={1} style={{ fontSize: 11, color: c.foregroundMuted }}>{name}</Text>
  </Pressable>;
}

function Big({ ui, id, name }: { ui: UI; id: string; name: string }) {
  const q = useShot(id, name);
  return q.data ? <Image source={{ uri: q.data.data }} style={{ width: "100%", height: ui.compact ? 520 : 680 }} resizeMode="contain" /> : <ActivityIndicator />;
}

export function Shots({ ui, id, shots }: { ui: UI; id: string; shots: string[] }) {
  const [show, setShow] = useState(false), [open, setOpen] = useState<string | null>(null);
  const c = ui.theme.colors, width = ui.compact ? 150 : 200, pairW = ui.compact ? 150 : 300;
  const pairs: [string, string][] = shots.filter(n => /(^|\/)before[-_/]/i.test(n)).map(b => [b, b.replace(/(^|\/)before([-_/])/i, "$1after$2")] as [string, string]).filter(([, a]) => shots.includes(a)).slice(0, 6);
  return <View style={{ gap: 10 }}>
    <Pressable accessibilityRole="button" onPress={() => setShow(!show)} style={{ minHeight: 48, borderRadius: 14, paddingHorizontal: 14, flexDirection: "row", alignItems: "center", gap: 8, backgroundColor: "#ECFEFF", borderWidth: 1, borderColor: "#67E8F9" }}>
      <Text style={{ fontSize: 18 }}>📸</Text>
      <Text style={{ flex: 1, fontSize: TYPE.md, fontWeight: "700", color: "#155E75" }}>{`Screenshots / evidence (${shots.length})`}</Text>
      <Text style={{ fontSize: TYPE.sm, fontWeight: "700", color: "#155E75" }}>{show ? "Hide" : "Show"}</Text>
    </Pressable>
    {show && pairs.length > 0 && <View style={{ gap: 10 }}>
      <Text style={{ fontSize: TYPE.sm, fontWeight: "700", color: c.foreground }}>Before → After</Text>
      {pairs.map(([b, a]) => <View key={b} style={{ flexDirection: "row", gap: 10, alignItems: "flex-start" }}>
        <View style={{ flex: 1, gap: 4 }}><Text style={{ fontSize: 12, fontWeight: "700", color: "#991B1B" }}>BEFORE</Text><Thumb ui={ui} id={id} name={b} width={pairW} onOpen={() => setOpen(b)} /></View>
        <View style={{ flex: 1, gap: 4 }}><Text style={{ fontSize: 12, fontWeight: "700", color: "#166534" }}>AFTER</Text><Thumb ui={ui} id={id} name={a} width={pairW} onOpen={() => setOpen(a)} /></View>
      </View>)}
    </View>}
    {show && <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 10 }}>
      {shots.map(name => <Thumb key={name} ui={ui} id={id} name={name} width={width} onOpen={() => setOpen(name)} />)}
    </View>}
    {open && <Modal title={open} open onOpenChange={o => !o && setOpen(null)}>
      <Modal.Content contentContainerStyle={{ padding: 12, gap: 12, backgroundColor: c.surface0 }}><Big ui={ui} id={id} name={open} /></Modal.Content>
    </Modal>}
  </View>;
}
