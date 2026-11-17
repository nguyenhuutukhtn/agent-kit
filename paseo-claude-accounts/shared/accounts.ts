import { defineRpc } from "@getpaseo/plugin";
import { z } from "zod";

export const switchAccountRpc = defineRpc({
  name: "claude-accounts.switch",
  // An empty account only reports the current one without switching
  input: z.object({ agentId: z.string(), account: z.string() }),
  output: z.object({ message: z.string() }),
});

export const NOTICE_KIND = "claude-account-notice";
export const NOTICE_VERSION = 1;
export const noticeSchema = z.object({ text: z.string() });
