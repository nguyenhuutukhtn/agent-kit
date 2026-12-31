# Configuration

Agent-kit reads `.agent-kit.toml` from the resolved repository or workspace root. The file uses a deliberately small
TOML subset: section headers, quoted strings, integers, booleans, arrays of quoted strings, and # comments.
Unknown keys and unknown sections are ignored after one warning line on stderr
(`config: <path>:<line>: unknown key <key> (ignored; newer agent-kit?)`), so a newer config does not break an older
tool; invalid values for known keys are errors. Strict mode (`config.py --check`, `agent-kit static --full`) turns an
unknown key or section back into an error (exit 2). Run agent-kit config --dump to see every effective
value, or agent-kit config repo.base_branch to print one value. Array items print one per line;
pm.pm_dir and pm.briefs_dir print as absolute paths.

## Private PM hub (`repos.toml`)

`~/.config/agent-kit/repos.toml` keeps PM state outside a public repo. It is keyed by the `origin` remote URL exactly
as `git remote get-url origin` prints it; a repo without `origin` matches no entry.

```toml
["git@github.com:owner/repo.git"]
pm.pm_dir = "~/pm-hub/repo"        # absolute or ~/ path
pm.briefs_dir = "~/pm-hub/repo/tasks"  # optional
```

Only these two keys are allowed, and here they override `.agent-kit.toml`. A malformed file is an error. `AGENT_KIT_REPOS=<path>` reads another file instead;
test suites point it at a missing file so the host entry never applies to them.

Report rule: workers write `<pm_dir>/reports/<ID>.md` for an in-repo `pm_dir` (default `docs/reports/<ID>.md`), and
`build/reports/<ID>.md` in the task tree for an external one. `agent-task done` keeps that file, and
`agent-task close` copies it to `<pm_dir>/reports/<ID>.md`.

## Keys and defaults

| Key | Default | Meaning |
| --- | --- | --- |
| repo.forge | "github" | Forge adapter: github or gitlab. |
| repo.forge_host | "" | GitLab hostname passed to `glab auth status`; empty uses the glab default. |
| repo.base_branch | "main" | Branch from which tasks start and into which PRs merge. |
| repo.branch_prefix | "task/" | Prefix placed before the task ID. |
| repo.check | "" | Check command for `agent-task check <ID>`. A pass is recorded per repo (git common dir) + content key: the check command, the merge-base SHA with `origin/<Base>` (what `AGENT_TASK_BASE` carries; a changed Base or base override misses) and every file the tree would commit (`git add -A` into a throwaway index), minus `repo.check_ignore_paths`. It is reused only on a clean tree, where the key equals the committed HEAD tree, so a pass recorded on the uncommitted chain tree is reused after that exact tree is committed. `agent-task check`, the chain check stage and `agent-task pr` then print `check reused (<HEAD short>, <date>)` instead of rerunning; workspace check and pr never record or reuse. A commit that changes content, a dirty tree, another repo, another base, a different command or a failed run leaves nothing to reuse; a commit that changes only ignored paths (or only the message) keeps the record. `agent-task check <ID> --force` reruns anyway. `agent-task pr` never runs the check itself; CI runs the full check. Records live in `<git common dir>/agent-kit-check/`. Sets `AGENT_TASK_BASE` to the merge-base with `origin/<Base>`; unset if missing. With no code change against the merge-base, `agent-task check`, `check --detach [--pr]` and the chain check stage skip `repo.check`: when every changed path (committed, staged, unstaged, untracked) is `*.md`, a static image/video asset, or matches `repo.check_ignore_paths`, they print `check skipped: no code change (...)`, exit 0, record no pass and still open the PR. A Markdown file that the repo's tests read as input counts as code, as does any source, script, test, config, lockfile or unknown file; a missing or invalid merge-base also runs the check. `agent-task check <ID> --force` and `--full` still run it. |
| repo.static | "" | Static-analysis tools per file type for `agent-kit static`: space-separated `type=tool[,tool]` entries (types `shell`, `python`, `ts`). Empty uses the defaults: `shell=shellcheck python=ruff,pyright`, plus `ts=tsc,eslint` when a `tsconfig.json` / eslint config exists. `none` disables the runner (`static: disabled`, exit 0). |
| static.require | false | `true` turns a configured but not installed static tool into exit 3 naming the missing tools; `false` prints `static: <tool> skipped (not installed)` and continues. |
| static.readability | false | Opt-in readability gate inside `agent-kit static` (agent-kit enables it). It inspects added lines only (default changed-files mode, `--base`, and the same added lines in `--full`): public Python modules/classes/functions need docstrings (ruff `D1` rules, Google convention), shell functions in `bin/*`, `lib/*.sh` and `test/*.sh` need a comment line directly above the definition, and new identifiers' underscore/camel tokens must not be in the shipped denylist (`share/static/abbreviations.txt`) outside its allowlist. Each finding prints `path:line rule message`. Legacy lines and `false` leave output and exit codes unchanged. |
| repo.code_delta | "" | Shell command that prints the code-map delta; an empty value omits the section. |
| repo.typecheck | "" | The repo's typecheck command. When a chain Verify line equal to it passes, the pass is recorded per repo + tree; `agent-task check` on that same tree prints `typecheck ok (reused)` and sets `AGENT_TYPECHECK_REUSED=1` for `repo.check` to skip its typecheck step. A different tree or command reruns it. |
| repo.known_reds | "docs/known-reds.md" | Known-reds list (path relative to the repo root; every `path.ext` token counts). When `repo.check` fails it may still pass, but only structurally: the check prints `STEP <name> ok|FAIL` per step, the `test` step is the only failing step, the run was not killed or timed out (exit 124/137/143/>128), and every failure is a `FAIL <path>` line on the list -> `KNOWN-RED <path>` lines and the check passes. Any other failing step (typecheck, lint, ...), a killed/timed-out run, a failure with no `FAIL <path>` line, a path off the list (`UNKNOWN-RED <path>`), a log with no `STEP` lines, or a missing or empty list fails as before. |
| repo.regen_paths | [] | Legacy config key (retained for compatibility; `agent-task pr` no longer runs `repo.check` or commits regenerated paths). |
| repo.check_ignore_paths | [] | `fnmatch` globs of paths ignored by changed-path test selection, `agent-task pr` dirty-tree checks, and the no-code-change skip (a changed path matching one is non-code). |
| pm.pm_dir | "docs" | Directory containing PM state; relative values are resolved from the repo root. |
| pm.status_keep_days | 5 | Age in days after which `agent-task done` archives closed STATUS entries. |
| pm.max_workers | 1 | Worktree task limit: integer >= 0 (0 = no cap). `agent-task start --worktree` checks it now; `agent-chain` enforces the live cap later (AK-parallel-b). |
| pm.briefs_dir | "" | Brief directory; empty means pm_dir/tasks. |
| pm.attribution | "default" | default adds generated commit trailers and the Claude Code PR footer; none omits them. |
| pr.body | "short" | PR/MR body format: short (default owner summary, <= 20 lines) or full (Goal, Acceptance, full worker report, code map delta). |
| agents.allowed | ["codex", "deepseek", "qwen", "claude"] | Allowed agents (`codex`, `deepseek`, `glm`, `qwen`, `agy`, `claude`). `claude` enables the `agent-claude` launcher. Doctor finds it via `$CLAUDE_BIN`, `PATH`, or `~/.claude/local/claude`. |
| agy.allow | [] | Additional agy command allow rules (array of strings; repo and workspace). |
| providers.allowed | [] | Allowed provider names for this repo; absent or empty allows all names, including explicit `--provider`. |
| providers.down_minutes | 15 | Positive integer minutes a failed provider (or a second DeepSeek strike) stays marked down in the shared provider health cache. |
| sandbox.net_checks | [] | PM-approved network-check definitions; see below. |
| sandbox.loopback_modes | [] | `agent-codex` cache-flag modes (any of `go`, `pnpm`, `npm`, `flutter`, `gradle`) whose native workspace-write sandbox gets `sandbox_workspace_write.network_access=true`, so tests can open local sockets. Opt-in only. Codex 0.163.0 has no loopback-only switch: **this opens outbound network too** (the offline dependency contract, `GOPROXY=off` and the caches, is unchanged; the PM review is the guard). Such workers can reach host `127.0.0.1` services, including the provider proxy. The default `[]` is off; a repo that lists a mode accepts full network (including outbound) for that mode. The agy/opencode bwrap jails are separate: they do not unshare the network (`lib/jail.py`), so they share the host network and outbound is open. Unknown names fail validation. Example: `loopback_modes = ["go", "pnpm"]`. |
| sandbox.mise_dir | "." | Relative directory under the repo root where mise resolves worker toolchains. |
| sandbox.jail | "auto" | For `agent-run --jail`, use bubblewrap when available; `require` fails if unavailable, `off` disables it. `AGENT_KIT_JAIL` overrides this setting. |
| sandbox.jail_rw | [] | Additional existing absolute or `~/` paths writable in the jail, without `..` components. Git metadata, run records, host caches, and hidden paths remain protected. |
| sandbox.jail_hide | [] | Existing absolute or `~/` paths, without `..` components, hidden in the jail after writable mounts. |
| caps.token_hard | false | Enable a hard stop at six times the historical median uncached tokens; otherwise only warn. |
| notify.os | true | Send OS notifications; `false` disables them (`AGENT_NOTIFY=0` also silences). |
| notify.sound | true | Play the explicit notification sound where supported; `false` disables the sound. |
| verify.max_suites | 4 | `agent-brief lint` rejects a whole-suite Verify (a loop or glob over test files, `test/all.sh`, `AGENT_TEST_ALL=1`, `repo.check`, or more than this many suite files); a `Verify-full: yes — <reason>` header allows an exception. |
| verify.parallel | 3 | Maximum Verify lines run in parallel inside one host lock hold; a brief's `Verify-serial: yes` runs them one at a time. |
| verify.retry_max_minutes | 3 | A failing Verify line is retried once only if its first run took at most this many minutes; longer failing lines are reported without a retry. |
| verify.lock_wait_minutes | 60 | Longest a chain Verify waits for the `heavy` host lock. The Verify cap (`--verify-minutes`) starts after the lock is acquired. Exceeding this ends the chain as `NEEDS-PM: verify blocked: host lock held by <holder>`. `AGENT_CHAIN_LOCK_WAIT_SECONDS` overrides it. |
| hostlock.selftest | false | Marks this repo as an agent-kit self-test repo: its `agent-task check` and chain Verify queue behind other repos for the shared `heavy` host lock. Waiting longer than `AGENT_HOSTLOCK_STARVE_SECONDS` (default 1800) restores its normal FIFO turn. A `test/all.sh` full check holds `heavy` per suite batch and yields between batches to waiting `other`-class jobs; its suite budgets scale with host load (`AGENT_TEST_LOAD` test seam) and a timed-out suite is rerun once alone, reported as `FLAKY-TIMEOUT` when it passes. |
| chain.max_fix_rounds | 1 | Maximum fix rounds after a review `FIX` or tester `FAIL`: 1 (default), 2, or 3 (continue while BLOCK count drops). Round 2 escalates one tier; round 3 escalates if available or reuses round 2; other values are a config error. |
| chain.fix_scope | "in-scope" | Findings sent to fix rounds: `in-scope` (default) sends all BLOCKs plus SHOULD/NOTE inside `Owns` within ± 20 lines of the diff hunks; `block` sends BLOCKs only. `build/logs/<ID>.fix-pick.txt` overrides the whole pick (BLOCKs included) using exact `path:N — LEVEL: text` lines; unmatched lines are logged and ignored. |
| chain.diverge_growth_pct | 30 | Fix rounds diverge (`NEEDS-PM: fix rounds diverging`) when the diff grows more than this percent over the previous round. |
| chain.mass_edit_limit | 5 | Acceptance gate limit on files outside Owns after the coder stage; more ends the chain `NEEDS-PM`, while a brief `Mass-edit: allowed — <reason>` header lifts it. |
| chain.catch_up | "auto" | How a branch behind `origin/<base>` catches up. Before chain Verify: `auto` merges `origin/<base>` into a pushed branch (the remote has a branch of the same name, or it has an upstream; no history rewrite) and rebases an unpushed one; `merge` and `rebase` force that method; `off` skips catch-up (`agent-task pr` still refuses a behind branch); `at-check` merges nothing in the chain and leaves catch-up to `agent-task check` / `pr`. `agent-task check` on a clean committed branch behind `origin/<base>` merges `origin/<base>` first for `auto`, `merge`, `rebase` and `at-check`, and not for `off`; a dirty tree skips it with `catch-up skipped: dirty tree`, and a git conflict aborts, prints `catch-up conflict: <paths>` and exits non-zero. Plain `agent-task pr` behind a chain branch refuses as before, except `at-check` catches up like `pr --catch-up`; `--catch-up` merges under every value including `off`. Other values are a config error. |
| review.post | "inline" | inline, summary, or none; none prints the review without posting it. |
| review.label | "AI review" | Label in the [label · reviewer] prefix on every review item. |
| review.target_minutes | 10 | Positive soft review target in minutes; must be below the review cap. |
| review.cap_minutes | 0 | Optional positive hard review cap in minutes; 0 keeps the reviewer-specific default (75 for opencode, 60 for DeepSeek, 15 otherwise). |
| review.shell | true | opencode reviewers (`agent-opencode --role review`) get bash through `agent-run --jail` (the jail blocks writes outside allowed paths; network is not isolated, as for coding workers); edit, webfetch and external_directory stay denied. If the jail cannot start the review fails instead of running unjailed. A review that changes the worktree ends as `NO VERDICT: reviewer modified the worktree (<paths>)`. `false` keeps the old read-only reviewer with no shell. |
| workspace.repos | [] | Workspace-relative globs used to discover repositories and worktrees. |
| workspace.worktrees_dir | "wt" | Workspace-relative directory used for task worktrees. |
| workspace.setup | "" | Host-side command run once in each task worktree after `agent-task start`; empty disables setup. |
| tracker.kind | "" | Issue tracker adapter: `""` (disabled, no sync or output) or `"meegle"`. |
| tracker.post | false | Opt-in write switch for tracker sync on `agent-task done`; `false` prints a dry-run preview without posting. |
| tracker.retest_transition | "" | Meegle workflow transition ID to move a fixed bug to retest after commenting; empty posts comment only. |
| tracker.deploy_check | "" | Shell command run via `bash -c` from the repo root (or once at the workspace root) before reporting; non-zero skips reporting without failing `done`. |
| tracker.deploy_env | "" | Environment name shown in `**Fixed on …**`; empty uses `<base branch> (not deployed yet)`. |
| quality.enabled | false | Opt-in switch for both quality tiers: the tier 1 static gate in `check` and the tier 2 `quality` stage after review. Agent-kit's own `.agent-kit.toml` enables it. |
| quality.diff_lines | 1000 | Tier 2 trigger: a diff with more changed lines than this (base..worktree, excluding `quality.exclude_paths`) runs the `quality` stage. A brief's `Stages:` header listing `quality` forces it regardless of size. |
| quality.max_file_lines | 800 | Tier 1 finding when a changed file has more lines than this. |
| quality.max_function_lines | 120 | Tier 1 finding when a function in a changed file has more lines than this. |
| quality.max_growth_lines | 100 | A file/function already over its limit in the base branch may grow by max(this, `max_growth_percent` of its base size) per MR (SHOULD); more is BLOCK. 0 is allowed (0 with `max_growth_percent` 0 = no growth allowed). |
| quality.max_growth_percent | 5 | Percent of the base size used in the growth allowance above. 0 is allowed. |
| quality.duplicate_lines | 8 | Tier 1 finding when a block of this many normalized lines repeats. |
| quality.literal_count | 5 | Tier 1 SHOULD finding when a string literal newly added on the diff repeats more than this count. |
| quality.exclude_paths | [...] | `fnmatch` globs ignored by quality diff measurement and tier 1 (shipped defaults skip generated files, lockfiles, state docs, reports and test fixtures). |
| quality.checklist | "" | Optional checklist path relative to the repo root; empty uses `<pm_dir>/prompts/quality-checklist.md` (default `docs/prompts/quality-checklist.md`) when present, else the shipped checklist. |
| public.guard | false | Opt-in switch for the private-data guard (`agent-kit public-guard`) on git commits, pushes, and outward GitHub text. |


Codex writing workers without cache flags, DeepSeek/GLM, Qwen, and agy writing workers on file-token accounts request the shared jail. Jailed agy runs have full permissions; the default keyring account and other unjailed agy runs use the allow-list. The default agy account is unjailed and is not a credential boundary. The jail keeps Git metadata and host toolchains read-only. Go, npm, pnpm, Gradle, and pip use private stores under `${XDG_CACHE_HOME:-~/.cache}/agent-kit-jail`; these are separate from host build caches. The worker can read the run registry, but can write only its own temporary run directory. Jail-enabled records include `jail` and `jailReason`.

The jail clears the host environment and passes only an explicit allowlist: `PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`, `TERM`, `COLORTERM`, `LANG`, `LC_ALL`, `LC_CTYPE`, `TZ`, `NO_COLOR`, `FORCE_COLOR`, `XDG_CACHE_HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME`, `SSL_CERT_FILE`, `SSL_CERT_DIR`, `NODE_EXTRA_CA_CERTS`, `HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY`, `http_proxy`, `https_proxy`, `no_proxy`, `AGENT_RUNS_DIR`, `AGENT_KIT_LIB`, `AGENT_KIT_HOME`, `AGENT_KIT_SHARE`, `AGENT_KIT_PYTHON`, `AGENT_KIT_NO_ADDENDUM`, `AGENT_KIT_RELEASE`, `AGENT_REAL_HOME`, `AGENT_TASK_BASE`, `AGENT_TASK_ID`, `AGENT_TASK_REPO`, `AGENT_TYPECHECK_REUSED`, `AGENT_NOTIFY`, `MISE_DATA_DIR`, `MISE_STATE_DIR`, `MISE_CACHE_DIR`, `CODEX_HOME`, `CLAUDE_CONFIG_DIR`, `DEEPCODE_BASE_URL`, `DEEPCODE_MODEL`, `DEEPCODE_REASONING_EFFORT`, and `OPENCODE_DISABLE_MODELS_FETCH`. Credential-shaped names (`*TOKEN*`, `*SECRET*`, `*PASSWORD*`, `*_KEY`, `SSH_AUTH_SOCK`, `SSH_ASKPASS`, `GIT_ASKPASS`, `GH_*`, `GITLAB_*`) are never passed even if listed. Codex runs also set `shell_environment_policy.exclude` to those same credential patterns. The jail masks `~/.ssh`, `~/.netrc`, `~/.gitconfig`, and `~/.config/git` (and `$XDG_CONFIG_HOME/git`) and mounts a generated read-only git config (`GIT_CONFIG_GLOBAL` with `GIT_CONFIG_NOSYSTEM=1`) containing only identity (`user.name`/`user.email`) and `safe.directory = *` (never `credential.*`, `include.*`, or `url.*.insteadOf`).

Worker launchers detach into a new session by default, so the worker keeps running and writes its final record
after the calling shell or PM session ends. Pass `--attached` or set `AGENT_RUN_ATTACHED=1` to keep the worker in
the caller's foreground session; `run.json` records the boolean `attached` field for every launcher run.


Claude hooks installed by `agent-kit install-hooks` support these guard settings:

- `AGENT_KIT_PM_GUARD=0` disables Claude PM context and polling warnings.
- `AGENT_KIT_CONTEXT_WARN` sets the context warning threshold (default 150000 tokens).
- `AGENT_KIT_CONTEXT_STEP` sets the additional tokens between context warnings (default 50000).
- `AGENT_KIT_IMAGE_MAX_PX` sets the read guard image long-side limit (default 1280 pixels).

## Workspace mode

A directory can own several repositories and worktrees by placing a `.agent-kit.toml` with a `[workspace]`
section at its root; this header selects workspace mode even when the root is itself a git repository. From any
claimed descendant, `agent-kit root` prints that physical root and `agent-kit root --mode` prints `workspace`.
An ancestor workspace claims a nested git repository only when its path matches one of `workspace.repos`; an
unlisted repository remains in repo mode. Non-git descendants are claimed without a glob match. Broken or
repo-style ancestor configs are ignored, while an invalid config at the selected root is reported normally.

~~~toml
[workspace]
repos = ["cs-refactor/*/*", "wt/*"]
worktrees_dir = "wt"

[agents]
allowed = ["codex", "deepseek"]
~~~

## Provider profiles

Run registry entries may include `launcher`, supplied automatically by the four agent wrappers. The monitor and Office display `launcher/model` when a model is known (for example `agent-codex/minimax-m3.1`); otherwise they display the launcher and append `@provider` only when that provider is not the launcher's default. Older entries without `launcher` keep their existing agent label.

A model registry row may specify `providers = ["default", "gateway"]` to try providers in order. Two or more names render as `--providers default,gateway`; one non-default name renders as `--provider NAME`. `default` uses the tool's own configuration. The two options are mutually exclusive. DeepSeek and Codex chain reviewers use the selected registry row’s providers. Resume keeps the recorded provider and does not fail over.

A model registry row with `tool = "agy"` may set `accounts = ["acc1", "acc2"]` to consider only those accounts during quota checks and append the best eligible account to `--account`; non-agy rows reject `accounts`. Claude models run through agy do not require `ask_first = true` (non-agy Claude models still require user approval).

A row may set `like = "<target>"` to inherit all keys from `<target>` except `like`, `accounts`, `note`, `until`, and `tool_default`. Launch lines may include `{model}` to substitute the row's `id`. A new model can be added in five lines:

```toml
[model.agy-hydrogen-medium]
like = "agy-hydrogen-high"
id = "gemini-4-hydrogen-medium"
roles = ["coding", "review"]
ask_first = false
```

A row may set `peak_utc = ["mon-fri 01:00-04:00"]` for UTC windows using a day, day range, or comma list and a 24-hour start-end time (end exclusive; windows do not cross midnight). During a window, `agent-route pick` skips the row unless `--include-ask` is passed (`ask=yes`), and `agent-chain --reviewer deepseek` refuses with exit 2 unless `--allow-peak` is passed; `like` rows inherit this key.

Registry overrides (`~/.config/agent-kit/models.toml` or `AGENT_KIT_MODELS`) ignore unknown keys, sections, `[quota_floor]` keys and `[pool_limits]` pools with one stderr warning (`models: <path>:<line>: unknown key <key> (ignored; newer agent-kit?)`), while invalid values for known keys stay errors; the shipped `share/models.toml` stays strict. Run `agent-kit models --check [path]` to validate strictly for any file. A missing override named by `AGENT_KIT_MODELS` warns only under `--check` and otherwise behaves as an absent file.

Set `[providers] allowed = ["default", "gateway"]` to restrict provider names for this repo; an absent or empty list allows all names, including for explicit `--provider`. Set `down_minutes = 15` (a positive integer) to change the default health cooldown. Health is shared across repos in `${AGENT_KIT_CACHE:-${XDG_CACHE_HOME:-~/.cache}/agent-kit}/provider-health.json`. Before launch, candidates marked down are skipped and others are probed with a one-token chat completion. Connect errors, timeouts, 401, 403, 429 and 5xx mark a provider down; other HTTP responses count as usable. Codex's default and profiles without a `base_url` are not probed. Set `AGENT_KIT_PROVIDER_PROBE=0` to disable probes. A DeepSeek attempt that fails with an HTTP 5xx or request timeout records a strike in the cache. A second strike within `down_minutes` marks that provider down for the same interval, even if its probe succeeds. With no output tokens, the first failure is retried once on the same provider, then a down provider is skipped for the next candidate. A DeepSeek or Codex resume with `--providers` stays on the session’s provider and exits 75 if it is down. A chain reviewer whose provider is down gets one fresh retry before or after resume. Other failed attempts with no output tokens use a second probe to detect failure. If no provider is usable, or the ID belongs to a running chain, the wrapper exits 75. Keys are sent only in the authorization header and never stored in the health cache.

`agent-deepseek <ID> --provider NAME` and `agent-codex <ID> --provider NAME` run the worker against a
gateway instead of the default endpoint. The profile is a JSON file named after the provider:

~~~
${AGENT_KIT_PROVIDERS:-$HOME/.config/agent-kit/providers}/<name>.json
~~~

`<name>` must match `^[a-z0-9][a-z0-9_-]*$`; `openai`, `ollama` and `lmstudio` are reserved and refused.
The file holds:

~~~json
{
  "base_url": "https://gateway.example.test/v1",
  "codex_base_url": "https://gateway.example.test/codex/v1",
  "api_key": "sk-FAKE-KEY-000000",
  "model": "minimax/minimax-m3.1-flash",
  "models": {
    "minimax/minimax-m3.1-flash": {
      "max_output_tokens": 65536,
      "context_window": 1000000
    }
  }
}
~~~

Only `api_key` is always required, plus `base_url` for deepseek and `codex_base_url` for codex. `model`
is the default model when `--model` is not given. DeepSeek reads `DEEPCODE_BASE_URL` and
`DEEPCODE_API_KEY` from the environment; Codex gets the endpoint through `model_provider`/`model_providers`
arguments and reads the key from `AGENT_KIT_PROVIDER_KEY`.

These limits apply only to `agent-codex`; a model absent from `models` gets no limits and uses the gateway default cap (4096 on Vercel).
`max_output_tokens` and
`context_window` are independently optional integers from 1 to 10000000. The context window is passed
to Codex. An output limit starts a loopback-only proxy which inserts `max_output_tokens` into JSON
Responses requests only when the field is absent. The key passes through as an Authorization header
and is never stored by the proxy. This avoids Vercel AI Gateway’s default 4096-token output limit
when Codex omits the field. Resumes apply the effective model’s limits again.

The key never reaches the worker through an argv: it is exported into the worker's environment only, so it
never appears in a log, in the registry, in `<ID>.out` or in the usage line. A deepcode worker reads the key
from its own environment (`DEEPCODE_API_KEY`), never from a file or an argument. A profile that is missing,
unparsable, a symlink, not owned by the current user, readable or writable by group or other, or missing a
required key is refused with exit 2 and `agent-<worker>: provider <name>: <reason>`; the worker never runs.
Keep the profile private: every group/other permission bit must be unset (use 0600), and the providers
directory must be owned by the current user and must not be group/other-writable:

~~~sh
chmod 600 ~/.config/agent-kit/providers/gw.json
chmod 700 ~/.config/agent-kit/providers
~~~

Never run the wrappers under `bash -x` when a provider key is configured: the key lines run with the shell
trace off, so the secret is not printed, but an xtrace of the whole session is still the wrong place for a
live key.

A resume without `--provider` keeps the provider of the first run (the registry field `provider`), so the
worker talks to the same endpoint. The usage line then reports `provider=<name>` instead of the host from
`~/.deepcode/settings.json` or `openai`.

## Antigravity CLI (`agent-agy`)

Include `"agy"` in `agents.allowed` to enable `agent-agy <ID> [--model M] [--effort E] [--minutes N] [--role R] [--account NAME|auto] [--account-min N] [--resume last|<conversation-id>] [--auto-resume N] [--allow "<words>"] [--allow-claude] [--min-quota N] [--preset worktree] [--go] [--pnpm] [--edit-only] "<prompt>"`, `agent-agy --quota [--account NAME|all]`, `agent-agy --models [--account NAME]` (exit 0; exit 2 for bad or not-logged-in account; exit 3 if unavailable), or `agent-agy --account-add NAME`.
- Accounts: `default` is the OS-keyring account used today; the default agy account is unjailed and is not a credential boundary. Every directory `${AGENT_AGY_ACCOUNTS_DIR:-$HOME/.config/agent-kit/agy-accounts}/<name>/` (name `^[a-z0-9][a-z0-9-]{0,31}$`) is an extra account; it is logged in only when `.gemini/antigravity-cli/antigravity-oauth-token` exists and is non-empty. `agent-agy --account-add <name>` creates the directory with mode 700 and runs `agy` interactively; re-running it for a half account retries login, while a failed login removes that account directory. A ready account cannot be added again (exit 2).
- Account environment: for an extra account every `agy` call (quota and run) gets `HOME=<account dir>` and `SSH_CONNECTION` set (the caller's value, else `127.0.0.1 0 127.0.0.1 22`), plus `AGENT_RUNS_DIR`, `AGENT_KIT_LIB`, `AGENT_REAL_HOME=<real HOME>` and a `PATH` whose `~`/`$HOME` entries are expanded to the real HOME, so child commands (`agent-ask`, `agent-status`, `agent-brief`, `agent-task`, `git`) still see the user setup. Unjailed extra-account calls pass `GIT_CONFIG_GLOBAL=<real HOME>/.gitconfig`; jailed runs omit it so the jail's generated git config is used instead.
- Selection: `--account auto` is the default when at least one extra account exists (otherwise `default`, with no quota read). `auto` reads the quota of each logged-in account (cached 600 s in `$RUNS/agy-quota/<name>.json` with its read time; the entry of the account a run just used is dropped); each extra-account quota read is capped at 30 seconds, configurable with `AGENT_AGY_QUOTA_SECONDS`. Tokenless accounts are skipped. The remaining selection rules are unchanged: eligible accounts meet `--account-min N` for all rows needed by the model pool and are sorted by soonest weekly reset, then higher five-hour percentage, then name.
- Mid-run exhaustion: when a fresh `auto` run ends without a success result, that account's quota is read again uncached; if a needed row is below 5%, `quota-exhausted` is recorded in its cache entry and one new fresh run starts on the next eligible account (each account is left behind at most once, so a chain can walk through the remaining accounts), with the original prompt plus `Previous attempt stopped on quota. Continue from the current working tree; do not redo finished steps.` Each attempt gets its own conversation and the registry ends with the last account. A run pinned with `--account <name>` never switches.
- The run record stores `account`. `--resume` reuses that recorded account (records without it mean `default`) and never re-selects; an explicit `--account` that differs from the record exits 2.
- `agent-agy --quota` keeps printing the default account's raw table; `agent-agy --quota --account <name>` prints that account's raw table (a read that hits the cap exits 124), and `--quota --account all` prints one `== <name>` header per account followed by its table (`not logged in` for a tokenless account, `quota unavailable` for a failed read; exit status 1 if any failed). Extra-account quota reads use `AGENT_AGY_QUOTA_SECONDS` when it is an integer from 1 through 9999; other values use 30 seconds. Explicit account runs and resumes of a tokenless account exit 2 without calling agy.
- `agent-agy --models [--account NAME]` lists accepted model slugs. `AGENT_AGY_MODELS_TTL` sets the cache lifetime in seconds (default 86400; invalid values use the default); `AGENT_AGY_NO_MODEL_CHECK=1` skips launch validation. Launch refuses a model absent from the selected account's `agy models` list (exit 2); an unavailable list never blocks launch.
- `agent-agy --help` or `agent-agy -h` prints the usage line and exits without checking permissions or launching agy.
- Quota check (`agent-agy --quota`): prints the Antigravity pool quotas (`agy -p "/usage"`, no model call, no ID, no registry entry) and exits 0 (exit 3 if `agy` is not in `agents.allowed`; non-zero exit prints `agent-agy: could not read quota`).
- Models (default `gemini-4-hydrogen-high`): must match `^(gemini-[0-9.]+-[a-z]+(-(low|medium|high))?|gpt-oss-[0-9a-z]+(-(low|medium|high))?)$` (e.g., `gemini-4-hydrogen-{low,medium,high}`, `gemini-4-argon-{low,medium,high}`, `gpt-oss-120b-medium`), or with `--allow-claude`, `^claude-(opus|sonnet)-[0-9]+-[0-9]+(-(low|medium|high))?$`. Without `--allow-claude`, any `claude-*` model is refused with exit 2 (`claude models are reserved for the PM`).
- Claude quota guard (`--allow-claude`, `--min-quota N`): when running a `claude-*` model with `--allow-claude`, the shared "Claude and GPT models" pool (the Claude pool is shared with GPT-OSS) must have at least `--min-quota N` percent (default 20, integer 0–100, invalid value exits 2) left in both its weekly and five-hour windows. If either window is `< N%`, either row is missing, or the quota call fails, `agent-agy` prints `agent-agy: Claude pool low (weekly=<w>% five-hour=<f>%, min=<N>%): use real Claude` to stderr and exits 4 without starting `agy`, allowing the PM to fall back to real Claude. Otherwise it prints `agent-agy: Claude pool ok (weekly=<w>% five-hour=<f>%)` and continues.
- Exit codes: 0 on success; 2 on bad ID/args/model/min-quota/account name or `claude-*` without `--allow-claude`, or when an explicit `--account` differs from the account recorded for `--resume`; 3 if `agy` not in `agents.allowed`; 4 if Claude pool low, quota unreadable, or no account is eligible under `auto`; 7 on stream interrupted after `--auto-resume`; 75 on refused resume or when the ID belongs to a running chain.
- Denied actions exit 5 and record `blocked: <commands>` in the registry and output; `--resume last` prints the previous denial.
- Final verdicts (exit 5 on denial, exit 7 on interruption; one `.pm` line and one notification): `blocked: <command>` for a denied command, `blocked: denied <action>: <path>` for a denied non-command tool such as `read_file` (the path comes from the last step of that tool), `asked, no answer: <question>` when the worker's `agent-ask <ID> "…"` got no answer, and `worker stream interrupted (resume: agent-agy <ID> --resume last)` (exit 7, registry `interrupted: <error>`) when a stream interruption persists. An unanswered ask is never auto-resumed; answer it with `agent-agy <ID> --resume last "<answer>"`.
- `--resume last` uses the last valid conversation ID from result, top-level, or step update events; it works after a cap kill that left only step events. A capped or killed run can continue with `agent-agy <ID> --resume last "<remaining steps>"` in the same worktree.
- `--preset worktree` adds `git branch --show-current`, `git rev-parse`, `find`, `grep -rn`, and `pwd`; it omits `rg` (`--pre` runs programs) and `sed -n` (`w` writes files), so agy reads files with read_file. `find` is not read-only (`-exec`, `-delete`, `-fprint*`), so use this preset only in disposable worktrees. `--go` configures offline Go builds (jailed runs use `GOMODCACHE=/tmp/agent-kit-cache/go-mod`, `GOPROXY=file:///tmp/agent-kit-cache/go-mod/cache/download`, `GONOSUMDB` from the host's `go env GOPRIVATE`/`GONOSUMDB`, empty `GONOPROXY`, `GOPRIVATE` unset, and `GOFLAGS=-mod=mod`; default-account/unjailed runs allow `go` via the allow-list and use the host module cache with `GOPROXY=off`) and appends the offline Go prompt note. `--pnpm` adds `pnpm run verify`, `pnpm run test`, `pnpm run typecheck`, `pnpm run lint`, `pnpm run format`, `pnpm exec vitest`, `pnpm exec prettier`, and `bash scripts/check.sh`; prefix matching also allows write variants such as `pnpm exec prettier --write`.
- Rules match prefixes per word list; `find` requires an explicit rule or the worktree preset, `sed -n` an explicit rule.
- Auto-resume: a denied command or interrupted stream resumes the same conversation up to `--auto-resume N` times (0–5, default 2), within the original `--minutes` budget; repeated denials stop the chain.
- SSH environment: `agy` treats a shell with `SSH_CONNECTION`/`SSH_CLIENT` set as an SSH session and keeps a token file under `HOME` instead of using the OS keyring. For the `default` account `agent-agy` unsets `SSH_CONNECTION`, `SSH_CLIENT`, `SSH_TTY` and `SSH_AUTH_SOCK` (keyring mode); for an extra account it unsets the other three and sets `SSH_CONNECTION` (the caller's value, else `127.0.0.1 0 127.0.0.1 22`) together with `HOME=<account dir>`.
- Permissions allow-list: headless `agy` auto-denies shell commands unless matched by `permissions.allow` in `--settings <json>`. Jailed file-token writing runs pass `--dangerously-skip-permissions`; fallback runs pass the default command prefix list (`git status`, `git diff`, `git log`, `git show`, `git ls-files`, `ls`, `cat`, `head`, `tail`, `wc`, `grep`, `agent-ask`, `agent-status`, `node --test`, `bash test/run.sh`, `bash test/forge.sh`, `bash test/cache.sh`, `bash test/task-ws.sh`, `bash test/gitlab.sh`) plus `agy.allow` and any repeatable `--allow "<words>"` rules (each becomes `command(<words>)`; values containing `*`, newline, `&`, `;`, `|`, `$`, backtick, `>` or `<` are rejected with exit 2). `agy.allow` uses the same rejection rules, also rejects empty or whitespace-only items and tabs, and is read once at launch, not between auto-resume attempts. No `bash`, `sh`, `python3`, `node`, `env`, `find`, `sed`, `git add|commit|push|checkout|reset`, `rm`, `mv`, `cp`, or `curl` is allowed by default.
- Sandbox warning: `agy --sandbox` is not passed (no sandbox, worker can write anywhere the user can).

## Offline toolchains

Codex build/test workers can use `agent-codex --go`, `--pnpm`, `--flutter`, and `--npm` (combinable with each other and `--gradle`).
These flags resolve host toolchains from `PATH` or mise in `sandbox.mise_dir` (default `.`), prepend them to
the worker `PATH`, and configure offline caches. Node pins come from `.nvmrc`, `.node-version`, or the lower bound
in `package.json` `engines.node`; pnpm pins come from an exact `packageManager` value or the lower bound in
`engines.pnpm`. Go uses `GOMODCACHE`, `GOPROXY=off`, `GOFLAGS=-mod=mod`, and `build/go-cache`; pnpm uses its
store plus `build/pnpm-cache` with `install --offline` and `engine-strict=false` (the standalone pnpm binary
cannot probe `node` inside the sandbox and falls back to its embedded Node). With pnpm 11 or newer, the store is
isolated at `build/pnpm-store` because pnpm's SQLite index cannot be opened in the shared read-only host store.
Flutter copies the resolved host SDK into `build/flutter-sdk/<version>` because Flutter writes SDK stamps and locks;
the worker uses that private copy, `build/pub-cache`, and `build/flutter-home`. The copy is reused, so disk cost is
one complete SDK copy per Flutter version per ROOT. npm uses `build/npm-cache`, disables audit/fund/update notices,
and runs offline. With `--npm --pnpm`, both package-manager settings remain active and npm's cache path wins.

Missing dependencies are warmed by the PM with `agent-kit warm go|pnpm|flutter|npm <dir>`; `agent-kit warm go <dir>` warms the jail module cache (`${XDG_CACHE_HOME:-~/.cache}/agent-kit-jail/go-mod`) on the host with `GOMODCACHE` set to the jail cache, `GOPROXY="file://<host GOMODCACHE>/cache/download,https://proxy.golang.org"`, `GONOSUMDB` from the host's `go env GOPRIVATE`/`GONOSUMDB`, `GONOPROXY=""`, `GOPRIVATE` unset, and `GOFLAGS=-mod=mod`. When a private dependency is missing from the host cache, `agent-kit warm go` exits non-zero and prints a line naming the missing `module@version` (`agent-kit warm go: missing <module>@<version> from host cache ...` or Go's lookup error naming `<module>@<version>`). The other warm commands work in temporary `build/warm/<tool>.XXXXXX` directories, so the requested repo is never modified.
Run `agent-kit warm pnpm <dir>` once for each repository using pnpm 11 or newer to populate `build/pnpm-store`.
Flutter copies the project except `.git`, `build`, and `.dart_tool`, then runs `flutter --version` and
`flutter pub get --enforce-lockfile`; npm copies only `package.json`, its lock file, and optional `.npmrc`, then runs
`npm ci --ignore-scripts --no-audit --no-fund`. Flutter requires `pubspec.lock`; npm requires `package-lock.json` or
`npm-shrinkwrap.json`. pnpm likewise copies only its manifests.
Workers must ask with `agent-ask` for missing dependencies and keep to the offline caches (modes in `sandbox.loopback_modes` can open local sockets for tests).
`sandbox.mise_dir` is a quoted relative path and rejects absolute paths and `..` components.

`agent-kit workspace repos` expands those globs and prints only git repositories and worktrees, relative to
the workspace root and sorted. Logs, run cwd, PM paths, and configuration all use the workspace root.
Workspace keys are rejected in a repo-mode config.

Use `agent-kit init --workspace` to create a new workspace config explicitly. Plain `agent-kit init` initializes
only an already resolved repository or workspace and never turns an arbitrary directory into a workspace.
`agent-run` and the agent launchers refuse directories that are neither git repositories nor inside a workspace.

## Workspace tasks

In workspace mode, each task brief names one or more repositories and their shared target branch in the header before the first
`##` heading:

~~~markdown
Repo: cs-refactor/apps/example, old-system/apps/example · Base: release · Hotfix: no · Version: Example release row
~~~

The header may share a line with other `Key: value` segments separated by ` · `. Each comma-separated `Repo` is a
distinct workspace-relative path listed by `workspace.repos`. `Base` accepts a
branch, `origin/<branch>`, or `origin/<branch>@<commit>` and is normalized to the branch. `Hotfix` is `yes` or
`no` (default `no`), and `Version` is free text. In repository mode, `Base` overrides `repo.base_branch`, while
`Repo` is rejected.

In single-repo mode, `agent-task start <ID>` creates the task branch (`--dry-run` previews; pre-created branches refuse with a recovery hint), `agent-task check <ID>` runs `repo.check` as a separate manual command, and `agent-task pr <ID>` pushes the branch and opens or updates the PR without running `repo.check` (it only prints `check reused` when a record for the clean HEAD exists).

In both repo and workspace modes, `agent-task start <ID> --bug <meegle-url>` fetches a Meegle bug via the `meegle` CLI in memory (no raw JSON on disk), masks secrets and `goapi` file URLs, downloads attachments and inline images to `build/scratch/<ID>/`, and writes a `bug` brief stub at `<pm.briefs_dir>/<ID>.md` without creating a branch, worktree, or commit (`--dry-run --bug` prints the stub to stdout and writes nothing; refuses an existing brief or `--worktree`). Complete `Owns`, `Cause`, `Fix`, and `Verify`, then run `agent-task start <ID>`.

`agent-task start <ID>` preflights every named repository (in repo mode `--dry-run` previews; pre-created branches refuse with a recovery hint), then fetches the shared base and creates the same task
branch in one isolated worktree per repository without switching
or cleaning the shared checkout. With the default directory and branch prefix, repository `apps/example` and task
`T1` use `wt/apps.example@task-T1`; the full relative repository path is part of the name, so repositories with
the same basename remain distinct. The command prints the absolute worktree paths in `Repo` order. Workers must do
task work in those printed directories.

When `workspace.setup` is configured, `start` runs `bash -c` with that command in each task worktree after writing
the task state. Successful worktrees are recorded in `<ID>.setup`; a failed setup stops `start`, and rerunning it
retries only worktrees not yet recorded. Setup runs on the host with `AGENT_TASK_ID`, `AGENT_TASK_REPO`, and
`AGENT_TASK_BASE` set for the current worktree. Its output is not printed: every run of the command appends to
`build/logs/<ID>.setup.log` under one `== <repo> ==` header, and stderr gets one line per repository,
`setup ok: <repo> (log build/logs/<ID>.setup.log)`. A failure prints `setup failed: <repo> (exit N)`, then the last
20 lines of that log, then the usual failure text and non-zero exit. Stdout stays the worktree path list, so a
resumed `start` prints the same lines as the first one. Repository-mode `start` has no setup step.

Lifecycle state is stored at `ROOT/build/tasks/<ID>.json` with `id`, normalized `base`, `hotfix`, `version`,
`branch`, `created`, and an ordered `repos` array of `{repo, worktree}` entries. Readers also accept the older
top-level `repo`/`worktree` shape. Before any push, `agent-task pr` requires every worktree to be clean and every
existing MR to be open. A repository with no commits ahead of `origin/<Base>` is skipped; if all are skipped the
command refuses. For each participant it pushes the branch and creates or updates a Draft PR/MR without ever running or reusing `repo.check`.
When two or more participate, every description gets a `Linked MRs` section containing all participating
repositories and URLs. The workspace brief stays outside the repositories and is never committed or removed. Workspace
`agent-task check` sets `AGENT_TASK_BASE` to each worktree's merge-base SHA with `origin/<Base>` while running `repo.check`.

`agent-task done` preflights every repository and removes nothing unless each task tip is contained by its fetched
base or the forge reports that exact tip merged, and no task branch is checked out elsewhere. It then removes all
task worktrees and local branches before deleting state; entries whose worktree and branch are already absent are
treated as cleaned so a partial cleanup can be rerun. Removal never uses force. Remote branches are never deleted,
and no other worktree or shared-checkout HEAD is changed. For hotfixes, whether to back-merge or cherry-pick
remains the user's decision.

## Tracker sync

When `[tracker] kind = "meegle"` is set and a brief header includes `Bug: <meegle-url>`, `agent-task done <ID>`
syncs the fix back to Meegle after the merge check passes (once per task in workspace mode). `agent-task pr` never
posts to the tracker. The project key is resolved from the `Bug:` URL (`url decode` + `project search`); there is no
`tracker.project_key`.

- **Dry-run default:** `tracker.post` defaults to `false`. In dry-run mode, `done` resolves the URL and prints
  `tracker (dry-run): comment on <work_item_id>:` followed by the comment and (when set)
  `tracker (dry-run): transition-state <transition_id>`, making no write calls and recording nothing. Enable
  `tracker.post = true` per repo only after the user approves posting.
- **Deploy probe and `agent-task report`:** if `tracker.deploy_check` is non-empty, it runs via `bash -c` from the repo
  root (in workspace mode, once at the workspace root) first; a non-zero exit prints
  `agent-task: tracker: deploy check failed (exit N); not reporting fix; rerun: agent-task report <ID>` to stderr and
  skips reporting while `done` finishes normally. Once deployment is ready, run `agent-task report <ID> [--base <branch>]`
  to rerun only the tracker step after the task is done (if the local task branch or worktree still exists, `report`
  refuses with exit 1 and `refusing: <ID> is not done; run agent-task done <ID>`; `done` writes
  `build/logs/<ID>.done` after its merge check, and without it `report` refuses with
  `refusing: <ID> has no done record; run agent-task done <ID>`). In single-repo mode it reads the
  brief from disk or the last content revision in the base branch history (`git log --diff-filter=AM -1`). In workspace
  mode `report` reads the on-disk workspace brief only (workspace briefs stay outside git); when missing it prints
  `agent-task: tracker: brief not found: <path>` to stderr and exits 0. Both modes read `build/logs/<ID>.chain.md` from
  the main checkout (or workspace root) and share `build/logs/<ID>.tracker` so already-posted actions are skipped.
- **Comment contents:** every text passes through secret masking and is formatted in Markdown in order:
  `**Fixed on <deploy_env, or "<base branch> (not deployed yet)">**`, `**Root cause:**` (`## Cause`),
  `**Solution:**` (`## Fix`), `**Evidence:**` (optional PM-written `## Evidence` section plus `- passed: <command>`
  for each passing `Verify PASS:` / `Verify FLAKY:` line of the last Verify block in `build/logs/<ID>.chain.md`, or
  `- automated checks: not recorded`), and `**Please retest:**` (`## Retest`). Comments never contain PR/MR URLs,
  task branch names, task IDs, model names, or agent names.
- **Transition and idempotency:** after `meegle comment add`, `done` calls `meegle workflow transition-state` when
  `tracker.retest_transition` is non-empty (otherwise prints `agent-task: tracker: no retest_transition set; comment only`).
  Posted actions (`done comment`, `done transition <id>`) are recorded in `build/logs/<ID>.tracker`; reruns skip
  recorded actions with `agent-task: tracker: already posted <action>`. Any tracker error prints one masked
  `agent-task: tracker: <error>` warning and leaves `done`'s exit status unchanged.

## Task close, usage ledger and scorecard

`agent-task close <ID> [--size S|M|L] [--result pass|fix|fail] [--note "<text>"] [--runs <id>[,<id>…]] [--pm-since <ISO>] [--force]`
does the PM's bookkeeping after a task verdict, in one command and at most five output lines (one names the `token_log.md` path it wrote):

- it sums every usage-ledger record of the task, inserts one `token_log.md` row directly below the table header
  (newest first), appends one record to `<pm.pm_dir>/scorecard.jsonl`, sets `"closed": "<ISO time>"` in each
  matched run's registry record, and prints `STATUS: - <ID> (<date>, closed): <result>; <N> runs, …` for the PM
  to paste into `STATUS.md`;
- runs are `--runs` when given, otherwise every `build/logs/<run>.usage.jsonl` whose run id matches
  `^<ID>(-(review|rev|fix|qc)[0-9A-Za-z-]*)?$`, so `AK-close` never picks up `AK-close-a`; `--runs` names the runs
  explicitly when a task used another suffix;
- ledger model/provider use registry values first and fall back to the parsed usage line; an absent role is inferred
  from the last `-` segment when it is `review`, `rev`, or `qc` followed by optional digits, or otherwise coding.
  Close applies these fills to older records too;
- input tokens are `prompt + cached` for Google (agy, whose cached counter is separate) and `prompt` for other
  providers. The row keeps `<cached>% cached` for one provider; with multiple providers it lists each provider's
  percentage in first-seen order, such as `(cached api.deploy.com 90.0%, google 75.0%)`;
- the row is `| <date> | <ID> | <launcher/model (role)> per run, repeated runs as ×N | <requests> req,
  <input> prompt (<cached>), <output> out | <note> |`, with pipes in note and model text escaped;
- PM usage comes from Claude transcripts under `AGENT_CLAUDE_PROJECTS`, or `~/.claude/projects` by default.
  The window starts at `--pm-since` when supplied, otherwise at the latest valid scorecard `closed_at`, or the
  earliest task run `started` (the close time if none exists). It ends at the close time. Matching transcript
  records must have a cwd at or under the main checkout; streamed messages are counted once by message ID;
- a registry record whose status is `running` is skipped and named in the output, so a live run is never claimed.
  Closed runs are not failures in the Monitor: a handled `killed` run shows as finished for its linger, then leaves;
- a `--runs` id must match `^[A-Za-z0-9._-]+$` (the task-ID alphabet); anything else is exit 1
  `bad run id: <id>` and never becomes a path;
- the scorecard line is written before the `token_log.md` row, so the idempotence guard always sees a close that
  half-finished; both files are written through the same `O_NOFOLLOW` append as the ledger, so a planted symlink in
  the PM directory is refused (exit 1, `cannot write <path>`);
- close is idempotent: a second close of the same task refuses with `already closed: <ID>; use --force`
  (exit 1) and `--force` writes again. No ledger records for the task is exit 1 `no runs recorded for <ID>`.

The ledger is what makes the totals survive. Each launcher appends one line to
`build/logs/<ID>.usage.jsonl` right after it publishes the final `usage:` line of `<ID>.out`
(`python3 lib/ledger.py append <logs_dir> <run_id> "<usage line>" <registry file>`; a `usage: unavailable` line
stores `usage: null`). One JSON line per run carries `id`, `time`, `launcher`, `agent`, `model`, `provider`, `role`,
`effort`, `status`, `started`, `ended` and the parsed `usage` object. The ledger is append-only, opened with
`O_NOFOLLOW` like `build/logs` elsewhere (a planted symlink is refused), and silent on any failure: it never
changes a launcher's exit status. The registry itself keeps only the last run's `usage`, which is why the ledger
exists.

The scorecard record is `{"date", "task", "size", "result", "note", "runs": [<ledger records>], "totals":
{"requests", "prompt", "cached", "output", "by_provider": {"<provider>": {"prompt", "cached"}}},
"pm": <PM usage or null>, "closed_at": <ISO time>}`; `prompt` is normalized input tokens and provider entries
retain first-seen order. `size` is `-` when `--size` was not given. PM usage includes the transcript source,
window, request and token counts, and request, input and output totals by model and by Claude account
(`~/.claude`, `~/.claude-*`, `CLAUDE_CONFIG_DIR`). `agent-kit pm-usage [--weeks N]` summarizes it per ISO week.

## Brief lint and Verify runner

`agent-brief lint <ID>` (or `--brief <path>`) checks a brief against its base ref before launch: `Base` must name a
branch that exists in every participating repository, every backticked `Owns` path must exist on the base or sit
under an existing directory, `Read only` paths and line ranges must exist on the base, and `Verify` commands must
parse, run in an existing `Verify cwd`, and reference package scripts, interpreter files, and binaries that exist.
Briefs whose header includes a `Bug:` segment are linted as bug briefs: `Repro`, `Cause`, `Fix`, `Verify`, and `Retest`
must be non-empty with no `TODO` left in the header or those sections, while Size S needs no `Read only`.
It prints `error: <field>: <text>` and `warn: <field>: <text>` lines plus `lint: <E> errors, <W> warnings`, and exits
1 when there are errors. Findings read the base ref through git, never the working tree. No tool has special Verify
rules: every tool's brief writes ordinary commands, because a Verify command that calls `agent-brief verify` is a
self-reference and is rejected. In workspace mode an `Owns` or `Read only` path may start with its repository
(`app/a/src/x.ts`), and a `Read only` path that exists in no repository is read from the workspace root, where PM
docs live. `agent-task start` runs the same lint once the base is fetched and mirrors at most ten findings plus the
summary to stderr, prefixed `lint: `; it never changes start's exit status.

`agent-brief verify <ID> [n]` runs all Verify commands (or the n-th) with `bash -c` in the brief's cwd, streaming
output and ending each command with `Verify PASS:` or `Verify FAIL:`. It stops at the first failure and exits with
that command's status (1 for 0 or above 125), resolves the repository or workspace worktree from
`build/tasks/<ID>.json`, and works from any directory inside the repository or workspace. In a multi-repo
workspace, each Verify group starts with `Verify cwd: <Repo>[/<subdir>]` outside its fenced `sh` block or bullets;
the Repo path must match a declared repository, and commands run in that repo's worktree and subdirectory. Every
command needs a group. Single-repo tasks keep the optional `Verify cwd` relative to their worktree. A Verify command that itself calls
`agent-brief verify` is refused before anything runs, since it would run the same list again. Indirect calls the
pattern cannot see (a script, `bash -c "..."`, an npm script) are stopped by a depth guard: the runner passes
`AGENT_BRIEF_VERIFY_DEPTH` to its commands and refuses at depth 3 with `nested agent-brief verify refused`, so a
suite that calls `agent-brief verify` once more still works. This is the runner agy is allowed to use,
so agy sees an allow rule for it instead of one rule per Verify command.

## `agent-chain`

`agent-chain <ID> --brief <path> --reviewer deepseek|minimax|opencode|codex:<model>|agy:<model>|claude:<model> [options] -- <coder command>`
runs one coder, the brief's Verify commands, one read-only cross review and at most one fix round, then writes
`build/logs/<ID>.chain.md`, one `.pm` line and one notification. Exit codes are 0 for `READY*`, 6 for `NEEDS-PM:
<reason>` and 2 for usage, a brief the chain cannot parse, or `--reviewer deepseek` during a `peak_utc` window without
`--allow-peak` (normal launch and `--replace-reviewer`). Verify comes from the shared parser in `lib/brief.py`
(`brief.py verify-json <brief> [<state>] [--root <dir>]`; `--root` resolves a non-workspace `Verify cwd`
against the repository root, as the chain passes it); each `(command, cwd)` pair runs under one total deadline, its own
process-group kill, and its own working directory.

`opencode` uses DeepSeek via deploy.com, no effort knob.

A workspace task with one `Repo` behaves as before: the chain reads the worktree and base from
`build/tasks/<ID>.json`, runs every Verify command in that worktree (plus its `Verify cwd`), diffs against
`git merge-base HEAD origin/<Base>` and snapshots the fix round from that one worktree. With more than one `Repo` the
chain keeps the state order: `tree()` hashes `git status --porcelain` plus `git diff` of every worktree, so a review
that touches any of them ends `NEEDS-PM: reviewer changed the tree`; the review base is
`git merge-base HEAD origin/<Base>` per worktree; the agy `build/logs/<ID>-review.diff` carries one
`## <repo> (<worktree>)` header per repository before that repository's diff and untracked list; the reviewer prompt
names each worktree with its base commit and states that findings use paths relative to the workspace root,
`wt/<repo>@<branch>/path:line`, which is what `agent-route` resumes from; and the fix snapshot plus the `Fix round
diff stat` block in `<ID>.chain.md` cover every worktree under one header per repository. A command before the first
`Verify cwd: <Repo>` is an error, as in `agent-brief verify`.

## Personal GitHub repository

~~~toml
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"
check = "scripts/check.sh"
code_delta = "scripts/code_delta.py main"
regen_paths = ["docs/CODEMAP.md"]

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "default"

[agents]
allowed = ["codex", "deepseek", "qwen", "claude"]

[review]
post = "inline"
label = "AI review"
~~~

## Sandboxed worker network checks

Codex’s native worker sandbox blocks network access unless the mode is in `sandbox.loopback_modes` (default none; a listed mode enables full `network_access`, including outbound, not loopback-only); the shared bwrap jail leaves networking open (loopback sockets work for agy, opencode, deepseek and jailed claude/codex runs, `test/jail.sh`; a non-jailed `agent-claude` run uses Claude's own sandbox settings, loopback there is not verified). `sandbox.net_checks` defines commands that the
unsandboxed `agent-run` parent may execute when a worker requests one:

~~~toml
[sandbox]
net_checks = [
  "follow|node web/scripts/follow-check.mjs|web/scripts/follow-check.mjs web/package.json",
  "gradle-warm|./gradlew --version|gradlew gradle/wrapper/gradle-wrapper.jar|600"
]
~~~

Each entry is `name|command|space-separated pinned paths|timeout_seconds`. The timeout is optional,
defaults to 300 seconds, and must be an integer from 1 through 3600. Names use letters, digits,
`.`, `_`, and `-`. At least one pinned path is required. Pins may be files or directories and must be
normalized relative paths without spaces. The command is
split into arguments using shell-style quoting, but shell operators and expansions are not evaluated;
put complex logic in a pinned script. Invalid entries make configuration parsing exit 2 and name the
bad entry.

The PM reviews the command and all files it can execute, then runs:

~~~console
agent-kit approve-check follow
~~~

Approval prints a file/byte summary. It makes real, mode-preserving copies beneath
`${AGENT_RUNS_DIR:-~/.agent-runs}/net-approvals/<repo-key>/<name>/tree/` and records a sorted recursive
manifest plus the full entry hash in that repository key's `approvals.json`. Every source file is read
through one no-follow, nonblocking descriptor; symlinks, special files, and hardlinked files are refused.
Approval warns when pinned text or the configured command contains the repository's absolute path. After approval,
launch the worker; `agent-run` snapshots approvals before the worker starts. The worker requests the
check with `agent-netcheck <run-ID> follow`. The result uses the check's exit code; refusal uses 126
and timeout uses 124. Requests and verdicts are appended to `build/logs/<run-ID>.pm` without following
a worker-created symlink or hardlink.

## Notifications

`notify.os` and `notify.sound` are booleans and default to `true`. Set either to
`false` to disable OS notifications or their explicit sound. `AGENT_NOTIFY=0`
temporarily disables the notifier for tests or a quiet session.
Placing the single word `off` in `${XDG_CONFIG_HOME:-$HOME/.config}/agent-kit/notify`
silences notifications across all sessions without requiring shell environment variables.

`agent-run` warns when a Codex worker exceeds three times its historical median uncached tokens; `[caps] token_hard = true` enables a stop at six times the median.

When a worker ends, `agent-run` sends a notification and appends its exit or watchdog
result to `build/logs/<ID>.pm`. `AGENT_NOTIFY=0` silences the push, but not the `.pm` line.

Any pinned-file, pinned-directory, or entry change requires `approve-check` again and a new worker run.
Checks execute from the external snapshot tree, never the worker repository, with output limited to
the last 200 lines. The exact environment is `PATH`, `HOME`, `LANG`, `TERM`, `AGENT_NETCHECK=1`, and
`AGENT_NETCHECK_REPO`. See [the command reference](commands.md#network-checks) for filesystem reach and residual risks.

With `agent-codex --gradle`, the worker uses `GRADLE_USER_HOME=<repo>/build/gradle-home` and reads shared
dependencies from `GRADLE_RO_DEP_CACHE=$HOME/.gradle/caches`; the user cache is not writable in the
workspace sandbox. Before launch, agent-codex copies the configured wrapper distribution from the user
cache into the repository-local Gradle home on first use. Gradle commands still use `--offline`.

## Company GitLab repository with PM files outside the repo

An absolute PM directory keeps briefs and PM state out of the company repository.

~~~toml
[repo]
forge = "gitlab"
forge_host = "git.example.org"
base_branch = "develop"
branch_prefix = "feature/"
check = ""
code_delta = ""
regen_paths = []

[pm]
pm_dir = "/home/me/pm/company-project"
briefs_dir = ""
attribution = "none"

[agents]
allowed = ["codex", "claude"]

[review]
post = "summary"
label = "Automated review"
~~~

GitLab task PRs are opened as Draft merge requests against the brief's `Base`, with source-branch removal enabled
for after the eventual merge. Updating an MR changes only its title and description; GitLab stores Draft as a
`Draft:` title prefix, so the update keeps that prefix while the MR is a draft and readiness remains a user
decision. Descriptions reach `glab` on stdin because a snap-installed `glab` has a private `/tmp`. Squash merges
are recognised through the MR head `sha`. GitLab does not support this tool's inline review format; `review.post = "inline"` posts the generated
review as a summary note and reports that fallback on stderr.

## Run lifecycle and status waiting

`agent-status <ID> --wait` exit codes:

| Code | Meaning |
| --- | --- |
| 0 | The run ended with `exit 0` or `done`. |
| 1 | The run ended in any other state (stale, killed, or a nonzero exit). |
| 2 | Usage error, or no registry record for the ID. |
| 3 | The wait deadline (`--minutes`, 60 by default) expired first. |
| 4 | A running worker has an unanswered question. |

Exit 4 prints the status line and then one `question:` line read from `<ID>.ask` through the same no-follow
rules as `lib/safefile.py`, so a symlinked, hardlinked or special `.ask` yields `question: (unavailable: unsafe or
unreadable ask file)` without following the link. Newlines and other control characters become spaces, and the text
is cut to 300 characters without splitting a UTF-8 character. An end state that still has a pending question
(`exit 0 asking`, `stale asking`) prints the `question:` line too, with its exit code unchanged (0 or 1).
`--ignore-ask` with `--wait` keeps waiting for the run to end while a question is pending. For agy runs, status
may include `denied: <target> xN` and `waiting-background: N polls` lines, in that order, after the status line.
The denial count covers the last 2 MiB of the log and can drop as long logs grow.
With `--wait`, these notes appear before any `question:` line.

For runs capped at 10 seconds or more, `agent-run` sends one automatic inbox note after 70% of the cap has elapsed,
asking the worker to update its report and verdict. Caps under two minutes express the remaining time in seconds;
longer caps express it in minutes. Caps under 10 seconds (including `--minutes 0`) get no note, and the note is never
sent once the cap has already elapsed. A fresh run or `--append` clears an existing question and answer before
starting the worker; the worker therefore never sees a question left over from an earlier run under the same ID.
If the previous question was unanswered, the cleanup is recorded in `<ID>.pm` with the first 300 characters of that
question. An unsafe `.ask` (symlink, hardlink or special file) is refused and left in place, so it keeps counting as
`asking` until answered or replaced; the waiter never prints its target's contents.

`AGENT_RUN_TEST_CAP_SECONDS` is a test-only environment hook: when set to digits, it replaces `MINUTES*60` as the wall
clock cap in seconds, so lifecycle tests can exercise the soft cap note and the cap kill without waiting minutes.

## Quota sources

`[routing]` supports `<role>_S|_M|_L` keys; `<role>_high` takes precedence, overrides replace individual keys, and `agent-kit models --role` lists only the base order.
`agent-route pick` reports the selected `order`.
`agent-route pick` uses percentage floors from `[quota_floor]` in the model registry: the shipped default is 10% and Codex is 0%.
Override individual pools in your registry; `--min-quota N` overrides all floors for one pick. A pool at 0% is exhausted.
`agent-agy` takes both its account pick (`--account-min`) and Claude guard (`--min-quota`) thresholds from the
`[quota_floor]` value of the model's pool (`agy-gemini` for Gemini/Argon, `agy-claude` for Claude) when those flags are
not given; a pool without a value keeps 30% and 20%, and `[quota_floor].default` is not used by `agent-agy`. A window
is eligible only when it is at least the floor and above 0%, so floor 0 accepts 1% and refuses 0%; explicit flags win.

`agent-quota` reads Claude's five-hour and weekly usage via a live read per account every 10 min when the token is valid (`AGENT_KIT_CLAUDE_ACCOUNTS`, `AGENT_KIT_CLAUDE_USAGE_URL`), otherwise falling back to the last statusline cache; rate limits are cached per account in `claude-rate.<hash>.json` snapshots (with legacy `claude-rate.json` retained for the default config directory) and values are kept with age until the window resets. Vercel credits come from the AI Gateway using the `vercel` provider profile and are cached for 600 seconds in `vercel-credits.json`. OpenCode Go reads its 5h (`rolling`), weekly and monthly usage from `https://opencode.ai/inference/go/v1/usage` with the `opencode-go` API key in `~/.local/share/opencode/auth.json` (`AGENT_KIT_OPENCODE_AUTH`, `AGENT_KIT_OPENCODE_GO_USAGE_URL` override the path and URL) and caches it for 600 seconds in `opencode-go-usage.json`; when the source is unreachable or credentials are missing the pool is `n/a`. All three cache files live under `AGENT_KIT_CACHE`, defaulting to `${XDG_CACHE_HOME:-$HOME/.cache}/agent-kit`. `AGENT_KIT_VERCEL_CREDITS_URL` overrides the credits URL. The Vercel gate and `agent-route pick` require a balance of at least $0.20. DeepSeek, GLM, luna-relay, and muse remain `n/a`.

`agent-opencode <ID> [--resume SESSION] [--minutes N] [--role research|review] [--provider NAME] [--base REF] "<prompt>"` runs a read-only OpenCode worker using a private Deploy profile (default `deploycom`). Install the `opencode` CLI separately. Models named `opencode-go/<id>` receive only the `opencode-go` entry from `~/.local/share/opencode/auth.json` in scratch `data/opencode/auth.json` (mode 600), for every role; the auth file is removed when the wrapper exits. All other providers receive no auth file. Its isolated state persists in the run scratch directory for resume; edit and webfetch are denied, and bash is denied unless `--role review` runs with `review.shell = true` (default; jailed, see `review.shell`). For direct reviews, pass `--base <ref>` to write the merge-base diff and untracked file list to `build/logs/<ID>.diff` and append the diff path and merge-base SHA to the prompt. In workspace mode, when `build/tasks/<ID>.json` exists for the run ID's task (a trailing `-review` style suffix is stripped), the diff file has one `### repo: <name>` section per recorded repo (`no changes` for unchanged repos); exit 2 when every repo is unchanged.

An invalid value exits non-zero with one line `FILE:LINE: KEY: expected ALLOWED (got VALUE)`, also outside a git repository when a `.agent-kit.toml` is found above the current directory. `not inside a git repository or workspace` appears only when no config is involved.
