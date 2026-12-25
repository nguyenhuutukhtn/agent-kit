#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEPS="$ROOT/paseo-agy-accounts/node_modules"
if [ ! -d "$DEPS" ]; then
  DEPS="$ROOT/paseo-plugin/node_modules"
fi
if [ ! -d "$DEPS" ]; then
  echo "skip: no node_modules"
  exit 0
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/paseo-agy-accounts.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/plugin" "$TMP/home" "$TMP/accounts"
cp -R "$ROOT/paseo-agy-accounts/." "$TMP/plugin/"
rm -rf "$TMP/plugin/node_modules"
ln -s "$DEPS" "$TMP/plugin/node_modules"
ln -s "$DEPS" "$TMP/node_modules"

"$DEPS/.bin/tsc" -p "$TMP/plugin/tsconfig.server.json" --outDir "$TMP/dist" --noEmit false
python3 - "$TMP/dist" <<'PY'
import pathlib, re, sys
for path in pathlib.Path(sys.argv[1]).rglob("*.js"):
    text = path.read_text()
    text = re.sub(
        r'(from\s+["\'])(\.[^"\']*?)(["\'])',
        lambda match: match.group(1) + match.group(2) + ("" if match.group(2).endswith(".js") else ".js") + match.group(3),
        text,
    )
    path.write_text(text)
PY
printf '{"type":"module"}\n' > "$TMP/dist/package.json"

cat > "$TMP/test.mjs" <<'MJS'
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import path from "node:path";

const accountsDir = process.env.AGENT_AGY_ACCOUNTS_DIR;
const statePath = process.env.PASEO_AGY_ACCOUNTS_STATE;
const realHome = process.env.HOME;

async function account(name, token = "token", tokenName = "antigravity-oauth-token") {
  const dir = path.join(accountsDir, name, ".gemini", "antigravity-cli");
  await fs.mkdir(dir, { recursive: true });
  if (token !== null) await fs.writeFile(path.join(dir, tokenName), token);
}

await account("acc2");
await account("acc3", "unified-token", "antigravity-oauth-token-unified");
await account("empty", "");
await account("nologin", null);
await fs.mkdir(path.join(accountsDir, "Bad_Name"), { recursive: true });

const { default: contribute } = await import("./dist/index.server.js");

const hooks = new Map();
const handlers = new Map();
const server = {
  handle(contract, handler) {
    handlers.set(contract.name, handler);
  },
  addHook(name, handler) {
    hooks.set(name, handler);
    return () => {};
  },
};
contribute(server);
const hook = hooks.get("agent.open.before");
const switchAccount = handlers.get("agy-accounts.switch");
assert.equal(typeof hook, "function");
assert.equal(typeof switchAccount, "function");

const notices = [];
const paseo = {
  agents: {
    ref(agentId) {
      return {
        timeline: {
          async append(item) {
            notices.push({ agentId, item });
            return { seq: notices.length, epoch: "epoch" };
          },
        },
      };
    },
  },
};
const context = { paseo };
const open = (request) =>
  hook({
    request: {
      agentId: "agent-1",
      provider: "antigravity",
      reason: "create",
      env: {},
      ...request,
    },
  });
const readState = async () => JSON.parse(await fs.readFile(statePath, "utf8"));

const originalPath = process.env.PATH;
const originalSsh = process.env.SSH_CONNECTION;
process.env.SSH_CONNECTION = "10.0.0.1 1234 10.0.0.2 22";
process.env.PATH = `~/bin:$HOME/lib:\${HOME}/lib2:${originalPath}`;

assert.equal(await open({ agentId: "agent-1" }), undefined);
let state = await readState();
assert.equal(state.default, "default");
assert.deepEqual(state.agents, { "agent-1": "default" });
assert.equal((await fs.stat(statePath)).mode & 0o777, 0o600);

assert.equal(await open({ agentId: "claude-1", provider: "claude" }), undefined);
assert.deepEqual((await readState()).agents, { "agent-1": "default" });

let result = await switchAccount({ agentId: "agent-1", account: "acc2", provider: "claude" }, context);
assert.equal(result.message, "Only Antigravity agents use agy accounts.");
assert.equal((await readState()).default, "default");

result = await switchAccount({ agentId: "agent-1", account: "constructor", provider: "antigravity" }, context);
assert.match(result.message, /Unknown account "constructor"/);
assert.match(result.message, /known: default, acc2, acc3\.$/);
assert.equal((await readState()).default, "default");

for (const name of ["empty", "nologin", "Bad_Name", "__proto__"]) {
  result = await switchAccount({ agentId: "agent-1", account: name, provider: "antigravity" }, context);
  assert.match(result.message, /^Unknown account /);
  assert.equal((await readState()).default, "default");
}

result = await switchAccount({ agentId: "agent-1", account: "", provider: "antigravity" }, context);
assert.match(result.message, /^This agent uses Antigravity account default; new agents default to default; known: default, acc2, acc3\.$/);

result = await switchAccount({ agentId: "agent-1", account: " ACC2 ", provider: "antigravity" }, context);
assert.match(result.message, /^Antigravity account acc2 is now the default for new agents\. This agent stays on default: /);
assert.match(result.message, /start a new agent for acc2\.$/);
state = await readState();
assert.equal(state.default, "acc2");
assert.equal(state.agents["agent-1"], "default");

const created = await open({ agentId: "agent-2", reason: "create" });
assert.equal(created.env.HOME, path.join(accountsDir, "acc2"));
assert.equal(created.env.SSH_CONNECTION, "10.0.0.1 1234 10.0.0.2 22");
assert.equal(created.env.GIT_CONFIG_GLOBAL, path.join(realHome, ".gitconfig"));
assert.equal(created.env.AGENT_REAL_HOME, realHome);
assert.equal(created.env.PATH, `${realHome}/bin:${realHome}/lib:${realHome}/lib2:${originalPath}`);
assert.equal((await readState()).agents["agent-2"], "acc2");

result = await switchAccount({ agentId: "agent-1", account: "acc3", provider: "antigravity" }, context);
assert.match(result.message, /^Antigravity account acc3 is now the default for new agents\./);
assert.equal((await readState()).default, "acc3");

const unified = await open({ agentId: "agent-3", reason: "create" });
assert.equal(unified.env.HOME, path.join(accountsDir, "acc3"));
delete process.env.SSH_CONNECTION;
const loopback = await open({ agentId: "agent-4", reason: "create" });
assert.equal(loopback.env.SSH_CONNECTION, "127.0.0.1 0 127.0.0.1 22");
process.env.SSH_CONNECTION = originalSsh;
process.env.PATH = originalPath;

const resumed = await open({ agentId: "agent-2", reason: "resume" });
assert.equal(resumed.env.HOME, path.join(accountsDir, "acc2"));
assert.equal(await open({ agentId: "agent-1", reason: "refresh" }), undefined);
assert.equal(await open({ agentId: "legacy-agent", reason: "resume" }), undefined);

result = await switchAccount({ agentId: "agent-2", account: "acc2", provider: "antigravity" }, context);
assert.equal(result.message, "Antigravity account acc2 is the default for new agents; this agent already uses it.");
assert.equal((await readState()).default, "acc2");
await switchAccount({ agentId: "agent-1", account: "acc3", provider: "antigravity" }, context);
assert.equal((await readState()).default, "acc3");

await Promise.all([1, 2, 3, 4, 5].map((index) => open({ agentId: `batch-${index}`, reason: "create" })));
state = await readState();
for (let index = 1; index <= 5; index++) assert.equal(state.agents[`batch-${index}`], "acc3");

await fs.chmod(path.join(accountsDir, "acc3", ".gemini", "antigravity-cli", "antigravity-oauth-token-unified"), 0o600);
await fs.writeFile(path.join(accountsDir, "acc3", ".gemini", "antigravity-cli", "antigravity-oauth-token-unified"), "");
assert.equal(await open({ agentId: "agent-3", reason: "resume" }), undefined);

await fs.writeFile(statePath, "{broken");
const consoleError = console.error;
console.error = () => {};
try {
  assert.equal(await open({ agentId: "broken-agent", reason: "create" }), undefined);
} finally {
  console.error = consoleError;
}
state = await readState();
assert.equal(state.default, "default");
assert.equal(state.agents["broken-agent"], "default");

const ids = notices.map((entry) => entry.item.id);
assert.equal(new Set(ids).size, ids.length);
assert.ok(notices.every((entry) => entry.item.kind === "agy-account-notice" && entry.item.version === 1 && entry.item.type === "plugin"));

console.log("ok paseo-agy-accounts");
MJS

HOME="$TMP/home" \
AGENT_AGY_ACCOUNTS_DIR="$TMP/accounts" \
PASEO_AGY_ACCOUNTS_STATE="$TMP/state.json" \
node "$TMP/test.mjs"
