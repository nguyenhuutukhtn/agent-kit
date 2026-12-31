# agent-kit command reference

- `agent-task ci <ID>` summarizes CI failures and saves full job logs under `build/logs`.

`agent-task check <ID>` catches up first: on a clean committed branch behind `origin/<base>` it merges `origin/<base>` unless `chain.catch_up = off` (a dirty tree logs `catch-up skipped: dirty tree` and skips the merge; a git conflict aborts, prints `catch-up conflict: <paths>` and exits non-zero). It then prints a verdict and red case names while saving full output under `build/logs`; pass `--verbose` to stream the full output. `--detach [--pr]` runs the check in its own session and records running|pass|fail|died under `<runs>/checks/<ID>.json` (`--pr` runs `agent-task pr` only after pass); `check`/`pr` run from another checkout use the task's worktree. A full check (`repo.check = bash test/all.sh`) takes the `heavy` hostlock only for each suite batch and yields it at the batch boundary to a waiting `other`-class job; agent-kit's own checks stay `selftest`. Suite time budgets scale with host load, and a suite that hits its time limit is rerun once alone: a pass is reported as `FLAKY-TIMEOUT <suite>` and the run records `CHECK PASS`; a second timeout stays in `RED: <suites>`. When changed paths include any `*.py`, `*.sh`, `bin/*`, or `lib/*` file, the selection also runs `static-full`. After a conflict-free merge of `origin/<base>` into the task branch (`HEAD` merge commit whose first parent has a passing check record and whose second parent is on `origin/<base>`), the check is reused with `check reused after clean merge (<P1 short>, <date>)` and a pass record is written for `HEAD` when the merge is a pure auto-merge and the two sides changed no common path; otherwise the normal check runs and prints `clean-merge reuse: no (<a|b>: ...)`. `pr --catch-up` merges `origin/<base>` into a behind branch under any `chain.catch_up`; plain `pr` refuses a behind chain branch except under `chain.catch_up = at-check`, where it catches up like `--catch-up`. `--force` and `--full` never reuse.

Launch worker agents (codex, deepcode/DeepSeek, qwen, agy) from any repo and watch them live in VSCode/Cursor.
A PM session starts a worker in the background, a tab opens by itself, the user can message the PM from the tab,
and the PM corrects the worker (`agent-tell`, `agent-answer`, stop + resume).

## Install
```
bash install.sh      # bin/* copied to ~/.local/bin (re-run after changes), extension -> ~/.vscode|.cursor/extensions, skill -> ~/.claude/skills and ${CODEX_HOME:-~/.codex}/skills
```
Then reload the editor window. Make sure `~/.local/bin` is on PATH (the installer prints the line if not).
Run `agent-kit install-user` once to include the installed `USER.md` preferences in `~/.claude/CLAUDE.md`;
it creates a `.bak-agent-kit` backup and is safe to repeat. Use `--claude-md P` to target another file.
In each repo: `agent-kit init` (callback-channel block in AGENTS.md, `build/logs/` in .gitignore). Use
`agent-kit init --workspace` to explicitly create a workspace at a non-git root.

## Commands
- `agent-kit orient [--size S|M|L]`: STATUS Now, git state, briefs, quota and route picks in one call. When live runs or dead-without-result runs exist it also prints `== runs ==` with ID, tool, state and log idle time; a live attached run is marked `dies on reset`. In workspace mode `== git ==` has one line per workspace repo (branch, dirty count, ahead/behind upstream or `no upstream`, last fetch age; no network fetch). Quota is read once and shared by both route picks, which run concurrently.
- `agent-kit static [--base <ref>] [--files <path>...] [--full] [--json]`: run shellcheck, ruff, pyright (and tsc, eslint in TS repos) on the files changed since the merge-base with the base branch plus uncommitted and untracked files; `--full` runs on the whole repo. Tools come from `repo.static`; missing tools are skipped unless `static.require = true` (exit 3). Exit 0 pass/skipped, 1 any FAIL, 2 usage. Findings are capped on screen and saved under `build/logs/`. Changed-file only during work; full runs belong to the idle gate.
- `agent-kit config <section.key>` / `agent-kit config --dump`: inspect effective [repository configuration](config.md).
- Workspace mode supports a root containing many repositories and worktrees: create it explicitly with `agent-kit init --workspace`, then use `agent-kit root` and `agent-kit workspace repos` from any listed nested checkout.
- `agent-kit install-user [--claude-md P]`: include cross-repository user preferences in Claude instructions.
- `agent-task start <ID> [--worktree|--no-worktree] [--dry-run] | pr|done <ID> [--base <branch>]`: start a configured task branch (a repo whose installed skills link into its main checkout defaults to `--worktree`; `--no-worktree` switches that checkout instead; a new worktree with `pyproject.toml` and `uv.lock` runs `uv sync --frozen` and reports `venv: synced` or `venv: skipped (<reason>)` on stderr without failing start; `agent-task [<cmd>] --help` prints usage; `--dry-run` previews; pre-created branches refuse with a recovery hint), create/update its GitHub PR or GitLab Draft MR, or clean up after merge; `pr --catch-up` merges `origin/<base>` into a behind branch first (also done by plain `pr` under `chain.catch_up = at-check`), and `agent-task check <ID>` merges a behind clean branch first unless `chain.catch_up = off`. `--base` overrides the brief/recorded base for that call (workspace mode also records it) and names the branch a stacked MR must be retargeted to once its base MR was merged and deleted. In workspace mode, one task ID can span multiple repositories with one worktree and linked MR per repository. GitLab MRs target the brief Base, request source-branch removal, and preserve Draft/readiness on updates; inline reviews fall back to summary notes. Stacked MRs get no CI until they are retargeted to the branch their base landed in.
- `agent-review <PR> <findings-file> --reviewer NAME`: post configured inline or summary review findings.
- `agent-review --route <ID> <findings-file> [--minutes N]`: send precise review findings to a running worker or resume its last session.
- `agent-quota [--pool POOL] [--json] [--gate POOL PCT]`: show pool quotas and gate routing. Claude's 5-hour and weekly limits come from a live read per account every 10 min when the token is valid (`AGENT_KIT_CLAUDE_ACCOUNTS`, `AGENT_KIT_CLAUDE_USAGE_URL`), otherwise the last cache; values are kept with age until the window resets. Vercel's USD balance comes from AI Gateway credits. Cache files are per-account `claude-rate.<hash>.json` snapshots (with legacy `claude-rate.json` retained for the default config directory) and `vercel-credits.json` under `AGENT_KIT_CACHE` (default `${XDG_CACHE_HOME:-$HOME/.cache}/agent-kit`). `AGENT_KIT_VERCEL_CREDITS_URL` overrides the credits endpoint. Vercel passes the gate at $0.20 or more.
- `agent-route <ID> <findings-file> [--minutes N]`: route precise review findings without posting a review.
- `agent-deepseek <ID> [--resume SESSION|last] [--effort low|high|max] [--model M] "<prompt>"`: launch or resume DeepSeek via `agent-run`; `--resume last` reuses the newest `session:` id from `build/logs/<ID>.log` and exits 2 when there is none.
- `agent-glm <ID> [--model M] "<prompt>"`: launch GLM Flash (the later `--model` flag overrides the preset).
- `agent-codex|agent-qwen <ID> [opts] "<prompt>"`: launch an allowed agent via `agent-run` with the callback footer.
- `agent-agy [--quota [--account NAME|all]] | --account-add NAME | <ID> [--account NAME|auto] [--account-min N] [--model M] [--effort E] [--minutes N] [--role R] [--resume last|<conversation-id>] [--auto-resume N] [--allow "<words>"] [--allow-claude] [--min-quota N] [--preset worktree] [--go] [--pnpm] [--edit-only] "<prompt>"`: launch or resume the Antigravity CLI (`agy`) via `agent-run` on the Google AI plan quota (default `gemini-4-argon-medium`, plus `gemini-3.8-flash-*` and `gpt-oss-120b-medium`; `claude-*` models are refused unless `--allow-claude` with pool quota check; `agent-agy --quota` prints pool quotas); publishes `result.response` and `usage: model=<m> provider=google requests=<n> prompt=… cached=… output=… reasoning=…` to `build/logs/<ID>.out`. `--go` enables offline Go builds (jailed file-token accounts use `/tmp/agent-kit-cache/go-mod` via `file://` proxy with private patterns from host `go env`; the default agy account is unjailed and is not a credential boundary — it adds `go` to the allow-list and uses the host cache with `GOPROXY=off`). Denials resume automatically up to twice by default (`--auto-resume 0` disables this), and `agy.allow` adds project command rules.
- `agent-kit warm go <dir>`: populate the jail Go module cache (`${XDG_CACHE_HOME:-~/.cache}/agent-kit-jail/go-mod`) on the host using the host module cache as first `file://` proxy and the public proxy after it; exits non-zero with a line naming the missing `module@version` when a private dependency is not in the host cache.
- `agent-agy --account-add work` creates an isolated Antigravity account (one `HOME` under `~/.config/agent-kit/agy-accounts/`, logged in interactively); runs then use `--account auto` by default to pick the eligible account whose weekly quota resets soonest (`--account-min N`, default 30%), or `--account <name>` to pin one.
- `agent-codex <ID> [--resume <session-id>|last] [opts] "<prompt>"`: resume Codex under the same task ID, registry, log, and wall-clock cap; `--resume last` reuses the `thread_id` from `build/logs/<ID>.log` and exits 2 when there is none.
- Every deepseek/glm and codex run ends with one `usage: model=… provider=… requests=… prompt=… cached=… hit=…% miss=… output=… reasoning=…` line in `build/logs/<ID>.out` (a resume reports only its delta) and the same numbers as a `usage` object in `<ID>.run.json`; errors print `usage: unavailable (<reason>)` and never change the exit status.
- Codex writing workers use the shared jail with full access when available; if unavailable, they fall back to the native workspace-write sandbox. Read-only and cache-flag runs use the native sandbox. Every Codex run excludes credential-shaped env vars (`*TOKEN*`, `*SECRET*`, `*PASSWORD*`, `*_KEY`, `SSH_AUTH_SOCK`, `SSH_ASKPASS`, `GIT_ASKPASS`, `GH_*`, `GITLAB_*`) via `shell_environment_policy.exclude`; jailed workers also clear the host env to the documented allowlist and mount a generated git config (identity + `safe.directory` only; host `~/.gitconfig` and `~/.config/git` are hidden). See [docs/config.md](config.md).
- A fresh (non-`--append`) run rotates a previous `<ID>.out` to `<ID>.out.1` (older `.2`, `.3`, at most three kept), then writes a fresh `<ID>.out`. A resume appends to the existing `<ID>.log` (one `--- agent-run resume <time> ---` marker, old lines kept) and keeps the first run's model, effort, wall-clock cap, brief and role, plus the Codex sandbox and cache flags, unless this call overrides them. A refused resume (run still alive, unsafe log) exits 75 and changes no log, output or registry entry. Because the registry is keyed by `<ID>` alone, a record whose `cwd` is another repo is ignored (one `<launcher>: ignoring registry of <ID> from another repo (<cwd>)` stderr line) and nothing is carried; records without `cwd` still carry as before.
- `agent-codex <ID> --gradle [opts] "<prompt>"`: use repository-local `build/gradle-home`, seed its wrapper distribution from the read-only user cache, and run Gradle offline. Other sandbox modes are refused.
- `agent-deepseek|agent-codex <ID> --provider NAME "<prompt>"`: run the worker against the named provider profile (`${AGENT_KIT_PROVIDERS:-$HOME/.config/agent-kit/providers}/<name>.json`); the profile name must match `^[a-z0-9][a-z0-9_-]*$` and may not be the reserved name `openai`, `ollama` or `lmstudio`. The profile's key reaches the worker through the environment only, never through argv, the log, the registry or `.out`. A resume keeps the provider of the first run. See [docs/config.md](config.md).
- `agent-run <ID> [--append] [--minutes N] [--model M] [--effort E] [--sandbox S] [--flags F] -- <cmd…>`: generic launcher (log, wall-clock cap, loop watchdog, registry); `--append` keeps the existing log instead of truncating it.
- `agent-run --provider P`: record the provider name in the registry so the run shows which endpoint it used; omitted when not passed.
- `agent-opencode <ID> [--role research|review|coding|qc] [--base REF] [--resume last|<session-id>] "<prompt>"`: OpenCode worker. `--role review` runs a jailed shell by default (`review.shell`; the jail blocks writes outside allowed paths, network is not isolated like coding workers; fails closed when the jail cannot start) and ends as `NO VERDICT: reviewer modified the worktree (<paths>)` if it changes the worktree; `--base` diffs every task repo in workspace mode. See `docs/config.md`.
- `agent-claude <ID> [--model sonnet|opus] [--effort E] [--minutes N] [--role review|coding] [--resume last|<session-id>] "<prompt>"`: Claude Code review by default (read-only git and `agent-ask`); `--role coding` enables a jailed coder, with Claude Code sandbox fallback when the jail is unavailable (including off Linux); final message, `KILLED:` and `usage:` lines in `build/logs/<ID>.out`. Both roles need `claude` in `agents.allowed`; shares the PM's Claude subscription quota.
- Worker launchers run detached by default: the worker flow (`agent-run`, the worker, session id, report and notify) runs in a new session, so it survives the calling shell and a PM reset; the launcher waits and relays output and the exit code. `--attached` (or `AGENT_RUN_ATTACHED=1`) keeps the old foreground-session behaviour; the choice is recorded as boolean `attached` in `run.json`.
- `agent-run --launcher NAME`: record the wrapper that launched the worker (`agent-codex`, `agent-deepseek`, `agent-qwen`, `agent-agy`, or `agent-claude`). The monitor labels a modeled run as `launcher/model` (for example `agent-codex/minimax-m3.1`); without a model it uses `launcher`, adding `@provider` only for a non-default provider.
- `agent-run --model M`: record the model in the registry so the Office tag shows it; omitted when not passed.
- `agent-run --sandbox S` / `--flags go,pnpm`: record the worker's sandbox and cache flags; omitted when not passed.
- `agent-run --effort E`: record the reasoning effort in the registry; omitted when not passed.
- `agent-run --minutes N` also records `capMinutes`, which the Office prints as `<elapsed> / <cap>m`.
- `agent-kit approve-check <name>`: PM-side snapshot approval of a configured network check and every pinned file/directory.
- `agent-netcheck <ID> <name>`: worker-side request for an approved check; the unsandboxed `agent-run` parent returns its output and exit code.
- `agent-ask <ID> "<q>" | --inbox`: worker side. `agent-tell`, `agent-answer`, `agent-asking <ID>`: PM side.
- `agent-status <ID> [--wait [--minutes N]]`: print the derived run status, or wait for it to leave `running` (including detecting a stale launcher).
- `agent-wait <ID>... [--minutes N]`: block until every named direct run or chain is terminal, using the run/chain registry; prints one line per ID. A run whose pid is gone without a result prints `<ID> dead (no result, log idle since HH:MM)` (log mtime, local time) plus `resume: agent-<tool> <ID> --resume <session-id>` when a session id is known, and exits 1. Exits 0 when all finish, 1 if any run is dead, 2 for usage, 3 for an unknown ID, 124 on timeout; a chain is waited with `agent-chain --wait`.
- `agent-watch <ID>`, `agent-stop`, `agent-port-stop <port>` (kill a dev server left listening on a port), `agent-fake <ID>` (quota-free test run), `agent-kit init`.
- `agent-kit public-sync build <out-dir> [--source <repo>] [--config <dir>] [--branch <name>]` / `agent-kit public-sync scan <out-dir> [--clone] [--config <dir> | --patterns <file> [--identity <file>] [--mailmap <file>] [--dropped-paths <file>]] [--branch <name>] [--gitleaks <path>]`: build a rewritten full-history public repository copy with `git-filter-repo` (never touching the source repo, refusing non-empty output or behind `main`), and verify every object, path, commit message, identity, ref, and gitleaks finding before publication (use `--clone` for cloned checkouts; see [docs/public-release.md](public-release.md)).
- `agent-kit public-guard install [--repo <dir>]` / `agent-kit public-guard check (--staged | --range <a>..<b> | --text <file>) [--surface <name>] [--title <text>] [--config <dir>] [--repo <dir>]`: private-data guard for opted-in public repositories (`[public] guard = true` in `.agent-kit.toml`; default `false`). `install` places idempotent `pre-commit` and `pre-push` hooks in the shared git common hooks directory (covering all worktrees and chaining any pre-existing user hooks). When opted in, commits, pushes, and outward GitHub text (`agent-task pr`, `agent-review`, `agent-task comments`) are checked against the external private config directory (`~/.config/agent-kit/public-guard/`, override with `AGENT_KIT_PUBLIC_GUARD_DIR`) and pinned `gitleaks v8.24.3` (`AGENT_KIT_GITLEAKS`, else `<guard dir>/gitleaks`). Missing config or gitleaks fails closed; matches exit non-zero printing only `file:line` or surface and the pattern label (never the matched text). Override one action with `AGENT_KIT_ALLOW_PRIVATE="<reason>"`, which appends a timestamped record to `<guard dir>/overrides.log`. `git --no-verify` bypasses client-side git hooks and is outside the guard's reach.

## Layout
- Registry `~/.agent-runs/<ID>.run.json` (override dir: `AGENT_RUNS_DIR`); logs in `<repo>/build/logs/`. Each launch moves up to 100 records ended over seven days ago into the registry’s `archive/` directory.
- The tab shows the brief (`docs/tasks/<ID>.md`, snapshot in `build/logs/<ID>.brief.md`).
- `extension/`: plain-JS VSCode extension; the panel opens only in the window containing the run's repo.
  `format.js` (codex), `format_deepcode.js` (session file), `format_qwen.js` (untested).
- `skill/agent-orchestration/SKILL.md`: how a Claude PM session uses all this.

PM-side tools never follow symlinks or hardlinks planted in `build/logs`; read worker output only through these tools.

OS notifications cover PR-ready and PM decision reminders; worker completion is shown in Cursor’s status bar and
popups only for asks, failures, and kills. Notifications appear on the machine running agent-kit; with Remote-SSH that
is the remote machine. Configure `notify.os` / `notify.sound`, or set
`AGENT_NOTIFY=0` for a quiet test.

## Network checks

Codex worker sessions get no network access by default; jailed workers (agy, opencode and others) share the host network (Codex modes listed in `sandbox.loopback_modes`, default none, are an opt-in: they run with `network_access` on, which is full network including outbound, not loopback-only). A repository may declare fixed checks in
`[sandbox].net_checks`; the PM reviews one, runs `agent-kit approve-check <name>` outside the
sandbox, and then launches the worker. At least one pin is required. Approval copies every pinned
file or directory, refuses symlinks, special files, and hardlinked files, preserves modes, and binds
the complete entry plus a recursive SHA-256 manifest. Snapshots live outside the worker's
writable repository under `${AGENT_RUNS_DIR:-~/.agent-runs}/net-approvals/<repo-key>/<name>/tree/`.

When the worker runs `agent-netcheck <ID> <name>`, its `agent-run` parent uses the approval state
snapshotted before worker launch, compares the worker tree to the manifest, and refuses unknown,
unapproved, entry-changed, or content-changed checks. Accepted commands run only from the approval
snapshot, never from the worker tree. Their environment contains exactly `PATH`, `HOME`, `LANG`,
`TERM`, `AGENT_NETCHECK=1`, and read-only information `AGENT_NETCHECK_REPO=<repo>`. Output is limited
to its last 200 lines. Changing a pinned file or directory requires re-approval and a new worker run.

`HOME` is `${AGENT_RUNS_DIR:-~/.agent-runs}/netcheck-home` (mode 0700). It starts with only
`.cache/ms-playwright` and `.gradle` symlinked to the real caches when those caches exist. The command
can reach its snapshot cwd, programs on `PATH`, those two caches, and the original repository path in
`AGENT_NETCHECK_REPO`. This is not an OS filesystem sandbox: approved code is unsandboxed and can use
absolute paths to reach anything allowed to the user account. The snapshot prevents worker-edited code
from becoming that approved code; the synthetic HOME reduces accidental credential discovery.
Because `.gradle` links to the real user cache, an approved check can also read files such as
`~/.gradle/gradle.properties`, which often contain tokens. Keep secrets out of that file or do not
approve Gradle checks.

This boundary matters because an unsandboxed networked process could otherwise read credentials
outside the repository and exfiltrate them. Pin every repository file a command executes, including
scripts and relevant manifests. A browser check script may read `AGENT_NETCHECK_CHROME_ARGS` for
extra launch flags when the PM or user runs that same script directly; ambient values are deliberately
not passed through `agent-netcheck`'s scrubbed environment. Real Chrome checks are performed by the PM
on Linux and by the user on macOS, not in the worker sandbox.

Approving a check means the PM has read every pinned file; approved code can still read absolute paths
the user can read. Approval warns when pinned text contains the repository's absolute path, but the PM
must review any absolute path and every dependency the command can load.

Residual risks: approved code that daemonizes into a new session can outlive the process-group timeout.
Codex writing workers, DeepSeek, GLM, and Qwen use the shared jail when available. Antigravity (`agy`) remains unsandboxed and can write anywhere allowed to the user.

## Tests
```
bash test/all.sh
```
`test/all.sh` runs selected suites in small batches of `AGENT_TEST_JOBS` jobs. Each batch takes the `heavy` hostlock through `lib/hostlock.py` (class `selftest` when the repo sets `hostlock.selftest = true`, else `other`) and releases it between batches, so a waiting other-class `agent-task check` or Verify gets the host at the next batch boundary instead of behind the whole run. `test/all.sh` writes a `TIMING` file whose status column is `pass`, `fail`, or `flaky-timeout`; a suite that ends at its time limit (exit 124) is rerun once, alone, and a pass prints `FLAKY-TIMEOUT <suite>` and keeps the run green (only that issue records `CHECK PASS`), while a second timeout stays in `RED: <suites>`. Per-suite budgets come from `suite_timeout()` in `agentkit/tests/test_suites.py`: base 900 s for `run`, 300 s otherwise, `AGENT_TEST_SUITE_TIMEOUT` overrides it, and above one load per CPU the base scales linearly with the 1-minute load average (`AGENT_TEST_LOAD` is the test seam). Set `AGENT_TEST_JOBS` to change the default of 2 parallel jobs.

Fixtures in `test/fixtures/` are real run outputs (codex `--json` log, deepcode session minus system rows).

## Claude subagent tabs (read-only)
`agent-kit install-hooks` (user-run; `--settings P` for tests, `--sample`/`--remove-sample` for the payload dump) merges hooks
into `~/.claude/settings.json` (backup `.bak-agent-kit`). `hooks/claude-subagent.sh` then registers each subagent in `~/.agent-runs`. The PreToolUse Read guard denies unbounded text Reads over 16 KB and Reads of `build/logs/*.log` in an agent-kit root. Set `AGENT_KIT_READ_GUARD=0` to disable it or `AGENT_KIT_READ_GUARD_BYTES` to change the size threshold. The PreToolUse Bash launch guard denies direct worker launches that have no wait in the same command (launch, then `agent-wait <ID>` with `run_in_background`); `AGENT_KIT_NO_WAIT_GUARD=1` allows them, and `agent-chain --detach` stays a non-blocking reminder.
Fixture `test/fixtures/claude-subagent.jsonl` = the SubagentStop `agent_transcript_path` file, copied unedited.
The Claude `SessionEnd` hook stops that session's background Bash shells and records killed roots in `~/.agent-runs/session-end.log`.
`agent-kit doctor` reports the number of Claude sessions whose cwd is in this repository and warns when there is more than one. It also fetches the install source checkout (5 s cap; skipped offline) and warns when it is behind its upstream or `origin/HEAD`, printing the installed commit; set `AGENT_KIT_DOCTOR_FETCH=0` to compare without fetching.

`agent-chain ID --brief path --reviewer deepseek -- agent-codex ID "prompt"` runs the coder, brief verification, one read-only cross review and at most one routed fix. Reviewers include `deepseek`, `minimax`, `codex:<model>`, `agy:<model>`, and `claude:<model>` (`agent-claude`, read-only `claude -p`; ask the user first). The agy and claude reviewers read a saved diff and untracked file list. Workspace mode runs verification and review diffs in the task worktree; a multi-repo task runs each Verify group in its own worktree, guards and diffs every worktree, and asks findings to use `wt/<repo>@<branch>/path:line`. It writes a summary and wakes the PM, who still gives the final verdict.

## Paseo plugin

The Paseo plugin shows recent agent-kit runs and chains, provider quota, and worker questions; you can answer a waiting worker from the app. Turn on **Settings → Plugins → Enable plugins**, then install it with `paseo plugin install <repo>/paseo-plugin`. Make the daemon reachable only over Tailscale and protect it with a password. Launch tasks through agent-kit rather than Paseo's New agent.

### Claude accounts plugin

`paseo-claude-accounts/` switches the Claude login that Paseo Claude agents run on (`/account b` in the composer reloads the agent and resumes the same session on account `b`). One-time setup per extra account on the daemon host: `paseo-claude-accounts/scripts/setup-account.sh b`, then `CLAUDE_CONFIG_DIR=~/.claude-b claude auth login`; install with `paseo plugin install <repo>/paseo-claude-accounts`. Details: [OVERVIEW.md](../paseo-claude-accounts/OVERVIEW.md).
