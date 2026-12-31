# agent-kit

**A control plane for teams of AI coding agents: brief in, verified and reviewed pull request out.**

![tasks closed: 201](docs/assets/badge-tasks.svg) ![merged PRs: 308](docs/assets/badge-prs.svg) ![bash 3.2 or newer](docs/assets/badge-bash.svg) ![license: MIT](docs/assets/badge-license.svg)

| 868 | 308 | 201 | 80% | 7 |
| :---: | :---: | :---: | :---: | :---: |
| commits since 2026-10-27 | merged pull requests | tasks closed through the loop | first-pass review success | worker adapters |

<p align="center">
  <img src="docs/assets/demo.gif" alt="A task launched from the terminal and followed on a phone" width="800"><br>
  <em>A real task: launched from the terminal, followed and answered from a phone.</em>
</p>

Measured on 2026-12-30. Full table: [results](docs/results.md).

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

Review runs in a fresh session; blocking findings return to the worker for a fix round. Details: [the chain guide](docs/chain.md), [configuration reference](docs/config.md), [loop in words](docs/results.md#the-loop-in-words).

## Quickstart

Requirements: bash 3.2+, git, `uv`, Python 3.11+. `gh` or `glab` only to open pull requests. The fake run needs no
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

## Safety and limits

Workers run in an isolated task worktree, with a bubblewrap jail where available. Isolation differs by adapter and
mode, and the jail does not isolate networking. agent-kit is a local tool, not a hosted service; interfaces are not a
stable public API; Linux and macOS (bash 3.2) are tested, Windows is not. Full detail: [safety model and limits](docs/safety.md).

## Watch the agents work

<p align="center">
  <img src="docs/assets/office3d.gif" alt="3D office view of agents working on tasks" width="640"><br>
  <em>Optional 3D office view of running agents. Demo data.</em>
</p>

## License

MIT. See [LICENSE](LICENSE).
