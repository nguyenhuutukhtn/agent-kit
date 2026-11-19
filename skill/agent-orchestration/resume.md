# Resume, providers and Codex tiers

## Resume internals

`agent-stop`, then resume the same session under its own ID:
`agent-deepseek <ID> --resume last "<msg>"` / `agent-codex <ID> --resume last "<msg>"` / `agent-agy <ID> --resume last "<msg>"`.
The wrapper reads the session id from `<ID>.log` (deepcode `session:` line, codex `thread_id`, agy conversation id) and relaunches through
`agent-run --append`, so the tab keeps one log (old lines kept, a resume marker appended), the registry returns
to `running` with the new pid and then `exit N`, and exit notifications fire again. A resume keeps the first
run's model, effort, wall-clock cap, brief and role unless this call passes new ones, and for Codex also its
sandbox and cache flags (`--go`, `--pnpm`, …), so the worker really runs with them. A refused resume (the run
is still alive, or the log is unsafe), or a launch whose ID belongs to a running chain, exits 75 and changes nothing: no log line, no `<ID>.out`, no registry
entry.

A raw CLI resume (`codex exec … resume <session>`, `deepcode -r <session> -p`) bypasses the registry, tab and
notifications: the run stays `exit 0`, the tab shows it as failed, and no completion notification fires.

## Review findings and resume routing

For precise review findings that name the fix, `agent-review --route <ID> <findings-file> [--minutes N]` sends an inbox note to a running worker, while an ended or stale worker resumes its last session. Keep the PM as the gate: use a `-fix` brief for decisions or tier changes.

## Providers and gateway profiles

Add `--provider NAME` (codex/deepseek) to run against a gateway profile in
`${AGENT_KIT_PROVIDERS:-$HOME/.config/agent-kit/providers}/<name>.json` (mode 0600; the name must match
`^[a-z0-9][a-z0-9_-]*$` and `openai`, `ollama` and `lmstudio` are reserved); the key stays in the worker's
environment, never in an argv or a log. A DeepSeek or Codex resume with `--providers` stays on the recorded session provider and exits 75 if it is down.

## Codex tier names

Codex `--model` requires a full tier name: 6.1 has `gpt-6.1-sol` and `gpt-6.1-terra`; 6.0 has
`gpt-6-astra`, `gpt-6-sol`, and `gpt-6-luna`. Astra is expensive, ask first. The registry rows (`agent-kit models --all`) list the tiers routing uses today.
