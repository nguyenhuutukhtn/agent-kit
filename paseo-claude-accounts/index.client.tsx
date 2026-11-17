import type { PluginClientContext } from "@getpaseo/plugin/client";
import { AccountNotice } from "./client/notice";
import { NOTICE_KIND, NOTICE_VERSION, noticeSchema, switchAccountRpc } from "./shared/accounts";

export default function contribute(client: PluginClientContext) {
  const removeRenderer = client.addTimelineRenderer({
    kind: NOTICE_KIND, version: NOTICE_VERSION, schema: noticeSchema, Component: AccountNotice,
  });
  const removeCommand = client.addSlashCommand({
    name: "account",
    description: "Switch the Claude login this agent runs on (reloads it)",
    argumentHint: "[a|b]",
    context: "agent",
    async onSubmit({ args, agent, rpc }) {
      await rpc(switchAccountRpc, { agentId: agent.id, account: args });
    },
  });
  return () => {
    removeCommand();
    removeRenderer();
  };
}
