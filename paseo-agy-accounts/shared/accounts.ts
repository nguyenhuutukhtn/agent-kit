import { defineRpc } from "@getpaseo/plugin";
import { z } from "zod";

export const switchAccountRpc = defineRpc({
  name: "agy-accounts.switch",
  input: z.object({ agentId: z.string(), account: z.string(), provider: z.string() }),
  output: z.object({ message: z.string() }),
});

export const NOTICE_KIND = "agy-account-notice";
export const NOTICE_VERSION = 1;
export const noticeSchema = z.object({ text: z.string() });
