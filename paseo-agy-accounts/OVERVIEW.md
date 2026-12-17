# Antigravity accounts

Chooses the Antigravity (`agy`) login that Paseo Antigravity agents run on. Each named account is a HOME under
`~/.config/agent-kit/agy-accounts/<name>` prepared with `agent-agy --account-add <name>`; `default` is the daemon
user's real HOME (OS keyring login). Paseo's built-in `antigravity` provider spawns `agy` with the session env, so
the plugin's `agent.open.before` hook sets `HOME`, `SSH_CONNECTION`, `GIT_CONFIG_GLOBAL`, `AGENT_REAL_HOME` and the
expanded `PATH` for the chosen account, mirroring `agent-agy`. A named account is selectable when its
`.gemini/antigravity-cli/antigravity-oauth-token` (or `antigravity-oauth-token-unified`) file is non-empty.

Type `/agy-account <name>` in an Antigravity agent composer to make `<name>` the default for new agents. The
current agent keeps the account it was created on because Antigravity stores conversations, tokens and caches per
HOME; switching accounts mid-conversation cannot resume the existing conversation, so start a new agent to use the
new account. New agents record their account in `~/.config/agent-kit/agy-accounts-paseo.json` (`default` plus an
`agents` map); existing agents from before the plugin keep `default`. `/agy-account` alone reports this agent's
account, the new-agent default and the ready accounts.

Limitations: Paseo discovers the Antigravity model list once per provider connection using the daemon's default
account, so models offered only on another account do not appear in the picker; selecting a model the chosen
account lacks fails when the session starts. The plugin only affects Paseo-launched agents; tasks launched through
`agent-agy` keep using its `--account` option and sandbox routing. Install the plugin with
`paseo plugin install <repo>/paseo-agy-accounts`, then run `npm install` in its installed source directory after
each source update (`node_modules` is not committed). Setup reuses `AGENT_AGY_ACCOUNTS_DIR` when set; the state
path can be overridden with `PASEO_AGY_ACCOUNTS_STATE`. Tested on Paseo 0.16.2 on a Linux daemon host.

## Account and model in the new-agent picker

To choose the account and the model together from Paseo's model picker, point the Antigravity provider command at
`paseo-agy-accounts/bin/agy-wrapper` in `~/.paseo/config.json`:

```json
"agents": {
  "providers": {
    "antigravity": {
      "command": ["/absolute/path/to/paseo-agy-accounts/bin/agy-wrapper"]
    }
  }
}
```

Then reload the daemon config. The wrapper lists every ready account's models as `<account>/<model>` (for example
`acc8/gemini-4-neon-high`) with the account in the label, so Paseo's provider catalog shows exactly the models each
account offers. Before starting `agy` it strips the account prefix from `--model`, sets `HOME`,
`SSH_CONNECTION`, `AGENT_REAL_HOME`, `GIT_CONFIG_GLOBAL` and the expanded `PATH` for that account, and delegates
every other invocation unchanged. `--version` delegates to the real `agy`. The wrapper reads
`AGENT_AGY_ACCOUNTS_DIR` and `AGENT_REAL_HOME` like the plugin; `PASEO_AGY_REAL_BIN` (or `AGY_REAL_BIN`) can pin
the real `agy` binary. Unprefixed models keep the old behavior (the plugin hook's account), so existing sessions
still reopen. Changing the model to a different account mid-session tries to resume a conversation that belongs to
the other account and fails; start a new agent after changing accounts. With the wrapper configured, the account is
selected by the model entry in the new-agent picker; `default/<model>` uses the real HOME login.
