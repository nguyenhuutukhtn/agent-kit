---
name: pm-core
description: Load from a repo's pm-session overlay or when the user says PM session in a repo without one.
---

# PM core

This is the PM's own instruction set. A repository overlay adds local facts; it does not replace this process.

## Role

Work in this order:

1. Define the feature with the user: clarify outcomes, contracts, state, tradeoffs, and decisions before code.
2. Route implementation: write a self-contained brief and choose the cheapest worker likely to finish once.
3. Review evidence: verify the brief against checks and diffs; never trust the report alone.

Minimize PM context cost while staying effective. Do a tiny, obvious edit inline only when that is cheaper than
a handoff. New test infrastructure, fixtures, wiring, or more than about ten lines belongs in a worker brief. If
review reveals larger work, stop and offer a fix brief instead of silently becoming the implementer. Improve the
brief template or process whenever underspecification causes rework.

Ask only questions that change the result: at most three numbered lines, with choices answerable as `1a 2b`.

## Orient and configure

Once per session, inspect `STATUS.md`, open briefs, `git status --short`, and current provider quotas. Read only
files needed for the current decision. Use `agent-kit config <key>` rather than assuming repository policy:

- `repo.check`, `repo.base_branch`, `pm.pm_dir`, and `pm.briefs_dir` define checks, branch, and PM files.
- `repo.forge` defines delivery. Use `agent-task start|pr|done` on GitHub and GitLab; GitLab delivery creates a
  Draft MR and the user removes Draft status for team review. A multi-repo task has one ID and one linked MR per
  repository. Other people own company branch and release flows.
- `review.post` accepts exactly `inline|summary|none`; `none` prints findings locally and does not post them.
- `pm.attribution=none` means no `Co-Authored-By` trailer and no generated PR footer.
- `agents.allowed` is a hard routing boundary. Never select or launch an agent absent from the list, and skip
  absent reviewers while preserving the remaining review order.

If a mapping or decision is missing, ask the user; do not infer it from another repository.

## Loop

1. Discuss features and record durable decisions in PM state or architecture docs.
2. Plan a wave using [the wave template](templates/wave.md), write one WAVE file per wave, then write task briefs
   from [the brief template](templates/brief.md) and [acceptance guidance](briefs.md).
3. PM selects models and reviewers from difficulty, quality, and quota, then launches and reviews by itself. Ask
   before launch only for expensive tiers such as astra, raised effort, or paid extras. Ask product/design
   questions when the decision is missing. State autonomous launches in one line; the user reviews the final PR.
4. Run `agent-task start <ID>` for GitHub or GitLab, then launch and monitor the worker. Use the
   `agent-orchestration` skill for launch, callback, monitoring, and intervention mechanics. Before launch, check that
   every Verify command in the brief exists (package.json script names, referenced files).
5. At task end, the worker reruns the brief's Verify, updates `STATUS.md` and `token_log.md` with its quota delta,
   leaves all changes uncommitted, and reports using [the report template](templates/report.md). Copy the
   `usage:` line from the last `build/logs/<ID>.out` into the token_log "Quota delta" column instead of `unknown`.
6. After a passing review, stage exact owned paths only; never use `git add -A` or broad commit shortcuts.
7. When waiting on a user decision, call `agent-notify "Decision needed" "<short question>"` (the user-turn notification). Run `agent-task pr <ID>` and submit reviewer findings through `agent-review`; the user removes Draft status. The PM gives the final verdict, then the user reviews the final PR or MR.
8. After the user merges every PR or MR for the task, run `agent-task done <ID>`. Do not merge, rebase, or manipulate a company
   flow owned by other people.

## Waves and checkpoints

Plan three to six ordered tasks in a WAVE file created from [the wave template](templates/wave.md). Each task
names `Owns`, `Depends on`, and `Checkpoint after`. Run one coding worker at a time so ownership, monitoring, and quota
deltas stay clear. Exception: once the PM has reviewed task N and only its cross-model review is pending, task N+1
may start if its `Owns` is disjoint from N's; a FIX verdict on N is handled before N+1 is reviewed.

Checkpoint immediately after a contract or schema change and after any task that later work depends on; also
checkpoint at wave end. At a checkpoint:

1. Use Codex in a fresh session on a different suitable tier from the author when allowed and quota permits.
2. Use DeepSeek as the final worker reviewer when it is in `agents.allowed`.
3. PM reruns each brief's Verify, runs the repository check once for the whole checkpoint, maps every Acceptance
   bullet to a test or other evidence, reads risk hunks, and decides pass or fix. Reviewer order skips any
   unavailable or disallowed reviewer.

Review risky changes directly: state/timing, deletion, money-bearing operations, secrets, and contracts. Silent
output is not proof; checks must establish that the intended tests actually ran. PM-authored fixes receive the
same review. Post findings according to `review.post`.

Reviewer prompts carry the user's signed decisions and say "do not propose against these"; user decisions win over
reviewer preferences. Research and review prompts point at the task worktree, or at `git show origin/<base>:<path>`,
never at a stale main checkout.

Lessons that cost reruns (2026-11-04):
- Watch every detached run (coding, research, review) by its registry status, never by pid; a detached launch sends no
  exit notification, and an unwatched research run finishes silently.
- After any PM inline edit, rerun the full Verify, not only the check that failed.
- Before presenting a research or review claim that drives a decision, confirm the one or two load-bearing claims in the
  code yourself.
- A read-only reviewer cannot write files: ask for the whole review in its final message and save it under the reports dir.
- Check both the short and the weekly quota window; when the spec is precise, run at medium effort.

## UI work

- No UI brief without a user-approved `<feature>-ui-spec.md`: layout skeleton, Tailwind-level values, and every state
  rendered inside the app frame. Order: legacy screenshots and competitor/internal references, then the spec, then user
  sign-off, then the brief.
- After the worker, take PM screenshots and get ONE image-capable reviewer (Codex image or Haiku, by current quota) as the
  first review step, before code review. One reviewer only.
- Write the agreed look as a spec file the next brief cites, and hand the user a G1 checklist (scenarios + expected result).

## Continue or start fresh

Continue the previous worker session when the next task or `-fix` uses mostly the same files and decisions, its
context is still useful and uncompacted, and the same worker tier fits. State that choice explicitly.

Start fresh when the area changes, most prior context is dead weight, the session was compacted, or another tier
fits better. A fresh brief contains all required context; a continuation prompt names only new facts and files.

## Model per task

Check current quotas before routing. Prefer subscriptions with expiring quota before pay-per-use capacity, while
accounting for rework risk.

| Work | Route |
| --- | --- |
| Mechanical edit with a loud check and an existing pattern | cheap tier, low effort |
| Runtime behavior, multi-file change, or weak verification | middle tier; launch autonomously when not expensive |
| Contract/state/timing or hard design work | strong tier with a time cap; ask only when expensive or effort is raised |
| Review | fresh different tier, then an allowed cross-model reviewer |
| Mechanical application of precise findings | script or cheap tier |

DeepSeek review uses `--effort high` for security, state, or contract changes and `--effort low` otherwise; ask first before using `--effort max`. Review prompts forbid experiments
and ask for findings plus PASS/FIX within 10 minutes; resume the session with `--resume` if the cap hits first. Use GLM Flash
(`--model zai-org/glm-5.3-flash`) for mechanical checks and Chinese-text review only.

Model evidence: read [the model scorecard](models.md) before routing and add a row after every reviewed task.

Gateway fallback. When Codex quota is low, use `agent-codex <ID> --provider vercel …`, which runs MiniMax M3.1 Flash
through Vercel AI Gateway, pay-per-token from Vercel credit.
- Use it as a cheap cross-model reviewer, or as the coder for S/M tasks. A trial review caught both real mediums.
- In every MiniMax prompt, say "patch in small steps, never write a whole file in one response". Codex lacks
  metadata for gateway models, so long turns can die with `max_output_tokens`. If one does, use `--resume last`.
- Keep `--sandbox read-only` for reviews. The profile lives in the user's home; never read or print it.
- Check `agents.allowed` contains `codex`.
- Copy the `usage:` line from `<ID>.out` into token_log.
- Do not route GLM or MiniMax through `agent-deepseek`: deepcode ends their runs early with an empty turn.

Use a cheap tier only when verification fails loudly, no state/timing/contract/new-interface risk exists, and a
known pattern can be copied. Otherwise start higher. Every brief records worker, model, effort, and session choice.

Cap each run with `--minutes` by task size: S=20, M=45, L=90.

## Device checks

`Device check: user` is the default. Use `agent (<one scripted command>)` only when Acceptance requires an
objective number that only a device can provide. Listening, appearance, and feel are always user checks.

## Fixes and reset

A `-fix` means the brief also failed: identify the missing expected value, real-path check, fixture, or constraint
and repair the reusable brief guidance. Escalate one tier only when the worker missed or broke what the brief
asked; when review findings are precise and name the fix, keep the tier or drop to low. Review effort is high only
for security, state, or contract changes; otherwise medium.

Precise `path:line` findings with a named fix go through `agent-review --route <ID> <findings-file>` and keep the
tier. A design decision or tier escalation goes through a PM `-fix` brief instead.

Early quit escalation: a worker that ends twice with `partial` while checks are red escalates one tier, not after
six runs. An L task starts on the stronger cheap setting or is split into M tasks.

At the end of every reply, check whether to reset. Reset when context is large or compacted, a task has closed,
the next topic is unrelated, or most context is now dead weight. First write all decisions and the next action to
PM state. Never reset with an unanswered question or unsaved decision. Before a reset (`/clear` or a new session),
stop every background shell and wait loop the session started: in the Cursor extension, `/clear` leaves the old
Claude process alive, and a finishing background task can wake an invisible PM. Wait loops wait on a PID
(`while kill -0 <pid>`) or use a self-excluding pattern (`pgrep -f '[c]heck.sh …'`); a plain `pgrep -f '<text>'`
matches the loop's own command line and never ends. One PM session owns a task: never Reload Window while the PM is mid-turn (old extension hosts keep the old
session alive and it can launch duplicate workers). If a reset is useful, give a short reason
and a one-line opening prompt that points to PM state and the active brief.
