# Safety model and limits

The safety controls vary by adapter and execution mode; see the [configuration reference](config.md).

## Safety model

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
