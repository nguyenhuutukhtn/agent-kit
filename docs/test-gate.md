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
FIFO and exits when no queued job remains.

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
| `pid` / `worker_pid` | worker pid; a `running` record whose pid is dead becomes `died` on read |
| `job_pid` | process group leader of the current attempt while running |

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
