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
7. **Stdlib only.** No new runtime or test dependency. Python >= 3.10. Bash entry points stay bash 3.2-safe (macOS).
   *(now)*

## Layout

```
bin/agent-*      entry points. target: 3-line wrappers -> python3 -m agentkit.<command>
agentkit/
  cli/           argument parsing and exit codes only; calls a service
  chain/         ChainState, transition table, Stage interface, ChainOrchestrator
  task/          start / check / pr / close / done services
  routing/       model registry, ranking, quota gates, pool limits
  review/        findings, verdicts, review levels
  ports/         Protocols: WorkerProvider, Forge, Sandbox, QuotaSource, Notifier, StateStore, ProcessRunner, Clock
  adapters/      workers/ (claude, codex, agy, opencode, deepseek, qwen, glm), forge/ (github, gitlab),
                 sandbox/ (bwrap), store/ (file JSON), notify/ (desktop)
  shared/        config schema, safe files, redact, logging
  tests/         unit tests, mirroring the package tree
lib/             legacy (now): bash libraries and Python modules; shrinks slice by slice, nothing new goes here
test/            bash e2e/smoke suites, contract snapshots (test/contract/), suite-map.txt
share/           shipped data (models.toml defaults)
skill/           agent skills (PM, orchestration)
```

Now: `agentkit/chain/`, `agentkit/cli/`, `agentkit/routing/`, `agentkit/shared/` and `agentkit/tests/` exist (R0, R3). Each slice creates its packages.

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
| New worker provider | `bin/agent-<name>` copy of another launcher + `lib/provider.py` + chain case trees + models | 1 adapter in `agentkit/adapters/workers/` + 1 registry row (R1/R2) |
| New chain stage | `agentkit/chain/stage_plan.py` constants + `stage_plan` + `lib/brief_lint.py` + `p_stage` calls | 1 `Stage` class + 1 registration in `agentkit/chain/` (R5) |
| Pipeline state (`pipeline.json`, check cache) | `agentkit/chain/state.py` | same module behind a `StateStore` adapter (R5) |
| Stage plan / prompts | `agentkit/chain/stage_plan.py` | `Stage` classes + registration in `agentkit/chain/` (R5) |
| Pipeline shell command parser | `agentkit/chain/command_parser.py` | same module |
| Acceptance gate / report parser | `agentkit/chain/acceptance.py` | same module |
| Resume command / verdict parsing | `agentkit/chain/resume.py` | same module |
| Pipeline CLI parsing | `agentkit/cli/pipeline.py` | `agentkit/cli/<command>.py` wrappers |
| New config key | `lib/config.py` sets + `docs/config.md` + bash readers | 1 declaration in `agentkit/shared/config` schema; docs table generated or tested against it (R4) |
| New CLI flag | launcher arg loop | `agentkit/cli/<command>.py`; contract snapshot updated in the same PR |
| Run / chain record field | ad-hoc readers of `run.json` | `RunRecord` / `ChainRecord` schema behind `StateStore` (R1/R5) |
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
