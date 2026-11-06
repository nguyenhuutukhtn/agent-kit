# Model scorecard (evidence from real agent-kit tasks)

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

## Codex (review rows)

| Model | Task | Result | Quota cost | Lesson |
| --- | --- | --- | --- | --- |
| gpt-6.1-terra medium | AK-check-once (S, coder) | all Do items, 6 named tests + mutation | PM fix of a brief gap: `-uall` clean-tree rule never fired (tests create `__pycache__`), regen_paths reuse hole; +2 tests | 2.52M in (96.5% cached) / 9.3k out, one request | Brief: when gating on a clean tree, say tracked-only and run the gate against the real repo once. |
| gpt-5.6-terra medium | AK-labels (M, coder) | all Do items; 1 PM fix (rooms split per session, brief was ambiguous) | 4.98M in (96.5% cached) / 18.8k out | State the room model explicitly in Office briefs. |
| gpt-6.1-terra medium | AK-labels review (read-only) | 3 precise findings, 1 real production bug (`state()` dropped `sessionId`/`log`, filter was dead) | 266k in (85% cached) / 1.2k out, about 3 min | First 6.1 sample: cheap and sharp as a reviewer; try it as coder next (STATUS backlog). |
| gpt-6.1-terra medium | AK-exit-notify (S, coder) | all Do items, 300 run.sh ok after PM fix; first pass left 2 tests expecting the old `.pm`/stderr count (side effect of the new line); asked once at the end instead of finishing | 1.25M in (97% cached) / 6.1k out, one request, about 13 min | ~4x fewer input tokens than 5.6-terra on AK-labels but S vs M, so not comparable; brief must say "grep existing tests that count `.pm` lines". |
| gpt-6-luna medium | AK-exit-notify review (read-only) | 2 minor test-hygiene findings, one noise (`|| true`), one valid (refused-resume count not isolated); FIX verdict was overcautious | 147k in (77% cached) / 0.9k out | Fine for cheap diff review of S tasks. |
| gpt-6.1-terra medium | AK-agy-blocked (M, coder, after agy failed) | all Do items; 1 routed fix round (4 luna findings) | 2.52M + 4.64M in (98% cached) / 9.5k + 14.1k out | Real fixture in the brief worked first time. |
| gpt-6.1-terra medium | AK-agy-exit-label (S, coder) | all Do items + 5 named tests + mutation, host suite green first try | 1 two-line PM edit: `export` leaked the switch to the worker env | 2.89M in (97.9% cached) / 8.0k out, one request | Brief should say env switches are per-call and unset by the callee. |
| gpt-6.1-terra medium | AK-agy-autoresume (M, coder, after agy died twice) | finished agy's partial work, 9 tests + mutation; 1 routed fix round (PM finding from the real log) | 2.00M + 3.99M in (98% cached) / 7.7k + 11.8k out | Fixture copied from one real denial form missed the second form: briefs for parsers of external CLIs must list every observed form from real logs. |
| gpt-6-luna medium | AK-agy-blocked review | 6 findings, 4 valid (file mode, exit-5 on registry error, denied_actions shape, clean-resume test) | 264k in / 1.3k out | User decision: no more Codex-on-Codex reviews. |
| minimax-m3.1-flash (vercel) | AK-agy-blocked review | 10 findings, 2 kept (accumulate `denied_result`; presets still write via find/sed/prettier); rest speculative or describing intended behavior; hit 10 min cap once, needed `--resume last` "write the verdict now" | 1.37M in (80% cached) / 87k out | Cap reviews at 15 min and tell it to stop exploring by minute 10; triage its list hard. |

Routing guidance (update as rows are added):
- Codex default (user decision 2026-11-06): use the newest tier (`gpt-6.1-terra` coder, `gpt-6-luna` cheap review) instead of 5.6. Token cost vs 5.6 is
  unmeasured; the user watches the Codex quota percentage. If he reports faster drain, fall back to `gpt-5.6-*` and add a row here.
- Gemini 3.8 Flash High is a cheap-tier candidate for M tasks that copy an existing pattern when the brief carries real fixtures and a
  loud Verify. Sample size is 1: raise tier after a `-fix` caused by a missed brief.
- Argon spends a separate scarce cap; keep it for hard design work or comparison trials, not for pattern-copy tasks.
- Claude models through agy: `agent-agy --allow-claude`; the launcher itself exits 4 when the shared pool is below `--min-quota`
  (default 20%) in either window, so fall back to real Claude then. GPT-OSS shares that pool and is weaker than Codex: skipped.
- Not yet measured: Gemini 3.8 Flash Low/Medium, Argon High, review quality of any agy model.

## Gateway fallback

When Codex quota is low, use `agent-codex <ID> --provider vercel …`, which runs MiniMax M3.1 Flash
through Vercel AI Gateway, pay-per-token from Vercel credit.
- Use it as a cheap cross-model reviewer, or as the coder for S/M tasks. A trial review caught both real mediums.
- In every MiniMax prompt, say "patch in small steps, never write a whole file in one response". Codex lacks
  metadata for gateway models, so long turns can die with `max_output_tokens`. If one does, use `--resume last`.
- Keep `--sandbox read-only` for reviews. The profile lives in the user's home; never read or print it.
- Check `agents.allowed` contains `codex`.
- Copy the `usage:` line from `<ID>.out` into token_log.
- Do not route GLM or MiniMax through `agent-deepseek`: deepcode ends their runs early with an empty turn.
