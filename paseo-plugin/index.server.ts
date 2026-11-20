import type { PluginServerContext } from "@getpaseo/plugin/server";
import { snapshot, detail, quota, answer } from "./server/agentkit";
import { snapshotRpc, detailRpc, quotaRpc, answerRpc } from "./shared/agentkit";
export default function contribute(server: PluginServerContext) {
  quota().catch(() => {});
  server.handle(snapshotRpc, snapshot);
  server.handle(detailRpc, detail);
  server.handle(quotaRpc, quota);
  server.handle(answerRpc, answer);
  return () => {};
}
