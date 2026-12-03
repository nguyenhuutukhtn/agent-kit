import { openExternalUrl, useRpc } from "@getpaseo/plugin/client";
import { useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { ActivityIndicator, Pressable, Text, View } from "react-native";
import { linksRpc } from "../shared/agentkit";
import { TYPE } from "./status";
import type { UI } from "./ui";

const STATE: Record<string, [string, string]> = { merged: ["#EDE9FE", "#5B21B6"], opened: ["#DCFCE7", "#166534"], open: ["#DCFCE7", "#166534"], closed: ["#FEE2E2", "#991B1B"] };

export function Links({ ui, id }: { ui: UI; id: string }) {
  const [show, setShow] = useState(false), c = ui.theme.colors;
  const rpc = useRpc(linksRpc);
  const q = useQuery({ queryKey: ["agentkit", "links", id], queryFn: () => rpc({ id }), enabled: show, staleTime: 300000, refetchInterval: false, retry: 1 });
  const links = q.data?.links ?? [];
  return <View style={{ gap: 10 }}>
    <Pressable accessibilityRole="button" onPress={() => setShow(!show)} style={{ minHeight: 48, borderRadius: 14, paddingHorizontal: 14, flexDirection: "row", alignItems: "center", gap: 8, backgroundColor: "#F5F3FF", borderWidth: 1, borderColor: "#C4B5FD" }}>
      <Text style={{ fontSize: 18 }}>🔗</Text>
      <Text style={{ flex: 1, fontSize: TYPE.md, fontWeight: "700", color: "#5B21B6" }}>Pull / merge requests</Text>
      <Text style={{ fontSize: TYPE.sm, fontWeight: "700", color: "#5B21B6" }}>{show ? "Hide" : "Show"}</Text>
    </Pressable>
    {show && (q.isLoading ? <ActivityIndicator /> : q.isError ? <Text style={{ fontSize: TYPE.sm, color: c.foregroundMuted }}>Could not reach GitHub/GitLab.</Text>
      : links.length === 0 ? <Text style={{ fontSize: TYPE.sm, color: c.foregroundMuted }}>{`No PR/MR found for branch task/${id}.`}</Text>
      : links.map(l => {
        const [bg, fg] = STATE[l.state] || ["#F3F4F6", "#374151"];
        const num = l.url.match(/(?:pull|merge_requests)\/(\d+)/)?.[1];
        return <Pressable key={l.url} accessibilityRole="link" accessibilityLabel={`Open ${l.url}`} onPress={() => l.url.startsWith("https://") && void openExternalUrl(l.url)}
          style={{ backgroundColor: c.surface1, borderWidth: 1, borderColor: c.border, borderRadius: 14, padding: 14, gap: 6 }}>
          <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }}>
            <Text style={{ fontSize: TYPE.md, fontWeight: "700", color: c.foreground }}>{`${l.url.includes("/pull/") ? "PR #" : "MR !"}${num ?? ""}`}</Text>
            <Text style={{ fontSize: TYPE.xs, color: c.foregroundMuted }}>{l.repo}</Text>
            <View style={{ flexGrow: 1 }} />
            <View style={{ height: 22, paddingHorizontal: 8, borderRadius: 11, backgroundColor: bg, justifyContent: "center" }}><Text style={{ fontSize: TYPE.xs, fontWeight: "700", color: fg }}>{l.state || "unknown"}</Text></View>
          </View>
          {!!l.title && <Text numberOfLines={2} style={{ fontSize: TYPE.sm, color: c.foreground }}>{l.title}</Text>}
          <Text numberOfLines={1} style={{ fontSize: 12, fontWeight: "600", color: "#5B21B6" }}>{"Open in browser ›"}</Text>
        </Pressable>;
      }))}
  </View>;
}
