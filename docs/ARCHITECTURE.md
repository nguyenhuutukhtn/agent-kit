# Architecture

The rules every change follows. Status markers: **now** = true in the code today; **target** = where the refactor
(`docs/refactor-plan.md`, slices R0-R7) is taking the code. New code follows the target; old code moves when its slice
runs. A slice that changes the structure updates this file in the same PR.

Enforced by `agentkit/tests/test_architecture.py` (AK-arch-guard): a rule marked *(checked)* fails `bash test/unit.sh`. Baseline of today's offenders: `agentkit/tests/architecture_baseline.json`; lower it with `python3 -m agentkit.tests.arch_guard --rewrite-baseline` (refuses to raise a number).

## Principles

1. **Python decides, bash plumbs.** Decisions (state transitions, routing, parsing, policy, verdicts) live in Python.
   Bash is limited to entry points and process plumbing that must stay in shell (exec, traps, signals, fd juggling).
   *(target; checked: no new Python heredoc inside bash — today's count is a ceiling)*
2. **CLI contracts are frozen.** Command names, flags, exit codes, stdout formats and the `run.json` / `pipeline.json`
   fields stay identical unless a brief says otherwise. Oracle: `bash test/contract.sh`; regenerate snapshots only when
   the brief allows the change (`AGENT_CONTRACT_UPDATE=1`). *(now)*
3. **Modular monolith by feature, ports and adapters inside.** A feature owns its decisions; anything external
   (processes, files, network, time, forges, workers) is reached through a port. *(target)*
4. **Composition over inheritance.** At most one level of base class (the worker base). Everything else is small
   interfaces (`typing.Protocol`) and plain functions. *(target)*
5. **One declaration per fact.** A config key, a stage, a provider, a record field is declared once; readers derive
   from the declaration. *(target)*
6. **Unit tests first, e2e as smoke.** Every decision function has a stdlib `unittest` test with fake ports (no sleeps,
   no real processes). Bash e2e suites stay as ~30-40 smoke cases. *(target; runner now: `bash test/unit.sh`)*
7. **Coding standards are tool-enforced.** Python >= 3.11 (`pyproject.toml`); runtime deps psutil, pathspec,
   filelock, pydantic and tomlkit (pinned by `uv.lock`); ruff, basedpyright, import-linter, shellcheck and shfmt
   are configured in `pyproject.toml`, `.shellcheckrc` and `.editorconfig` (see `docs/install.md` "Coding
   standards"); installed releases carry a runtime venv. Legacy findings are ratcheted without editing legacy
   files: ruff per-file-ignores plus a `ruff format` exclude, a basedpyright baseline, and legacy-shell exclusions in `pyproject.toml`. The custom
   arch guard keeps only file/function size, heredoc, `lib/` freeze and noqa ratchet checks. Bash entry points
   stay bash 3.2-safe (macOS). *(now)*

## Layout

```
bin/agent-*      entry points. target: 3-line wrappers -> python3 -m agentkit.<command>
agentkit/
  cli/           argument parsing and exit codes only; calls a service
  chain/         ChainState, transition table, Stage interface, ChainOrchestrator
  task/          start / check / pr / close / done services
  routing/       model registry, ranking, quota gates, pool limits
  review/        findings, verdicts, review levels
  brief/         brief markdown/Owns/shell parsing, git-ref linter, Verify runner and CLI
  snapshot/      read-only run/chain/token/detail snapshot presentation and answer delivery
  ports/         Protocols: WorkerProvider, Forge, Sandbox, QuotaSource, Notifier, StateStore, ProcessRunner, Clock
  adapters/      workers/ (claude, codex, agy, opencode, deepseek, qwen, glm), forge/ (github, gitlab),
                 sandbox/ (bwrap), store/ (file JSON), notify/ (desktop)
  shared/        config schema, safe files, redact, logging, path matching
    lock.py      the only lock primitive: flock with O_NOFOLLOW, no truncate, timeout/probe, fd for holder labels
    procs.py     the only liveness primitive: psutil identity (pid + create_time), zombie state and cwd
    paths.py     the only path-pattern matcher: gitignore-style covers for Owns, suite map, quality excludes and
                 check ignores; overlap for two Owns pattern lists
    verdict.py   the only verdict parser: tolerant VERDICT line parse/strip for review, quality, tester and opencode
  tests/         unit tests, mirroring the package tree
lib/             legacy (now): bash libraries and Python modules; shrinks slice by slice, nothing new goes here
test/            bash e2e/smoke suites, contract snapshots (test/contract/), suite-map.txt
share/           shipped data (models.toml defaults)
skill/           agent skills (PM, orchestration)
```

Installed layout (see `docs/install.md`):
```
~/.local/share/agent-kit/
  releases/<git-sha>[-dirty-<hash>]/  immutable release: bin/, lib/, agentkit/, share/, hooks/, venv/, .complete
  current -> releases/<sha>           atomic symlink switch; previous/rollback target
  lib/                                real compat copy refreshed per file from current
~/.local/bin/agent-*                  generated wrappers from the command registry exec current/bin/<cmd>
```

## Install, current and rollback

`install.sh` is a bash 3.2 bootstrap that finds `uv` (`AGENT_KIT_UV`, `PATH`, `~/.local/bin/uv`) and runs
`python -m agentkit.cli.install`. It builds an immutable release (`uv sync --frozen --no-dev --no-editable`),
smokes it, writes `.complete` last, then switches `current` atomically (symlink + rename) and refreshes the compat
files from `current`. The command registry in `agentkit/cli/registry.py` lists every `bin/agent-*` command; the
installer writes `~/.local/bin/agent-*` as bash 3.2-safe wrappers that resolve the baked install root, refuse a
release without `.complete`, and directly `exec "$root/current/bin/<cmd>" "$@"` (every target is the release's own
`bin/<cmd>`; args pass verbatim). A release without `.complete` is never selected; a failed smoke leaves `current`
and installed commands unchanged. `--venv-from .venv` (auto-used when present) and `--offline` reuse the warm uv
cache offline. `agent-kit rollback [sha]` switches `current` to the named complete release or the previous one by
install time and refreshes the compat files from it; the wrappers follow `current` without being rewritten.
Skill links and extension copies stay as before; a pre-V1b `install.sh` over the new layout still works because
the compat `lib/` and `agentkit/` directories are real directories.

Now: `agentkit/chain/`, `agentkit/cli/`, `agentkit/routing/`, `agentkit/shared/` and `agentkit/tests/` exist (R0, R3), plus the
worker core (R1a): `ports/worker.py`, `shared/run_record.py`, `adapters/local.py`, `adapters/workers/`, `cli/worker.py`.
Each slice creates its packages.

## Worker core *(now for deepseek, glm, qwen, claude, opencode, codex, agy; R2 complete)*

```
bin/agent-<name>   usage check (`: "${1:?usage}"`, keeps bash's contract message; opencode keeps its invalid-ID
                   message) then exec python3 -I <pkg>/agentkit/cli/worker.py <name> <wrapper-path> "$@"
                   (<pkg> = the checkout, else the install dir next to ~/.local/share/agent-kit/lib)
agentkit/cli/worker.py                composition root: real ports -> registry.create(name).main(args)
agentkit/adapters/workers/registry.py one Row per launcher: adapter class, agent name, env, preset args
agentkit/adapters/workers/base.py     WorkerProvider: the shared flow (template method) + Options/Context/Row
agentkit/adapters/workers/<name>.py   adapter: only what differs (argv, env, session id, markers, providers)
agentkit/adapters/workers/claude.py   claude parser/discovery/jail probe/settings/resume carry/stream-json finish
agentkit/adapters/workers/opencode.py opencode parser/profiles/scratch config+auth/base diffs/guard/report finish
agentkit/adapters/workers/opencode_state.py worktree fingerprint + JSONL log/text parsers
agentkit/adapters/workers/codex.py   codex parser/jail probe/provider proxy/limits/cache flags/resume/finish
agentkit/adapters/workers/codex_state.py safe Gradle wrapper seed, thread.started parser, build-dir checks
agentkit/adapters/workers/codex_cache.py Gradle and Go/pnpm/Flutter/npm offline sandbox environment
agentkit/adapters/workers/agy.py      agy flow: pre-ID dispatch, accounts/quota gates, run loop, auto-resume/switch
agentkit/adapters/workers/agy_args.py agy flags/validation (valueless flags, model/effort/role/resume checks)
agentkit/adapters/workers/agy_commands.py agy pre-ID commands (--quota, --models, --account-add, jail probe/checks)
agentkit/adapters/workers/agy_accounts.py agy account dirs, per-account env, model/quota selection
agentkit/adapters/workers/agy_quota.py agy quota/model parsing and caches
agentkit/adapters/workers/agy_state.py agy stream-json parser, verdict/redaction markers, resume id, run records
agentkit/adapters/workers/agy_prompt.py agy prompt preamble/footer, allow rules/settings, result notices
agentkit/adapters/quota/              quota source registry, provider readers, shared cache and CLI orchestration
agentkit/adapters/workers/agy_mcp.py  agy edit-only MCP setup (calls lib/agy_ask_mcp.py)
agentkit/adapters/local.py            real ports: SubprocessRunner, SystemClock, SafeFileLogs (lib/safefile.py),
                                      FileRunStore (run.json)
agentkit/ports/worker.py              ProcessRunner, Clock, StateStore, LogFiles protocols
agentkit/shared/run_record.py         RunRecord: the run.json schema (fields, carry-over, same-checkout check)
```

`python3 -I` on the file (not `-m`): no PYTHONPATH reaches the worker and a checkout's own `agentkit/` in the cwd never
shadows the package next to the wrapper.

Flow (`WorkerProvider.main`), steps in order; a hook in *italics* is the adapter's:
1. registry env; if `Row.gate_first` (glm) root + gate before parsing.
2. `parse_args` (strict: every flag needs a value; exit 2) — qwen, claude, opencode and codex override it (claude:
   review|coding only, default model sonnet, role review, 20 minutes; free effort; opencode: research|review|
   coding|qc, default 75 minutes, opencode/<id> or opencode-go/<id> model gate, `--base`; codex: coding|review|qc|
   research, default gpt-6-luna/low/20/workspace-write, `--sandbox`, cache flags, `--provider(s)`).
3. root (`agent-kit root`, status passed through); *before_gate*; allow gate (`agents.allowed`, exit 3).
4. *prepare* (deepseek: cd root, `--providers` checks, failover loop; opencode: binary check, cd root,
   `review.shell` config, `--base` merge-base diff file for a repo or workspace task state; codex: `--provider`/
   `--providers` conflict and list checks, then `--providers` failover by relaunching the wrapper per provider with
   `AGENT_KIT_FAILOVER_APPEND`) — may return the exit code.
5. resume (`supports_resume`): deepseek reads `--resume last` from `<ID>.log` and carries model/effort/cap/provider
   from the RunRecord; claude instead reads the record's `session_id` (silently skipping another checkout) and
   carries model/effort/cap/role; opencode reads the last JSONL `sessionID`, carries role/cap and picks carried
   model (opencode/ prefix) or provider, silently skipping another checkout; codex reads the last JSONL
   `thread.started` thread_id, carries model/effort/cap/sandbox/cache flags/provider from the record, silently skips
   another checkout, and checks provider status for a resumed `--providers` run (exit 75 when down).
6. *configure* (deepseek: provider profile env, model choice; claude: binary discovery + claude addendum + system
   rules, always including the addendum on resume; opencode: provider profile/model choice via `lib/provider.py` or
   built-in opencode model, per-run scratch dirs, opencode-go credential copy and `opencode.json` permissions;
   codex: jail probe (workspace-write -> danger-full-access when the jail is usable, workspace-write fallback
   with a warning), private temp dir (under `runs/tmp/jail-<ID>` when jailed), provider profile allowed/env/model
   carry, limits and `lib/codex_proxy.py` local proxy); usage snapshot before a resume (`usage_kind`).
7. *worker_env* (claude: coding root/runs realpath checks, jail probe, Claude sandbox settings and grants;
   opencode: review shell requires the jail and a workspace task state, records the worktree fingerprint before
   and after the run; codex: `sandbox.loopback_modes` network_access opt-in, workspace `--skip-git-repo-check`,
   Gradle wrapper seed and offline Go/pnpm/Flutter/npm cache env);
   prompt = prompt + registry addendum (`addendum_tool`, fresh runs only; claude includes its addendum in the
   system rules on every run, including resumed runs, see step 6; opencode appends addendum + footer only to
   coding/qc prompts and the diff note for `--base`; codex appends addendum + footer with cache-mode notes);
   argv = `agent-run <ID> [--role] --minutes N` + *run_flags* + `--jail --` + *worker_argv* (claude builds its
   own agent-run argv; the jail probe marks coding runs `AGENT_KIT_JAIL=require` and cleans `claude.json`;
   opencode passes `--append`/`--jail` and runs `env HOME=... XDG_...=... opencode run --format json`; codex builds
   its own agent-run argv with model/effort/sandbox/provider/flags and runs `codex exec --json` with provider and
   cache `-c` settings plus `resume <id>`).
8. `post_run = False` (qwen): exec agent-run, done. Else run it: 75 -> exit 75 with nothing written (opencode
   still publishes when the review shell modified the worktree).
9. *detect_session*; `session:` line to `<ID>.log`; publish `<ID>.out` (failover attempts append); *after_publish*
   (deepseek: strikes, KILLED/FAILED markers); usage line + ledger (`usage_kind`); token cap + notify (`tokencap`).
   claude overrides `finish`: parses the stream-json log itself, writes the report text/carry to `<ID>.out`,
   merges usage + `session_id` into run.json, updates the claude rate-limit cache via `lib/quota.py`, prints the
   usage line and appends the ledger entry.
   opencode overrides `finish`: JSONL text events to `<ID>.out`, `NO VERDICT` on a denied/no-verdict or modified
   worktree review, `KILLED` and the log-based `usage.py opencode` line + ledger; `finished` removes its scratch
   auth file.
   codex overrides `finish`: closes the proxy, publishes `result.out` (newline-terminated, append on failover),
   `KILLED` on 124, and the log-based `usage.py codex` line + ledger; `finished` stops the proxy and removes its
   private temp dir.
10. exit with the worker's status.

agy reuses `TypedWorker` but keeps its own entry flow: `agy_commands.py` runs the pre-ID commands before the ID/worker
dispatch, `agy_args.py` parses the agy flags (valueless `--allow-claude`/`--edit-only`/`--pnpm`, account/quota/resume
options), then `agy.py` resolves root/gate, carries resumed records, probes the jail, selects accounts/model/quota,
creates the private temp dir and loops `agent-run` attempts with blocked/interrupted auto-resume and quota account
switching. `agy_state.py` parses the stream-json log, redacts denials and writes verdict markers/out; `agy_record.py`
updates the run record through the StateStore path; `agy_prompt.py` owns prompts/allow settings; `agy_mcp.py` wires
the edit-only MCP; `lib/agy_ask_mcp.py`, `lib/usage.py`, `lib/ledger.py`, `lib/safefile.py`, `lib/redact.py`,
`lib/models.py`, `lib/config.py` stay where they are.

Adding a provider: one `adapters/workers/<name>.py` (subclass `WorkerProvider`, set the class flags, override the
hooks that differ; add a small helper module for provider-only state) + one `Row` in `registry.py` + the 6-line
`bin/agent-<name>` wrapper (+ its suite-map row and contract snapshot). A variant of an existing worker (glm) is a
registry row only. R2a (codex) uses the same pattern (with codex-only helper modules for state/cache) and gets
the allow gate for free from step 3; R2b (agy) uses the agy-specific modules above and a custom typed flow;
R2 is complete (no standalone worker launchers remain). Unit tests:
`agentkit/tests/test_worker_*.py` with the fakes in `agentkit/tests/worker_fakes.py` (FakeRunner answers by
command key, FakeLogs/FakeStore/FakeClock in memory).

## Dependency rules *(checked once the packages exist)*

- `cli` -> feature services (`chain`, `task`, `routing`, `review`) -> `ports` + `shared`.
- `adapters` -> `ports` + `shared`. Features never import `adapters`; the composition root (`cli`) wires adapters in.
- `ports` and `shared` import nothing from `agentkit` except `shared`.
- No import cycles anywhere in `agentkit/`. *(checked)*
- New Python code goes in `agentkit/`, not `lib/`. *(checked: no new file under `lib/`)*

## Size limits *(checked; today's offenders are a ceiling that may only shrink)*

- File <= 800 lines, function <= 120 lines, in Python and bash.
- No duplicate block of 8+ lines (copy a second time = extract).

## Where to put a change

| Change | Now | Target |
|---|---|---|
| New worker provider | now for deepseek-like workers: 1 adapter in `agentkit/adapters/workers/` + 1 registry row + wrapper ("Worker core"); others: `bin/agent-<name>` copy + chain case trees + models | 1 adapter + 1 registry row (R1/R2) |
| New chain stage | `agentkit/chain/stage_plan.py` constants + `stage_plan` + `lib/brief_lint.py` + `p_stage` calls | 1 `Stage` class + 1 registration in `agentkit/chain/` (R5) |
| Pipeline state (`pipeline.json`, check cache) | `agentkit/chain/state.py` | same module behind a `StateStore` adapter (R5) |
| Stage plan / prompts | `agentkit/chain/stage_plan.py` | `Stage` classes + registration in `agentkit/chain/` (R5) |
| Pipeline shell command parser | `agentkit/chain/command_parser.py` | same module |
| Acceptance gate / report parser | `agentkit/chain/acceptance.py` | same module |
| Resume command / verdict parsing | `agentkit/chain/resume.py` / per-site verdict parsers | resume command in `agentkit/chain/resume.py`; verdict parsing in `agentkit/shared/verdict.py` |
| Pipeline CLI parsing | `agentkit/cli/pipeline.py` | `agentkit/cli/<command>.py` wrappers |
| New config key | `lib/config.py` sets + `docs/config.md` + bash readers | 1 declaration in `agentkit/shared/config` schema; docs table generated or tested against it (R4) |
| New CLI flag | launcher arg loop | `agentkit/cli/<command>.py`; contract snapshot updated in the same PR |
| Run / chain / check record field | `agentkit/shared/run_record.py` for the worker core; ad-hoc readers elsewhere | `agentkit/shared/records.py` defines `RunRecord` / `ChainRecord` / `CheckRecord` models and JSON Schema snapshots behind `StateStore` (R1/R5) |
| External call (process, network, clock) | direct `subprocess` / `time` | through a port; unit tests use the fake |

When "Now" and "Target" differ and the slice has not run yet, follow "Now" but keep the new logic in Python and add a
unit test; do not start the slice's move inside an unrelated task.

## Safety rules that every layer keeps *(now)*

- Files under `build/logs`, `~/.agent-runs` and other shared state are written through `lib/safefile.py`
  (no symlink follow, atomic replace); target home: `agentkit/shared/safefile`.
- Secrets and tokens pass through `redact` before they reach logs or PR text.
- Tests never call real notifiers, real workers or the network; heavy tests run under
  `systemd-run --user --scope -p TasksMax=300`.
- Worker network: Codex has none by default (opt-in per mode via `sandbox.loopback_modes` = full network); jailed
  workers share the host network.

## Refactor state

- V7a-1a done: all chain stage transition decisions, edge names, READY variants, and NEEDS-PM reason texts moved from `lib/chain-*.sh` into the pure `agentkit/chain/transitions.py` module (`TRANSITION_ROWS`, `NEEDS_PM_REASONS`, `next_stage`) via `agentkit/cli/pipeline.py transition <event.json>`; `chain_flow_start` and `chain_flow_loop` shrank below the 120-line limit and bash modules branch only on returned `edge`, `next`, and `terminal`.
- V8b done: all Python heredocs moved out of `bin/agent-run` (heredocs in `bin/agent-run` = 0) into `agentkit/supervisor/` (`bootstrap.py`, `launch.py`, `netcheck.py`) via `agentkit/cli/supervisor.py`, and the heredoc ratchet in `agentkit/tests/arch_guard.py` counts both `python3` and `AGENT_KIT_PYTHON` heredocs.
