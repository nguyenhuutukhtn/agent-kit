# `agent-chain` Pipeline State Machine

`agent-chain` executes a fixed per-stage state machine for each task:

```text
code -> verify -> (test || review) -> [quality] -> join -> check -> done
```

`quality` is present only when the repository's `.agent-kit.toml` sets `quality.enabled = true` (agent-kit enables it);
repositories without that opt-in keep the original stage list and output.

The PM intervenes only on `HELD` (worker question), `NEEDS-PM`, and the wave-end checkpoint.

## State Contract (`pipeline.json`)

Every transition atomically writes `<registry>/chains/<ID>.pipeline.json` (where `<registry>` is `${AGENT_RUNS_DIR:-~/.agent-runs}`):

```json
{
  "id": "TASK-1",
  "state": "running",
  "stages": [
    {
      "name": "code",
      "status": "pending",
      "agent": "agy",
      "model": "gemini-4-hydrogen-high",
      "account": "acc1",
      "started": "2026-12-21T10:00:00+00:00",
      "ended": null,
      "attempt": 1,
      "edge": null,
      "question": null,
      "reason": null
    }
  ],
  "fix_rounds": 0,
  "tree": "<sha256>",
  "head": "<sha>",
  "reason": null
}
```

- Stage names (ordered): `code`, `verify`, `test`, `review`, `join`, `check`, `pr`; with `quality.enabled = true` the ordered list is `code`, `verify`, `test`, `review`, `quality`, `join`, `check`, `pr`.
- Stage statuses: `pending`, `running`, `pass`, `pm-fixed`, `fail`, `held`, `skipped`. `pm-fixed` (edge `pm-commits`) marks a failed/blocked `code` or rebase stage the PM fixed by committing on the branch; Verify judges the new tree.
- `pr` stage: `pending` until `agent-task pr <ID>` runs (a chain that never reaches PR leaves it `pending`), then `pass` with `url` (the PR/MR link) or `fail` with `reason`; it also carries `started` and `ended`. `url` exists only on this stage.
- `reason` (top level and per stage): every NEEDS-PM or failed end writes the same one-line text as the `State:` line of `build/logs/<ID>.chain.md` at top level and on the stage that halted; READY clears it (`null`).
- Single state source: the pipeline record is the only place chain state, reason and outcome are written. The registry record (`<registry>/chains/<ID>.json`) keeps process facts (`pid`, `phase`, timestamps) and a lifecycle `state` (`running`/`done`) projected from the pipeline record; a direct reader of a new registry record therefore sees `running` or `done`, never the `READY`/`NEEDS-PM` verdict, and must read the pipeline record for the outcome (the shared accessor, `--wait` and the other readers do this). Every reader prefers a valid pipeline state and falls back to the registry `state` field for a missing, malformed or partial (no state) pipeline record, so legacy records keep working. `build/logs/<ID>.chain.md` is rendered from the pipeline record.
- `head` (top level): the worktree HEAD recorded when the chain finished; `--rerun` compares it to the current HEAD to detect PM commits.
- Old readers keep working: all of the above are additive fields.
- Typed record models and JSON Schema snapshots: `agentkit/shared/records.py` defines `RunRecord` (`run.json`), `ChainRecord` (`<registry>/chains/<ID>.json`) and `CheckRecord` (`<runs>/checks/<ID>.json`); the snapshots live in `agentkit/tests/shared/schemas/` and fail the tests when a model changes without an update.
- Pool queue wait: `status: "pending"` with `edge: "pool-wait"`.
- Atomic persistence: each update writes to a sibling temporary file under a per-ID lock and swaps it with `os.replace`, so concurrent readers always observe valid JSON.
- Existing CLI fields and artifact paths (`build/logs/<ID>.chain.md`, `<registry>/chains/<ID>.json`) remain unchanged; `chain.md` lines stay byte-identical. `--wait` exit codes: `0` READY, `2` usage error, `3` timeout (`--minutes`), `4` question, `5` review over target, `6` NEEDS-PM, `7` unknown ID (`no such chain <ID>` on stderr after the registration grace `AGENT_CHAIN_WAIT_REGISTER_SECONDS`). Detached checks (`agent-task check <ID> --detach [--pr]`, record `<runs>/checks/<ID>.json` with state running|pass|fail|died) are also watched by `--wait <ID>` and `--wait --all` (a check that was running or finished in the last 30s, or starts later); a check wakes the wait with exit `0` pass, `8` fail, `9` died (a running record with a dead pid), printing `<ID> check <state>`, `log: <path>` and `pr: <url>` when `--pr` opened one. The "no waiter" reminder counts only chains changed in the last 24 h.
- Stage timings: `<registry>/chains/<ID>.json` carries an additive `timings` list of `{stage, start, end, seconds, note}` rows; skipped and reused stages are recorded with `0` seconds, and reruns or reviewer replacements append rows without dropping earlier ones. `build/logs/<ID>.chain.md` ends with a `## Timings` table (`| stage | start | end | seconds | note |`) and a total wall-time line.
- `agent-chain --wait --all [--new]` watches every non-terminal chain of the current repo, including chains launched after it started, and wakes on the first state change (READY, NEEDS-PM, question, review over target), printing one line per chain. Only chains started or changed within the 30s before the wait began (or after) are watched; older READY/NEEDS-PM records are left to the Stop hook. Unlike multi-ID `--wait` (0 only when all are READY), `--all` exits 0 as soon as any watched chain is READY, to wake the PM on the first finished chain; other states keep their usual exit codes, and no chains to watch exits 2. After every launch and every wake, run `agent-chain --wait --all --new` in the background. The `Stop` hook `claude-pm-wait.sh` reminds the PM of running or NEEDS-PM/HELD chains while no `agent-chain --wait` is alive for the repo (never blocks).

## HELD (Worker Questions)

- When a coder writes an unanswered question via `agent-ask <ID> ...`, the `code` stage transitions to `status: "held"` with `question` populated and top-level `state: "held"`. If the coder exits while its question is unanswered, the chain waits for the answer (cap 30 min, counted in the coder stage, `AGENT_CHAIN_OPEN_QUESTION_SECONDS` overrides it for tests), resumes the same session once with the answer, and on cap expiry ends `NEEDS-PM: worker ended with an open question`.
- The chain stays alive without blocking other chains, and `agent-chain --wait <ID>` exits `4` with the question text.
- While a worker is held under `agent-run`, the wall-clock watchdog pauses its deadline.
- When an answer arrives (via `agent-answer <ID> ...` or appended to `build/logs/<ID>.inbox`), the chain resumes the coder so it reads the answer—even if the coder process had already exited.
- The chain never reaches `READY` while a question is unanswered.

## Acceptance Gate

- Mapping rule: map report items 1-to-1 to brief Output items by ID/number or in order (wording may differ), each with concrete evidence (a file path, line reference, or code span; bare words such as `verified`, `tested`, or `passed` do not count) and none marked not done.
- If the brief contains `## Output` items, the report file is required and the mapping is checked against it (and the coder report `build/logs/<ID>.out`, scoping to the report's Output section when present); a mapping in `.out` alone does not pass. The report file, read from the task tree: `<pm_dir>/reports/<ID>.md` (`build/reports/<ID>.md` when `pm_dir` is outside the repo, see docs/config.md), or the path the brief names (any named path that exists counts); if none exists the gate fails naming the path(s). A fresh `agent-run` (no `--append`) rotates a previous `<ID>.out` to `<ID>.out.1`, shifting older ones to `.2` and `.3` and keeping at most three; `--resume`/`--append` still appends (a coding-role `agent-claude` resume appends after a `--- resumed turn ---` marker), and the gate reads only the latest run section after the last resume/turn marker. Fix workers append a `## Fix round N` section to the report and never delete items.
- A missing report, missing/unmapped item, item marked not done, or placeholder-only entry fails the acceptance gate—naming the missing item, stating the mapping rule, and naming the files read—and ends the chain in `NEEDS-PM`, never `READY`.
- After a gate failure, `--rerun <ID> --from gate` re-runs only the gate and, if it passes, continues to Verify and review without relaunching the coder; `--rerun <ID> --from verify` runs the gate first.

## Fork / Join (`test || review` -> `join`)

- `test` runs a fresh-session QC tester (`--role qc`) after `verify` passes. When both stages run, `test` finishes first, then the tree guard is re-baselined and `review` starts, so the reviewer's diff includes tester-written files and the review never overlaps a tree the tester can write. A tester whose edits are only new files under `agentkit/tests/` or `test/` keeps its verdict like a read-only tester, `build/logs/<ID>.chain.md` lists them as `Tester added: <paths>`, and files under `build/` never count as edits.
- The review worktree guard counts tracked and untracked files, `HEAD`, the index and the worktree's own Git dir (and `config`, `hooks`, `info` of a shared Git dir). It ignores shared Git metadata that other chains write: objects, refs, logs, `FETCH_HEAD`, `packed-refs` and other worktrees' Git dirs.
- A tester route on `agy` (explicit `--tester agy:<key>` or derived from an agy reviewer when the test stage runs) is refused at launch or rerun with `tester agy cannot run a headless shell; pick another --tester`, never at the test stage; agy reviewers stay allowed. Use `opencode:<key>` or `codex:<key>` for testers.
- `test` runs for briefs with header `Size: M`, `Size: L`, or `Risk: high`. `Size: S` (without `Risk: high`) marks `test` as `skipped`.
- `agent-chain <ID> --no-tester` skips `test` on any brief: the stage is marked `status: "skipped"` with `edge: "no-tester"` and `build/logs/<ID>.chain.md` prints `test: skipped (no-tester)`. A `Stages:` header without `test` does the same with `edge: "not-in-stages"` and `test: skipped (not-in-stages)`; passing `--no-tester` as well produces the same result as the header alone.
- Simple S rule: a `Size: S`, `Risk: low` brief runs coder, the automatic gate and the Verify for the touched files only, with no separate tester (skipped from the brief header, no flag; `--tester <route>` forces it). Security, money, state or contract changes still require a different-family or fresh independent review. `agent-brief lint` warns when `Size: S` owns more than 4 files or `Size: M` more than 10 (paths under `docs/`, test paths and locale paths are not counted, by one shared predicate also used by the split check); it prints one owned-file count line per brief.
- Optional `--tester <spec>` overrides the tester model spec (defaults to `--reviewer`). `<spec>` accepts `deepseek`, `minimax`, `opencode` (bare deploy.com row), `opencode:<model|key>` (resolved registry row, e.g. `opencode:opencode-go`), `codex:<model|key>`, `agy:<model|key>`, and `claude:<model|key>`.
- Tester input contains only the brief's Acceptance / Output criteria—never the git diff—and writes `build/logs/<ID>-test.out` ending with `VERDICT: PASS` or `VERDICT: FAIL`.
- `join` waits for both `test` and `review` to finish before deciding. If they disagree (one `PASS`, one `FAIL`/`FIX`), the failure wins.

## Verdict Line

Review, quality and tester outputs end with one verdict line parsed by the single rule in
`agentkit/shared/verdict.py`: `VERDICT: PASS|FIX` for review and quality, `VERDICT: PASS|FAIL` for the tester.
The line is case-sensitive and may be plain, wrapped in `**` or backticks around the whole line or just the word
(`VERDICT: **PASS**`), with surrounding whitespace ignored. Blank lines and trailing `usage: model=` lines are
skipped and the last meaningful verdict wins. Quality still requires the verdict to be its last non-blank,
non-usage line, and a verdict word outside the stage's set counts as none.

## Fix Budget & Round-2 Escalation

- Configured in `.agent-kit.toml` under `[chain]`:
  ```toml
  [chain]
  max_fix_rounds = 1 # default 1; allowed 1..3
  fix_scope = "in-scope" # default "in-scope"; "block" sends only BLOCK findings to fix rounds
  diverge_growth_pct = 30 # default 30; fix rounds diverge when the diff grows more than this percent
  mass_edit_limit = 5 # default 5; files allowed outside Owns before the acceptance gate stops the chain
  ```
  Values outside `1..3` or non-integers are rejected with `<file>:<line>: chain.max_fix_rounds: expected 1..3`.
- Tester `FAIL` consumes a fix round: the coder receives `build/logs/<ID>-test.out`, then `verify`, `test`, and `review` rerun.
  - With `max_fix_rounds = 1`, a tester-only `FAIL` that remains after round 1 ends in `NEEDS-PM: tester FAIL after one fix round`.
  - With `max_fix_rounds = 2`, a tester `FAIL` after round 1 (or a review `FIX` after a tester-only round 1 that had no prior review findings) skips the findings-count comparison and runs round 2 with the next-higher coding model (passing `build/logs/<ID>-test.out` and any precise review findings); if tester `FAIL` persists after round 2, the chain ends in `NEEDS-PM: tester FAIL after 2 fix rounds`.
- Review `FIX` with precise `path:line — <fix>` findings consumes a fix round: `verify` and `review` rerun (and `test` reruns if the tree changed).
- `DESIGN:` findings or imprecise `FIX` verdicts immediately end in `NEEDS-PM`.
- Scope guard: when the diff touches more than `chain.mass_edit_limit` (default 5) files outside Owns, the acceptance gate ends the chain `NEEDS-PM` right after the coder stage, naming the count and the first 10 paths, even with an `Outside Owns:` line. The brief header `Mass-edit: allowed — <reason>` lifts the limit; at or below it the `Outside Owns:` line rule is unchanged. Record legacy lint/format/type debt in tool config (ruff `per-file-ignores`, format `exclude`, `basedpyright-baseline.json`), never by editing legacy files. `agent-brief lint` warns when Input/Output mention `noqa`, `--fix`, `ruff format` or "legacy files" with a lint/format tool and no such config pattern. The arch guard fails when those config entries grow versus the base branch unless the brief header has `Ratchet: raise allowed — <reason>`.
- Review severity: the reviewer (every route) writes one finding per line as `path:line — BLOCK|SHOULD|NOTE: <fix>` and may inspect the whole diff. BLOCK = wrong behaviour, security, broken contract, a brief Output item not met, or a regression; SHOULD/NOTE = everything else (pre-existing issues, improvements outside the brief). Only BLOCK findings make the verdict `FIX` and start a fix round. With `chain.fix_scope = "in-scope"` (default), the fix prompt carries all BLOCKs plus SHOULD/NOTE inside the brief's `Owns` within ± 20 lines of the diff hunks (`"block"` sends BLOCKs only); `build/logs/<ID>.fix-pick.txt` replaces the whole pick (BLOCKs included) with exact `path:N — LEVEL: text` lines, logging and ignoring unmatched lines. Leftover SHOULD/NOTE are deduplicated into the summary (`Follow-ups (not blocking):`) and `agent-task pr` copies them into the PR body under "Follow-ups (not blocking)". A finding line without a level (old format) counts as BLOCK and the summary says so. When the fix-round cap is spent with BLOCKs left, the chain ends `NEEDS-PM: BLOCK after N fix rounds` with a table (finding, level, round first seen). Each review records the diff size against the base and the BLOCK count; before a fix round the chain ends `NEEDS-PM: fix rounds diverging` when the diff grew more than `chain.diverge_growth_pct` (default 30) over the previous round or the BLOCK count did not drop, and the summary shows a table of round, diff lines, BLOCK count and findings by file.
- `Review attempts` end labels: `quota` for an agent-agy exit 4 with its `Claude pool low (...)` or account-pick
  refusal line (the chain picks the next allowed route under the same high-risk `--not-family` rule; none left
  ends `NEEDS-PM: no reviewer: quota (<routes tried>)`), `nostart` for a non-zero launcher exit with no output
  file, no new session id and only stderr (redacted `build/logs/<ID>-<stage>.launch.log`, named in the state and
  attempt row, never resumed; the tester follows the same rule), and `cap` for a started run hitting its limit.
  At review start the previous `build/logs/<ID>-review.log` is rotated (existing helper) and `review_log_offset` reads the rotated state, so a run that produced no review cannot serve an older file's verdict.
- Rounds 2..3 on review `FIX` after a review-`FIX` round (when `chain.max_fix_rounds` is 2 or 3; round 3 reuses the round-2 coder when no higher tier exists) run only if:
  1. findings are precise with no `DESIGN:` finding,
  2. the finding count is strictly fewer than round 1, and
  3. a next-higher active, non-ask-first coding model exists in `routing.coding_high`.
  Otherwise (or once the budget is spent) the chain ends in `NEEDS-PM`.

## Quality Gate (Opt-in)

Quality is configured by `[quality]` in the repository's `.agent-kit.toml` (all keys are documented in `docs/config.md`;
thresholds, `exclude_paths` and `checklist` are per-repo with shipped defaults: `diff_lines = 1000`,
`max_file_lines = 800`, `max_function_lines = 120`, `max_growth_lines = 100`, `max_growth_percent = 5`, `duplicate_lines = 8`, `literal_count = 5`, and the shipped
exclude globs). The defaults follow the measured changed-line sizes of merged PRs #247-#254 (excluding generated
files and test fixtures): 505, 10, 647, 697, 3214, 26, 64, 4291; 1000 separates the large #251/#254 diffs from the
routine ones, while the tier 1 file/function limits sit above normal source files but below the 1015-2834 line
outliers in #251/#254. Both tiers are off unless
`quality.enabled = true`; a repo without it gets no quality stage and unchanged chain output.

### Tier 1 (`check`)

Tier 1 runs once per review cycle right after `review`/`quality` and before `join`, so a tier 1 BLOCK takes the same
fix round as a tier 2 BLOCK (`join` fails with edge `quality-block`, the findings go to the coder). A rerun
`--from check` runs it inside `check` instead (BLOCK there ends in `NEEDS-PM: quality BLOCK in check`). It measures
the diff against the chain's resolved base branch, the one it launched or reran with (excluding `quality.exclude_paths`); an unresolvable base or a failed `git diff` ends the chain in `NEEDS-PM` naming the cause, never 0 changed lines and judges growth, not whole pre-existing files.
Findings are `path:line — BLOCK|SHOULD|NOTE: <message>`:
- a changed file over `quality.max_file_lines`, or a changed function over `quality.max_function_lines` that overlaps
  added lines, is BLOCK when it is new or crossed the limit in this diff; one already over the limit in the base
  branch may grow by up to max(`quality.max_growth_lines`, `quality.max_growth_percent` of its base size) per MR (SHOULD),
  growth beyond that allowance is BLOCK (split the file/function), and no growth is ignored. Same-named functions are
  matched to the base by name plus order of occurrence, so adding or removing a same-named function before a long one
  can shift the match, and a renamed long function has base length 0 and is BLOCK;
- a block of `quality.duplicate_lines` repeated lines is BLOCK only when the block overlaps added lines; the other copy may be in a changed or an unchanged tracked file;
- a new string literal repeated more than `quality.literal_count` times in added lines is SHOULD.

Findings are printed in `build/logs/<ID>.chain.md` under `Quality findings:`. SHOULD/NOTE findings do not stop the
chain. The measured changed-line count is recorded as `diff_lines` on the `quality` stage and the pipeline record.

### Tier 2 (`quality`)

Tier 2 passes only when the reviewer output ends with a `VERDICT: PASS|FIX` line and has an Impact section (plain `Impact:`, bold `**Impact:**` / `**Impact**:`, or markdown heading `## Impact`).
A `MISSING` verdict (or no output) retries the next `review` route once, still `--not-family <coder-family>`, then ends in `NEEDS-PM: quality produced no verdict (build/logs/<ID>-quality.log)`; it never passes silently.

When `quality.enabled = true` and `review` ran, the changed-line count (projected from the measured diff) selects the
stage:
- above `quality.diff_lines`, or when the brief's `Stages:` header lists `quality`, it runs a fresh-session reviewer
  routed with `agent-route pick --role review --not-family <coder-family>` (never the coder's family);
- at or below the threshold (and not listed), the stage is `status: "skipped"` with
  `edge: "diff-below-threshold"` and the count in `diff_lines`;
- `Stages:` omitting `quality` follows the threshold; unknown stage names still fail lint with
  `Stages: unknown stage <name>`. With `--no-review`, `quality` is skipped with `edge: "no-review"`.

The reviewer prompt is `share/prompts/quality` (override `<pm_dir>/prompts/quality`) plus a checklist: a configured
`quality.checklist` path, else `<pm_dir>/prompts/quality-checklist.md` (`docs/prompts/quality-checklist.md`) when
present, else the shipped `share/prompts/quality-checklist.md`. The checklist covers duplication, long files and
functions, hard-coded values, extensibility, dead code, stale comments, test gaps, and the architecture rules read from
the repository's `AGENTS.md` (never hard-coded in the tool). It also asks the reviewer to compare diff size with the
brief's Output and to emit an `Impact:` section listing, for every changed public function, CLI flag, state/file
format or config key, its consumers found by search and the covering test or `none`; an uncovered consumer is SHOULD,
or BLOCK for a contract change.

### Findings and Levels

Quality findings carry one level:
- BLOCK: the quality stage fails with `edge: "quality-block"`, and only BLOCK counts as `VERDICT: FIX` and triggers a
  fix round (joining the findings from review/tester);
- SHOULD: reported in the chain report and in the PR body (`**Quality (SHOULD):** ...`, and `## Quality findings
  (SHOULD)` in full PR bodies);
- NOTE: appended to the chain report only (`Quality findings:` in `build/logs/<ID>.chain.md`).

The tester prompt (`share/prompts/test`) asks for at least one regression test for a consumer outside the brief's Owns
on `Size: M`/`L` or `Risk: high` briefs. `agent-brief lint` warns (`warn: Consumers: ...`) when a brief with
`Risk: high` or a contract change (`Contract: yes` header or "contract change" in the header) has no consumer list
(a `Consumers:` header or non-empty `## Consumers` / `## Impact` section).

## Check Stage & Caching

- After `join` passes (or after `verify` on `--no-review`), `check` runs `agent-task check <ID>`. When the task changed no code (only `*.md`, image/video assets or `repo.check_ignore_paths` paths against the merge-base), the check is skipped with one `check skipped: no code change` line, exit 0, and the pass is not cached (see `repo.check` in `docs/config.md`).
- The full check runs once, at `check`, on the final tree. Fix rounds never run it: `verify-fix` runs only the brief's Verify lines (no `repo.check`).
- Test ladder: feature tests while working (coder, chain Verify, fix rounds), the full suite once at `agent-task check` before the PR. `agent-brief lint` errors on a whole-suite Verify (a loop or glob over test files, `test/all.sh`, `AGENT_TEST_ALL=1`, the `repo.check` command, or more than `verify.max_suites` suite files, default 4); `Verify-full: yes — <reason>` allows a rare exception.
- The fix prompt lists only the failing findings/tester output and the brief's Verify lines, tells the worker not to run other suites, and asks for a `Tests run:` report line.
- Verify output: a failing line's full output goes to `build/logs/<ID>.verify.log`; the chain report and `NEEDS-PM: verify failed: <cmd> (<first failing lines> (log <path>))` name the `FAIL`/`not ok` lines (first 20 in the report, the fix prompt gets them too). A line killed by the Verify cap is `Verify TIMEOUT <cmd> after N min` (`NEEDS-PM: verify timeout`), a missing command is `Verify ENV: <cmd>` (`NEEDS-PM: verify env`); a lock wait cap stays `verify blocked`. A coder or fix worker that exits 124 (cap) with a changed tree goes on to Verify (the acceptance gate is skipped for that run); with an unchanged tree it is a failure.
- Verify lines run in parallel inside one `heavy` hostlock hold, at most `verify.parallel` at once (default 3), each in its own `systemd-run --scope -p TasksMax=300`; results are reported in brief order, and a failing line stops new starts but lets running lines finish. `Verify-serial: yes` in the brief runs one line at a time. `--rerun --from verify` schedules Verify like a fresh run (written order, serial header honored, passed-line reuse kept) and never starts with the last-failed line. A failing line is retried once only if its first run took at most `verify.retry_max_minutes` (default 3); longer failing lines are reported without a retry.
- When the chain worktree is an agent-kit checkout (it has `bin/agent-kit` and `lib/config.py`), Verify commands run with the worktree's `bin/` first on `PATH`, so `agent-kit ...` resolves `agentkit/` and `lib/` from one tree; other repos keep `PATH` unchanged.
- After a fix round `verify-fix` reruns failed Verify lines plus lines covering a changed file, literally or via `test/suite-map.txt`; an uncovered line that passed earlier in the run (HEAD plus modified-file hashes, recorded per chain run) is reused and logged as `Verify reused: <reason>`.
- `check` runs `agent-task check <ID>`, which records a pass keyed by repo + base merge-base + the content the tree would commit (see `repo.check` in `docs/config.md`). Coder changes are uncommitted at this point, so the record matches once exactly that tree is committed: the PM's manual `agent-task check` and `agent-task pr` then print `check reused (<HEAD short>, <date>)` instead of rerunning. A rerun of `check` on a clean HEAD reuses the same record (edge `check-reuse`). A failed single-repo `agent-task check` (manual or `--force`; workspace checks do not record) also deletes `<ID>.check.json`, so the chain cache cannot return an older pass. Workspace check and pr never record or reuse.
- Check scope rules: (1) a failing test file listed in `repo.known_reds` is printed `KNOWN-RED <path>` and does not fail check only when the `test` step (`STEP test FAIL`) is the only failing step and every failure is a listed `FAIL <path>`; any other failing step, a killed/timed-out check or an unlisted red fails. (2) A brief with `Parent:` (`-fix`/`-part`) runs check with `AGENT_TASK_BASE` = the merge-base with the parent task branch (its HEAD before the sub-task), so changed-test selection covers only the sub-task diff; `agent-task check <ID> --full` (run before `agent-task pr`) keeps the `origin/<Base>` merge-base, and a passing record on the same tree counts. (3) For `Parent:` sub-tasks the check stage is scoped, so `agent-task check <ID> --full` must pass before `agent-task pr` (`pr` refuses otherwise). (4) A passing Verify line equal to `repo.typecheck` on the current tree makes check print `typecheck ok (reused)`.
- A rerun on the same uncommitted tree uses `<registry>/chains/<ID>.check.json`: a pass for the same repo, tree hash and HEAD(s) is reused with `edge: "check-reuse"` and the same `check reused (...)` line; a failed result, a new commit or any tree change reruns `agent-task check <ID>`.

## Stage Timings & Summary

Every chain stage records its start and end time in the chain record (`<registry>/chains/<ID>.json`, field `timings`):
`code`, `rebase`, `gate`, `verify` (including reruns), `test`, `review`, `quality`, `fix` rounds, `join`, `check` and
`pr`, whose start is recorded when `agent-task pr` begins and whose row refreshes the report table when it finishes.
Skipped or reused stages (for example `check` cache reuse) are stored with `0` seconds and a note; reruns and
`--replace-reviewer` append rows and never drop earlier rows. `build/logs/<ID>.chain.md` renders them as a `##
Timings` table (`| stage | start | end | seconds | note |`) followed by a total wall-time line.

`agent-chain --timings [--since <hours>] [--json]` prints one row per chain started in the window (default 24 hours)
with seconds per stage group (`code`, `verify`, `review`, `fix`, `test/quality`, `check`, `other`, `total`), then a
`median` row. Chains without timing rows are listed with `-` values and do not error. Group mapping: `rebase`, `gate`,
`join` and `pr` count as `other`; `test` and `quality` share `test/quality`, and fix rounds count as `fix`. `--json`
outputs the same rows and median as JSON (`rows` and `median`, with `chain` plus the same column keys).

## Rerun & Crash Recovery

```sh
agent-chain --rerun <ID> --from code|verify|gate|test|review|quality|join|check
```

- Restarts from `<stage>`, preserving upstream stages and invalidating `<stage>` and downstream stages.
- A changed tree is not an error: when an upstream stage recorded a different tree, `--rerun` and `--replace-reviewer` rerun Verify on the new tree, then review. If Verify fails on the new tree, the chain stops with the Verify result before review. An unchanged tree keeps the previous behaviour (skipping Verify when it already passed).
- `--rerun <ID> --from gate` re-runs only the acceptance gate and, if it passes, continues to Verify and review without relaunching the coder; `--from verify` after a gate failure runs the gate first.
- `--rerun <ID> --from verify|gate` re-reads `## Verify` from the launch brief (unreadable brief: stored commands, one warning line). On `--rerun` the chain compares the recorded brief file with `build/logs/<ID>.brief.md`; when they differ it re-snapshots and logs `brief: re-snapshot (changed since launch)` in `chain.md` (unchanged: no line) and `--rerun` still takes no `--brief` flag. `--reviewer` on rerun that differs from the stored one drops the stored review effort; without `--reviewer` both stay. When no merge-base can be computed, review/quality diff against `origin/<base>` and log `diff base: origin/<base> (no merge-base)` in `chain.md` instead of falling back silently.
- A worker that exits on its cap (124) with a changed tree goes on to Verify on every fix path; after a capped coder `--rerun --from verify` and `--replace-reviewer` proceed when the tree changed since, and refuse when it did not.
- If the chain process is killed mid-stage, `agent-chain --wait <ID>` reports `NEEDS-PM: chain died in <stage>` (exit `6`), and `agent-chain --rerun <ID> --from <stage>` recovers from that stage.

## Review Impact List

At every `review` stage start (including `--rerun` and `--replace-reviewer`), `agent-chain` runs the deterministic,
model-free impact command in `agentkit/chain/impact.py` (via `agentkit/cli/pipeline.py impact`) against the same
merge-base as review plus uncommitted and untracked worktree changes. It searches `git ls-files` minus
`quality.exclude_paths` and reuses the function/diff helpers from `lib/quality.py`. The saved list
`build/logs/<ID>.impact.md` has two sections: (a) every function/method definition the diff changes or removes with
each call site (`path:line`, definition line excluded; a rename is removed plus added), and (b) every added function
with up to 5 existing functions whose name tokens or signature are similar (`path:line` plus a one-line reason).
Workspace entries carry their repo prefix (`<repo>/<path>`); changed files in unsupported languages are listed once
as `unsupported: <path>`; entries are deduplicated, ordered by `(path, line)` and capped at 200 entries followed by
`... +N more`.

The review is fail-open: any impact error renders `Impact: unavailable (<reason>)` in the prompt and never fails or
skips review. The shipped review prompt's `{{impact}}` placeholder carries section (a) and the rule to check each
call site against the changed definition (a broken caller is BLOCK with its `path:line`); an empty (a) renders
`Impact: none`. A repository prompt override without `{{impact}}` keeps working with no impact section.

## Prompt Templates

- Shipped plain-text templates live in `share/prompts/` (`code`, `fix`, `test`, `review`) with placeholders such as `{{id}}`, `{{brief}}`, `{{base}}`, `{{worktree}}`, `{{result_file}}`, `{{findings_file}}`, `{{acceptance}}`, `{{review_source}}`, `{{review_target}}`, `{{decisions}}`, `{{outside_owns}}`, `{{impact}}`, and `{{fix_instructions}}`.
- A repository may override any stage template with a same-named file under `<pm.pm_dir>/prompts/<stage>` (default `docs/prompts/<stage>`), affecting that repository only.
- Before launching a stage, `agent-chain` renders its template and saves the rendered prompt to `build/logs/<ID>.<stage>.prompt` (`code`, `fix`, `test`, `review`) with no unresolved `{{...}}`.
- An unknown placeholder fails stage start before launch with `<file>:<line>: unknown placeholder {{x}}`.
- The `fix` prompt includes the review findings file (`build/logs/<ID>.chain-findings.txt`) or the tester result file (`build/logs/<ID>-test.out`), whichever triggered the fix round.

## `Stages:` Brief Header

- An optional `Stages:` header (e.g. `Stages: code, test, review, check, pr`) lists which pipeline stages run. Allowed names: `code`, `verify`, `test`, `review`, `quality`, `join`, `check`, `pr`.
- Unknown stage names fail `agent-brief lint` (and `agent-chain`) with `<file>:<line>: Stages: unknown stage <name>`.
- When `Stages:` is present, omitted optional stages (`test`, `review`, `check`) are marked `status: "skipped"` with `edge: "not-in-stages"`; a skipped `test` is shown in the summary as `test: skipped (not-in-stages)`. Listing `test` on a `Size: S` task is honored unless `--no-tester` is passed.
- When `Stages:` is omitted, existing Size/Risk defaults apply (`Size: S` skips `test` with `edge: "size-S"` and summary `tester: skipped (Size S, Risk low)`; `--tester <route>` forces the stage; `Size: M`/`L` or `Risk: high` runs `test` unless `--no-tester` is passed).

## Auto Route Per Stage

- Launching from a brief alone without a coder command or `--reviewer`:
  ```sh
  agent-chain <ID> --detach --brief <path>
  ```
  picks each stage's agent at stage start via `agent-route pick` (`coding` for `code`, `qc` for `test`, `review` for `review`) using the brief's `Size` and `Risk`, and records `agent`, `model`, and `account` per stage in `pipeline.json`.
- For `Risk: high`, the `review` pick excludes the coder's family (`--not-family <coder_family>`); for `Risk: low`, the family may match.
- If a picked route has `ask=yes` (expensive tier or peak window), the stage enters `status: "held"` with the pick and approval question; the chain stays alive without blocking other chains, and launches the stage once `agent-answer <ID> ...` arrives.
- When `chain.max_fix_rounds` is 2 or 3, fix round 2 escalates one tier above round 1 (round 3 escalates if a higher tier exists, else reuses round 2).
- A picked `opencode` row launches its resolved model with `agent-opencode ... --model <id>` in the review role for both `review` and `qc`; it never falls back to deploy.com.
- Explicit `--reviewer`, `--tester`, and coder commands still take precedence and preserve existing behaviour.

## Tester Smoke Pre-Step (`--smoke`)

- Before the first full `test` fork (also accepted as `--smoke` on a chain launch, or runnable standalone via `agent-chain --smoke <ID> --brief <path>`), `agent-chain` checks tester harness prerequisites: required base/acceptance git refs, acceptance scripts named in the brief or expected for a `Tester:` header, and any harness commands or stubs required by the brief or acceptance script.
- A harness fault marks `test` as `status: "held"` with a `question` starting `harness:`; `review` still runs, and the chain does not count a tester `FAIL` or consume a fix round. When the harness is complete, the tester runs normally.

## Host lock (`heavy`)

- Chain Verify and `agent-task check` share one host lock (`~/.agent-runs/locks/heavy.lock`). Waiters queue by ticket: a repo with `hostlock.selftest = true` (agent-kit itself, see `docs/config.md`) goes after waiting holders from other repos; same-class waiters keep FIFO order. A self-test waiter older than `AGENT_HOSTLOCK_STARVE_SECONDS` (default 1800) takes its normal turn.
- Lock wait time does not count against the Verify deadline (`--verify-minutes`). The chain log records `Verify lock wait: <seconds>s (was held by <label>)`.
- The Verify cap counts from lock acquisition. The lock wait has its own cap, `verify.lock_wait_minutes` (default 60; `AGENT_CHAIN_LOCK_WAIT_SECONDS` overrides it). Exceeding it ends the chain as `NEEDS-PM: verify blocked: host lock held by <holder>`; recover with `agent-chain --rerun <ID> --from verify` after a `verify blocked` state. A Verify killed while it waits leaves no `hostlock.py run heavy` wrapper: the wrapper leaves the queue when its parent exits.

## Owns is a planning hint

`Owns` never blocks a launch or an edit. `agent-chain` starts a chain whose `Owns` overlaps a running chain and prints one warning naming the other chain and the overlapping paths (globs match as globs, never widened to the parent directory). The coder may edit outside `Owns` without asking and ends the report with `Outside Owns: <files or none>`; the reviewer prompt lists those files for checking, and a report without that line while the diff touches paths outside `Owns` fails the acceptance gate with a named reason. `agent-brief lint` warns when `Owns` lists only single files; write `Owns` at area level.

## Rebase stage

Before Verify (new chain, `--rerun --from code|verify`, or `--rerun ID --from rebase`), a branch behind `origin/<base>` catches up by the method `chain.catch_up` selects (below); an up-to-date branch is left alone and uncommitted work is carried across. A clean rebase continues to Verify and review on the rebased tree; with conflicts a coder run (the chain's coder route) gets the conflicted files and the task and base-side briefs, resolves them, and the chain continues. The report gains `Rebase: clean` or `Rebase: resolved <files>`. An unresolved conflict or a red Verify after resolution ends in `NEEDS-PM: rebase conflict: <files>` and the branch and working tree are restored as before the rebase. The base is always the commit just fetched, never a possibly stale `origin/<base>` ref, and the conflict resolver receives the contents of the briefs that landed on the base. `agent-task pr` never rebases, reruns or pushes to catch up: if the branch is behind the selected base (or the comparison cannot be made) it refuses and prints `agent-chain --rerun <ID> --from rebase`; no tool pushes or merges `main`.

`chain.catch_up` (`auto` default, `merge`, `rebase`, `off`) picks the method. `auto`: a pushed branch (the remote has a branch of the same name, or it has an upstream) gets `git merge origin/<base>`, one merge commit with the old HEAD an ancestor, so a plain `git push` works; an unpushed branch is rebased.
`merge` and `rebase` force that method; `off` skips catch-up and logs `catch-up off (chain.catch_up)`. The merge report line is `Rebase: merged: clean|resolved <files>`.

Catch-up before the coder: when `chain.catch_up = merge`, or the brief has a line `Catch-up: merge` (honoured only with `chain.catch_up = auto`), and the branch is behind its base, the chain merges the base itself, outside the jail (a jailed coder cannot write the worktree gitdir), before the coder starts. A clean merge is committed (`Catch-up: merging N commit(s)` in the log). On conflicts the merge stays open, the coder prompt gains the conflict list, and the chain commits the merge after Verify passes; markers left in the unmerged files end in `NEEDS-PM: rebase conflict: <files> (catch-up merge left in progress ...)`.

Merge in progress: if a merge, rebase or cherry-pick is unfinished in the worktree, the chain stops with `NEEDS-PM: merge in progress in <path>; commit or abort it` before any rebase attempt.

Rerun after PM commits: the chain records the worktree HEAD when it finishes (`head` in `pipeline.json`). If a code or rebase stage failed or was blocked and HEAD has since moved forward (the PM committed a catch-up merge or a hand fix), `agent-chain --rerun ID --from verify|review|gate` is accepted (with `--from review`, Verify, still pending, runs first, then review): the code stage is recorded as `pm-fixed` (edge `pm-commits`) instead of `fail`, and Verify runs on the new tree. Without new commits the old refusal (`upstream stage code has not passed`) stands.
Merge conflicts take the same coder-resolve / `NEEDS-PM` path; a merge is never completed with conflict markers left. `agent-task pr` refuses a behind branch under every value.

## Code layout

`bin/agent-chain` keeps argument parsing, globals, the EXIT trap and module sourcing, then calls `chain_flow_start` and `chain_flow_loop`. Stage code lives in sourced modules (functions only, no traps or shell options), resolved from the repo `lib/` next to the bin, else `AGENT_KIT_LIB`/the installed lib: `lib/chain-common.sh` (shared helpers, prompts, `finish`), `chain-verify.sh` (Verify, acceptance gate), `chain-tree.sh` (tree and checkpoints), `chain-fix.sh` (coder runs, fix routing), `chain-rebase.sh`, `chain-test.sh`, `chain-review.sh`, `chain-quality.sh`, `chain-flow.sh` (sequencing up to the fork/join loop), `chain-loop.sh` (fork/join, fix rounds, check, final rebase).

Test fixtures: `test/installed-layout.sh` (`fake_installed_layout <home> [<source>]`) lays out a fake install exactly like `install.sh` (bin, lib, agentkit without tests, share, hooks); suites that fake the installed layout use it instead of hand copies, and `test/installed-smoke.sh` runs the real `install.sh` into a temp HOME, imports every installed module and runs `--help` of every `bin/agent-*`.

## Transition table

All chain stage transitions, edge names, and terminal state texts live in `agentkit/chain/transitions.py` (stdlib-only, no I/O, no subprocess), reached from `lib/chain-*.sh` through `agentkit/cli/pipeline.py` (`"$AGENT_KIT_PYTHON" "$LIB/pipeline.py" transition <event.json>`). The CLI reads the JSON event, resolves the current pipeline record when `id` is present, calls `next_stage(record, event)`, and prints one JSON line `{"edge": str, "next": [str], "terminal": bool, "state": str|null}` (exit `0` ok, `2` bad event). Bash writes the event file with `printf`, invokes `chain_transition`, and branches only on `TR_EDGE`, `TR_NEXT`, and `TR_TERMINAL`—never on `READY`, `NEEDS-PM`, or `HELD` text.

To add a stage or transition edge in one place:

1. Declare any new stage name in `agentkit/chain/state.py` (`STAGES` / `STAGES_WITH_QUALITY`) and `agentkit/chain/transitions.py`.
2. Add the handler branch, its `(<from>, <to>, <edge>, <summary>)` row in `TRANSITION_ROWS`, and any new template in `NEEDS_PM_REASONS` inside `agentkit/chain/transitions.py`.
3. Add the matching `` - `NEEDS-PM: ...` `` bullet under `## NEEDS-PM reasons` below (verified in both directions against `NEEDS_PM_REASONS` by `agentkit/tests/chain/test_transitions.py`).
4. Add a table-driven test row for the new edge in `agentkit/tests/chain/test_transitions.py` and wire the shell call site in `lib/chain-*.sh` to pass the stage event.

## NEEDS-PM reasons

- `NEEDS-PM: <template_error>`
- `NEEDS-PM: acceptance gate: <reason>`
- `NEEDS-PM: BLOCK after <N> fix rounds`
- `NEEDS-PM: cannot add the catch-up note to the coder prompt`
- `NEEDS-PM: cannot build escalated fix command`
- `NEEDS-PM: cannot build round 3 fix command`
- `NEEDS-PM: cannot commit the catch-up merge`
- `NEEDS-PM: cannot determine review base`
- `NEEDS-PM: cannot measure quality diff: <detail>`
- `NEEDS-PM: cannot read base branch`
- `NEEDS-PM: cannot read quality checklist`
- `NEEDS-PM: cannot read tree`
- `NEEDS-PM: cannot record review`
- `NEEDS-PM: cannot rotate review log`
- `NEEDS-PM: cannot save fix state`
- `NEEDS-PM: cannot save review state`
- `NEEDS-PM: cannot save Verify evidence`
- `NEEDS-PM: cannot write review diff`
- `NEEDS-PM: catch-up merge failed (see chain log)`
- `NEEDS-PM: chain died`
- `NEEDS-PM: chain died in <stages>`
- `NEEDS-PM: check failed (exit <exit>)`
- `NEEDS-PM: coder exit <exit>`
- `NEEDS-PM: coder interrupted (resume)`
- `NEEDS-PM: design finding`
- `NEEDS-PM: escalated coder exit <exit>`
- `NEEDS-PM: fix failed`
- `NEEDS-PM: fix rounds diverging`
- `NEEDS-PM: fix snapshot failed`
- `NEEDS-PM: fix-pick triage failed`
- `NEEDS-PM: FIX after <N> fix rounds`
- `NEEDS-PM: FIX after one fix round`
- `NEEDS-PM: FIX findings did not decrease (<current> vs <previous>)`
- `NEEDS-PM: FIX without precise findings`
- `NEEDS-PM: harness: <reason>`
- `NEEDS-PM: invalid escalation pick`
- `NEEDS-PM: invalid review target timer`
- `NEEDS-PM: invalid reviewer command`
- `NEEDS-PM: merge in progress in <path>; commit or abort it`
- `NEEDS-PM: no coder available for round <N>`
- `NEEDS-PM: no coding route available`
- `NEEDS-PM: no higher coder available for round 2`
- `NEEDS-PM: no qc route available`
- `NEEDS-PM: no quality route available`
- `NEEDS-PM: no quality verdict (reviewer output, VERDICT line and Impact section required)`
- `NEEDS-PM: no review route available`
- `NEEDS-PM: no reviewer verdict`
- `NEEDS-PM: no reviewer verdict (nostart: <detail>; launch log build/logs/<id>-review.launch.log)`
- `NEEDS-PM: no reviewer verdict (provider down)`
- `NEEDS-PM: no reviewer verdict (reviewer start failed)`
- `NEEDS-PM: no reviewer: quota (<routes>)`
- `NEEDS-PM: no tester verdict`
- `NEEDS-PM: no tester verdict (nostart: <detail>; launch log build/logs/<id>-test.launch.log)`
- `NEEDS-PM: quality BLOCK in check`
- `NEEDS-PM: quality produced no verdict (build/logs/<id>-quality.log)`
- `NEEDS-PM: quality reviewer changed the tree`
- `NEEDS-PM: quality tier 1 failed: <cause>`
- `NEEDS-PM: rebase blocked: <reason>`
- `NEEDS-PM: rebase conflict: <files> (<reason>; branch left as before the rebase)`
- `NEEDS-PM: rebase conflict: <files> (catch-up merge left in progress in <path>; resolve and commit it)`
- `NEEDS-PM: review input missing`
- `NEEDS-PM: reviewer changed the tree`
- `NEEDS-PM: route failed`
- `NEEDS-PM: route failed (exit <exit>: <reason>)`
- `NEEDS-PM: route pick declined for <stage>`
- `NEEDS-PM: stopped by agent-stop`
- `NEEDS-PM: tester FAIL after <N> fix rounds`
- `NEEDS-PM: tester FAIL after one fix round`
- `NEEDS-PM: tester stage failed`
- `NEEDS-PM: unanswered question`
- `NEEDS-PM: verify <kind>: <cmd><detail>`
- `NEEDS-PM: verify <kind> after fix: <cmd><detail>`
- `NEEDS-PM: worker ended with an open question`
