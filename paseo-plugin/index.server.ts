import type { PluginServerContext } from "@getpaseo/plugin/server";
import { snapshot, detail, quota, answer, image, links } from "./server/agentkit";
import { snapshotRpc, detailRpc, quotaRpc, answerRpc, imageRpc, linksRpc } from "./shared/agentkit";
export default function contribute(server: PluginServerContext) {
  quota().catch(() => {});
  server.handle(snapshotRpc, snapshot);
  server.handle(imageRpc, image);
  server.handle(linksRpc, links);
  server.handle(detailRpc, detail);
  server.handle(quotaRpc, quota);
  server.handle(answerRpc, answer);
  return () => {};
}
