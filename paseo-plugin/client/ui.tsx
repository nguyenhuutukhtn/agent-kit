import type { PluginScreenProps } from "@getpaseo/plugin/client";
import { Icon } from "@getpaseo/plugin/client/ui";
import type { ReactNode } from "react";
import { Platform, Pressable, Text, View } from "react-native";
import type { Kind } from "../shared/agentkit";
import { KIND_ICON } from "./icons";
import { DANGER_TEXT, ON_STATUS, STATUS, TYPE } from "./status";

export type UI = { theme: PluginScreenProps["theme"]; compact: boolean };
export const MONO = Platform.select({ ios: "Menlo", default: "monospace" });

export function Btn({ ui, label, onPress, variant = "secondary", disabled, grow, tone }: { ui: UI; label: string; onPress: () => void; variant?: "primary" | "secondary" | "ghost" | "soft"; disabled?: boolean; grow?: boolean; tone?: string }) {
  const c = ui.theme.colors;
  const fill = variant === "primary" ? c.accent : variant === "soft" ? c.surface1 : "transparent";
  const color = disabled ? c.foregroundMuted : variant === "primary" ? c.accentForeground : tone || c.foreground;
  return <Pressable accessibilityRole="button" accessibilityLabel={label} accessibilityState={{ disabled: !!disabled }} disabled={disabled} onPress={onPress}
    style={{ minHeight: 44, paddingHorizontal: 16, borderRadius: 10, alignItems: "center", justifyContent: "center", flexGrow: grow ? 1 : 0, backgroundColor: disabled ? c.surface2 : fill, borderWidth: variant === "secondary" ? 1 : 0, borderColor: c.border }}>
    <Text style={{ color, fontSize: variant === "primary" ? TYPE.md : TYPE.sm, fontWeight: variant === "primary" ? "600" : "500" }}>{label}</Text>
  </Pressable>;
}
export function Card({ ui, children, border, onPress, gap = 10, label }: { ui: UI; children: ReactNode; border?: string; onPress?: () => void; gap?: number; label?: string }) {
  const style = { backgroundColor: ui.theme.colors.surface1, borderWidth: 1, borderColor: border || ui.theme.colors.border, borderRadius: 14, padding: 14, gap };
  return onPress ? <Pressable accessibilityRole="button" accessibilityLabel={label} onPress={onPress} style={style}>{children}</Pressable> : <View style={style}>{children}</View>;
}
const TAG_COLORS = [["#DBEAFE", "#1E40AF"], ["#FCE7F3", "#9D174D"], ["#DCFCE7", "#166534"], ["#FEF3C7", "#92400E"], ["#EDE9FE", "#5B21B6"], ["#CFFAFE", "#155E75"]];
export function Tag({ ui, text }: { ui: UI; text: string }) {
  let h = 0; for (const ch of text) h = (h * 31 + ch.charCodeAt(0)) >>> 0;
  const [bg, fg] = TAG_COLORS[h % TAG_COLORS.length];
  return <View style={{ height: 22, paddingHorizontal: 8, borderRadius: 6, backgroundColor: bg, justifyContent: "center" }}><Text style={{ fontSize: TYPE.xs, fontWeight: "600", color: fg }}>{text}</Text></View>;
}
export function KindIcon({ kind, size = 28 }: { kind: Kind; size?: number }) {
  const s = STATUS[kind];
  return <View style={{ width: size, height: size, borderRadius: size / 2, backgroundColor: s.bg, alignItems: "center", justifyContent: "center" }}><Icon icon={KIND_ICON[kind]} size={Math.round(size * 0.57)} color={s.fg} /></View>;
}
export function Chip({ ui, kind, text }: { ui: UI; kind: Kind; text: string }) {
  const s = STATUS[kind];
  return <View style={{ height: 28, paddingHorizontal: 10, borderRadius: 14, backgroundColor: s.bg, flexDirection: "row", alignItems: "center", gap: 6 }}><Icon icon={KIND_ICON[kind]} size={14} color={s.fg} /><Text style={{ fontSize: TYPE.sm, fontWeight: "600", color: s.fg }}>{text}</Text></View>;
}
export function Head({ ui, title, count, kind, right }: { ui: UI; title: string; count?: number; kind?: Kind; right?: ReactNode }) {
  return <View style={{ flexDirection: "row", alignItems: "center", gap: 8 }} accessibilityRole="header">
    <Text style={{ fontSize: TYPE.sm, fontWeight: "600", letterSpacing: 0.6, color: ui.theme.colors.foreground }}>{title.toUpperCase()}</Text>
    {count !== undefined && kind && <View style={{ minWidth: 20, height: 20, paddingHorizontal: 6, borderRadius: 10, backgroundColor: STATUS[kind].fg, alignItems: "center", justifyContent: "center" }}><Text style={{ fontSize: TYPE.xs, fontWeight: "600", color: ON_STATUS }}>{count}</Text></View>}
    <View style={{ flexGrow: 1 }} />{right}
  </View>;
}
export function Banner({ ui, text, kind, action, onAction, icon }: { ui: UI; text: string; kind?: "danger" | "plain"; action?: string; onAction?: () => void; icon?: ReactNode }) {
  const danger = kind === "danger";
  const fg = danger ? DANGER_TEXT : ui.theme.colors.foreground;
  return <View accessibilityRole={danger ? "alert" : undefined} style={{ flexDirection: "row", alignItems: "center", gap: 10, paddingVertical: 12, paddingLeft: 14, paddingRight: action ? 8 : 14, borderRadius: 12, backgroundColor: danger ? STATUS.failed.bg : ui.theme.colors.surface1, borderWidth: danger ? 0 : 1, borderColor: ui.theme.colors.border }}>
    {icon}<Text style={{ flex: 1, fontSize: TYPE.sm, lineHeight: 20, color: fg }}>{text}</Text>
    {action && onAction && <Btn ui={ui} label={action} onPress={onAction} variant={danger ? "soft" : "secondary"} tone={fg} />}
  </View>;
}
export function Row({ ui, children, last }: { ui: UI; children: ReactNode; last?: boolean }) {
  return <View style={{ borderBottomWidth: last ? 0 : 1, borderBottomColor: ui.theme.colors.border }}>{children}</View>;
}
export function More({ ui, label, onPress }: { ui: UI; label: string; onPress: () => void }) {
  return <Pressable accessibilityRole="button" onPress={onPress} style={{ minHeight: 48, alignItems: "center", justifyContent: "center", backgroundColor: ui.theme.colors.surface2 }}><Text style={{ fontSize: TYPE.sm, fontWeight: "500", color: ui.theme.colors.foreground }}>{label}</Text></Pressable>;
}
