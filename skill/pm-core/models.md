# Model scorecard (evidence from real agent-kit tasks)

Routing data (order, caps, status, expiry, addenda) lives in `share/models.toml`; this file holds evidence only.

Every PM reads this when routing. Add one row per task the PM reviewed; record facts, not impressions.
Columns: task · size · what shipped · PM edits needed · quota cost · lesson for the next brief.

## agent-agy (Antigravity CLI, Google AI plan)

Quota pools (`agent-agy --quota`): Gemini (5 h + weekly), Claude+GPT (one shared 5 h + weekly pool), Gemini 4 Argon (own weekly cap).
Permission model: allow-list only; one denied shell command ends the run, so briefs for agy workers list Verify commands one by one
(no `&&`, `|`, `>`, loops) and `--allow` anything extra.

| Model | Task | Size | Result | PM edits | Quota cost | Lesson |
| --- | --- | --- | --- | --- | --- | --- |
| gemini-4-argon-medium | AK-agy (new launcher) | M | all 13 named tests delivered, suites green | 1 inline fix: parsed `usage` from the wrong JSON level; its fixture matched its own assumption | 19 min, about 1% of the Argon weekly cap, 259k in / 38k out | Fixtures for an external CLI must be copied from a real run. First launch died on a denied command (launcher gap, not a model fault). |
| gemini-3.8-flash-high | AK-agy-quota (`--quota`, `--allow-claude`) | M | all 13 named tests, node/run/forge/cache/task-ws/gitlab green on first host rerun; mutation check failed the intended tests; diff matched the brief | 1 one-line (review by Codex terra medium: `--min-quota` accepted unbounded digits and could overflow Bash arithmetic; fixed to `{1,3}` plus a test) | 31 min, 262 requests, 749k prompt (36.7M cached) / 92k out; Gemini pool 99→94% weekly, 96→84% 5 h | Real fixture pasted verbatim into the brief removed the earlier failure mode. Used `agent-ask` once for a design detail instead of guessing. |
| gemini-3.8-flash-high | AK-agy-blocked | M | 2 launches, 0 edits: first died on `./bin/agent-ask` (prefix rule `agent-ask` does not match a path), second after 4 min exploring on `ls … 2>/dev/null \|\| echo` | none (task moved to Codex) | ~160k tokens wasted | Exploration-heavy tasks fail on agy until AK-agy-blocked ships; agy writes compound shell commands. |
| gemini-3.8-flash-high | AK-agy-autoresume | M | 2 launches (1 manual resume), died on `python3 lib/config.py` then `bash -n`; left config.py + an untested partial loop | none (task moved to Codex) | 42 requests, 244k prompt (2.5M cached) / 57k out | Until auto-resume is installed, agy cannot do shell-heavy tasks; after install, retry agy on the next pattern-copy M task. Real denials also come as a DONE step + `jetski` line, not only ERROR. |
| gemini-3.8-flash-high | AK-tail-exit (S, coder + fix) | Do 1-5 correct on first run, then killed: brief asked for `sha256sum` (denied), auto-resume began with 4 min left; fix run stopped on a denied `which agent-brief` after 6 requests | fix moved to DeepSeek | 36 + 6 requests | agy still probes with shell commands outside the allow list; keep mutations with the PM and add "do not probe commands with which" to the prompt. |
| gemini-4-hydrogen-high | AK-agy-hydrogen (S, coder; first trial) | all Do items, 5/5 Verify on first run; routed 1-finding fix round ended with an unanswered `agent-ask` and no edit (brief wording was ambiguous) | 1 comment line | 21 min + fix; 29 req, 509k prompt (2.1M cached) / 28.7k out | One S run: good on mechanical rename with tests. Say exactly which example rows a docs change may use. |

## Codex (review rows)

| Model | Task | Result | Quota cost | Lesson |
| --- | --- | --- | --- | --- |
| gpt-6.1-terra medium | AK-chain (M, coder) | all Do items, 27 checks, mutation; 127-line script, correct Verify cap (`communicate`), route failure handled | PM: tests skip many brief assertions (exit codes, no-route, <10 s, leftover process, `agent-codex OTHER-ID`), unnamed argv check; DeepSeek found the same plus 6 real code gaps (stale `.out` accepted as verdict, raw writes vs safefile); Codex applied 25/26 before its usage limit | 611k in (97% cached) / 8.2k out, 1 request, 16 min | Brief: list each assertion per named test as a checklist; Codex satisfies names, not clauses. |
| gpt-6.1-terra medium | AK-check-once (S, coder) | all Do items, 6 named tests + mutation | PM fix of a brief gap: `-uall` clean-tree rule never fired (tests create `__pycache__`), regen_paths reuse hole; +2 tests | 2.52M in (96.5% cached) / 9.3k out, one request | Brief: when gating on a clean tree, say tracked-only and run the gate against the real repo once. |
| gpt-5.6-terra medium | AK-labels (M, coder) | all Do items; 1 PM fix (rooms split per session, brief was ambiguous) | 4.98M in (96.5% cached) / 18.8k out | State the room model explicitly in Office briefs. |
| gpt-6.1-terra medium | AK-labels review (read-only) | 3 precise findings, 1 real production bug (`state()` dropped `sessionId`/`log`, filter was dead) | 266k in (85% cached) / 1.2k out, about 3 min | First 6.1 sample: cheap and sharp as a reviewer; try it as coder next (STATUS backlog). |
| gpt-6.1-terra medium | AK-exit-notify (S, coder) | all Do items, 300 run.sh ok after PM fix; first pass left 2 tests expecting the old `.pm`/stderr count (side effect of the new line); asked once at the end instead of finishing | 1.25M in (97% cached) / 6.1k out, one request, about 13 min | ~4x fewer input tokens than 5.6-terra on AK-labels but S vs M, so not comparable; brief must say "grep existing tests that count `.pm` lines". |
| gpt-6-luna medium | AK-exit-notify review (read-only) | 2 minor test-hygiene findings, one noise (`|| true`), one valid (refused-resume count not isolated); FIX verdict was overcautious | 147k in (77% cached) / 0.9k out | Fine for cheap diff review of S tasks. |
| gpt-6.1-terra medium | AK-agy-blocked (M, coder, after agy failed) | all Do items; 1 routed fix round (4 luna findings) | 2.52M + 4.64M in (98% cached) / 9.5k + 14.1k out | Real fixture in the brief worked first time. |
| gpt-6.1-terra medium | AK-agy-exit-label (S, coder) | all Do items + 5 named tests + mutation, host suite green first try | 1 two-line PM edit: `export` leaked the switch to the worker env | 2.89M in (97.9% cached) / 8.0k out, one request | Brief should say env switches are per-call and unset by the callee. |
| gpt-6.1-terra medium | AK-agy-autoresume (M, coder, after agy died twice) | finished agy's partial work, 9 tests + mutation; 1 routed fix round (PM finding from the real log) | 2.00M + 3.99M in (98% cached) / 7.7k + 11.8k out | Fixture copied from one real denial form missed the second form: briefs for parsers of external CLIs must list every observed form from real logs. |
| gpt-6-luna medium | AK-agy-blocked review | 6 findings, 4 valid (file mode, exit-5 on registry error, denied_actions shape, clean-resume test) | 264k in / 1.3k out | User decision: no more Codex-on-Codex reviews. |
| deepseek-v4.1-flash (agent-deepseek) | AK-agy-ask (S, coder, Codex out of quota) | all Do items + 6 named tests green, but killed at the 30 min cap before its report; fix round (4 routed findings, +3 tests) also killed at its 25 min cap after finishing | PM ran mutation + host suite; host run.sh 331 ok / 0 FAIL | 7.58M + 4.36M in (~89% cached) / 114k + 54k out, 86 + 59 requests | Code quality fine but slow: give DeepSeek coder runs `--minutes` above 60 (user decision); when a cap hits, check the tree before rerunning. |
| gemini-3.8-flash-high (acc2) | AK-skill-split (M, docs split + routed fix) | both SKILL.md files under the byte cap, links valid, 5/5 Verify first run; but 7 rules lost a condition or softened while compressing | none (fix routed via resume, 20 req) | 69 req, 274k prompt (4.9M cached) / 100k out | For text compression briefs, say "move verbatim, do not reword rules"; a cross-family rule-diff review is required.
| claude-sonnet-5-5-medium (agy acc3, --allow-claude) | AK-skill-split review | 7 precise findings, all valid; caught a stale rule too | 4 req, 37k prompt / 5k out, ~2 min | Cheap, precise doc-diff reviewer from the Google pool; use it for docs/rule reviews. |
| gpt-6-luna medium (luna-relay) | AK-registry (M, coder + routed fix) | all Do items + 14 tests inside the 45 min cap; 11 routed findings applied in one resume | PM: 3-line role-filter fix + test (reviewer's suggested assertion contradicted the data) | relay usage coarse (1.36M prompt) | Brief with "append to the report, test once per Do item, mutations stay with PM" finished in time; check reviewer-suggested assertions against the data. |
| gpt-6-luna medium (luna-relay) | AK-agy-accounts-ux (S, coder + routed fix) | Code for all 8 Do items correct, but killed at the 20 min cap without running the suite; watchdog held the `$(...)` pipe (every quota read waited the full cap) and fake-agy fixtures were wrong (PM fixed). Routed 7 precise findings: all applied first try, but it overwrote the report's Deviations | relay reports no usage | S tasks with process-kill work: cap 30 min and require one focused test run per Do item; tell it to append to the report, not rewrite it. |
| deepseek-v4.1-flash high | AK-agy-accounts-ux review | 11 findings: 7 valid and precise, 1 wrong (missed that `default` stays in the auto rotation), 3 low-value | 736k in (78% cached) / 157k out | Good I/O and failure-path reviewer for bash; confirm the top claim before routing. |
| gpt-6-luna medium (luna-relay) | AK-close-b1 (M, coder + routed fix) | Do 1-5 and 10 tests delivered, but 4 tests were vacuous (fixtures deleted by the code under test, a test that wrote through the symlink it checked) and unbounded `--wait` calls; killed at the 45 and 30 min caps, both times inside mutation loops, the second time leaving `bin/agent-status` mutated | relay reports no usage (`requests=0`) | Free and fast to start, weak at test design and repetitive steps: give luna the code, keep mutations with the PM, always diff against a saved copy after a cap kill, and get a cross-family review (Claude Sonnet caught all 4 vacuous tests). |
| deepseek-v4.1-flash (agent-deepseek) | AK-close-b1-fix (13 findings + 3 DESIGN) | all applied, 5 extra tests, Verify green twice in a row; one provider network error (`Invalid EOF state`) at request 79, `--resume <session>` finished it | 103 req, 8.3M prompt (~92% cached) / 153k out | A provider error is not a model failure: resume the same session instead of relaunching. |
| deepseek-v4.1-flash (agent-deepseek) | T-03 widget proxy mode (M, coder, client-a) | done after 1 cap kill (45m) + resume at 75m; 3 PM questions; 1 review fix (legacy fallback when gateway key empty), mutation-verified | 3.4M prompt (95.6% cached) / 13.5k out, 41 req | Brief gap: did not pre-classify background vs user calls or name the toast owner. Signed 'never fall back' rules need an empty-key test in the brief. |
| minimax-m3.1-flash (vercel) | AK-agy-ask review | 5 findings, 4 kept (ask lost + auto-resume when a command denial is in the same attempt; `--resume last` ignores ask; params reset by empty step; notify title untested); 1 out of scope (124 path) | 1.29M in (88% cached) / 32k out, 1 request, within 15 min | Better signal than on AK-agy-blocked when the prompt lists signed decisions and failure paths to target. |
| minimax-m3.1-flash (vercel) | AK-agy-blocked review | 10 findings, 2 kept (accumulate `denied_result`; presets still write via find/sed/prettier); rest speculative or describing intended behavior; hit 10 min cap once, needed `--resume last` "write the verdict now" | 1.37M in (80% cached) / 87k out | Cap reviews at 15 min and tell it to stop exploring by minute 10; triage its list hard. |

Routing guidance (update as rows are added):
- agy after 2026-11-11 (promotion ended, agy 1.5.5, all four accounts): only Gemini 3.8 Flash, Claude Sonnet/Opus 4.6 and
  GPT-OSS; weekly quota only. Measured: ~2% weekly per 41k-token Flash call (~50 such calls per account per week),
  ~9% per 48k-token Sonnet 4.6 call (~11 per week); frequent Flash 503 capacity errors. Use agy Flash for S tasks and
  docs reviews spread over acc2-4, not for M coding. Argon is removed by Google temporarily (user 2026-11-11): rows below are history; keep launcher support. Renewed paid accounts (acc2) get weekly + five-hour quota again but the same catalog.
- Codex default (user decision 2026-11-06): use the newest tier (`gpt-6.1-terra` coder, `gpt-6-luna` cheap review) instead of 5.6. Token cost vs 5.6 is
  unmeasured; the user watches the Codex quota percentage. If he reports faster drain, fall back to `gpt-5.6-*` and add a row here.
- Gemini 3.8 Flash High is a cheap-tier candidate for M tasks that copy an existing pattern when the brief carries real fixtures and a
  loud Verify. Sample size is 1: raise tier after a `-fix` caused by a missed brief.
- Argon spends a separate scarce cap; keep it for hard design work or comparison trials, not for pattern-copy tasks.
- agy on acc3 (2026-11-19): Gemini 4 Neon High (`agy-neon-high`, ask first; user-registry order puts it first for
  coding_S, coding and review) and Claude Sonnet 5.5 (`agy-sonnet-55`); both rows pin `accounts = ["acc3"]`.
  A new agy model is a `like = "<row>"` registry row plus `id`; launch lines use `{model}`.
- Claude models through agy: picked without asking; `agent-agy --allow-claude`; the launcher itself exits 4 when the shared pool is below `--min-quota`
  (default 20%) in either window, so fall back to real Claude then. GPT-OSS shares that pool and is weaker than Codex: skipped.
- Not yet measured: Gemini 3.8 Flash Low/Medium, Argon High, review quality of any agy model.
- DeepSeek, every run (user decision 2026-11-06, widened 2026-11-10 to all roles): set `--minutes` above 60 (e.g. 75) for
  coder, fix, review and research runs alike, regardless of task size; the S=20/M=45 caps in pm-core do not apply. On
  AK-agy-ask it was killed at 30 and 25 min caps; reviews hit 12-15 min caps on AK-chain and AK-tail-exit. Review prompts
  still ask for the verdict early; the long cap only stops a kill before the verdict is written.

## Claude Code (`agent-claude`, subscription shared with the PM, ask first)

| Model | Task | Result | Usage | Note |
|---|---|---|---|---|

- Not yet measured: no review run through `agent-claude` yet (launcher added 2026-11-15, AK-claude-launcher). Add rows like the Codex review rows.

## Muse Code (Meta, `muse` 1.4.14, API key, pay-per-token; trial 2026-11-06, no launcher yet)

Headless: `muse exec --json --effort <e> --max-model-steps N --no-foreign-personal-context [--disable-write]`. JSONL records carry
`payload_type`; `run.usage` has per-model tokens, `run.terminal.completed` has the final text. Approval judge + OS sandbox are on by
default (network via proxy; `curl` was allowed). Without `--no-foreign-personal-context` it loads the user's Claude Code rules.
Untrusted workspaces skip AGENTS.md (`--trust-workspace` loads it). Model ran as `muse-spark-1.3-contributor`.

PAUSED (user 2026-11-06: Meta API credit is used up). Do not route any work to Muse, and do not start AK-muse, until
the user says the credit is topped up. The routing below applies only after that.

Routing (user decision 2026-11-06, Muse is currently cheap): prefer Muse over Codex as the coder for S/M code tasks.
- Always follow with a cross-family review (Codex luna or DeepSeek) that targets I/O, pipes, and error and failure paths. In AK-chain, Muse's
  tests were stronger than Codex's, but its code had a pipe deadlock and an ignored failure exit.
- Keep Codex terra for contract, state, or timing work until Muse has a reviewed row on such a task.
- Personal repos only, unless the user confirms contributor-mode data sharing for a company repo.
- Until `bin/agent-muse` exists (AK-muse step 2), run it by hand: `muse exec --json --effort medium --no-foreign-personal-context
  --trust-workspace "<prompt>" > build/logs/<ID>.muse.jsonl`. The run has no registry entry, no `agent-ask`, and no
  wall-clock cap, so wrap it in a 45 min wait loop. Shipping AK-muse first is the cheaper path.

| Model | Task | Result | Quota cost | Lesson |
| --- | --- | --- | --- | --- |
| muse-spark-1.3 medium | review of PR #48 final diff (read-only) | PASS, 0 findings, 3.4 min | 560k in (455k cached) / 16k out, 10 calls | Clean code gives no signal; seed known bugs. |
| muse-spark-1.3 medium | review of PR #48 with 4 seeded bugs (stderr in allow rules, exit 75, repeat-denial bypass, budget math) | 4/4 seeded bugs with exact fixes, +5 minor real nits, 2 DESIGN noise; 34 s | 169k in (113k cached) / 6.7k out, 4 calls | Strong, fast reviewer; better signal/noise than DeepSeek flash on AK-agy-autoresume (15 min cap, needed resume). Next: coder trial on an S task. |
| muse-spark-1.3 medium | AK-chain (M, coder, parallel comparison with Codex terra; scratch worktree, not shipped) | 13/13 named tests, mutation done, 12 min. Tests assert nearly every brief clause (order, empty call log, <10 s, no leftover process). Code 428 lines: Verify reads the stdout pipe only after exit (deadlocks on >64 KB output until the cap), does not skip `#` lines, ignores agent-route failure, dead second `do_route` written only to make the mutation meaningful | 5.52M in (97% cached) / 51k out, 53 calls | Best test writer so far; code needs review for I/O and error paths. Good candidate to write tests or review tests. |

## Gateway fallback

luna-relay (free `gpt-6-luna` relay): see the `luna-relay` registry row; user 2026-11-12: keep using it until its API errors, then set its `status = "removed"`. Luna is GPT family: never use it to review Codex-written code.

When Codex quota is low, use `agent-codex <ID> --provider vercel …`, which runs MiniMax M3.1 Flash
through Vercel AI Gateway, pay-per-token from Vercel credit.
- Use it as a cheap cross-model reviewer, or as the coder for S/M tasks. A trial review caught both real mediums.
- In every MiniMax prompt, say "patch in small steps, never write a whole file in one response". Codex lacks
  metadata for gateway models, so long turns can die with `max_output_tokens`. If one does, use `--resume last`.
- Keep `--sandbox read-only` for reviews. The profile lives in the user's home; never read or print it.
- Check `agents.allowed` contains `codex`.
- Copy the `usage:` line from `<ID>.out` into token_log.
- Do not route GLM or MiniMax through `agent-deepseek`: deepcode ends their runs early with an empty turn.
| gpt-6-luna medium/high (luna-relay) | AK-chain-multirepo (L brief, coder, 5 runs) | medium rewrote agent-chain at once: chain.sh 0 -> 80 FAIL; high x3 ended partial with Do 1, Do 4/5 and tests only (stopped at "two attempts"); suites green after each run | none | 1.1M-3.4M prompt per run, relay usage coarse | Free but quits early on L briefs with a big existing suite: split the brief, state the baseline, say "ask and continue", never "stop". |
| deepseek-v4.1-flash high (agent-deepseek) | AK-chain-multirepo (Do 3 + 9 routed review findings, 2 runs) | finished what luna left: 165/54/40 suite cases green, own mutation with cmp proof, 16-scenario single-repo parity | none after review | 4.7M + 8.0M prompt (92-93% cached) / 39k + 53k out | Reliable finisher for repetitive bash/python edits with a named red list; resumes well. |
| minimax-m3.1-flash (vercel) | AK-chain-multirepo review (2 tries) | failed both times with `max_output_tokens` before any verdict, even with the diff split into 150-line parts | n/a | requests=0 | Not usable for a 600-line multi-file diff; use DeepSeek high or agy. |
| deepseek-v4.1-flash high (agent-deepseek) | AK-chain-multirepo review | 10 findings, 2 blockers the suites could not see (cwd regression, installed layout), both PM-confirmed in code; 7 more valid | none | 2.4M prompt / 310k out | Caught what green tests missed because it read the callers and the installer. |
