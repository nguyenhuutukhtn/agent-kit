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
- **Gate rules**: `D100`, `D101`, `D102`, `D103` (public docstrings plus non-public functions of 10+ body lines), `D417` (`Args:` must document every parameter except `self`/`cls`), `missing-function-comment`, `missing-arguments-comment` (functions in `bin/*` and `lib/*.sh` that read positional parameters need `Arguments:` in the header comment), `abbreviation`.

`static.readability = false` (the default) leaves `agent-kit static` output and exit codes unchanged.

## Comments and docstrings (what every worker writes)

Standards: Google Python Style Guide (sections 3.8 Comments and Docstrings), Google Shell Style Guide (Function
Comments), PEP 257. These apply to every line a task adds or changes; never rewrite or annotate untouched code.

**Python functions and methods**

- Public (no leading `_`, or called from another module/CLI): Google docstring with a one-line summary, `Args:` for
  **every** parameter, `Returns:` when the return value is not `None`, `Raises:` for exceptions raised on purpose.
- Non-public: a docstring unless the function is under 10 lines **and** obvious from its name; `Args:` only for
  parameters whose meaning is not obvious.
- `Args:` text never repeats the type hint; it states meaning, unit (seconds, bytes, lines), allowed values, and what
  `None`/empty means.
- Modules and classes: a one-line summary of their responsibility.
- Tests: no docstring required; the test name states the scenario.

```python
def similar_functions(added: Function, corpus: Corpus, limit: int = 5) -> list[Match]:
    """Rank existing functions that may duplicate a newly added one.

    Args:
        added: function the diff introduces.
        corpus: functions on the task branch, excluding the diff's own.
        limit: max matches returned; 0 returns none.

    Returns:
        Matches sorted by score, highest first; a signature match outranks name overlap.
    """
```

**Shell functions** (`lib/*.sh`, `bin/*`, `test/*.sh`): a header comment above every function except a short obvious
helper (one line is enough there). A sourced-library function lists what applies:

```bash
# Merge origin/<base> into the task branch when it is clean.
# Globals: ROOT (read), BASE_BRANCH (read)
# Arguments: $1 task ID, $2 worktree path
# Outputs: one reason line on stderr when refused
# Returns: 0 merged or already current, 1 conflict (merge aborted)
```

**Inline comments explain why, never what.** Required at: magic numbers, thresholds, weights and caps; fallbacks and
broad `except`/`|| true`; lookup order for files, paths or env vars; priority, ordering or truncation policies;
race/locking decisions; workarounds (name the bug or tool). A comment that restates the code is a finding. Keep
comments current: a changed line with a stale comment is a finding.

## Gate vs checklist

The static gate enforces the mechanical rules on added lines only. The quality checklist
(`share/prompts/quality-checklist.md`) also asks reviewers to use full words for new names and to add
a short comment explaining why for non-obvious logic. Existing code is not rewritten or annotated.
