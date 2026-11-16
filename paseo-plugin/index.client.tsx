import type { PluginClientContext, PluginSidebarItemProps } from "@getpaseo/plugin/client";
import { SidebarRow } from "@getpaseo/plugin/client/ui";
import { Main, Detail } from "./client/agentkit";
function Item({ currentScreen, openScreen }: PluginSidebarItemProps) {
  return <SidebarRow icon="Activity" active={currentScreen?.screenId === "main"} onPress={() => openScreen({ screenId: "main" })} />;
}
export default function contribute(client: PluginClientContext) {
  client.addScreen({ id: "main", title: "agent-kit", Component: (props) => <Main {...props} openScreen={client.openScreen} /> });
  client.addScreen({ id: "detail", title: (params) => params.id || "agent-kit detail", Component: Detail });
  client.addSidebarHeaderItem({ id: "main", title: "agent-kit", Component: Item });
  return () => {};
}
