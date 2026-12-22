# `agent-chain` Pipeline State Machine

`agent-chain` executes a fixed per-stage state machine for each task:

```text
code -> verify -> (test || review) -> join -> check -> done
```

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
      "question": null
    }
  ],
  "fix_rounds": 0,
  "tree": "<sha256>"
}
```

- Stage names (ordered): `code`, `verify`, `test`, `review`, `join`, `check`.
- Stage statuses: `pending`, `running`, `pass`, `fail`, `held`, `skipped`.
- Pool queue wait: `status: "pending"` with `edge: "pool-wait"`.
- Atomic persistence: each update writes to a sibling temporary file under a per-ID lock and swaps it with `os.replace`, so concurrent readers always observe valid JSON.
- Existing artifacts (`build/logs/<ID>.chain.md`, `<registry>/chains/<ID>.json`) remain unchanged. `--wait` exit codes: `0` READY, `2` usage error, `3` timeout (`--minutes`), `4` question, `5` review over target, `6` NEEDS-PM, `7` unknown ID (`no such chain <ID>` on stderr after the registration grace `AGENT_CHAIN_WAIT_REGISTER_SECONDS`).

## HELD (Worker Questions)

- When a coder writes an unanswered question via `agent-ask <ID> ...`, the `code` stage transitions to `status: "held"` with `question` populated and top-level `state: "held"`.
- The chain stays alive without blocking other chains, and `agent-chain --wait <ID>` exits `4` with the question text.
- While a worker is held under `agent-run`, the wall-clock watchdog pauses its deadline.
- When an answer arrives (via `agent-answer <ID> ...` or appended to `build/logs/<ID>.inbox`), the chain resumes the coder so it reads the answer—even if the coder process had already exited.
- The chain never reaches `READY` while a question is unanswered.

## Acceptance Gate

- Mapping rule: map report items 1-to-1 to brief Output items by ID/number or in order (wording may differ), each with concrete evidence (a file path, line reference, or code span; bare words such as `verified`, `tested`, or `passed` do not count) and none marked not done.
- If the brief contains `## Output` items, the coder report (`build/logs/<ID>.out`) plus the report file `<pm_dir>/reports/<ID>.md` (or the report path the brief names) are checked against this rule (scoping to the report's Output section when present); a mapping found in either passes.
- A missing report, missing/unmapped item, item marked not done, or placeholder-only entry fails the acceptance gate—naming the missing item, stating the mapping rule, and naming the files read—and ends the chain in `NEEDS-PM`, never `READY`.
- After a gate failure, `--rerun <ID> --from gate` re-runs only the gate and, if it passes, continues to Verify and review without relaunching the coder; `--rerun <ID> --from verify` runs the gate first.

## Fork / Join (`test || review` -> `join`)

- `test` runs a fresh-session QC tester (`--role qc`) concurrently with `review` after `verify` passes.
- `test` runs for briefs with header `Size: M`, `Size: L`, or `Risk: high`. `Size: S` (without `Risk: high`) marks `test` as `skipped`.
- `agent-chain <ID> --no-tester` skips `test` on any brief: the stage is marked `status: "skipped"` with `edge: "no-tester"` and `build/logs/<ID>.chain.md` prints `test: skipped (no-tester)`. A `Stages:` header without `test` does the same with `edge: "not-in-stages"` and `test: skipped (not-in-stages)`; passing `--no-tester` as well produces the same result as the header alone.
- Optional `--tester <spec>` overrides the tester model spec (defaults to `--reviewer`). `<spec>` accepts `deepseek`, `minimax`, `opencode` (bare deploy.com row), `opencode:<model|key>` (resolved registry row, e.g. `opencode:opencode-go`), `codex:<model|key>`, `agy:<model|key>`, and `claude:<model|key>`.
- Tester input contains only the brief's Acceptance / Output criteria—never the git diff—and writes `build/logs/<ID>-test.out` ending with `VERDICT: PASS` or `VERDICT: FAIL`.
- `join` waits for both `test` and `review` to finish before deciding. If they disagree (one `PASS`, one `FAIL`/`FIX`), the failure wins.

## Fix Budget & Round-2 Escalation

- Configured in `.agent-kit.toml` under `[chain]`:
  ```toml
  [chain]
  max_fix_rounds = 1 # default 1; allowed 1..2
  ```
  Values outside `1..2` or non-integers are rejected with `<file>:<line>: chain.max_fix_rounds: expected 1..2`.
- Tester `FAIL` consumes a fix round: the coder receives `build/logs/<ID>-test.out`, then `verify`, `test`, and `review` rerun.
  - With `max_fix_rounds = 1`, a tester-only `FAIL` that remains after round 1 ends in `NEEDS-PM: tester FAIL after one fix round`.
  - With `max_fix_rounds = 2`, a tester `FAIL` after round 1 (or a review `FIX` after a tester-only round 1 that had no prior review findings) skips the findings-count comparison and runs round 2 with the next-higher coding model (passing `build/logs/<ID>-test.out` and any precise review findings); if tester `FAIL` persists after round 2, the chain ends in `NEEDS-PM: tester FAIL after 2 fix rounds`.
- Review `FIX` with precise `path:line — <fix>` findings consumes a fix round: `verify` and `review` rerun (and `test` reruns if the tree changed).
- `DESIGN:` findings or imprecise `FIX` verdicts immediately end in `NEEDS-PM`.
- Round 2 on review `FIX` after a review-`FIX` round 1 (when `chain.max_fix_rounds = 2`) runs only if:
  1. findings are precise with no `DESIGN:` finding,
  2. the finding count is strictly fewer than round 1, and
  3. a next-higher active, non-ask-first coding model exists in `routing.coding_high`.
  Otherwise (or once the budget is spent) the chain ends in `NEEDS-PM`.

## Check Stage & Caching

- After `join` passes (or after `verify` on `--no-review`), `check` runs `agent-task check <ID>`.
- The result is cached per `(repo, tree hash)` in `<registry>/chains/<ID>.check.json`. A subsequent run on the same tree hash reuses the cached result with `edge: "check-reuse"`; any tree change reruns `agent-task check <ID>`.

## Rerun & Crash Recovery

```sh
agent-chain --rerun <ID> --from code|verify|gate|test|review|join|check
```

- Restarts from `<stage>`, preserving upstream stages and invalidating `<stage>` and downstream stages.
- A changed tree is not an error: when an upstream stage recorded a different tree, `--rerun` and `--replace-reviewer` rerun Verify on the new tree, then review. If Verify fails on the new tree, the chain stops with the Verify result before review. An unchanged tree keeps the previous behaviour (skipping Verify when it already passed).
- `--rerun <ID> --from gate` re-runs only the acceptance gate and, if it passes, continues to Verify and review without relaunching the coder; `--from verify` after a gate failure runs the gate first.
- If the chain process is killed mid-stage, `agent-chain --wait <ID>` reports `NEEDS-PM: chain died in <stage>` (exit `6`), and `agent-chain --rerun <ID> --from <stage>` recovers from that stage.

## Prompt Templates

- Shipped plain-text templates live in `share/prompts/` (`code`, `fix`, `test`, `review`) with placeholders such as `{{id}}`, `{{brief}}`, `{{base}}`, `{{worktree}}`, `{{result_file}}`, `{{findings_file}}`, `{{acceptance}}`, `{{review_source}}`, `{{review_target}}`, `{{decisions}}`, and `{{fix_instructions}}`.
- A repository may override any stage template with a same-named file under `<pm.pm_dir>/prompts/<stage>` (default `docs/prompts/<stage>`), affecting that repository only.
- Before launching a stage, `agent-chain` renders its template and saves the rendered prompt to `build/logs/<ID>.<stage>.prompt` (`code`, `fix`, `test`, `review`) with no unresolved `{{...}}`.
- An unknown placeholder fails stage start before launch with `<file>:<line>: unknown placeholder {{x}}`.
- The `fix` prompt includes the review findings file (`build/logs/<ID>.chain-findings.txt`) or the tester result file (`build/logs/<ID>-test.out`), whichever triggered the fix round.

## `Stages:` Brief Header

- An optional `Stages:` header (e.g. `Stages: code, test, review, check, pr`) lists which pipeline stages run. Allowed names: `code`, `verify`, `test`, `review`, `join`, `check`, `pr`.
- Unknown stage names fail `agent-brief lint` (and `agent-chain`) with `<file>:<line>: Stages: unknown stage <name>`.
- When `Stages:` is present, omitted optional stages (`test`, `review`, `check`) are marked `status: "skipped"` with `edge: "not-in-stages"`; a skipped `test` is shown in the summary as `test: skipped (not-in-stages)`. Listing `test` on a `Size: S` task is honored unless `--no-tester` is passed.
- When `Stages:` is omitted, existing Size/Risk defaults apply (`Size: S` skips `test` with `edge: "size-S"` and summary `test: skipped (size-S)`; `Size: M`/`L` or `Risk: high` runs `test` unless `--no-tester` is passed).

## Auto Route Per Stage

- Launching from a brief alone without a coder command or `--reviewer`:
  ```sh
  agent-chain <ID> --detach --brief <path>
  ```
  picks each stage's agent at stage start via `agent-route pick` (`coding` for `code`, `qc` for `test`, `review` for `review`) using the brief's `Size` and `Risk`, and records `agent`, `model`, and `account` per stage in `pipeline.json`.
- For `Risk: high`, the `review` pick excludes the coder's family (`--not-family <coder_family>`); for `Risk: low`, the family may match.
- If a picked route has `ask=yes` (expensive tier or peak window), the stage enters `status: "held"` with the pick and approval question; the chain stays alive without blocking other chains, and launches the stage once `agent-answer <ID> ...` arrives.
- When `chain.max_fix_rounds = 2`, fix round 2 escalates one tier above round 1.
- A picked `opencode` row launches its resolved model with `agent-opencode ... --model <id>` in the review role for both `review` and `qc`; it never falls back to deploy.com.
- Explicit `--reviewer`, `--tester`, and coder commands still take precedence and preserve existing behaviour.

## Tester Smoke Pre-Step (`--smoke`)

- Before the first full `test` fork (also accepted as `--smoke` on a chain launch, or runnable standalone via `agent-chain --smoke <ID> --brief <path>`), `agent-chain` checks tester harness prerequisites: required base/acceptance git refs, acceptance scripts named in the brief or expected for a `Tester:` header, and any harness commands or stubs required by the brief or acceptance script.
- A harness fault marks `test` as `status: "held"` with a `question` starting `harness:`; `review` still runs, and the chain does not count a tester `FAIL` or consume a fix round. When the harness is complete, the tester runs normally.
