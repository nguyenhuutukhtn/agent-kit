# Idle full test gate

`agent-task gate <ID> [--force]` queues the full test run for the current clean task worktree and returns
immediately. It prints one line:

- `gate queued <key8>`: a job was added to the queue.
- `gate attached <key8>`: the same key is already queued or running.
- `gate reused <key8>`: a green record already exists for the key.
- `gate refused: <reason>`: exit 2; a dirty tree is refused (also with `--force`).
- `gate <state> <key8>`: the last job for the key ended `fail`, `starved` or `died`; exit 0 and no new
  job is created until `--force` is given.

The key is the existing `pipeline.py check-key` hash of the repository, the merge-base with
`origin/<base_branch>`, the full-run command (`AGENT_TEST_ALL=1 <repo.check>`) and the non-ignored files
of the clean tree. A job for the same key is deduplicated in the queue.

## Queue and idle worker

Queue state and records live under `${AGENT_RUNS_DIR:-~/.agent-runs}/test-gate/` (host-wide, shared by all
repos). If no worker holds `test-gate/worker.lock`, `gate` spawns a detached worker. The worker takes jobs
FIFO and exits when no queued job remains. Before exiting, the worker stops its pending reporter, re-checks
the queue, releases `worker.lock`, and re-checks the queue once more (re-acquiring `worker.lock` if needed)
so a job enqueued during shutdown is never left `queued` with no worker alive.

Before starting a job the worker requires host idle: the `heavy` hostlock is free, there is no live
non-`selftest` ticket in `locks/heavy.queue/`, and the 1-minute load average is at most `0.5 * CPU count`
on two consecutive samples. The predicate is re-checked immediately before starting.

The job runs the full command under `lib/hostlock.py run heavy` in `selftest` class with the prefix
`nice -n 10` (plus `ionice -c3` when `ionice` is available), in a new session/process group, in a
temporary detached worktree at the job sha. The temporary worktree is removed after each attempt. The
log is written to `build/logs/<ID>.gate.txt` in the original repo. A green job writes the unchanged plain
reuse record (`pass YYYY-MM-DD`) under both its gate key and the `repo.check` key (same base), so
`agent-task check` and `agent-task pr` reuse it. Only a green job writes a reuse record; failed, starved or
died jobs remove any reuse record for their key.

The worker polls `locks/heavy.queue/` at most every 5 s. When a live ticket of any class other than
`selftest` appears, it sends SIGTERM then SIGKILL (after 10 s) to the job's process group, removes its
temporary worktree and requeues the job at the head of the queue. Each yield increments `yields`; a job
yielded 3 times ends `starved` and needs `--force` to be queued again.

## States and record

Each key has one JSON sidecar `test-gate/<key>.json`:

| field | meaning |
|---|---|
| `state` | `queued`, `running`, `pass`, `fail`, `starved` or `died` |
| `id` (and `ID`) | task ID |
| `repo` | job repo git common dir (never the temporary worktree) |
| `worktree` | original repo worktree used for the log |
| `sha` | HEAD commit the job runs at |
| `tree` | git tree hash of `sha` (`git rev-parse <sha>^{tree}`); first 8 chars appear as `<tree8>` |
| `base` / `base_branch` | merge-base sha with `origin/<base_branch>` and the base branch name |
| `key` / `tree_key` | queue key (check-key with the full-run command) |
| `check_key` | reuse key for plain `repo.check` (same base and tree) |
| `command` / `check_command` | full command (`AGENT_TEST_ALL=1 <repo.check>`) and `repo.check` |
| `enqueued`, `started`, `ended` | ISO timestamps |
| `duration` | seconds of the last attempt |
| `hostlock_wait` | seconds waited for the `heavy` hostlock (from `AGENT_HOSTLOCK_STATUS`) |
| `yields` | number of yield/requeue cycles |
| `exit_code` | command exit code (128 + signal when killed by a signal) |
| `log` | path of `build/logs/<ID>.gate.txt` |
| `failing` | failing suite/test names parsed from the log |
| `error` | internal error text for a failed attempt or a died record |
| `pr` | PR URL or branch the report updated, or `none` when the task branch has no PR |
| `report_error` | last reporting failure (PR or pipeline); never changes the gate state |
| `pid` / `worker_pid` | worker pid; a `running` record whose pid is dead becomes `died` on read |
| `job_pid` | process group leader of the current attempt while running |

## Reports

Every state change (`queued`, `running`, `pass`, `fail`, `starved`, `died`) updates the PR body block
for the task branch (`<repo.branch_prefix><ID>`, default `task/<ID>`) and the `full-gate` pipeline stage
for the task ID. Reporting is serialized per task and newest wins: when a newer tree is enqueued for a
task, an older job finishing later keeps its own record result without replacing the newer job's PR block
or `full-gate` stage.

The PR block is delimited by `<!-- agent-kit:full-gate -->` and `<!-- /agent-kit:full-gate -->` and is
replaced in place on every update; a PR body without the block gets it appended once and all other body
text stays unchanged:

```text
<!-- agent-kit:full-gate -->
Full gate: PENDING|RUNNING|GREEN|RED|STARVED|DIED <sha8> <tree8> <ISO date> <duration or -> <log path>
<!-- /agent-kit:full-gate -->
```

`<sha8>` is the first 8 chars of `sha` and `<tree8>` is the first 8 chars of the git tree hash `tree` (not
the composite `key`). A `RED` block lists up to 10 failing test/suite names from `failing`, one per line,
followed by `... +N more` when more exist. A `RED` or `DIED` report with no parsed failing names shows
`(no failing names: <reason>)`. The PR is updated through `lib/forge-github.sh`; when `repo.forge` is not
`github`, `agent-task gate` prints `forge unsupported` once on stderr for that repo, the gate record sets
`pr: none` and `report_error: forge unsupported`, and wait/status output appends `(forge unsupported)`.
When the task branch has no PR it is skipped quietly with `pr: none`. Reporting failures (gh down, no auth)
never change the gate result and are stored in `report_error`.

The Paseo pipeline stage `full-gate` uses the existing statuses and carries `log` and `key` fields:

| gate state | stage status | reason |
|---|---|---|
| `queued` | `pending` | - |
| `running` | `running` | - |
| `pass` | `pass` | - |
| `fail` / `starved` / `died` | `fail` | gate state (`fail`, `starved`, `died`) |

`full-gate` is not in the default `STAGES`; the stage is created only when a gate job is enqueued. A
pipeline without a gate is unchanged, and old pipeline files without the stage still load.

## Waiting

`agent-chain --wait --all` and `agent-chain --wait <ID>` also read `test-gate/` records and wake on
`pass`, `fail`, `starved` and `died`, printing one line:

```
gate <ID> <state> <duration>s <log>
```

Exit codes: `pass` 0, `fail` 8, `died` 9, `starved` 10 (unchanged: `agent-chain` waits the same way for
detached `checks/` records).

## Test knobs

Environment variables used by tests and tuning:

- `AGENT_GATE_SAMPLE_SECONDS` (default 10): interval between the two idle load samples.
- `AGENT_GATE_POLL_SECONDS` (default 5, capped at 5): yield watch interval while a job runs.
- `AGENT_GATE_KILL_GRACE_SECONDS` (default 10): wait between SIGTERM and SIGKILL on yield.
- `AGENT_GATE_LOADAVG` / `AGENT_GATE_CPUS`: override the load average and CPU count for deterministic tests.
