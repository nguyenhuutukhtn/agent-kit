# PM Host Contract

A PM host must provide: shell, file edit, long wait that wakes the PM, ask the user, no self-spawned subagents, guarded reads, PM token logging.

Base branch policy: PM may checkout <base> and ff-pull it (start runs the ff-pull); never commit, push or merge <base> (PR merges are the user's).

| PM Need | Claude Code | Codex CLI |
| --- | --- | --- |
| Shell | Bash tool | shell tool |
| File edit | File editing tools | File editing tools |
| Wait / wake-up | launch `agent-chain <ID> --detach ...` in the foreground, then run `agent-chain --wait --all --new` after every launch and wake (or `agent-wait <ID>` for a direct run or chain) in a background shell (`run_in_background`) | `agent-chain --wait --all --new --minutes N` / `agent-status <ID> --wait` in the foreground shell with N below the host shell-call timeout; rerun the wait when it returns without a state change; Paseo heartbeat only for wake-up after the session ends (`PASEO_AGENT_ID=<id> paseo heartbeat create --max-runs N`) |
| Ask user | Plain reply | Plain reply plus `agent-notify` |
| Reset | `/clear` or new session | End the session and start a new `codex` session (no `/clear`) |
| Subagents | Never self-spawn; CLI orchestration (`agent-chain`) | Never use Codex subagent/spawn tools; CLI orchestration only |
| Guarded reads | `agent-kit install-hooks` | `agent-kit install-hooks --codex` (user trusts the hook once) |
| PM guard | `agent-kit install-hooks` warns about context and polling; never blocks | — |
| PM token logging | Claude transcripts | `agent-task close` reads `~/.codex/sessions` (non-`exec` sessions in the repo) |

For both hosts, `agent-chain --wait` exit 5 means a review crossed its soft target during this wait. Read the elapsed time and last activity, then replace the reviewer using the printed command or keep waiting. Exit 6 (NEEDS-PM) and exit 4 (question) take precedence.

After every launch and every wake, run `agent-chain --wait --all --new` in the background: it watches every chain of the repo and prints each chain's state when it wakes, so no chain sits in NEEDS-PM unnoticed. The Stop hook reminds you when chains run with no wait alive.
