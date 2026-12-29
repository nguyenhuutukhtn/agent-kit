# Chain, files and gotchas

## Chain a task

Run `agent-chain ID --detach --brief path --reviewer deepseek|minimax|opencode|codex:<model|key>|agy:<model|key>|claude:<model|key> -- <coder command> "<prompt>"` (the coder line from `agent-route pick` plus the prompt; without it the coder exits 2 `no prompt`; registry keys such as codex:terra resolve to their id at chain start; provider rows, non-active rows and other-tool ids exit 2) to run the coder, Verify, one fresh-session review and at most `chain.max_fix_rounds` fix rounds. The summary in `build/logs/ID.chain.md` reports `READY` (`READY (1 fix round)` after a fix round (routed or PM hand fix)) or `NEEDS-PM`; exit codes are 0, 2 (invalid input), and 6 (needs PM). NEEDS-PM states: coder interrupted (resume) (agy exit 7: provider stream interrupted after auto-resume; recover by resuming the coder by hand, then run `agent-chain --replace-reviewer <ID> --reviewer R` for Verify and review; do not write a fix brief), coder exit N (resume the coder by hand, then run `agent-chain --replace-reviewer <ID> --reviewer R` for Verify and review), verify failed: <cmd>, verify failed after fix: <cmd>, cannot read base branch, cannot determine review base, reviewer changed the tree, no reviewer verdict (reviewer start failed), review input missing (reviewer could not read the brief or diff; replace the reviewer, no fix round), design finding, FIX without precise findings, FIX after one fix round (for these three, fix by hand or resume the coder, then run `agent-chain --replace-reviewer <ID> --reviewer R` for Verify and review; no fix brief), fix snapshot failed, route failed (exit N: reason), fix failed. A reviewer or `agent-route` that starts no session is retried once, fresh; the second failure is final and the state names the exit status and the `FAILED:` reason (else the last output line). Workspace mode runs verification and review diffs in the task worktree; a multi-repo task runs each Verify group in its own worktree, guards and diffs every worktree, and asks findings to use `wt/<repo>@<branch>/path:line`. A failing Verify command is rerun once; a pass on the rerun logs `Verify FLAKY` and a `Flaky:` line in chain.md. Each chain writes `~/.agent-runs/chains/<ID>.json` (state, pool, Owns, root). With `pm.max_workers=2` a second chain in the same repository is admitted only with its own worktree (`agent-task start <ID> --worktree`) and a different coder quota pool (overlapping Owns only prints a warning); refusals exit 2 naming the other chain. Verify and `agent-task check`/`pr` checks hold the host-wide `heavy` lock (`lib/hostlock.py`), so two suites never run together. `agent-chain --wait ID [ID...] [--minutes N] [--new]` exits 6 at the first NEEDS-PM, 4 on a worker question, 5 when a review crosses its target during the wait, 0 when all READY, and 3 on timeout; `--new` waits for a chain launched or relaunched now, ignoring a terminal record that started more than 30 seconds before the wait began (it then prints `no new chain <ID>` and exits 2). The PM still gives the verdict.

Chain records expose `phase` (`starting`, `coding`, `verify`, `review`, `fix`, `verify-fix`, then `done`), with the current Verify command in `phase_detail`; the Monitor shows it even between worker runs. `--wait` allows 60 seconds for registration (`AGENT_CHAIN_WAIT_REGISTER_SECONDS` overrides this), then prints `no such chain <ID>` and exits 7 if missing; with `--new` an old terminal record counts as missing until a fresh one replaces it. A dead or reused chain PID is recorded as `NEEDS-PM: chain died` and exits 6.

For a `Lane: quick` brief, use `--no-review` in place of `--reviewer` and all review options: the coder and Verify run, then the chain ends `READY (no review)` without a review or fix round. `--wait` treats this as ready. To escalate, replace the reviewer from that verified checkpoint.

To replace a slow or stopped review, run `agent-chain --replace-reviewer ID --reviewer R` with optional `--review-effort E`, `--review-minutes N`, `--review-target N` and `--allow-peak`. A replacement is also allowed from `READY`, `READY (1 fix round)`, and `NEEDS-PM: review input missing`. After `NEEDS-PM: coder exit N` or `NEEDS-PM: coder interrupted (resume)`, it runs Verify on the current tree (changes after the exit are allowed), then reviews with one fix round. After a design finding, FIX without precise findings, or FIX after one fix round, replacement always reruns Verify on the current tree and spends the fix round; Verify failure ends `NEEDS-PM: verify failed: <cmd>`, PASS ends `READY (1 fix round)`, and FIX ends `NEEDS-PM: FIX after one fix round` without routing. After `NEEDS-PM: verify failed: ...` replacement reruns Verify before review: on an unchanged tree, a chain without a spent fix round ends `READY` on PASS or routes FIX, and a chain with a spent round ends `READY (1 fix round)` on PASS or stops on FIX; a tree changed since that Verify (hand fix or resumed coder) counts as a PM fix like the three review verdict states. A live chain must be in review. A replacement is allowed after `NEEDS-PM: fix failed`, `NEEDS-PM: route failed ...` and `NEEDS-PM: verify failed after fix: ...` only when the saved entry has `fix_ran` true; after `fix failed`, `route failed` or `verify failed after fix` the checkpoint is still pre-fix, so a replacement reruns Verify first. Except for those three review verdict states, when a passed Verify tree still matches the post-Verify snapshot nothing is rerun; after a fix round changed the tree, the replacement reruns the brief's Verify on the post-fix tree (a failure ends `NEEDS-PM: verify failed after fix: <cmd>`), refreshes the checkpoint and reviews that tree. Without `fix_ran` a changed tree is refused `tree changed since Verify`, except while recovering from a coder exit, a Verify failure or those three review verdict states. Replacement stops the old review, rechecks admission and runs review without rerunning the coder. The original Verify log stays in `ID.chain.md`; interrupted output and the last 200 log lines are archived as `ID-review.attempt-N.out` and `.log`, with attempt details in the summary. A review after a fix round keeps one round: verdict FIX ends `NEEDS-PM: FIX after one fix round`, PASS ends `READY (1 fix round)`.

The soft target defaults to `review.target_minutes` (10); `--review-target N` overrides it. The hard cap defaults to `review.cap_minutes` when set, otherwise the reviewer-specific cap; `--review-minutes N` overrides it. The target must be a positive integer below the cap. Crossing it sends one warning with the exact replacement command. `agent-chain --wait` exits 5 when a watched review crosses its target during that wait; an already-over-target review does not cause repeated wakeups. NEEDS-PM (6) and questions (4) take precedence. Replace the reviewer or wait again.

Coders may use `agent-agy`, `agent-codex`, `agent-deepseek`, `agent-glm`, `agent-qwen`, or `agent-claude`. A Claude coder requires `--role coding` and a non-Claude-family reviewer, including when replacing a reviewer.

## Claude subagents (read-only mirror)

After the user runs `agent-kit install-hooks` once, each Claude subagent (Agent tool) opens a read-only tab (`claude <short id>`)
via hooks/claude-subagent.sh. No input box: intervene by typing in the Claude chat. Remove the temporary payload dump with
`agent-kit install-hooks --remove-sample`.

`agent-run` sweeps the per-run token from worker environments on exit; dead registry PIDs are shown as `stale`; the
`SessionEnd` hook removes the matching PM state.

## Test the plumbing without quota

`agent-fake <ID>` runs a 15-second scripted fake worker; the tab should open and fill.

## Gotchas

- Worker runs in the git toplevel of the directory you launched from; that path is `cwd` in the registry and decides which window shows the tab.
- Codex only shows 💭 thinking because the wrapper passes `-c model_reasoning_summary=detailed`.
- deepcode prints only its final answer to stdout; the tab reads its session file instead.

## Files and registry

A tab opens by itself in the editor window whose workspace contains the repo (extension "Agent Monitor").
Registry: `~/.agent-runs/<ID>.run.json`. Files per run in `<repo>/build/logs/`: `<ID>.log` (raw), `.out` (codex final message),
`.pm` (what the user typed in the tab), `.ask` / `.answer` / `.inbox`, `.killed` (watchdog verdict).

The tab shows the brief (docs/tasks/<ID>.md, snapshot in build/logs/<ID>.brief.md).

`--review-effort low|high` applies to DeepSeek and Codex reviewers and is refused by minimax, agy and Claude; DeepSeek defaults to `low`, while Codex keeps its launcher default when omitted, and `--reviewer deepseek` exits 2 during a `peak_utc` window unless `--allow-peak` is passed (accepted on normal launch and `--replace-reviewer`, ignored for other reviewers).

A Codex worker exceeding three times the historical median uncached tokens for its model and role triggers a PM warning and continues. At six times the median, `caps.token_hard = true` enables a hard stop; the default is soft-only. A hard stop appears as `NEEDS-PM: coder exit 124` with `token cap:` in `<ID>.killed`. DeepSeek is checked after the run.

DeepSeek and Codex reviewers use their registry row providers; DeepSeek and Codex reviewer resumes use those providers, and a down provider gets one fresh retry before or after the resume.

`opencode` uses DeepSeek via deploy.com (75-minute default cap, no effort knob).
