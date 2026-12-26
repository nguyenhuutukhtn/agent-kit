# Installing agent-kit

`./install.sh` copies the checkout into `~/.local/share/agent-kit` and `~/.local/bin` (unchanged in V1a). The
release installer (immutable releases, `uv sync`, pinning, rollback, GC) is V1b, `AK-pkg-release`.

## Development setup

`pyproject.toml` declares the runtime dependencies (psutil, pathspec, filelock, pydantic, tomlkit) and the dev tool
group; `uv.lock` pins them with hashes. `uv sync` creates the checkout `.venv` for tests and static tools. The
installed runtime does not use these dependencies until V1b ships.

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
