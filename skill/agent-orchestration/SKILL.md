---
name: agent-orchestration
description: Launch external worker agents (codex, deepseek, opencode, claude, qwen, agy) in any repo with agent-kit, watch them live in VSCode/Cursor, answer their questions and correct them mid-run. Use when delegating a task to a worker agent or monitoring/steering one.
---

# Agent orchestration (agent-kit)

You are the PM/orchestrator. Workers run in the background; you watch, answer and correct them.
Setup once per repo: `agent-kit init` (adds callback-channel block to AGENTS.md and `build/logs/` to .gitignore).
Install tools once: `bash <agent-kit>/install.sh`, then reload editor window.

## Launch

For the chain lane, launch `agent-chain <ID> --detach --brief <path> --reviewer opencode|deepseek|minimax|codex:<model|key>|agy:<model|key>|claude:<model|key> [--review-effort E] -- <coder command>` in the foreground, then run `agent-chain --wait <ID> --new` in a background shell (coder, Verify, one fresh-session review; a different family only for security, money, state or contract changes, at most `chain.max_fix_rounds` fix rounds; summary `build/logs/<ID>.chain.md`, wait exit 0 READY / 6 NEEDS-PM; details in [chain.md](chain.md)). For security, state or contract changes, take the first row of `agent-route pick --role review --risk high` (an `agent-opencode ... --model <id>` line means `--reviewer opencode:<model|key>`; bare `--reviewer opencode` is only for the deploy.com row; no effort knob, no peak ask). Add `--review-effort high` only for Codex or `--reviewer deepseek`. Use `--reviewer deepseek` (official API) only when the pick prints `agent-deepseek`; in its peak window, ask first, then pass `--allow-peak`. For a `Lane: quick` brief, use `--no-review` instead of `--reviewer` and review options: coder and Verify finish with `READY (no review)`, and a later `--replace-reviewer` can escalate it. Run the single launchers below in the background for docs-only S tasks, reviews, and continuing after NEEDS-PM.

```
agent-codex    <ID> [--model M] [--effort E] [--minutes N] "<prompt>"   # codex exec --json, defaults gpt-6-luna / low
agent-deepseek <ID> [--minutes N] "<prompt>"                            # deepcode -x -p; always --minutes 75 (user rule, all roles)
agent-opencode <ID> [--resume SESSION] [--minutes N] [--role research|review|coding|qc] [--model M] [--base REF] "<prompt>"        # default role research (read-only), default 75 min
agent-qwen     <ID> [--minutes N] "<prompt>"                            # qwen -p … stream-json (untested)
agent-claude   <ID> [--model sonnet|opus] [--effort E] [--minutes N] [--role review|coding] [--resume last|<session-id>] "<prompt>"   # read-only review by default; coding = jailed coder (Claude sandbox fallback); ask the user first
agent-agy      <ID> [--account NAME|auto] [--account-min N] [--model M] [--effort E] [--minutes N] [--role R] [--resume last|<conversation-id>] [--auto-resume N] [--allow "<words>"] [--min-quota N] [--allow-claude] [--preset worktree] [--pnpm] [--edit-only] "<prompt>"   # agy -p … stream-json, default gemini-4-hydrogen-high; exit 7 = stream interrupted after --auto-resume attempts, resumable
```

Codex writing workers use the shared jail when available and fall back to native workspace-write; read-only and cache-flag runs use the native sandbox.

`agent-opencode` permissions follow the role: `coding` and `qc` can edit and use the shell; `review` gets a jailed shell when `review.shell` is true (default) and cannot edit; `research` has neither. Web fetch is always denied. For a direct review, pass `--base <ref>`: it writes the diff and untracked file list to `build/logs/<ID>.diff` and appends that path to the prompt. `agent-chain --reviewer opencode` does this itself.

`agent-codex` tier names and `--provider` gateway profiles (or `--providers a,b` for launch-time failover): see [resume.md](resume.md). Pass `--role review` for AI code reviews, `--role qc` for writing/running tests, `--role research` for exploration (codex/deepseek); without it the run shows under 💻 Coding in the Office tab. Wrappers append callback footers for `agent-ask <ID> --inbox` and `agent-ask <ID> "<question>"`. Default cap 20 min; watchdog kills stuck runs.

Which model: `agent-route pick --role R --size S|M|L` prints ranked launch lines from the registry; launchers append the row's prompt addendum on fresh runs (`AGENT_KIT_NO_ADDENDUM=1` skips it).

## Detached runs

Launchers run the worker in its own session by default (`--attached` turns this off), so it survives a window reload or
a PM reset. Start the launcher with `run_in_background`; it needs no `setsid` or `nohup` wrapper.
The run sends an exit notification and appends `worker exit` to `<ID>.pm` (`worker killed` on watchdog kill). Start `agent-status <ID> --wait` with `run_in_background`: exit 4 -> `agent-answer <ID> "…"` and restart wait; 0 or 1 -> review run; 3 -> decide next step. Dead launcher reports as `stale`.

## Watch

Arm one `Monitor` per run on **only** message files, never worker log:
```
tail -q -n0 -F build/logs/<ID>.pm build/logs/<ID>.ask
```
- Line in `.pm`: user message via tab; relay with `agent-tell`. Lines with timestamp and `worker exit|killed|netcheck` come from `agent-run`.
- Line in `.ask`: worker question; reply with `agent-answer <ID> "<answer>"`; `agent-asking <ID>` lists pending.
- Do not grep worker log for `ASK-PM:` (file reads cause false alarms).

A fresh run moves a non-empty previous `build/logs/<ID>.log` to `<ID>.<n>.log` with the lowest free n (normally the highest n is the most recent previous run); `--resume` appends.

- Monitors expire: re-arm while run lives. Background launch also sends exit notification.
- Simple wait: `agent-status <ID> --wait` (optional `--minutes N`); succeeds on `exit 0`/`done`; fails on killed/`stale`.
- Read `<ID>.out` / final message at end; read log tail only on failure. `agent-watch <ID>` follows log.

## Intervene (lightest first)

1. `agent-tell <ID> "<correction>"`: lands in inbox; worker reads at next checkpoint.
2. For precise review findings: `agent-review --route <ID> <findings-file> [--minutes N]` (note if running, resume if ended/stale; gate decisions with `-fix` brief; see [resume.md](resume.md)).
3. `agent-stop`, then resume same session under its ID (`agent-deepseek`/`agent-codex`/`agent-agy <ID> --resume last "<msg>"); see [resume.md](resume.md).
4. `agent-stop` and write a `-fix` brief for a fresh run when the worker went off the rails. `agent-stop <ID>` stops one run; `agent-stop` with no ID stops every worker (use bare form only when sole launcher).

## Reference files

- [agy.md](agy.md): Antigravity accounts, permissions, presets, quota habits and error handling.
- [resume.md](resume.md): Session resume mechanics, carried flags, provider profiles and Codex tiers.
- [chain.md](chain.md): Autonomous chain runs, Claude subagents, test plumbing, gotchas, files and registry.
