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
