# Routing and model selection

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

Gateway fallback (Codex quota low): see "Gateway fallback" in [the model scorecard](models.md).

Use a cheap tier only when verification fails loudly, no state/timing/contract/new-interface risk exists, and a
known pattern can be copied. Otherwise start higher. Every brief records worker, model, effort, and session choice.

Cap each run with `--minutes` by task size: S=20, M=45, L=90. Exception (user decision): every DeepSeek run, review included,
uses `--minutes` above 60 (e.g. 75); see [models.md](models.md).

## Fixes and escalation

A `-fix` means the brief also failed: identify the missing expected value, real-path check, fixture, or constraint
and repair the reusable brief guidance. Escalate one tier only when the worker missed or broke what the brief
asked; when review findings are precise and name the fix, keep the tier or drop to low. Review effort is high only
for security, state, or contract changes; otherwise medium.

Precise `path:line` findings with a named fix go through `agent-review --route <ID> <findings-file>` and keep the
tier. A design decision or tier escalation goes through a PM `-fix` brief instead.

Early quit escalation: a worker that ends twice with `partial` while checks are red escalates one tier, not after
six runs. An L task starts on the stronger cheap setting or is split into M tasks.
