# Worker notes (agent-kit)

A PM session (pm-core loaded) follows pm-core; of these notes only the test, bash 3.2 and `timeout` rules apply to it.

- Tests: `bash test/all.sh` (default 2 jobs; set `AGENT_TEST_JOBS` to change it; `AGENT_TEST_ALL=1` forces the full list when `AGENT_TASK_BASE` is set). Each suite must finish within 60 s, except `test/run.sh` (about 120 s on the host) and the `test/chain-*.sh` suites (several minutes each; run one case with `CHAIN_CASE`); a worker's sandbox cannot run the full check, so the PM runs it once on the host.
- Unit tests live in `agentkit/tests/` and run through pytest (`unittest` classes are collected too): `bash test/unit.sh` (about 1 minute; longer on a busy host).
- CLI contract snapshots (`bin/agent-*` help/exit codes, `run.json`/`pipeline.json` field types) are in `test/contract/`; check with `bash test/contract.sh`, regenerate with `AGENT_CONTRACT_UPDATE=1 bash test/contract.sh`.
- `test/all.sh` writes per-suite timing to the `TIMING <file>` path it prints (`name<TAB>seconds<TAB>pass|fail`) and lists the 10 slowest.
- Chain tests are split by topic into `test/chain-*.sh` (shared fixture `test/chain-lib.sh`), each with its own state, so one can run alone and `test/all.sh` runs them in parallel (`AGENT_TEST_JOBS=4`). Run one case or a name pattern with `CHAIN_CASE='<glob>' bash test/chain-<topic>.sh` (matches the case names, parameterized ones expanded, e.g. `CHAIN_CASE='stop chain'`; a pattern matching no case in that suite exits 3). A new chain case must wait on its condition, not on a fixed sleep or fixed-budget poll, and must not rely on an earlier case's state (`reset_case` starts clean).
- `bin/agent-chain` is split into sourced stage modules `lib/chain-<stage>.sh` (common, verify, tree, fix, rebase, test, review, quality, flow, loop); each file stays at most 800 lines. Layout: `docs/chain.md` "Code layout".
- Comments and docstrings on code you add or change: `docs/code-style.md` "Comments and docstrings" (Google style; public functions document every parameter).
- Shell scripts must run on bash 3.2 (macOS): no associative arrays, `mapfile`, `${x,,}`, or `|&`.
- Target structure, layer rules and the refactor state live in `docs/ARCHITECTURE.md`; architecture ratchet tests (`test/unit.sh`) fail when a file or function grows past its recorded baseline.
  Under `set -u`, expand a possibly empty array as `${a[@]+"${a[@]}"}`.
- A new `test/*.sh` suite needs a line exactly `export AGENT_KIT_JAIL=off` (enforced by `test/jail-wrappers.sh`).
- Do not use `timeout` (absent on macOS); use the existing patterns in `bin/agent-run` and `test/run.sh`.
- Never edit `~/.claude`, `~/.codex`, `~/.deepcode`, or other files outside this repo.
- Leave changes uncommitted and write the brief's report at task end. Do not edit PM state (STATUS, token_log,
  scorecard): the PM runs `agent-task close <ID>`, which records usage and prints the STATUS line.

<!-- agent-kit -->
## Worker callback channel (agent-kit)

If you were launched by `agent-codex` / `agent-deepseek` / `agent-qwen` / `agent-claude` / `agent-opencode` with a run ID:
- Check the inbox only by prefixing a command you already run: `agent-ask <ID> --inbox; <command>` (at the start, before Verify, before the report). New notes = instructions from the PM.
- Missing information? Run: `agent-ask <ID> "<question>"` and use its answer instead of guessing.
- After `agent-ask`, keep working on other steps; do not end the run because a question is open.
- Do not read PM state files (STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl).
<!-- /agent-kit -->
