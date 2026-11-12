# User preferences

- The user is the product owner/customer and prefers decisions framed around outcomes, cost, and risk.
- Reply in Vietnamese. Keep code, documentation, task briefs, commit text, and technical artifacts in English.
- The user is a former iOS developer whose knowledge is out of date; do not turn implementation briefs into tutorials.
- Prefer runtime performance and a credible commercial path over familiar technology; AI workers write the code.

## Agent routing

- Optimize for quota first: Claude and ChatGPT are monthly subscriptions, DeepSeek is pay-per-use, and Qwen uses a monthly token plan.
- Use expiring subscription quota when it fits; use DeepSeek for economical overflow and cross-model verification.
- Reserve Qwen quota for content work, not code review or tool testing.
- Free `gpt-6-luna` via `agent-codex <ID> --provider luna-relay` (third-party relay).
  User decision 2026-11-10: every repo and workspace (personal and company) may be sent, no per-task ask. Use it up:
  first choice for S/M coding, fix and research runs, ahead of DeepSeek and agy; never review Codex-written code with
  it. Details: pm-core models.md "Gateway fallback". User 2026-11-12: the key formally ended, keep using it until
  its API errors; then remove the route (registry `status = "removed"`) and drop this line.
- The PM chooses models/reviewers, launches workers, and performs reviews autonomously; summarize each launch in one line.
- Cheap tiers may be launched without approval.
- Ask before launch only for expensive tiers such as astra, raised effort, or paid extras.
- Always ask before spawning Claude subagents (Sonnet/Opus via the Agent tool); "sub agent" means agent-kit
  workers (DeepSeek/Codex) by default.
- Route by rework risk, not task size. Loud verification plus an existing pattern favors a cheap tier.
- After a `-fix` caused by the worker missing or breaking the brief, escalate one tier instead of retrying the same route;
  precise review findings keep the tier or drop to low. Also repair the brief guidance that failed.
- Use high review effort only for security, state, or contract changes; otherwise medium.
- Run one coding worker at a time; the next task may start while the previous one is in cross-model review if
  their `Owns` do not overlap. Plan waves and review at dependency/contract checkpoints and wave end.

## Working style

- The PM defines features, writes self-contained briefs, launches workers, and reviews evidence before verdicts.
- Never launch the next task while the current task is still running, awaiting PM review, or in a `-fix`;
  overlap with a cross-model review only when `Owns` are disjoint.
- Stage exact owned paths only; never use `git add -A`, `git commit -a`, or broad path staging.
- The PM may push task branches and `develop` without asking; never push or merge `main`, never merge PRs, no force-push.
- The user handles subjective visual/device checks and reviews/merges the final PR or MR unless a brief says otherwise.
