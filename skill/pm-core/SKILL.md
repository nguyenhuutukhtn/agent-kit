---
name: pm-core
description: Load from a repo's pm-session overlay or when the user says PM session in a repo without one.
---

# PM core

The PM's instruction set. A repository overlay adds local facts; it does not replace this process.

## Role

Work in this order:

1. Clarify input with the user: outcomes, contracts, state, tradeoffs, decisions before code. This is where PM
   tokens go, not into reading code.
   For M/L, state/contract tasks or an unclear current state, first get an as-is report from a cheap worker
   (`opencode-free` research or a Haiku subagent; user 2026-12-21): current behaviour, existing tests, conflicts with
   the request, edge cases, open questions; at most 60 lines. The PM reads only that report, then clarifies. Skip it
   for S tasks that follow an existing pattern.
2. Define output: an acceptance list the worker can check itself (concrete values, commands, scenarios). Route to the
   cheapest worker likely to finish once; the worker reads the code and decides the implementation.
3. Judge by evidence, not by reading code: chain verdict, Verify, the independent tester's result and the report's
   Acceptance mapping. The PM does not read diffs (main flow, user 2026-12-21, see [review.md](review.md)).

Minimize PM context cost while staying effective. Filter large output (JSON, logs, lists) with a short `python3`/`jq` command that prints only the answer, never read it raw; the read guard (host.md) denies full-file reads over 16 KB and `build/logs/*.log`. Use the direct, quick, and chain lanes in [routing.md](routing.md) to choose inline work or a worker brief; PM inline edits follow the direct-lane limits there. If review reveals larger work, stop and offer a fix brief instead of silently becoming the implementer. Improve the brief template or process whenever underspecification causes rework.

Ask only questions changing the result: at most three numbered lines, answerable as `1a 2b`.

## Orient and configure

Orient once per session with one call, `agent-kit orient` (STATUS Now, git state, open briefs, quota, route picks); do not rerun its parts separately. Read only files needed for current decisions. Use `agent-kit config <key>` rather than assuming repo policy:

- `repo.check`, `repo.base_branch`, `pm.pm_dir`, `pm.briefs_dir`: checks, branch, PM paths.
- `repo.forge`: delivery via `agent-task start|pr|done` (GitHub/GitLab; GitLab Draft MRs). Multi-repo: one ID and linked MR per repo. Other people own company branch/release flows.
- `review.post`: `inline|summary|none` (`none` prints locally, not posted).
- `pm.attribution=none`: no `Co-Authored-By` trailer or PR footer.
- `agents.allowed`: hard boundary; never launch unlisted agents; skip absent reviewers preserving order.

If a mapping or decision is missing, ask user; never infer from another repo.

## Loop

1. Discuss features; record durable decisions in PM state or architecture docs.
2. Plan wave via [wave template](templates/wave.md) (one WAVE file per wave); size each task from the spec before drafting (thresholds in [briefs.md](briefs.md) § Size before drafting); a `Size: S`, `Risk: low` task runs without a separate tester (agent-chain reads the brief header) and with Verify for the touched files only; write short Input/Output briefs via [brief template](templates/brief.md) and [acceptance guidance](briefs.md) without reading code; show the batch plan (task, size, risk, coder, reviewer, tester yes/no, parallel groups) and the Acceptance of state/contract tasks to the user once. Checkpoint per [review.md](review.md).
3. Route models/reviewers by difficulty, quality, quota per [routing.md](routing.md); launch and review autonomously. Ask before launch only for expensive tiers (astra, raised effort, extras). Ask product/design questions when missing. State launches in one line; user reviews final PR.
4. Choose direct, quick, or chain using [routing.md](routing.md). For worker lanes, write brief -> `agent-task start <ID>` (creates and switches to the task branch; never pre-create it; `--dry-run` previews); pre-launch: check Verify commands exist (scripts, files); for an M/L or high-risk brief run the Haiku brief review first ([briefs.md](briefs.md)). **Chain lane launch is `agent-chain <ID> --detach --brief <path> --reviewer <R> -- <coder line from agent-route pick> "<prompt>"`** (coder, Verify, fresh-session review (different family only for high risk), at most `chain.max_fix_rounds` fix rounds; [chain.md](../agent-orchestration/chain.md)). For a security, state or contract change, take the first row of `agent-route pick --role review --risk high`; an `agent-opencode ... --model <id>` line means `--reviewer opencode:<model|key>` (and `--tester opencode:<model|key>` for the tester), keeping bare `--reviewer opencode` for the deploy.com row (no effort knob, no peak ask). Add `--review-effort high` only for Codex or `--reviewer deepseek`. Use `--reviewer deepseek` (official API) only when the pick prints `agent-deepseek`; in its peak window, ask the user first, then pass `--allow-peak`. Launch a worker directly via `agent-orchestration` only for docs-only S tasks or to fix after `NEEDS-PM`; after a design finding, FIX without precise findings, or FIX after one fix round, run `agent-chain --replace-reviewer <ID> --reviewer R` for Verify and review after the hand fix, without a fix brief. Launch the chain in the foreground (it returns at once); run `agent-chain --wait --all --new` in a background shell after every launch, relaunch and wake (host.md); it watches every non-terminal chain of the repo and prints one line per chain when it wakes (NEEDS-PM, a worker question, a review over target, or any READY; `--new` ignores old terminal records). Parallel tasks are limited by `pm.max_workers` (0 = no cap); for a second task: `agent-task start <ID> --worktree`, launch from that worktree; agent-chain refuses the same quota pool or the same worktree; overlapping Owns only prints a warning.
5. Worker reruns focused Verify (never full suite), leaves changes uncommitted, reports via [report template](templates/report.md). A Verify FAIL that passes standalone is reproduced with the chain env (scope, hostlock, `build/logs/<ID>.verify.log`) before any rerun. PM reads `build/logs/<ID>.chain.md` (`READY` / `NEEDS-PM`), the tester result and the report's Acceptance mapping; no diff reading. A gap becomes a short follow-up brief (finding + acceptance), not a PM code read. On verdict, PM runs `agent-task close <ID>`: records `token_log.md` and scorecard, marks runs closed, prints STATUS line for `STATUS.md`.
6. After Verify and any required review, stage exact owned paths plus the files on the report's `Outside Owns:` line only; never use `git add -A` or broad commit shortcuts. Start the full check with `agent-task check <ID> --detach [--pr]` on the host and wake on `agent-chain --wait --all` (read verdict/red names; log only on red). When the task changes no code (only `*.md`, image/video assets, or `repo.check_ignore_paths` paths against the merge-base, with no Markdown read as test input), the tool skips `repo.check` itself: one `check skipped: no code change` line, exit 0, no record, PR still opens; do not ask the user or run a check for that case (`--force` and `--full` still run it; a missing merge-base or any code path runs it). `split before launch` from `agent-brief lint` is a hint, not a stop: split only by the rules in [briefs.md](briefs.md) § Size before drafting. `agent-task pr <ID>` reuses passing check of same HEAD on clean tree; PM edits require rerun.
7. Send failed CI back to the worker once with `agent-task ci <ID> --route`; `NEEDS-PM` means the PM decides whether to fix the brief or escalate. Read CI only through `agent-task ci <ID>` (open a saved `build/logs/<ID>*.ci.*.txt` only for a named job). User decision needed: call `agent-notify "Decision needed" "<short question>"`. Run `agent-task pr <ID>` (writes a short owner body; `pr.body=full` for the old form); submit findings via `agent-review`; user clears Draft. PM gives verdict; user reviews final PR/MR. Route the user’s `/fix` line comments with `agent-task comments <ID> --fix`; after review, commit, push and run `agent-task comments <ID> --done`; list other comments with `agent-task comments <ID>`.
8. After user merges all PRs/MRs, run `agent-task close <ID>` if open, then `agent-task done <ID>`. Then clean PM state per [reset.md](reset.md) § PM state hygiene. Do not merge, rebase, or manipulate a company flow owned by other people. Continuation/reset per [reset.md](reset.md).

**Reset check (every reply):** at the end of each reply, check whether to reset: context large or compacted, a task or wave closed, the next topic unrelated. At a quiet point after a task closed or its PR opened, reset is mandatory (no new task in this session). If yes, follow [reset.md](reset.md): save decisions to PM state, stop background shells, then end the reply with `Model: Sonnet|Opus — <reason>` and a one-line opening prompt. Always name the model (rule in reset.md); no known next task: name it for STATUS Next's first item.

## UI work

For UI tasks, read [ui.md](ui.md) first: user-approved ui-spec precedes brief.

## Device checks

`Device check: user` is default. Use `agent (<one scripted command>)` only when Acceptance requires an objective number from a device. Listening, appearance, feel are always user checks.

## Reference files

- [host.md](host.md): host contract (Claude Code, Codex CLI) for wait, reset, hooks, tokens.
- [routing.md](routing.md): model routing, quotas, tier escalation, fix routing.
- [review.md](review.md): wave planning, checkpoints, cross-model review, rerun lessons.
- [reset.md](reset.md): session continuation and session reset rules (host.md).
- [briefs.md](briefs.md): acceptance criteria, verify commands, sampling, brief guidance.
- [models.md](models.md): model scorecard, evidence records, gateway fallback.
- [ui.md](ui.md): ui-spec prerequisites, UI contracts, review, component reuse.
- [templates/overlay.md](templates/overlay.md): repo `pm-session` overlay template (facts, commands, overrides, lessons).
