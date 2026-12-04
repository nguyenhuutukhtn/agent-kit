import type { RpcOutput } from "@getpaseo/plugin";
import { snapshotRpc, detailRpc, quotaRpc, tokensRpc, answerRpc, imageRpc, linksRpc } from "../shared/agentkit";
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

type QuotaResult = RpcOutput<typeof quotaRpc>;

let lastGoodValue: QuotaResult | null = null;
let lastResult: QuotaResult | null = null;
let lastTime = 0;
let inFlight: Promise<QuotaResult> | null = null;

const TTL_MS = 120000;

function handleFailure(errOrMessage: unknown): QuotaResult {
  const line = errOrMessage instanceof Error ? errOrMessage.message : String(errOrMessage || "Quota check failed");
  if (lastGoodValue) {
    const fallback: QuotaResult = { ...lastGoodValue, error: line };
    lastResult = fallback;
    lastTime = Date.now();
    return fallback;
  }
  throw errOrMessage instanceof Error ? errOrMessage : new Error(line);
}

function startRefresh(): Promise<QuotaResult> {
  if (inFlight) return inFlight;
  const promise = invoke<QuotaResult>(["--quota"], undefined, 50000)
    .then((data) => {
      if (data.error) {
        return handleFailure(data.error);
      }
      lastGoodValue = data;
      lastResult = data;
      lastTime = Date.now();
      return data;
    })
    .catch((err) => {
      return handleFailure(err);
    })
    .finally(() => {
      inFlight = null;
    });

  inFlight = promise;
  return promise;
}

export const snapshot = () => invoke<RpcOutput<typeof snapshotRpc>>([]);
export const detail = ({ id }: { id: string }) => invoke<RpcOutput<typeof detailRpc>>(["--detail", id]);
export const quota = async ({ force }: { force?: boolean } = {}): Promise<QuotaResult> => {
  if (force) {
    return inFlight || startRefresh();
  }
  if (lastResult !== null) {
    const stale = Date.now() - lastTime >= TTL_MS;
    if (stale && !inFlight) {
      startRefresh().catch(() => {});
    }
    return lastResult;
  }
  return inFlight || startRefresh();
};
type TokensResult = RpcOutput<typeof tokensRpc>;
let tokenCache: TokensResult | null = null;
let tokenTime = 0;
let tokenFlight: Promise<TokensResult> | null = null;
export const tokens = async ({ force }: { force?: boolean } = {}): Promise<TokensResult> => {
  if (!force && tokenCache && Date.now() - tokenTime < 60000) return tokenCache;
  if (!tokenFlight) tokenFlight = invoke<TokensResult>(["--tokens"], undefined, 60000).then(value => {
    tokenCache = value; tokenTime = Date.now(); return value;
  }).finally(() => { tokenFlight = null; });
  return tokenFlight;
};
export const image = ({ id, name }: { id: string; name: string }) => invoke<RpcOutput<typeof imageRpc>>(["--image", id, name], undefined, 20000);
export const links = ({ id }: { id: string }) => invoke<RpcOutput<typeof linksRpc>>(["--links", id], undefined, 60000);
export const answer = ({ id, text }: { id: string; text: string }) => invoke<RpcOutput<typeof answerRpc>>(["--answer", id], text);

export const _test = {
  getCache: () => ({ lastGoodValue, lastResult, lastTime, inFlight }),
  setLastTime: (t: number) => { lastTime = t; },
  reset: () => {
    lastGoodValue = null;
    lastResult = null;
    lastTime = 0;
    inFlight = null;
  },
};
