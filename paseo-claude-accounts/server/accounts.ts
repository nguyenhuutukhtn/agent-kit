import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import type { RpcInput } from "@getpaseo/plugin";
import type { PluginServerContext } from "@getpaseo/plugin/server";
import { NOTICE_KIND, NOTICE_VERSION, switchAccountRpc } from "../shared/accounts";

type PaseoApi = Parameters<Parameters<PluginServerContext["handle"]>[1]>[1]["paseo"];
type OpenRequest = { agentId: string; provider: string; env: Record<string, string> };

const CONFIG_DIRECTORY = process.env.CLAUDE_ACCOUNTS_DIR ?? join(homedir(), ".config", "claude-accounts");
const ACCOUNTS_PATH = join(CONFIG_DIRECTORY, "accounts.json");
const STATE_PATH = join(CONFIG_DIRECTORY, "state.json");
const DEFAULT_ACCOUNT = "a";
const NOTICE_ID = "claude-account";

// Account name → Claude config directory; null keeps Claude's default ~/.claude
type Accounts = Record<string, string | null>;
type State = { default: string; agents: Record<string, string> };

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);

function parseAccounts(value: unknown): Accounts | null {
  if (!isRecord(value)) return null;
  const valid = Object.values(value).every((directory) => directory === null || typeof directory === "string");
  return valid ? (value as Accounts) : null;
}

function parseState(value: unknown): State | null {
  if (!isRecord(value) || typeof value.default !== "string" || !isRecord(value.agents)) return null;
  return Object.values(value.agents).every((name) => typeof name === "string") ? (value as State) : null;
}

// A missing or broken file must never fail an agent open, so every read falls back to Claude's default login
async function readJson<T>(path: string, parse: (value: unknown) => T | null, fallback: T): Promise<T> {
  let text: string;
  try {
    text = await readFile(path, "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") console.error(`claude-accounts: cannot read ${path}:`, error);
    return fallback;
  }
  try {
    const parsed = parse(JSON.parse(text));
    if (parsed) return parsed;
    console.error(`claude-accounts: ${path} has the wrong shape; using defaults`);
  } catch (error) {
    console.error(`claude-accounts: ${path} is not valid JSON; using defaults:`, error);
  }
  return fallback;
}

const readAccounts = () => readJson(ACCOUNTS_PATH, parseAccounts, { [DEFAULT_ACCOUNT]: null } as Accounts);
const readState = () => readJson(STATE_PATH, parseState, { default: DEFAULT_ACCOUNT, agents: {} } as State);

async function writeState(state: State): Promise<void> {
  await mkdir(CONFIG_DIRECTORY, { recursive: true, mode: 0o700 });
  const temporary = `${STATE_PATH}.${process.pid}.tmp`;
  await writeFile(temporary, JSON.stringify(state, null, 2) + "\n", { mode: 0o600 });
  await rename(temporary, STATE_PATH);
}

function isClaude(provider: string): boolean {
  return provider === "claude" || provider.startsWith("claude/");
}

export async function injectConfigDirectory<R extends OpenRequest>(request: R): Promise<R | undefined> {
  if (!isClaude(request.provider)) return undefined;
  const [accounts, state] = await Promise.all([readAccounts(), readState()]);
  const account = state.agents[request.agentId] ?? state.default;
  const directory = accounts[account];
  if (!directory) return undefined;
  return { ...request, env: { ...request.env, CLAUDE_CONFIG_DIR: directory } };
}

async function notify(paseo: PaseoApi, agentId: string, text: string): Promise<void> {
  await paseo.agents.ref(agentId).timeline.append({
    type: "plugin", id: NOTICE_ID, kind: NOTICE_KIND, version: NOTICE_VERSION, data: { text },
  });
}

export async function switchAccount(
  { agentId, account }: RpcInput<typeof switchAccountRpc>,
  { paseo }: { paseo: PaseoApi },
): Promise<{ message: string }> {
  const [accounts, state] = await Promise.all([readAccounts(), readState()]);
  const current = state.agents[agentId] ?? state.default;
  const known = Object.keys(accounts).join(", ");
  const target = account.trim().toLowerCase();
  if (!target || !(target in accounts)) {
    const prefix = target ? `Unknown account "${target}". ` : "";
    const message = `${prefix}This agent uses Claude account ${current}; default ${state.default}; known: ${known}.`;
    await notify(paseo, agentId, message);
    return { message };
  }
  await writeState({ default: target, agents: { ...state.agents, [agentId]: target } });
  await paseo.agents.ref(agentId).reload();
  const message = `Switched to Claude account ${target} (was ${current}); new agents default to ${target}.`;
  await notify(paseo, agentId, message);
  return { message };
}
