# Claude accounts

Switches the Claude login that Paseo Claude agents run on, without logging out. Each account is a Claude config
directory; the plugin launches Claude agents with that directory as `CLAUDE_CONFIG_DIR`. Memory, transcripts,
settings and skills stay shared because the extra directory symlinks them from `~/.claude`.

Type `/account b` in an agent composer to move that agent to account `b` and make `b` the default for new agents.
The agent reloads (a running turn is interrupted) and resumes the same conversation on the new login. `/account`
alone shows the agent's account; `/account a` goes back. The first turn after a switch re-reads the context on the
new account because the prompt cache does not carry over.

Setup: run `scripts/setup-account.sh b` on the daemon host, then `CLAUDE_CONFIG_DIR=~/.claude-b claude auth login`.
Accounts live in `~/.config/claude-accounts/accounts.json` (name to directory, `null` = default `~/.claude`), the
current choice in `state.json`. A broken file falls back to the default login and is logged. Paseo's usage popover
reads the same `CLAUDE_CONFIG_DIR`, so it shows the quota of the account each agent runs on. Agents outside Paseo
(tmux, Remote Control) are not affected. Tested only on a Linux daemon host.
