import type { PluginServerContext } from "@getpaseo/plugin/server";
import { injectConfigDirectory, switchAccount } from "./server/accounts";
import { switchAccountRpc } from "./shared/accounts";

export default function contribute(server: PluginServerContext) {
  server.handle(switchAccountRpc, switchAccount);
  const removeHook = server.addHook("agent.open.before", async ({ request }) => injectConfigDirectory(request));
  return () => removeHook();
}
