import type { RpcOutput } from "@getpaseo/plugin";
import { snapshotRpc, detailRpc, quotaRpc, answerRpc } from "../shared/agentkit";
import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";

function invoke<T>(args: string[], input?: string, timeout = 20000): Promise<T> {
  const binary = join(process.env.AGENT_KIT_BIN_DIR || join(homedir(), ".local", "bin"), "agent-kit");
  return new Promise((resolve, reject) => {
    const child = execFile(binary, ["snapshot", ...args], { timeout }, (error, stdout, stderr) => {
      if (error) { reject(new Error(stderr.trim().split(/\r?\n/)[0] || error.message)); return; }
      try { resolve(JSON.parse(stdout)); } catch (err) { reject(err); }
    });
    child.stdin?.on("error", () => {});
    child.stdin?.end(input);
  });
}
export const snapshot = () => invoke<RpcOutput<typeof snapshotRpc>>([]);
export const detail = ({ id }: { id: string }) => invoke<RpcOutput<typeof detailRpc>>(["--detail", id]);
export const quota = () => invoke<RpcOutput<typeof quotaRpc>>(["--quota"], undefined, 50000);
export const answer = ({ id, text }: { id: string; text: string }) => invoke<RpcOutput<typeof answerRpc>>(["--answer", id], text);
