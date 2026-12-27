# Installing agent-kit

`./install.sh` installs immutable releases under `${AGENT_KIT_HOME:-~/.local/share/agent-kit}` and refreshes the
installed commands and compat files from `current`.

## Bootstrap

`install.sh` needs `uv`. It checks `AGENT_KIT_UV`, then `PATH` and `~/.local/bin/uv`. Without `uv` it prints one
line naming the official installer (`curl -LsSf https://astral.sh/uv/install.sh | sh`) and exits non-zero;
`--bootstrap-uv` downloads `uv` into `~/.local/bin` explicitly. Then it runs `python -m agentkit.cli.install`.

```sh
./install.sh
```

`--venv-from DIR` reuses a checkout venv's Python and the warm uv cache offline (`uv sync --offline --frozen
--no-dev --no-editable`), and `--offline` uses the warm cache without a development Python. `./install.sh` picks
`.venv` automatically when that directory exists; tests and Verify use `--venv-from .venv`. Set `AGENT_KIT_BIN_DIR`
to override the command directory (default `~/.local/bin`).

## Layout

```
~/.local/share/agent-kit/
  releases/<git-sha>[-dirty-<hash>]/  immutable copy: agentkit/, bin/, lib/, share/, hooks/,
                                      test/fake_agent.sh, USER.md, pyproject.toml, uv.lock, venv/
  current -> releases/<sha>           atomic symlink switch (symlink + rename)
  lib/                                real compat directory refreshed per file
  source                              checkout path
~/.local/bin/agent-*                  generated wrappers (one per registry command) exec current/bin/<cmd>
```

The installer copies the payload to the release's final path, builds `venv/` with
`uv sync --frozen --no-dev --no-editable`, smokes `python -m agentkit.cli agent-kit --version`, writes `.complete`
last, switches `current`, refreshes the compat `lib/`, `share/`, `hooks/`, `test/fake_agent.sh`, `USER.md` and the
compat `agentkit/` copy from `current`, and writes `~/.local/bin/agent-*` as generated wrappers from the command
registry in `agentkit/cli/registry.py`. The registry lists every `bin/agent-*` command; every target is the
release's own `bin/<cmd>`. Each bash 3.2-safe wrapper resolves the
install root baked in at install time, refuses a release without `.complete` with a one-line error, exports
`AGENT_KIT_PYTHON=$root/current/venv/bin/python` and prepends `$root/current/venv/bin` to `PATH`, and directly
execs `$root/current/bin/<cmd> "$@"` so arguments pass verbatim and process parents are preserved. A release
without `.complete` is never selected; a failed smoke leaves `current` and installed commands unchanged, and the
next install rebuilds that release. Skill links keep pointing at the checkout; the VS Code/Cursor extension copy
is installed with the old `0.1.0` copy removed, as before.

## Python interpreter

Scripts and hooks resolve Python through `lib/python.sh` (bash 3.2). The order is:

1. `AGENT_KIT_PYTHON` when set (installed wrappers export the release `venv/bin/python`).
2. The venv of the kit checkout the calling script lives in, resolved from the script path and never from cwd:
   release `venv/bin/python`, repository `.venv/bin/python`, or an installed compat root's `current/venv/bin/python`.
3. `python3` on `PATH` when no kit venv exists (so tests with a fake `python3` keep working).

Hooks never see a wrapper export, so each hook sources the resolver from its own lib directory and runs it with
`$AGENT_KIT_PYTHON`. Worker wrappers (`bin/agent-<worker>`) source the resolver and exec `worker.py` with that
interpreter. Worker adapter modules defer annotations with `from __future__ import annotations`, so they also
import on Python 3.9 (macOS system Python); basedpyright checks `agentkit/adapters/workers` at Python 3.9 in the
unit tests.

## Rollback

```sh
agent-kit rollback [sha]   # default: previous release by install time
```

`rollback` switches `current` to the named complete release (or the previous one) and refreshes the compat
copies from it; the generated wrappers point at `current`, so every installed command follows the rollback
without a wrapper rewrite. With no other release or an unknown/incomplete sha it exits non-zero with one line and
changes nothing. A pre-V1b `install.sh` run over a V1b install still works: it overwrites `~/.local/bin` with full
script copies and refreshes the real compat `lib/` and `agentkit/` directories.

## Development setup

`pyproject.toml` declares the runtime dependencies (psutil, pathspec, filelock, pydantic, tomlkit) and the dev tool
group; `uv.lock` pins them with hashes. `uv sync` creates the checkout `.venv` for tests and static tools; installed
release venvs carry the runtime dependencies.

## Coding standards

Configured in `pyproject.toml` unless noted:

| Tool | Config |
|---|---|
| ruff | `line-length = 120`, `F,E,B,UP,SIM,N,C90,PLR0913,BLE,G,LOG,I`, complexity 10, max-args 5 |
| basedpyright | strict for `agentkit/` (`pyproject.toml`), basic for `lib/` and `hooks/` (`pyrightconfig.lib.json`); baseline in `basedpyright-baseline.json` |
| import-linter | layers, feature independence, no features -> adapters, no production -> tests |
| shellcheck / shfmt | `.shellcheckrc` (warning, bash), `.editorconfig` (`-i 4 -ci -bn`); legacy shell excluded via `[tool.agent-kit.static] legacy-shell` in `pyproject.toml` |
| arch guard | `agentkit/tests/arch_guard.py`: file <= 800, function <= 120, heredocs, lower-only noqa count ratchet, `lib/` freeze |

Legacy Python is never rewritten: its ruff findings live in `[tool.ruff.lint.per-file-ignores]` and it is excluded
from `ruff format`; basedpyright findings are recorded in `basedpyright-baseline.json`; legacy shell is excluded
from shellcheck/shfmt. Entries disappear as V-tasks migrate files; new code adds no exceptions.
`agent-kit static` runs ruff, basedpyright, shellcheck, shfmt and whole-graph `lint-imports`; `--full`/`--all`
runs the full tree (shell checking stays limited to changed shell files while legacy bash remains).
