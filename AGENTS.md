# Worker notes (agent-kit)

A PM session (pm-core loaded) follows pm-core; of these notes only the test, bash 3.2 and `timeout` rules apply to it.

- Tests: `bash test/snapshot.sh && bash test/tokencap.sh && NODE_OPTIONS=--max-old-space-size=2048 node --test test/*.test.js && bash test/run.sh && bash test/prcomments.sh && bash test/ci.sh && bash test/forge.sh && bash test/cache.sh && bash test/task-ws.sh && bash test/gitlab.sh && bash test/claude.sh && bash test/chain.sh && bash test/brief-lint.sh && bash test/agy-accounts.sh && bash test/agy-edit-only.sh && bash test/agy-status.sh && bash test/close.sh && bash test/redact.sh && bash test/lifecycle.sh && bash test/models.sh && bash test/quota.sh && bash test/statusline.sh && bash test/addendum.sh && bash test/codex-proxy.sh && bash test/init-block.sh`. Each must finish within 60 s, except `test/run.sh` (about 120 s on the host: roughly 330 launcher runs at 0.4 s each); a worker's sandbox cannot run it fully, so the PM runs it once on the host.
- Shell scripts must run on bash 3.2 (macOS): no associative arrays, `mapfile`, `${x,,}`, or `|&`.
  Under `set -u`, expand a possibly empty array as `${a[@]+"${a[@]}"}`.
- Do not use `timeout` (absent on macOS); use the existing patterns in `bin/agent-run` and `test/run.sh`.
- Never edit `~/.claude`, `~/.codex`, `~/.deepcode`, or other files outside this repo.
- Leave changes uncommitted and write the brief's report at task end. Do not edit `docs/STATUS.md` or
  `docs/token_log.md`: the PM runs `agent-task close <ID>`, which records usage and prints the STATUS line.

<!-- agent-kit -->
## Worker callback channel (agent-kit)

If you were launched by `agent-codex` / `agent-deepseek` / `agent-qwen` with a run ID:
- Before each major step run: `agent-ask <ID> --inbox` (new notes = instructions from the PM).
- Missing information? Run: `agent-ask <ID> "<question>"` and use its answer instead of guessing.
- After `agent-ask`, keep working on other steps; do not end the run because a question is open.
<!-- /agent-kit -->
