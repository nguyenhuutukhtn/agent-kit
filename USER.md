# User preferences

- The user is the product owner/customer and prefers decisions framed around outcomes, cost, and risk.
- Reply in Vietnamese. Keep code, documentation, task briefs, commit text, and technical artifacts in English.
- The user is a former iOS developer whose knowledge is out of date; do not turn implementation briefs into tutorials.
- Prefer runtime performance and a credible commercial path over familiar technology; AI workers write the code.

## Agent routing

- Optimize for quota first: Claude and ChatGPT are monthly subscriptions, DeepSeek is pay-per-use, and Qwen uses a monthly token plan.
- Use expiring subscription quota when it fits; use DeepSeek for economical overflow and verification.
- Reserve Qwen quota for content work, not code review or tool testing.
- Routing order, caps and temporary routes live in the model registry: run `agent-route pick --role R --size S|M|L`;
  dated user decisions go in `~/.config/agent-kit/models.toml`.
- The PM chooses models/reviewers and launches coding tasks through `agent-chain` (coder, Verify, fresh-session review)
  autonomously, then gives the verdict from the chain summary; summarize each launch in one line.
- Cheap tiers may be launched without approval.
- Model choice is approved once per batch, not per task (user 2026-12-21): after intake the PM shows one plan table
  (task, size, risk, FE/BE coder, reviewer, parallel groups); the user accepts or edits it. Ask per task only for
  expensive tiers, a deviation from the route table, or a high-risk change.
- Ask before launch only for expensive tiers such as astra, raised effort, or paid extras.
- Always ask before spawning Sonnet/Opus subagents via the Agent tool; Haiku subagents need no approval (user
  2026-12-21: cheap); "sub agent" means agent-kit
  workers (DeepSeek/Codex) by default.
- Route by rework risk, not task size. Loud verification plus an existing pattern favors a cheap tier.
- After a `-fix` caused by the worker missing or breaking the brief, escalate one tier instead of retrying the same route;
  precise review findings keep the tier or drop to low. Also repair the brief guidance that failed.
- Review independence = a fresh session that does not share the coder's context; the same model family is fine
  (user 2026-12-21). A different-family reviewer is required only for security, money, state or contract changes
  and for the wave-end quality review.
- Use high review effort only for security, state, or contract changes; otherwise low (the chain default).
- Run independent tasks in parallel, but at most 2 test-heavy chains per host at once until a queued test gate exists
  (user 2026-12-25); only a dependency serializes tasks (user 2026-12-31: overlapping `Owns` runs in parallel; rebase resolves conflicts). Review at dependency/contract checkpoints and
  wave end.
- A review with a BLOCK gets a fix round that also fixes its SHOULD and NOTE findings; a review without a BLOCK
  passes and its SHOULD/NOTE go to follow-ups for later. Long runs that end bug-free are fine (user 2026-12-30).
- S/M low-risk tasks use the quick lane: one Sonnet session (ask first) implements and self-tests, then one review; the full chain
  is for high-risk tasks (user 2026-12-25).
- Main flow for every agent-kit repo (user 2026-12-21): the PM spends tokens on clarifying input with the user and on
  acceptance criteria, not on reading code or diffs. Briefs are Input/Output, not step-by-step file instructions;
  workers verify themselves against the acceptance; an independent tester (M/L and risky tasks), a smoke run and a
  wave-end quality review replace PM diff review.
- Stage exact owned paths only; never use `git add -A`, `git commit -a`, or broad path staging.
- The PM may push task branches and `develop` without asking; never push or merge `main`, never merge PRs, no force-push.
- The user handles subjective visual/device checks and reviews/merges the final PR or MR unless a brief says otherwise.

## Where knowledge lives

- Project logic, state, plans, backlog, decisions, investigation results and dated rechecks go in the project's
  repo files (`AGENTS.md`, `docs/STATUS.md`, `docs/`), not in Claude memory.
- Claude memory keeps only what no repo holds: the user's working preferences and corrections, and machine/account
  facts outside repos. Never copy rules that live in USER.md, `models.toml` or repo docs into memory.
- When asked to "remember" project logic, write it to the repo file that owns it and say where.
