# Code style and readability

Agent-kit follows the [Google Python Style Guide](https://google.github.io/styleguide/pyguide.html),
the [Google Shell Style Guide](https://google.github.io/styleguide/shellguide.html), and PEP 257 for
readability. The rule is opt-in per repository: set `static.readability = true` in `[static]` of
`.agent-kit.toml` (agent-kit itself opts in).

## What `agent-kit static` enforces

When `static.readability = true`, `agent-kit static` checks only lines the diff adds (default
changed-files mode, `--base`, and the same added lines in `--full`; untouched legacy code is left
alone). Each finding prints `path:line rule message`:

- **Python docstrings** (ruff `D1` rules, Google convention): a new or changed public module, class,
  method or function needs a docstring. Rules `D100`, `D101`, `D102`, `D103`.
- **Shell function comments**: a new or changed function in `bin/*`, `lib/*.sh` or `test/*.sh` needs a
  comment line directly above its definition. Rule `missing-function-comment`.
- **Full-word identifiers** (both languages): a new function, parameter, local or module variable whose
  underscore/camel-case token is in the shipped denylist (`share/static/abbreviations.txt`) is rejected,
  except standard short names in the same file's allowlist (`i j k n id ok io os fd db pr mr url api
  cli env`). Rule `abbreviation`.

`static.readability = false` (the default) leaves `agent-kit static` output and exit codes unchanged.

## Gate vs checklist

The static gate enforces the mechanical rules on added lines only. The quality checklist
(`share/prompts/quality-checklist.md`) also asks reviewers to use full words for new names and to add
a short comment explaining why for non-obvious logic. Existing code is not rewritten or annotated.
