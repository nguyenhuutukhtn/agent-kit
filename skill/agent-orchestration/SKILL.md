---
name: agent-orchestration
description: Launch external worker agents (codex, deepcode/DeepSeek, qwen) in any repo with agent-kit, watch them live in VSCode/Cursor, answer their questions and correct them mid-run. Use when delegating a task to a worker agent or monitoring/steering one.
---

# Agent orchestration (agent-kit)

You are the PM/orchestrator. Workers run in the background; you watch, answer and correct them.
Setup once per repo: `agent-kit init` (adds the callback-channel block to AGENTS.md and `build/logs/` to .gitignore).
Install the tools once: `bash <agent-kit>/install.sh`, then reload the editor window.

## Launch (run in the background; the exit notification is your "done" signal)
```
agent-codex    <ID> [--model M] [--effort E] [--minutes N] "<prompt>"   # codex exec --json, defaults gpt-5.6-luna / low
agent-deepseek <ID> [--minutes N] "<prompt>"                            # deepcode -x -p; always --minutes 75 (user rule, all roles)
agent-qwen     <ID> [--minutes N] "<prompt>"                            # qwen -p … stream-json (untested)
agent-agy      <ID> [--account NAME|auto] [--account-min N] [--model M] [--effort E] [--minutes N] [--role R] [--resume last|<conversation-id>] [--auto-resume N] [--allow "<words>"] [--min-quota N] [--allow-claude] [--preset worktree] [--pnpm] "<prompt>"   # agy -p … stream-json, default gemini-4-argon-medium
```
`agent-agy` runs the Antigravity CLI (`agy`) on the Google AI plan quota with `gemini-4-argon-{low,medium,high}`,
`gemini-3.8-flash-{low,medium,high}`, or `gpt-oss-120b-medium` (`claude-*` models are refused unless `--allow-claude`).
With several Antigravity accounts, `--account auto` (the default once an extra account exists) picks the account whose
weekly window resets soonest among those above `--account-min`. An extra account is logged in when its
`.gemini/antigravity-cli/antigravity-oauth-token` file exists and is non-empty. Re-running
`agent-agy --account-add <name>` retries login for a half-created account. Extra-account quota reads are capped by
`AGENT_AGY_QUOTA_SECONDS` (30 seconds by default).
Permission rules match prefixes per word list; `sed -n` and `find` require explicit rules or `--preset worktree`. The preset adds read helpers that can still write (`find -exec|-delete|-fprint`, `sed -n` with `w`); use it only in disposable worktrees. `--pnpm` adds project verification commands. A denied action exits 5 and records `blocked:` with the commands; a denied non-command tool records `blocked: denied <action>: <path>`; an unanswered `agent-ask` records `asked, no answer: <question>` (exit 5, no auto-resume; answer with `--resume last "<answer>"`); `--resume last` repeats the denial.

PM habit: run `agent-agy --quota` before launching; use `--allow-claude` for Claude sub-agent work first, real Claude when exit 4. Denials resume automatically up to twice by default (`--auto-resume 0` disables this); add project command rules with `agy.allow`.
A capped or killed agy run continues with agent-agy <ID> --resume last "<remaining steps>" in the same worktree; do not start a new pass.
It unsets `SSH_*` variables, enforces a shell command allow-list via `--settings` (extendable with repeatable `--allow "<words>"`),
supports `--resume last|<conversation-id>` (the last conversation id of any event in `build/logs/<ID>.log`, so it works after a cap kill), and writes
`result.response` plus `usage: model=<m> provider=google requests=<n> prompt=<sum> cached=<sum> output=<sum> reasoning=<sum>`
to `build/logs/<ID>.out`.

Add `--provider NAME` (codex/deepseek) to run against a gateway profile in
`${AGENT_KIT_PROVIDERS:-$HOME/.config/agent-kit/providers}/<name>.json` (mode 0600; the name must match
`^[a-z0-9][a-z0-9_-]*$` and `openai`, `ollama` and `lmstudio` are reserved); the key stays in the worker's
environment, never in an argv or a log, and a resume keeps the provider of the first run.
Codex `--model` requires a full tier name: 6.1 has `gpt-6.1-sol` and `gpt-6.1-terra`; 6.0 has
`gpt-6-astra`, `gpt-6-sol`, and `gpt-6-luna`. Older tiers are `gpt-5.6-sol`, `gpt-5.6-terra`, and
`gpt-5.6-luna`. Astra is expensive, ask first.

Pass `--role review` for AI code reviews, `--role qc` for writing and running tests, and `--role research` for exploration (codex/deepseek); without it the run shows under 💻 Coding in the Office tab.
Every wrapper appends a footer telling the worker to run `agent-ask <ID> --inbox` before each major step and
`agent-ask <ID> "<question>"` when information is missing. Default cap 20 min; a loop watchdog also kills stuck runs.
When the PM session lives in an editor panel, detach the launch so a window reload does not kill the worker:
`mkdir -p build/logs` first (the shell may start in a fresh clone with no `build/`), then
`setsid nohup agent-codex … </dev/null >build/logs/<ID>.launch 2>&1 &` (macOS has no `setsid`: `nohup … &` then
`disown`). Read the launch line with
`until [ -s build/logs/<ID>.launch ]; do sleep 0.2; done; cat build/logs/<ID>.launch` — an empty file means the
wrapper has not printed yet, and reading it too early looks like a failed launch.
A detached run sends an exit notification and appends a `worker exit` line to `<ID>.pm` (or `worker killed` for a watchdog kill). Start `agent-status <ID> --wait` with `run_in_background`. On exit 4, answer with `agent-answer <ID> "…"` and start the wait again; on 0 or 1, review the run; on 3, decide how to proceed. A dead launcher is reported as `stale`.
A tab opens by itself in the editor window whose workspace contains the repo (extension "Agent Monitor").
Registry: `~/.agent-runs/<ID>.run.json`. Files per run in `<repo>/build/logs/`: `<ID>.log` (raw), `.out` (codex final message),
`.pm` (what the user typed in the tab), `.ask` / `.answer` / `.inbox`, `.killed` (watchdog verdict).

The tab shows the brief (docs/tasks/<ID>.md, snapshot in build/logs/<ID>.brief.md).

## Watch
Arm one `Monitor` per run on **only** the message files, never the worker log:
```
tail -q -n0 -F build/logs/<ID>.pm build/logs/<ID>.ask
```
- A line in `.pm` is the user speaking to you through the tab: act on it (relay with `agent-tell`). Lines starting with a timestamp and `worker exit|killed|netcheck` come from `agent-run`, not the user.
- A line in `.ask` is a worker question: reply with `agent-answer <ID> "<answer>"`; `agent-asking <ID>` shows what is pending.
- Do not grep the worker log for `ASK-PM:`: a worker that merely reads a file containing that string fires a false alarm.
- Monitors expire: re-arm while the run is alive. Also rely on the background launch's own exit notification.
- For a simple completion wait, run `agent-status <ID> --wait` (optionally `--minutes N`); it returns success only for `exit 0` or `done`, and reports a killed or `stale` run as failed.
- Read `<ID>.out` / the final message when it ends; read the log tail only on failure. `agent-watch <ID>` follows the log.

## Intervene (lightest first)
1. `agent-tell <ID> "<correction>"`: lands in the inbox; the worker reads it at its next checkpoint.
2. For precise review findings that name the fix, use `agent-review --route <ID> <findings-file> [--minutes N]`; a running worker gets an inbox note, while an ended or stale worker resumes its last session. Keep the PM as the gate: use a `-fix` brief for decisions or tier changes.
3. `agent-stop`, then resume the same session under its own ID:
   `agent-deepseek <ID> --resume last "<msg>"` / `agent-codex <ID> --resume last "<msg>"`. The wrapper reads the
   session id from `<ID>.log` (deepcode `session:` line, codex `thread_id`) and relaunches through
   `agent-run --append`, so the tab keeps one log (old lines kept, a resume marker appended), the registry returns
   to `running` with the new pid and then `exit N`, and exit notifications fire again. A resume keeps the first
   run's model, effort, wall-clock cap, brief and role unless this call passes new ones, and for Codex also its
   sandbox and cache flags (`--go`, `--pnpm`, …), so the worker really runs with them. A refused resume (the run
   is still alive, or the log is unsafe) exits 75 and changes nothing: no log line, no `<ID>.out`, no registry
   entry.
   A raw CLI resume (`codex exec … resume <session>`, `deepcode -r <session> -p`) bypasses the registry, tab and
   notifications: the run stays `exit 0`, the tab shows it as failed, and no completion notification fires.
4. `agent-stop` and write a `-fix` brief for a fresh run when the worker went off the rails.
`agent-stop` kills every codex/deepcode/qwen worker, not just one, so use it when you are the only launcher.

## Test the plumbing without quota
`agent-fake <ID>` runs a 15-second scripted fake worker; the tab should open and fill.

## Gotchas
- Worker runs in the git toplevel of the directory you launched from; that path is `cwd` in the registry and decides which window shows the tab.
- Codex only shows 💭 thinking because the wrapper passes `-c model_reasoning_summary=detailed`.
- deepcode prints only its final answer to stdout; the tab reads its session file instead.

## Claude subagents (read-only mirror)
After the user runs `agent-kit install-hooks` once, each Claude subagent (Agent tool) opens a read-only tab (`claude <short id>`)
via hooks/claude-subagent.sh. No input box: intervene by typing in the Claude chat. Remove the temporary payload dump with
`agent-kit install-hooks --remove-sample`.

`agent-run` sweeps the per-run token from worker environments on exit; dead registry PIDs are shown as `stale`; the
`SessionEnd` hook removes the matching PM state.

## Chain a task

Run `agent-chain ID --brief path --reviewer deepseek|minimax|codex:model|agy:model -- <coder command>` to run the coder, Verify, one cross-family review and at most one fix round. The summary in `build/logs/ID.chain.md` reports `READY` (`READY (1 fix round)` after a routed fix) or `NEEDS-PM`; exit codes are 0, 2 (invalid input), and 6 (needs PM). NEEDS-PM states: coder exit N, verify failed (before or after the fix), cannot read base branch, cannot determine review base, reviewer changed the tree, no reviewer verdict, design finding, FIX without precise findings, fix snapshot failed, route failed, fix failed. Workspace mode runs verification and review diffs in the task worktree; a multi-repo task runs each Verify group in its own worktree, guards and diffs every worktree, and asks findings to use `wt/<repo>@<branch>/path:line`. The PM still gives the verdict.
