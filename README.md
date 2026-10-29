# agent-kit

Launch worker agents (codex, deepcode/DeepSeek, qwen) from any repo and watch them live in VSCode/Cursor.
A PM session starts a worker in the background, a tab opens by itself, the user can message the PM from the tab,
and the PM corrects the worker (`agent-tell`, `agent-answer`, stop + resume).

## Install
```
bash install.sh      # bin/* copied to ~/.local/bin (re-run after changes), extension -> ~/.vscode|.cursor/extensions, skill -> ~/.claude/skills
```
Then reload the editor window. Make sure `~/.local/bin` is on PATH (the installer prints the line if not).
Run `agent-kit install-user` once to include the installed `USER.md` preferences in `~/.claude/CLAUDE.md`;
it creates a `.bak-agent-kit` backup and is safe to repeat. Use `--claude-md P` to target another file.
In each repo: `agent-kit init` (callback-channel block in AGENTS.md, `build/logs/` in .gitignore).

## Commands
- `agent-kit config <section.key>` / `agent-kit config --dump`: inspect effective [repository configuration](docs/config.md).
- `agent-kit install-user [--claude-md P]`: include cross-repository user preferences in Claude instructions.
- `agent-task start|pr|done <ID>`: start a configured task branch, create/update its GitHub PR, or clean up after merge.
- `agent-review <PR> <findings-file> --reviewer NAME`: post configured inline or summary review findings.
- `agent-deepseek <ID> [--resume SESSION] [--effort low|high|max] [--model M] "<prompt>"`: launch or resume DeepSeek via `agent-run`.
- `agent-glm <ID> [--model M] "<prompt>"`: launch GLM Flash (the later `--model` flag overrides the preset).
- `agent-codex|agent-qwen <ID> [opts] "<prompt>"`: launch an allowed agent via `agent-run` with the callback footer.
- `agent-codex <ID> --resume <session-id> [opts] "<prompt>"`: resume Codex under the same task ID, registry, log, and wall-clock cap.
- `agent-run <ID> [--minutes N] -- <cmd…>`: generic launcher (log, wall-clock cap, loop watchdog, registry).
- `agent-ask <ID> "<q>" | --inbox`: worker side. `agent-tell`, `agent-answer`, `agent-asking <ID>`: PM side.
- `agent-watch <ID>`, `agent-stop`, `agent-fake <ID>` (quota-free test run), `agent-kit init`.

## Layout
- Registry `~/.agent-runs/<ID>.run.json` (override dir: `AGENT_RUNS_DIR`); logs in `<repo>/build/logs/`.
- The tab shows the brief (`docs/tasks/<ID>.md`, snapshot in `build/logs/<ID>.brief.md`).
- `extension/`: plain-JS VSCode extension; the panel opens only in the window containing the run's repo.
  `format.js` (codex), `format_deepcode.js` (session file), `format_qwen.js` (untested).
- `skill/agent-orchestration/SKILL.md`: how a Claude PM session uses all this.

## Tests
```
node --test test/*.test.js && bash test/run.sh
```
Fixtures in `test/fixtures/` are real run outputs (codex `--json` log, deepcode session minus system rows).

## Claude subagent tabs (read-only)
`agent-kit install-hooks` (user-run; `--settings P` for tests, `--sample`/`--remove-sample` for the payload dump) merges two hooks
into `~/.claude/settings.json` (backup `.bak-agent-kit`). `hooks/claude-subagent.sh` then registers each subagent in `~/.agent-runs`.
Fixture `test/fixtures/claude-subagent.jsonl` = the SubagentStop `agent_transcript_path` file, copied unedited.
