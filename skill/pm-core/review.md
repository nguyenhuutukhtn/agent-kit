# Waves, checkpoints and review

## Main flow: tester, smoke, quality round (user 2026-12-21, all repos)

- Every M/L task and every state/contract/security/money task gets an independent tester in parallel with the coder:
  a fresh session (cheapest free route) that reads only the brief, writes acceptance tests or scenarios in its own
  Owns (never the coder's files), then runs them on the coder's branch after the chain is READY. S tasks skip it.
- After READY, one real smoke run where the repo has one (a real worker run, a dev deploy + e2e, a CLI run); UI tasks
  add screenshots for the user.
- The PM does not read diffs. Risky changes get a high-effort different-family chain reviewer instead. Tester or smoke
  failures go back as a short follow-up brief (finding + acceptance).
- Wave end: one code-quality review by a different family over the whole wave diff (duplication, extensibility, dead
  code, stale comments, test gaps); its findings become follow-up briefs.

## Waves and checkpoints

Plan three to six ordered tasks in a WAVE file created from [the wave template](templates/wave.md). Each task
names `Owns`, `Depends on`, and `Checkpoint after`. Run every task whose dependencies are met at once; overlapping `Owns` only prints a warning (merge conflicts are resolved by the chain's rebase stage with a worker; the PM never resolves conflicts by hand), while a dependency or a pool limit serializes tasks.

Checkpoint immediately after a contract or schema change and after any task that later work depends on; also
checkpoint at wave end. At a checkpoint:

1. Use Codex in a fresh session on a different suitable tier from the author when allowed and quota permits.
2. Take the final worker reviewer from `agent-route pick --role review --risk high` and launch it per [routing.md](routing.md) § Model per task.
3. PM reruns each brief's Verify, runs the repository check once for the whole checkpoint, checks that every Acceptance
   bullet maps to a test or other evidence (report + tester), and decides pass or fix. Reviewer order skips any
   unavailable or disallowed reviewer.

At checkpoints, read the worker report, tester result and `git diff --stat`; risky changes (state/timing, deletion, money, secrets, contracts) are covered by the high-effort reviewer, not by PM diff reading. Silent
output is not proof; checks must establish that the intended tests actually ran. PM-authored fixes receive the
same review. Post findings according to `review.post`.

Reviewer prompts carry the user's signed decisions and say "do not propose against these"; user decisions win over
reviewer preferences. Research and review prompts point at the task worktree, or at `git show origin/<base>:<path>`,
never at a stale main checkout.

## Lessons that cost reruns

- Watch every detached run by registry status, never by pid; a detached launch sends no exit notification. Pair it with
  `agent-status <ID> --wait` run in the background (host.md): it wakes the PM when the worker ends or asks.
- Wall-time rules (AK-wait-all took 7h15m):
  1. Every worker is watched: fix rounds run via `agent-chain --rerun --from code` or get a background completion wait; no unwatched side worker.
  2. Main is frozen inside a wave: shared-rule changes (guards, baselines, fixtures) land at wave start; no task stacks on an unmerged branch; at wave start catch up every running branch once.
  3. At most 2 test-heavy chains per host (plus docs/research tasks) until the queued test gate exists.
  4. Wall-time cap per task: S ~1.5h, M ~3h, L ~5h. Past the cap stop fix rounds and decide: cut scope, ship with a deferred list, or escalate tier; one line in build/pm-user-questions.md.
- After any PM inline edit, rerun the full Verify. Confirm the one or two load-bearing claims of a research or review
  finding in the code before it drives a decision.
- A read-only reviewer cannot write files: ask for the review in its final message and save it under the reports dir.
- Check both the short and weekly quota windows; with a precise spec, run at medium effort.

## Chain review severity

The chain reviewer grades each finding `BLOCK`, `SHOULD` or `NOTE`; only BLOCK findings start a fix round. Fix-round triage (user 2026-12-29): every round fixes all findings that can be fixed now (BLOCK plus in-scope SHOULD/NOTE: inside Owns, few lines, near the changed code); rounds continue while the BLOCK count strictly drops, cap 3 (`[chain] max_fix_rounds`), else NEEDS-PM. A review with a BLOCK sends its SHOULD and NOTE findings into the same fix round, also after the cap; a review without a BLOCK passes and its SHOULD/NOTE are noted for later (user 2026-12-30): personal repos in `docs/followups.md` (task ID, `path:line`), team repos as one "Known, deferred: <reason>" summary comment on the MR (no backlog file in company repos). Debt-sweep tasks run during idle or QC-wait time on their own branch; never push to a branch under QC. Triage `NEEDS-PM: BLOCK after N fix rounds` and `NEEDS-PM: fix rounds diverging` from the summary tables (finding, level, round first seen; round, diff lines, BLOCK count, findings by file) and read code only for findings that keep recurring.

## Detached checks and PM hygiene

- Start every full check with `agent-task check <ID> --detach [--pr]` (survives a session reset; status via `agent-chain --wait --all`, exit 0 pass, 8 fail, 9 died). A no-code-change task (docs `*.md`, image/video assets or `repo.check_ignore_paths` only against the merge-base) skips `repo.check` itself with one `check skipped: no code change` line (exit 0, no record, PR still opens); do not run a full check for it. Never write ad-hoc wait loops; use `agent-chain --wait`.
- On session start, reconcile every "running" item in the handoff with its live status and rerun the dead ones.
- Resolve merge conflicts per hunk, never by taking a whole file side.
- Briefs keep extra report rows (measurements) out of the Output|Evidence table; the acceptance gate counts rows.
- A task that adds a lint/format/type tool over the codebase records legacy debt in config or baselines and never edits legacy files.
- PM corrections go into the brief before a rerun, not only via `agent-tell`.
