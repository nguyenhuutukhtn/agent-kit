# Brief depth

- Main flow (user 2026-12-21, all repos): a brief is Input (the problem, user decisions, constraints, contracts)
  and Output (acceptance the worker checks itself), not a work plan. No `Read only` file maps, no numbered
  per-file Do steps, no line ranges. Models are strong enough to find the code; the PM's job is a precise problem and
  a precise finish line.
- Outcome, not design (user 2026-12-21, AK-test-time): Output states observable behaviour and the command that
  proves it. It names no mechanism (e.g. "a map file"), no location for new code and no exact message text unless
  another tool or a user already reads that text (a contract). Input gives symptoms and evidence, not a code-level
  diagnosis. Write `Owns` at area level (a backticked directory or glob) by default; never guess single files. `Owns` informs planning and review and never blocks a launch or an edit.
  When research comes back thin, send a cheap worker for an as-is report; the PM does not probe code to fill the gap.

- Specify outcome, contracts (CLI flags, output formats, state, config), Owns, Acceptance and Verify. The worker reads the code and decides the implementation: PM reading is
  Claude quota, worker reading is cheap (PM in-tokens matched or exceeded the coder's on S/M tasks, 2026-11).
- Draft from the issue or spec plus at most one or two greps (entry file, pattern suite); the PM does not read code
  to draft. A fact still missing goes into the brief as a worker step ("find X in Y") and sizes the task up one step,
  rather than more PM reading. No function-by-function or line-by-line instructions.
- Spell out implementation detail only where a miss costs a chain: state, security, money or contract changes;
  the brief after a `-fix` caused by a worker missing the brief; a known past failure (keep it as a one-line lesson).
- Optional `Stages:` header (e.g. `Stages: code, test, review, check, pr`) selects which pipeline stages run
  (allowed: `code`, `verify`, `test`, `review`, `join`, `check`, `pr`; omitted keeps the Size/Risk default:
  S skips `test`, M/L or `Risk: high` runs `test`; `test` on S is honored; unknown names fail `agent-brief lint`).

# Size before drafting

- Before writing a brief, estimate it from the spec. Split only for (a) parallel disjoint Owns that save wall time,
  (b) a contract the user must check first, or (c) the 150 min time cap; never by size or path count alone. One
  coherent flow stays one task: a larger task plus 1-2 fix rounds finishes sooner than several full chains, each with
  its own review, tester, rebase and dependency wait, and workers re-reading the same context (user 2026-12-30).
  `agent-brief lint` warns `split before launch` above 8 Do items or 10 code Owns paths; treat it as a hint, note in
  the brief header why the task stays whole, and launch.
- `agent-brief lint` also warns when `Size: S` owns more than 4 files or `Size: M` more than 10 (same
  exclusions: `docs/`, tests, locale); it prints one count line per brief, merged with the split warning: raise the size to M or split.
- Haiku brief review: before launching an M/L or high-risk brief, run a Haiku subagent (no approval needed) with the brief
  plus the files it names; it returns at most 10 lines of gaps (ambiguous Output, missing Verify for consumers, design
  left open that a worker must not choose). Record `brief-review: N findings, M used` per task in the close note for one
  wave, then decide keep or drop.
- Simple S rule: a `Size: S`, `Risk: low` brief runs coder, automatic gate and the Verify for the touched files only; no
  separate tester; `agent-chain` skips it from the brief header (`Size: S`, `Risk: low`, or `Stages:` without `test`), no flag; `--tester <route>` forces it. Security, money, state or contract changes still
  need a different-family or fresh independent review.

# Bug briefs

- Start a Meegle bug task with `agent-task start <ID> --bug <meegle-url>` (or `--dry-run --bug` to preview): it fetches
  the work item via `meegle`, masks credentials, downloads attachments to `build/scratch/<ID>/`, and writes a bug stub
  from `templates/bug.md` without creating a branch or worktree.
- Fill `Owns`, `Cause`, `Fix`, and `Verify` (and confirm `Retest`; Size S needs no `Read only`, and lane is usually
  `quick`), then run `agent-brief lint <ID>` and `agent-task start <ID>`.
- When `[tracker] kind = "meegle"` is set, `agent-task done <ID>` (after the merge check) reports root cause,
  solution, evidence (optional `## Evidence` section plus the last `Verify PASS:` / `Verify FLAKY:` lines from
  `build/logs/<ID>.chain.md`), and retest steps to QC, then transitions to `tracker.retest_transition` if set. If
  `tracker.deploy_check` was not ready at `done` time, rerun only the tracker step later with `agent-task report <ID>`.
  Posting defaults to dry-run (`tracker.post = false`); enable `tracker.post = true` per repo only after the user
  approves it.

# Writing Acceptance and Verify

- Check content, not only counts: name concrete expected values. Coverage can be high while the data is wrong.
- Treat acceptance tests as deliverables and write them before presentation details. A structural test cannot prove
  visual layout, so leave appearance to a user check.
- Every Acceptance bullet maps to an automated test or Verify line; a manual check by the worker never replaces
  it. If a test cannot run in the worker sandbox, the worker still writes it and names it for the PM to run.
- Test scope (user 2026-12-24, every repo): coder, chain Verify and every fix round run only the tests for the
  feature/changed files (named suites or name-greps), never the full suite or a loop over all suites. The full suite is
  the final gate, run once after the bugs are fixed, when creating the PR (`agent-task check`, host idle). A fix-round
  prompt names only the failing test plus the new tests.
  Before launch, grep the tests for any text the brief edits (prompts, footers, messages) and add each matching
  suite or case to Verify and Owns (AK-pm-read-guard: an exact-match footer test in `test/run.sh` went red).
  Ladder: feature tests while working and in fix rounds, the full suite once at PR. `agent-brief lint` errors on a
  whole-suite Verify (glob/loop over test files, `test/all.sh`, `repo.check`, more than `verify.max_suites`=4 files);
  `Verify-full: yes — <reason>` is the rare exception.
- For `agent-chain`, write Verify as a fenced `sh` block or command bullets (every bullet under Verify is a command); multi-repo briefs start each group with `Verify cwd: <Repo>[/<subdir>]`.
- Test shape (AK-test-split-chain): new logic gets in-process unit tests (Python/node); shell end-to-end cases (`test/chain-*.sh`) only for
  main flows and process lifecycle. A new case must not use fixed sleeps or fixed-budget polls: wait on the condition with a generous upper bound.
- Make Verify print the expected values and exit non-zero on mismatch. A quiet command is not evidence that the
  intended test ran.
- For data work, sample at least five named records spread across the dataset. First-entry samples hide drift.
- For generated data consumed elsewhere, parse a real generated artifact, include awkward real entries, copy new
  fields into contract fixtures from a real run, keep distinct shapes as distinct types, and make optional-feature
  failures isolate that feature rather than destroy unrelated state.
- For an API used by another client, list the real consumer call sites and every field and iteration they use. A
  facade can pass isolated tests while failing its first consumer.
- For browser events, name the real event target and dispatch there. Test helpers often accept events on elements
  that could never receive them in production.
- Make negative probes depend on the real failure. A hard-coded diagnostic containing the expected keyword can
  produce a false pass.
- Run real command paths over real inputs, using fakes only at paid or external boundaries. Function tests do not
  prove the CLI and its wiring work.
- When new content shapes pass through shared parsers, run the real files through every downstream parser and name
  near-miss cases that must remain unchanged.
- A brief that changes prompt or preamble text must grep `test/*.sh` for the old exact string and list the tests to
  update in `Owns` (AK-close-b2 broke `agy launcher prompt stays one argument` this way).
- A brief that refactors an existing script with a large suite states the baseline (`FAIL` count 0 on the branch) and
  requires that suite green after every Do item, small steps, no whole-file rewrite (AK-chain-multirepo luna medium
  broke 80 chain cases in one pass).
- A brief that moves logic into a shared `lib/` file must also require a test that runs the command from an installed-style
  layout (bin copied, lib only under `AGENT_KIT_LIB`) and one where the input file is not at the repo root; both regressions passed a
  green suite in AK-chain-multirepo and were found only by review.
- Before relying on existing behavior, search the current revision for it. If absent, specify its key and scope or
  remove the assumption.
- Workspace briefs name one or more `Repo` entries (comma-separated) plus `Base`; workers work only in the
  worktree paths printed by `agent-task start` (one per line, `Repo` order).
- When acceptance requires a real fixture, Verify checks both the fixture path and named values so an inline
  substitute cannot pass.
- Tests near secrets must use temporary environment files and clear every asserted key. A full suite can otherwise
  load a developer's real environment and leak it.
- For delete or rename briefs, grep every affected basename across all file types and directories, including tests,
  fixtures, scripts, and docs. Extension-limited searches miss stale references. Exclude history records
  (`docs/reports/`, `docs/HISTORY.md`) from that grep: they are not live references, and editing them trips the
  mass-edit gate (AK-test-prune-b, 2026-12-30).
- Put prerequisite availability checks before downstream diagnosis. Confirm the input or service exists before
  blaming its consumer.
- The PM runs `agent-brief lint <ID>` before launch to catch a wrong Base, a missing `Owns` parent, a stale
  `Read only` range, or a Verify command that does not exist; agy runs the same commands through `agent-brief verify <ID>`
  so one allow rule covers every command.
- When a brief changes how a command is invoked (wrappers, `env`, argv shape), name every consumer that reads the
  invocation or its derived fields (registry labels, parsers keyed on them) and require a test on that field.
- Prove an env or config override with a negative probe (a bogus value must fail) before writing it into a brief as
  fact; a run that merely succeeds may have ignored the override.
- Security-boundary briefs must list everything an approved command loads and executes (dependencies, wrappers,
  build files, caches in HOME), not just its entry script; execute approved content from a copy, never in place.
- New side effects (notifications, sound, network, or desktop UI) must be disabled for the whole test suite by default, not inside one test.
- For speed briefs, attach a per-line profile (top lines by wall time from
  `PS4='+${EPOCHREALTIME} ${LINENO}: ' bash -x <script>`), not only per-section totals: AK-runbudget's worker tuned the
  wrong side of a poll because the section total hid a 1 s client `sleep` repeated 13 times. Forbid off-switches for
  safety features as a speed-up.
- State cost limits as measured numbers in Verify (for example, `test/run.sh` wall time ≤ baseline + N s, measured
  on the base branch), not as "keep it cheap". Vague budgets are silently traded away.
- An Acceptance test must start from a state where the asserted effect is not already true (e.g. a PATH-prepend
  test with the tool absent from PATH, resolved only via the fallback). Otherwise it passes without the feature.
- Before a brief prescribes a host command that runs against real repos (warm, fetch, generate), run it once on a
  real target and check `git status` there; package tools often purge or regenerate tracked files.
- A parser for external CLI output needs one fixture per observed form, copied from real logs (AK-agy-autoresume: agy
  reports a denial both as an ERROR step and as a DONE step followed by a `jetski:` line; the one-form fixture hid the second).
- A fake for an external CLI must consume inputs the way the real one does (read the files it is given) and model
  state the real service changes (e.g. GitLab clears Draft when a title is replaced). Before the brief relies on a
  fake, make one real call that exercises the path; AK-gitlab shipped two bugs its fakes could not see.
- Verify must fail when an Acceptance test is missing, not only when it fails: give each Acceptance test a name
  and grep the suite output for it (AK-office-prune: a green Verify hid 6 unwritten tests). Run the grep on the base branch first: multi-file
  `node --test` prints file names only (Node 22.2: even with `--test-reporter=spec`); run the file directly (`node <file>`,
  TAP with names) and grep `ok [0-9]* - <name>` plus no `not ok`. A worker that
  cannot satisfy Verify honestly asks the PM; renaming files to match a grep is a FIX.
- Compare large outputs (bundles, fixtures, binary assets) by sha256 in tests, never with `deepStrictEqual` on the
  buffers: a stale 700 KB bundle made Node allocate 6–9 GB and crashed Cursor. Run node suites with
  `NODE_OPTIONS=--max-old-space-size=2048`.
- `Owns` names the area the change touches (directories or globs, never a guessed list of single files); tests that assert the behaviour being changed and bundled build outputs belong in it. The coder may edit outside it without asking and lists those files on an `Outside Owns:` report line; the reviewer checks them.
- Every wait in a test is bounded so a regression fails instead of hanging: pass `--minutes` to `agent-status --wait`,
  poll with a deadline instead of `sleep N` then assert, and kill the whole process tree in the trap. AK-close-b1: an
  unbounded `--wait` turned mutation M1 into a 60-minute hang and the worker was killed at its cap mid-mutation.
- Fixtures must survive the code under test: write a file the code deletes at start only after the run has started,
  and never write through a path whose symlink the test is checking (AK-close-b1 review: 4 vacuous tests).
- A guard against a tool calling itself (recursion, re-entry, retry loops) ships in the same edit as its test, and
  the brief says so. AK-brief-lint fix: the test for a self-calling Verify landed while the runner check was still
  a placeholder; running it forked without bound and oomd killed the worker and the PM pane (2605 processes).
  Add a depth or count bound, not only a pattern match; the PM runs such tests first under
  `systemd-run --user --scope -p TasksMax=300`.
- An agy brief asks only for commands its allow rules permit (`agent-brief verify <ID>`, the `--preset` rules,
  `agy.allow`). Mutation checks need a temporary edit, a restore and a hash: assign them to the PM (Acceptance says
  "PM runs mutations M1/M2") instead of the worker. AK-tail-exit: `sha256sum` was denied, the auto-resume started with
  4 min left and was killed, and the Monitor showed a finished task as failed.
- Workers never run Chrome or other host-only visual tools (`office3d/shot.mjs`); the brief assigns host shots to the PM.
- A test that greps the source (`assert.match(source, /…/)`) is not an Acceptance test for behaviour: it passes with
  the behaviour broken (AK-office3d-polish typing used `'UpperArm.L'` while the loaded GLB names the bone
  `UpperArmR`; AK-cleanup's post-count tests matched strings). Name the harness (fake module, real asset) in the
  brief and add a mutation to Verify that must make the test fail.
- Scenario tests must assert their setup succeeded (`errors` empty except the tx under test) and that the state the
  fix targets actually exists (e.g. the campaign balance). Otherwise a failed setup makes the test pass on old code
  (BF-02: E2 test had no funds, every margin tx failed, assertions held vacuously).
- Name-grep Verify is gameable by placeholders (BF-03 run 1, BF-04 run 1: `expect(true)` / dictionary-only asserts
  under the right names). Also make Verify fail on `expect(true)`, require each named test in its named file, and
  have the worker stash source changes and report which tests fail without them. PM spot-reads 3 tests before PASS.
  For shell suites, grep the suite's run output for `ok <name>` lines, never the source (AK-agy-accounts run 1:
  names only in comments, suite echoed one line and exited 0).
- UI Acceptance must name the component each test renders and the test file it lives in (table); Verify greps
  each file for the test name and `render`. Otherwise workers test the formatter/dictionary instead of the screen
  (BF-05 run 1: 8/11 hide tests only called `formatQty`). Hide/mask tests also assert the unhidden render shows the digits.
- UI briefs carry a `Reuse` header line naming the shared components the worker must use, so the worker builds states
  and navigation from existing pieces instead of hand-rolling them.
- Do not rely on worker network (Codex has none by default; jailed workers share the host network): when a task adds a dependency, the PM installs it (exact version) before launch and the
  brief says never to run `pnpm install`/`add` (a forced install wipes shared node_modules).
- Deleting CSS rules as "unused": Verify must run a whole-word class grep over all source files (`grep -rnw '<class>'
  <src> --include='*.tsx' --include='*.ts'`) for every deleted selector and fail on any hit; a PM survey grep is not
  proof (TD-3: PM's broken grep marked `.updated` unused and the worker deleted a live balance-card rule).
- Codex workers cannot write `.git` (sandbox blocks `index.lock`): never ask for `git stash` checks; ask for a
  hand-revert of one named wiring instead. Codex low effort ends its turn early on L-size briefs (UX-11: two ~2 min
  turns, each "not done"): give an ordered Do list with a hard exit condition ("turn ends only when <cmd> is green").
- A task that adds or changes anything under `bin/` or `lib/` needs one test that runs a COPY laid out like `install.sh`
  (bin dir with no sibling `lib/`, libs found through `AGENT_KIT_LIB`); tests from the repo checkout hide a broken
  installed layout (AK-facts run 1: `agent-stop`/`agent-status` would have failed with ImportError after install).
- A worker report that says "tests passed" proves nothing about new tests (AK-pnpm11: luna wrote none of the 10 named tests and
  reported green on the old suite). The PM greps the named tests in the suite output before reading anything else, and a missing
  name is a `-fix` one tier up; the brief tells the worker to paste that grep result into its report.
