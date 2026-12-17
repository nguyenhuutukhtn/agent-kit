import { mkdir, readFile, readdir, rename, stat, writeFile } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import type { RpcInput } from "@getpaseo/plugin";
import type { PluginServerContext } from "@getpaseo/plugin/server";
import { NOTICE_KIND, NOTICE_VERSION, switchAccountRpc } from "../shared/accounts";

type PaseoApi = Parameters<Parameters<PluginServerContext["handle"]>[1]>[1]["paseo"];
type OpenRequest = { agentId: string; provider: string; reason: string; env: Record<string, string> };

const ACCOUNTS_DIR = process.env.AGENT_AGY_ACCOUNTS_DIR ?? join(homedir(), ".config", "agent-kit", "agy-accounts");
const STATE_PATH = process.env.PASEO_AGY_ACCOUNTS_STATE ?? join(homedir(), ".config", "agent-kit", "agy-accounts-paseo.json");
const DEFAULT_ACCOUNT = "default";
const ACCOUNT_NAME = /^[a-z0-9][a-z0-9-]{0,31}$/;
const TOKEN_FILES = ["antigravity-oauth-token", "antigravity-oauth-token-unified"];
const LOOPBACK_SSH = "127.0.0.1 0 127.0.0.1 22";

type State = { default: string; agents: Record<string, string> };

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);

function parseState(value: unknown): State | null {
  if (!isRecord(value) || typeof value.default !== "string" || !isRecord(value.agents)) return null;
  return Object.values(value.agents).every((name) => typeof name === "string") ? (value as State) : null;
}

async function readJson<T>(path: string, parse: (value: unknown) => T | null, fallback: T): Promise<T> {
  let text: string;
  try {
    text = await readFile(path, "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") console.error(`agy-accounts: cannot read ${path}:`, error);
    return fallback;
  }
  try {
    const parsed = parse(JSON.parse(text));
    if (parsed) return parsed;
    console.error(`agy-accounts: ${path} has the wrong shape; using defaults`);
  } catch (error) {
    console.error(`agy-accounts: ${path} is not valid JSON; using defaults:`, error);
  }
  return fallback;
}

const readState = () =>
  readJson(STATE_PATH, parseState, { default: DEFAULT_ACCOUNT, agents: {} } as State);

async function writeState(state: State): Promise<void> {
  const directory = dirname(STATE_PATH);
  await mkdir(directory, { recursive: true, mode: 0o700 });
  const temporary = `${STATE_PATH}.${process.pid}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(state, null, 2) + "\n", { mode: 0o600 });
  await rename(temporary, STATE_PATH);
}

const lookup = (record: Record<string, string>, key: string): string | undefined =>
  Object.hasOwn(record, key) ? record[key] : undefined;

let stateQueue: Promise<unknown> = Promise.resolve();

function serialize<T>(task: () => Promise<T>): Promise<T> {
  const result = stateQueue.then(task);
  stateQueue = result.catch(() => undefined);
  return result;
}

function isAntigravity(provider: string): boolean {
  return provider === "antigravity" || provider.startsWith("antigravity/");
}

function isTokenFile(path: string): Promise<boolean> {
  return stat(path).then((info) => info.isFile() && info.size > 0, () => false);
}

async function accountReady(name: string): Promise<boolean> {
  if (name === DEFAULT_ACCOUNT) return true;
  if (!ACCOUNT_NAME.test(name)) return false;
  try {
    const directory = await stat(join(ACCOUNTS_DIR, name));
    if (!directory.isDirectory()) return false;
  } catch {
    return false;
  }
  for (const file of TOKEN_FILES) {
    if (await isTokenFile(join(ACCOUNTS_DIR, name, ".gemini", "antigravity-cli", file))) return true;
  }
  return false;
}

async function listAccounts(): Promise<string[]> {
  let entries;
  try {
    entries = await readdir(ACCOUNTS_DIR, { withFileTypes: true });
  } catch {
    return [DEFAULT_ACCOUNT];
  }
  const names: string[] = [];
  for (const entry of entries) {
    if (!entry.isDirectory() || entry.name === DEFAULT_ACCOUNT || !ACCOUNT_NAME.test(entry.name)) continue;
    if (await accountReady(entry.name)) names.push(entry.name);
  }
  names.sort();
  return [DEFAULT_ACCOUNT, ...names];
}

function expandPath(value: string, home: string): string {
  return value
    .split(delimiter)
    .map((item) => {
      if (item === "~") return home;
      if (item.startsWith("~/")) return home + item.slice(1);
      return item.replaceAll("${HOME}", home).replaceAll("$HOME", home);
    })
    .join(delimiter);
}

function applyAccount<R extends OpenRequest>(request: R, account: string): R | undefined {
  if (account === DEFAULT_ACCOUNT) return undefined;
  const realHome = homedir();
  const daemonPath = process.env.PATH ?? "";
  const env: Record<string, string> = {
    ...request.env,
    HOME: join(ACCOUNTS_DIR, account),
    SSH_CONNECTION: process.env.SSH_CONNECTION || LOOPBACK_SSH,
    AGENT_REAL_HOME: realHome,
    GIT_CONFIG_GLOBAL: join(realHome, ".gitconfig"),
  };
  if (daemonPath) env.PATH = expandPath(daemonPath, realHome);
  return { ...request, env };
}

export async function injectAccountEnv<R extends OpenRequest>(request: R): Promise<R | undefined> {
  try {
    if (!isAntigravity(request.provider)) return undefined;
    const accounts = await listAccounts();
    if (request.reason === "create") {
      return await serialize(async () => {
        const state = await readState();
        const account = accounts.includes(state.default) ? state.default : DEFAULT_ACCOUNT;
        if (lookup(state.agents, request.agentId) !== account) {
          try {
            await writeState({ ...state, agents: { ...state.agents, [request.agentId]: account } });
          } catch (error) {
            console.error("agy-accounts: cannot record the agent account:", error);
          }
        }
        return applyAccount(request, account);
      });
    }
    const state = await readState();
    const mapped = lookup(state.agents, request.agentId);
    const account = mapped !== undefined && accounts.includes(mapped) ? mapped : DEFAULT_ACCOUNT;
    return applyAccount(request, account);
  } catch (error) {
    console.error("agy-accounts: open hook failed; using the default login:", error);
    return undefined;
  }
}

async function notify(paseo: PaseoApi, agentId: string, text: string): Promise<void> {
  try {
    await paseo.agents.ref(agentId).timeline.append({
      type: "plugin", id: `agy-account-${randomUUID()}`, kind: NOTICE_KIND, version: NOTICE_VERSION, data: { text },
    });
  } catch (error) {
    console.error("agy-accounts: cannot append the timeline notice:", error);
  }
}

export function switchAccount(
  input: RpcInput<typeof switchAccountRpc>,
  context: { paseo: PaseoApi },
): Promise<{ message: string }> {
  return serialize(() => switchAccountNow(input, context));
}

async function switchAccountNow(
  { agentId, account, provider }: RpcInput<typeof switchAccountRpc>,
  { paseo }: { paseo: PaseoApi },
): Promise<{ message: string }> {
  if (!isAntigravity(provider)) {
    const message = "Only Antigravity agents use agy accounts.";
    await notify(paseo, agentId, message);
    return { message };
  }
  const accounts = await listAccounts();
  const state = await readState();
  const mapped = lookup(state.agents, agentId);
  const current = mapped !== undefined && accounts.includes(mapped) ? mapped : DEFAULT_ACCOUNT;
  const known = accounts.join(", ");
  const target = account.trim().toLowerCase();
  if (!target || !accounts.includes(target)) {
    const prefix = target ? `Unknown account "${target}". ` : "";
    const message = `${prefix}This agent uses Antigravity account ${current}; new agents default to ${state.default}; known: ${known}.`;
    await notify(paseo, agentId, message);
    return { message };
  }
  await writeState({ ...state, default: target });
  const message = target === current
    ? `Antigravity account ${target} is the default for new agents; this agent already uses it.`
    : `Antigravity account ${target} is now the default for new agents. This agent stays on ${current}: Antigravity stores each account's conversations separately, so start a new agent for ${target}.`;
  await notify(paseo, agentId, message);
  return { message };
}
