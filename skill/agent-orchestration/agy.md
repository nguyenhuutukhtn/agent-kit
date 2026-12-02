# Antigravity (agy) worker reference

`agent-agy` runs the Antigravity CLI (`agy`) on weekly-only quota. The catalog differs per account:
`agent-agy --models [--account A]` lists accepted ids; launch refuses others. As of 2026-12-01 all logged-in
accounts offer `gemini-4-hydrogen-high` (registry `agy-hydrogen-high`, default), and acc2/acc3 offer
`claude-sonnet-5-5-medium` (`agy-sonnet-55`). `gemini-4-neon-high` (`agy-neon-high`) is paused.
`claude-*` models are refused unless `--allow-claude`; Claude via agy needs no user approval.

## Accounts and authentication

With several Antigravity accounts, `--account auto` (the default once an extra account exists) skips logged-in
accounts whose model list lacks the requested model (refreshing a cached miss once) and ranks unavailable model
lists below every confirmed account (when jailed, non-`default` wins within each tier so a confirmed `default` still
beats an unconfirmed extra account). Among remaining accounts above `--account-min`, it picks the soonest weekly
reset, using expiring quota first, and applies the same filter on mid-run quota switches; if every logged-in account
lacks the model, launch exits 2. It is not round-robin; pin `--account accN` to rotate or spread load. An extra account
is logged in when its `.gemini/antigravity-cli/antigravity-oauth-token` file exists and is non-empty. Re-running
`agent-agy --account-add <name>` retries login for a half-created account. Extra-account quota reads are capped by
`AGENT_AGY_QUOTA_SECONDS` (30 seconds by default).
A registry row may set `accounts = ["acc3"]` (user registry) for a model offered on some accounts only;
`agent-route pick` then checks quota on those accounts and appends `--account`.

## Permissions and presets

Permission rules match prefixes per word list; `find` requires an explicit rule or `--preset worktree`, `sed -n` an explicit rule. The preset adds `git branch --show-current`, `git rev-parse`, `find`, `grep -rn` and `pwd`, not `rg` (`--pre` runs programs) or `sed -n` (`w` writes); `find` can still write (`-exec|-delete|-fprint`), so use it only in disposable worktrees. `--pnpm` adds project verification commands. A denied action exits 5 and records `blocked:` with the commands; a denied non-command tool records `blocked: denied <action>: <path>`; an unanswered `agent-ask` records `asked, no answer: <question>` (exit 5, no auto-resume; answer with `--resume last "<answer>"`); `--resume last` repeats the denial.

## Quota habits, environment and resume

PM habit: run `agent-agy --quota` before launching; use `--allow-claude` for Claude sub-agent work first, real Claude when exit 4. Denials resume automatically up to twice by default (`--auto-resume 0` disables this); add project command rules with `agy.allow`.
A capped or killed agy run continues with agent-agy <ID> --resume last "<remaining steps>" in the same worktree; do not start a new pass.
Writing runs on file-token accounts use the shared jail with full permissions when available. The `default` keyring account is never jailed; unjailed runs use the shell command allow-list via `--settings` (extendable with repeatable `--allow "<words>"`). It unsets `SSH_*` variables,
supports `--resume last|<conversation-id>` (the last conversation id of any event in `build/logs/<ID>.log`, so it works after a cap kill), and writes
`result.response` plus `usage: model=<m> provider=google requests=<n> prompt=<sum> cached=<sum> output=<sum> reasoning=<sum>`
to `build/logs/<ID>.out`.

Use one `--allow` per command prefix, for example `--allow curl --allow jq`. HTTP probes need explicit rules and one-line commands; agy denies `\` continuations and pipes into unlisted commands. A worker asks with `agent-ask <ID> --no-wait "<question>"` and ends the run with `asked, no answer`; answer with `--resume last "<answer>"`.

## Edit-only runs

`agent-agy <ID> --edit-only "<prompt>"` removes the shell tool and exposes the blocking `ask_pm` tool, which waits up to 150 seconds per call (configurable to at most 170); call it again with the same question if no answer arrives. The PM answers with `agent-answer`. Edit-only coders always go through `agent-chain` so Verify runs on the host. The launcher writes `.gemini/config/agents/agent-kit-edit-only.md` and merges the `agentkit` server into `.gemini/config/mcp_config.json` in the selected account HOME.
