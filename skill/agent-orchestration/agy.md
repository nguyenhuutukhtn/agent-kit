# Antigravity (agy) worker reference

`agent-agy` runs the Antigravity CLI (`agy`) on weekly-only quota. The catalog differs per account:
`agent-agy --models [--account A]` lists accepted ids; launch refuses others. As of 2026-11-19 acc3 also offers
`gemini-4-neon-high` (registry `agy-neon-high`, near-Opus, drains quota fast, ask first) and `claude-sonnet-5-5-medium`
(`agy-sonnet-55`). `claude-*` models are refused unless `--allow-claude`; Claude via agy needs no user approval.
Measured 2026-11-11 on acc4: one ~41k-token Flash High call cost 2% of the weekly Gemini pool, one ~48k-token
Sonnet 4.6 call 9% of the weekly Claude+GPT pool; Flash often answers `503 No capacity available` (retried by agy,
quota still spent).

## Accounts and authentication

With several Antigravity accounts, `--account auto` (the default once an extra account exists) picks the account whose
weekly window resets soonest among those above `--account-min`, using expiring quota first. It is not round-robin; pin `--account accN` to rotate or spread load. An extra account is logged in when its
`.gemini/antigravity-cli/antigravity-oauth-token` file exists and is non-empty. Re-running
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
