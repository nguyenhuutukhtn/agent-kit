# Routing and model selection

## Lanes

Tag the lane at intake from the brief's Owns by rework risk. Direct is mechanical work of at most about 30 lines: the PM edits inline, runs a loud repo check, and writes no brief. New test infrastructure, fixtures or wiring is never direct; it goes to quick or chain. Quick is mechanical work following an existing pattern, with no contract, state, security, or money change and a loud Verify; S/M low-risk work also goes here: one worker (Sonnet while the promo lasts) implements and self-tests via `agent-chain --no-tester` with one review, no second review round unless a BLOCK remains (user 2026-12-25). Batch several quick items in one brief, with one numbered Do item per item citing its issue, one branch and one PR; the report lists `Closes #N` per issue. Chain is for the rest. After a quick run, read only `git diff --stat` and the report; escalate to chain via `--replace-reviewer` when the stat touches a path outside Owns or the report names a contract, state, security, or money change.

## Registry first

Pool quota floors come from the registry; use `--min-quota` only as a one-off override.

Before routing run `agent-route pick --role <role> --size <S|M|L> --risk <low|high>` (a fresh reviewer session is enough; add
`--not-family <coder family>` only for security, money, state or contract changes and the wave-end quality review,
user 2026-12-21); `agent-quota` for pool state; `agent-kit models --all` for every row with status;
change routing by editing `share/models.toml` (shipped, via a task) or the user override
`~/.config/agent-kit/models.toml` (dated user decisions, temporary routes), or `.agent-kit.toml` `[routing]` for
per-repo orders (dated comment per key, not in overlay prose); prompt addenda are applied by the launchers.

## Model per task

Check current quotas before routing. Prefer subscriptions with expiring quota before pay-per-use capacity, while
accounting for rework risk.

| Work | Route |
| --- | --- |
| Mechanical edit with a loud check and an existing pattern | cheap tier, low effort |
| Runtime behavior, multi-file change, or weak verification | middle tier; launch autonomously when not expensive |
| Contract/state/timing or hard design work | strong tier with a time cap; ask only when expensive or effort is raised |
| Review | fresh different tier, then an allowed cross-model reviewer |
| Claude coder (ask the user first) | fallback when Codex is out; shares the PM pool |
| Claude reviewer (ask the user first) | security/state/money changes only: `--reviewer claude:sonnet` or `claude:opus`; shares the PM's quota |
| Mechanical application of precise findings | script or cheap tier |

For a security, state, or contract change, take the first row of `agent-route pick --role review --risk high`. An `agent-opencode ... --model <id>` line from the pick means `--reviewer opencode:<model|key>` (or `--tester opencode:<model|key>`), using the picked registry row (for example `opencode:opencode-go`); `agent-route pick` prints the matching role and model for every `opencode-*` row. Bare `opencode` (`--reviewer opencode`, DeepSeek via deploy.com, no effort knob) stays an auxiliary reviewer only (user 2026-12-05: about 3x slower than other reviewers): an S low-risk review or a parallel second opinion, never the blocking reviewer, never L; caps S 75 / M 120 minutes, and past the cap the PM drops it without waiting or rerunning. Add `--review-effort high` only for Codex or `--reviewer deepseek`; opencode, agy, Minimax and Claude refuse it. Use `--reviewer deepseek` (official API) only when the pick prints `agent-deepseek`; in its peak window, ask the user first, then pass `--allow-peak`. Other changes use the default effort. Ask first before using `--effort max`. Review prompts forbid experiments
and ask for findings plus PASS/FIX within 10 minutes; resume the session with `--resume` if the cap hits first.

Model evidence: read [the model scorecard](models.md) before routing and add a row after every reviewed task.

Gateway fallback (Codex quota low): see "Gateway fallback" in [the model scorecard](models.md).

Use a cheap tier only when verification fails loudly, no state/timing/contract/new-interface risk exists, and a
known pattern can be copied. Otherwise start higher. Every brief records worker, model, effort, and session choice.

Caps, per-model limits and notes: the registry row (`agent-kit models --all`).

agy coding workers launch only through `agent-chain`. Do not route shell-heavy work to agy (API probes with curl
scripts, shell variables, pipes, redirects, multi-line commands): its headless allow-list denies them (client-b
P4-API-P, 2026-11-13). Use Codex or DeepSeek for that work.

## Fixes and escalation

A `-fix` means the brief also failed: identify the missing expected value, real-path check, fixture, or constraint
and repair the reusable brief guidance. Escalate one tier only when the worker missed or broke what the brief
asked; when review findings are precise and name the fix, keep the tier or drop to low. Review of a fix follows the reviewer rule under Model per task.

Precise `path:line` findings with a named fix go through `agent-review --route <ID> <findings-file>` and keep the
tier. A design decision or tier escalation goes through a PM `-fix` brief instead.

Early quit escalation: a worker that ends twice with `partial` while checks are red escalates one tier, not after
six runs. An L task starts on the stronger cheap setting or is split into M tasks.
