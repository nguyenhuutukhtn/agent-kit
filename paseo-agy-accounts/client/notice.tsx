import type { PluginTimelineItemProps } from "@getpaseo/plugin/client";
import { Text, View } from "react-native";

export function AccountNotice({ item, theme }: PluginTimelineItemProps<{ text: string }>) {
  return (
    <View style={{ paddingVertical: 6 }}>
      <Text style={{ color: theme.colors.foregroundMuted, fontSize: 13 }}>{item.data.text}</Text>
    </View>
  );
}
