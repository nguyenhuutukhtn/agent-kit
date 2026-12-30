# agent-kit

**A control plane for teams of AI coding agents working on real repositories.** agent-kit turns a written task
brief into a repeatable delivery loop: route work to an agent, verify its changes, review them in a fresh session,
and keep an evidence trail from task to pull request.

<!-- DEMO-GIF: a PM launches a task, a worker tab opens, review sends a fix round, the PR opens. -->

## Results

Measured on 2026-12-30:

| Measure | Result |
| --- | ---: |
| Commits since 2026-10-27 | 1,635 |
| Merged pull requests | 308 |
| Tasks closed through the loop | 201 |
| Tasks closed from 2026-11-10 to 2026-12-28 | 182 |
| First-pass review success | 80% |
| Worker runs | 768 |
| Models used | 15 |
| Prompt tokens processed | 1.66 billion |
| Prompt-cache hit rate | 91% |
| Worker adapters | 7 |
| Shell test suites / Python test modules | 102 / 86 |

The seven adapters are Codex, DeepSeek, Qwen, Claude, OpenCode, Antigravity, and GLM.

## The loop

```mermaid
flowchart LR
    B[Brief] --> R[Route]
    R --> C[Code]
    C --> V[Verify]
    V --> T[Test]
    V --> RV[Review]
    RV -. optional .-> Q[Quality]
    T --> J[Join]
    RV --> J
    Q --> J
    J -->|BLOCK| F[Fix]
    F --> V
    J -->|PASS| K[Check]
    K --> PR[Pull request]
```

Each task starts with a self-contained brief that names owned paths and verification commands. The router selects an
adapter; the worker edits an isolated task worktree; then the chain verifies, tests, and reviews the result. Review
runs in a fresh session. Precise blocking findings return to the worker for a fix round. A passing result proceeds
to the final check and pull request. See [the chain guide](docs/chain.md) and [configuration reference](docs/config.md).

## Quickstart

Requirements: bash 3.2 or newer, git, `uv`, and Python 3.11 or newer. `gh` or `glab` is needed only to open pull
requests or merge requests. To run a real worker, install one of the supported agent CLIs. The fake run needs no
agent CLI. See [installation instructions](docs/install.md).

```sh
git clone <repository-url> agent-kit
cd agent-kit
bash install.sh
export PATH="$HOME/.local/bin:$PATH"
cd /path/to/your-repo
agent-kit init
agent-fake DEMO-1
agent-status DEMO-1
```

`agent-kit init` adds the callback block to `AGENTS.md` and `build/logs/` to `.gitignore`. The fake run exercises
the delivery flow without calling an external agent. The installer also links the PM skills and editor extension.

## Safety model

The safety controls vary by adapter and execution mode; see the [configuration reference](docs/config.md).

- **Filesystem isolation.** Supported writing workers use a bubblewrap jail when available, with Git metadata and
  host toolchains read-only. Workers can write to their own temporary run directory. Some modes use the agent's
  native sandbox or an explicit command allow-list.
- **Network boundaries.** The shared bubblewrap jail does not isolate networking. Codex native sandbox modes block
  network by default unless a repository opts into a mode with broader access. Network checks require an approved,
  pinned command and run in a scrubbed environment.
- **Adapter differences.** Not every adapter has the same sandbox. Unjailed modes rely on their configured command
  restrictions and can write wherever the user can. Review the active adapter and mode before running work.
- **State handling.** PM-side state and log writes refuse planted symlinks and hardlinks. Worker secrets are passed
  through the environment rather than command arguments or logs.

## Limits

- agent-kit runs from a local checkout with a local run registry; it is not a hosted service or multi-user system.
- CLI flags, configuration keys, and record layouts can change and are not a stable public API yet.
- Tested hosts are Linux and stock macOS with bash 3.2. Windows is not supported.
- Third-party agent CLIs and their interfaces change, so adapters need ongoing maintenance.
- Filesystem isolation does not necessarily restrict network access. Results are observational and do not imply
  isolated compute resources.

## License

MIT. See [LICENSE](LICENSE).
