# Waves, checkpoints and review

## Waves and checkpoints

Plan three to six ordered tasks in a WAVE file created from [the wave template](templates/wave.md). Each task
names `Owns`, `Depends on`, and `Checkpoint after`. Run one coding worker at a time so ownership, monitoring, and quota
deltas stay clear. Exception: once the PM has reviewed task N and only its cross-model review is pending, task N+1
may start if its `Owns` is disjoint from N's; a FIX verdict on N is handled before N+1 is reviewed.

Checkpoint immediately after a contract or schema change and after any task that later work depends on; also
checkpoint at wave end. At a checkpoint:

1. Use Codex in a fresh session on a different suitable tier from the author when allowed and quota permits.
2. Use DeepSeek as the final worker reviewer when it is in `agents.allowed`. In a DeepSeek peak window, ask the user before a high-effort review (then pass `--allow-peak`); any low-effort review uses the next allowed reviewer from `agent-route pick --role review`.
3. PM reruns each brief's Verify, runs the repository check once for the whole checkpoint, maps every Acceptance
   bullet to a test or other evidence, reads risk hunks, and decides pass or fix. Reviewer order skips any
   unavailable or disallowed reviewer.

At checkpoints, review the worker report and `git diff --stat` before opening risk hunks. Review risky changes directly: state/timing, deletion, money-bearing operations, secrets, and contracts. Silent
output is not proof; checks must establish that the intended tests actually ran. PM-authored fixes receive the
same review. Post findings according to `review.post`.

Reviewer prompts carry the user's signed decisions and say "do not propose against these"; user decisions win over
reviewer preferences. Research and review prompts point at the task worktree, or at `git show origin/<base>:<path>`,
never at a stale main checkout.

## Lessons that cost reruns

- Watch every detached run by registry status, never by pid; a detached launch sends no exit notification. Pair it with
  `agent-status <ID> --wait` run in the background (host.md): it wakes the PM when the worker ends or asks.
- After any PM inline edit, rerun the full Verify. Confirm the one or two load-bearing claims of a research or review
  finding in the code before it drives a decision.
- A read-only reviewer cannot write files: ask for the review in its final message and save it under the reports dir.
- Check both the short and weekly quota windows; with a precise spec, run at medium effort.
