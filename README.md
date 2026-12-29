# agent-kit

**A control plane for running a team of AI coding agents on real repositories.** One PM agent writes task briefs,
routes each task to a model, runs the code through a fixed chain of verification and fresh-session review, and
records what every run cost and whether it closed clean. For a developer or small team that wants several coding
agents working on the same codebase with a written evidence trail; not a hosted service.

<!-- DEMO-GIF: a PM launches a task, a worker tab opens, review sends a fix round, the PR opens. -->

## Metrics

All numbers below come from [docs/metrics.md](docs/metrics.md), recomputed from the
[scorecard](docs/scorecard.jsonl) for records dated up to `2026-12-28` with the fixed cutoff command given there.
The [token log](docs/token_log.md) is the per-task ledger behind the scorecard.

| Metric | Value |
| --- | --- |
| Tasks closed | 182 |
| Date range | 2026-11-10 to 2026-12-28 |
| Worker runs | 768 |
| Distinct model names | 15 (31 runs had no model name) |
| Closed pass / fix | 146 (80.2%) / 36 (19.8%) |
| Prompt tokens | 1,657,218,352 |
| Cached share | 91.2% (1,511,386,083 cached tokens) |
| Output tokens | 20,982,511 |

The published PM state is the evidence for the loop: [scorecard](docs/scorecard.jsonl),
[token log](docs/token_log.md), [task briefs](docs/tasks), [status](docs/STATUS.md) and
[reports](docs/reports).

## The loop

```mermaid
flowchart LR
    B[Brief] --> R[Route]
    R --> C[code]
    C --> V[verify]
    V --> T[test]
    V --> RV[review]
    RV -. quality.enabled .-> Q[quality]
    T --> J[join]
    RV --> J
    Q --> J
    J -->|precise BLOCK findings| F[fix]
    F --> V
    J -->|PASS| K[check]
    K --> PR[pr]
    J -->|FAIL or NEEDS-PM| VD[verdict]
    PR --> VD
    VD --> S[scorecard]
    S --> L[routing and brief rules]
    L --> B
```

The chain stages are the ones in [docs/chain.md](docs/chain.md): `code`, `verify`, `test`, `review`, optional
`quality`, `join`, `check`, `pr`.

- **Brief and route.** The PM writes a self-contained brief with owned paths, checks and Verify commands, then
  `agent-route pick` chooses a model from the registry in [share/models.toml](share/models.toml) by role, size,
  risk, quota and cost class.
- **Code and verify.** A worker edits the task worktree; `verify` reruns the brief's Verify commands. `test` runs a
  separate tester for `Size: M`/`L` or `Risk: high` briefs and is skipped for simple `Size: S` tasks.
- **Review and fix.** `review` runs in a fresh session that does not share the coder's context. A different model
  family is required only for security, money, state and contract changes and for the wave-end `quality` review.
  Precise `BLOCK` findings go back to the worker as a fix round; `chain.max_fix_rounds` sets the limit (default 1,
  allowed 1-2, [docs/config.md](docs/config.md)). Quality is opt-in per repository and runs a fresh-session
  reviewer.
- **Verdict, scorecard, rules.** The PM reads the chain summary and the evidence, gives the verdict and opens the
  PR or Draft MR. `agent-task close` records tokens and the pass/fix result in the scorecard; routing order and
  brief rules are adjusted from that record.

## Quickstart (5 minutes)

Requirements: bash 3.2 or newer, git, `uv`, and Python 3.11 or newer (`install.sh` builds an isolated release
venv with `uv`, and asks `uv` for Python 3.11+ when the system Python is older). `gh` or `glab` is needed only to
open PRs/MRs. Real workers need an installed agent CLI (Codex, DeepSeek/DeepCode, Claude Code, Antigravity/Gemini,
OpenCode, Qwen or GLM) and its credentials or quota; the fake run below needs none. See
[docs/install.md](docs/install.md).

```sh
cd agent-kit                  # a clone of this repository
bash install.sh               # immutable release under $AGENT_KIT_HOME, wrappers in ~/.local/bin
export PATH="$HOME/.local/bin:$PATH"
cd /path/to/your-repo         # any git repository
agent-kit init                # adds the callback block to AGENTS.md and build/logs/ to .gitignore
agent-fake DEMO-1             # ~15 s fake worker run, no model quota or account
agent-status DEMO-1           # prints the finished run record
```

The installer also links the PM skills and copies the VS Code/Cursor extension, so in an open editor window the
fake run opens its panel; the terminal shows the run ID, log path and exit status either way.

## Safety model

Statements here are backed by [docs/config.md](docs/config.md).

- **Shared filesystem jail.** Writing workers that request it use a bubblewrap jail: Codex writing workers without
  cache flags, DeepSeek/GLM, Qwen, agy file-token accounts, opencode review shells and jailed Claude/codex runs.
  The jail keeps Git metadata and host toolchains read-only; the worker can read the run registry but write only
  its own temporary run directory.
- **Network stays open in the shared jail.** The bwrap jails do not unshare the network, so agy, opencode,
  DeepSeek, Qwen, GLM and jailed Claude/codex runs share the host network and outbound is open. Loopback sockets
  work for tests; this is not a network sandbox.
- **Codex native sandbox.** Codex writing workers use the shared jail with full access when available and fall
  back to the native workspace-write sandbox; read-only and cache-flag runs use the native sandbox, which blocks
  network access by default. A repository can opt a cache mode in via `sandbox.loopback_modes`; that opens full
  network including outbound, not loopback-only.
- **What is not jailed.** Unjailed `agent-agy` runs get no `agy --sandbox`; they rely on the command allow-list
  and can write anywhere the user can. `agent-claude` review is read-only git and `agent-ask`; `agent-claude` coding
  uses the jail when available and falls back to Claude Code's own sandbox otherwise (including off Linux;
  loopback there is not verified). OpenCode edit/webfetch are denied and its review shell fails closed if the jail
  cannot start.
- **Network checks.** A worker cannot open a browser or run a network check on its own. The PM approves a declared
  `sandbox.net_checks` command; approval snapshots every pinned file with a SHA-256 manifest and the worker can
  only ask `agent-netcheck` to run that snapshot in a scrubbed environment. Approved code can still read absolute
  paths the user can read, so the PM reviews pinned files and residual risks.
- **Log and state handling.** PM-side state and log writes use no-follow descriptors, so planted symlinks and
  hardlinks in log directories are refused; worker secrets reach the worker through the environment, never argv
  or logs.

## Limits and roadmap

Current limits:

- Single-user tool: one PM session on a local checkout and local run registry; no hosted service or multi-user
  isolation.
- Interfaces may change: CLI flags, configuration keys and record layouts are not yet a stable public API.
- Tested hosts are Linux and stock macOS (bash 3.2); Windows is not supported.
- Third-party agent CLIs, their flags and their quota windows change often, so provider adapters need upkeep.
- The sandbox limits filesystem writes, not network access; unjailed `agent-agy` runs can write anywhere the user
  can, and the metrics are observational with no control group.

Roadmap, by outcome:

- A faster full test gate: slow end-to-end suites are replaced by unit tests that cover the same scenarios, with a
  few smoke runs kept per flow.
- Per-model concurrency limits stop parallel chains from oversubscribing a quota pool.
- Branch naming becomes configurable per repository for ticket and feature conventions.

## License

MIT. See [LICENSE](LICENSE).
