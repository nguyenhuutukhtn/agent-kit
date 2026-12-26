# agent-kit

**A control plane for running a team of AI coding agents.** One PM agent plans the work, routes each task to the
cheapest model likely to finish it, runs the code through verification and a review by a *different* model family,
and records what every run cost and how good it was. That evidence decides the next routing choice.

<!-- Demo GIF goes here: PM launches a task -> worker tab opens -> cross-family review -> PR. -->

## Why

Coding agents are cheap to start and expensive to trust. Running several of them in practice raises four problems:

- **Cost.** Subscriptions, pay-per-use APIs and token plans have different prices and quota windows. Picking a
  model by habit wastes the cheap quota and burns the expensive one.
- **Quality.** A model reviewing its own family's code tends to miss the same mistakes. Tests written by the same
  worker can pass without checking anything.
- **Safety.** A worker with shell access and network access can read credentials and send them out.
- **Visibility.** Background agents fail silently, loop, or stop to ask a question nobody sees.

agent-kit treats model choice as a measurement problem and the worker as untrusted code.

## How it works

```mermaid
flowchart LR
    U[User / product owner] --> PM[PM agent<br/>Claude Code]
    PM -->|self-contained brief| R[agent-route<br/>model registry]
    R -->|cheapest fit by role,<br/>size, risk, quota| C[agent-chain]
    subgraph C[agent-chain]
        direction LR
        W[Coder worker<br/>sandboxed] --> V[Verify<br/>brief checks]
        V --> X[Cross-family<br/>review]
        X -->|precise findings| F[One routed fix]
    end
    C -->|READY / NEEDS-PM| PM
    PM -->|verdict| PR[GitHub PR /<br/>GitLab MR]
    PM -->|agent-task close| S[(Scorecard<br/>cost + outcome)]
    S --> R
```

1. **Brief.** The PM writes a self-contained task brief with owned paths, acceptance checks and Verify commands.
   A linter flags briefs that should be split before launch.
2. **Route.** `agent-route pick --role coding --size M` reads the model registry (`share/models.toml`) and returns
   the first model that fits the role, task size, risk level, remaining quota and cost class.
3. **Chain.** `agent-chain` runs the coder, re-runs the brief's Verify commands, sends the diff to a reviewer from
   another model family, and routes at most one round of precise findings back to the worker.
4. **Verdict.** The PM reads the chain summary and the evidence, never the worker's report alone, and opens the PR.
5. **Measure.** `agent-task close` records tokens, cache hit rate, wall time and outcome (pass or needed a fix) per
   model. Routing order and per-model token caps are tuned from this record.

## Highlights

**Evaluation-driven routing**
- Model registry with roles, families, cost classes, quota pools, effort and wall-clock caps per task size.
- Cross-family review is enforced: the reviewer must come from a different model family than the coder.
- Every run ends with one normalized `usage:` line (requests, prompt, cached, output, reasoning tokens) across
  all providers, so cost and quality are comparable between models.
- Used on its own development: 110 tasks scored across 14 models, each with cost, outcome and lessons for the
  next brief.

**Workers as untrusted code**
- Writing workers run in a shared filesystem jail (it does not isolate the network; loopback sockets work for tests). `agent-codex` uses Codex's native sandbox with no network by default; a repo can opt a mode in via `sandbox.loopback_modes`, which gives that mode full network including outbound (not loopback-only).
- Network checks (for example a browser test) must be approved by the PM first. Approval snapshots every pinned
  file with a SHA-256 manifest; the worker can only run the snapshot, in a scrubbed environment.
- PM-side tools refuse symlinks and hardlinks planted in log directories; logs are redacted before display.
- Wall-clock caps, loop watchdog and orphan-process cleanup for every run.

**Live supervision**
- A VS Code / Cursor panel opens for each run and streams the worker's session.
- Two-way callback channel: a worker asks with `agent-ask`, the PM answers or corrects it mid-run with
  `agent-tell`, and a stopped run resumes with its session intact.
- A 3D "office" view and a mobile plugin show running agents, quota and pending questions.

**Delivery**
- Task branches, worktrees, GitHub PRs and GitLab Draft MRs, including one task that spans several repositories.
- CI failures are summarized and routed back to the worker once before the PM steps in.

**Engineering**
- Bash 3.2 compatible (stock macOS) and Linux; Python 3 and plain JavaScript, no framework.
- 50+ test suites using real recorded agent sessions as fixtures; the PM mutation-checks worker-written tests.

## Supported agents

| Launcher | Agent | Typical use |
| --- | --- | --- |
| `agent-codex` | OpenAI Codex CLI | coding, review |
| `agent-deepseek` | DeepSeek (DeepCode CLI) | economical coding, cross-model review |
| `agent-agy` | Google Antigravity CLI (Gemini) | small coding tasks, docs review |
| `agent-claude` | Claude Code | review, coding |
| `agent-qwen`, `agent-glm`, `agent-opencode` | Qwen, GLM, OpenCode | content work, auxiliary review |

Any OpenAI-compatible endpoint can be added as a provider profile; its key reaches the worker through the
environment only, never through argv or logs.

## Quick start

Requirements: bash, git, Python 3, and at least one of the agent CLIs above. `gh` or `glab` for PRs.

```bash
bash install.sh              # CLIs to ~/.local/bin, editor extension, PM skills
cd your-repo && agent-kit init
agent-fake DEMO-1            # 15-second fake worker, no quota: watch the panel open
agent-route pick --role coding --size S
```

Then start a Claude Code session in the repository and ask it to act as PM.

## Documentation

- [Command reference](docs/commands.md)
- [Repository configuration](docs/config.md)
- [PM process](skill/pm-core/SKILL.md) and [worker orchestration](skill/agent-orchestration/SKILL.md)
- [Model scorecard](skill/pm-core/models.md): per-task evidence behind the routing order

## Tests

```bash
bash test/all.sh             # AGENT_TEST_JOBS=N to change parallelism (default 2)
```

## Status

Personal project, used daily to build itself and other repositories. Interfaces may change.
