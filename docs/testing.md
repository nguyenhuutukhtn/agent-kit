# Testing: e2e pruning and timings

Scope: `run`, `chain-flow`, `chain-rebase` and `agentkit/tests/` unit coverage (PM decision 2026-12-29).

Table: suite, cases before, cases after, seconds before, seconds after. Before seconds are the Input numbers from `docs/tasks/AK-test-prune.md`; after seconds are single-suite runs in the worker environment (each suite passing alone). The `run` suite was not edited, so its after-seconds is this passing run. `chain-flow` and `chain-rebase` share the parallel child runner in `test/chain-lib.sh` (`run_cases_parallel`) with a fresh repo per child; `chain-rebase` merges related scenarios into the same chain run while all 34 original named checks stay except `catch-up off`, which is covered by `chain-cli`; `chain-flow` keeps e2e smoke cases for precise and bulleted backticked findings (including the deepseek coder fix-round `--minutes 60` assertion), both `DESIGN:` forms, and the chain timings table assertion for every stage row and total wall time.

| Suite | Cases before | Cases after | Seconds before | Seconds after |
| --- | ---: | ---: | ---: | ---: |
| `run` | 380 | 380 | 264 | 273.5 |
| `chain-flow` | 25 | 8 | 139 | 24.7 |
| `chain-rebase` | 34 | 33 | 168 | 34.3 |
| Sum | 439 | 421 | 571 | 332.5 |

After sum 332.5 s is 58.2% of the 571 s before sum (41.8% cut), within the 60% ceiling. `bash test/unit.sh` runs 615 tests.

New pure helpers moved out of shell (behaviour preserved): `agentkit/chain/rebase.py` (catch-up method, pre-coder marker, base-moved retry decision, conflict markers, fetch source, merge-in-progress files, base-brief prompt text) is called from `lib/chain-rebase.sh` and `lib/chain-loop.sh`; `agentkit/chain/review.py` (review log session, start-failure marker and retry decision, missing-verdict message) is called from `lib/chain-review.sh`; both go through `chain_py` in `lib/chain-common.sh`. `agentkit/tests/chain/test_rebase.py::RebasePolicyTest::test_other_briefs_text_reads_base_brief` injects a fake git runner, so unit tests run no real processes.

## Deleted e2e cases

| Deleted e2e case | Replacement unit test or remaining e2e case |
| --- | --- |
| `test/chain-flow.sh`: chain missing verdict needs pm | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_missing_verdict_messages` |
| `test/chain-flow.sh`: chain reviewer resume yields verdict | `agentkit/tests/chain/test_resume.py::ResumeTest::test_build_resume_cmd` and `test/chain-reviewers.sh` case `chain codex reviewer resume` |
| `test/chain-flow.sh`: chain stale review session not resumed | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_session_ignores_stale_log_before_offset` |
| `test/chain-flow.sh`: chain reviewer start fails twice needs pm | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_start_failure_marker_retries_fresh_only_when_recorded` and `test_missing_verdict_messages` |
| `test/chain-flow.sh`: chain reviewer no session without marker not retried | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_start_failure_marker_retries_fresh_only_when_recorded` |
| `test/chain-flow.sh`: chain-providers reviewer flags | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_provider_flags_and_resume_keep_providers` |
| `test/chain-flow.sh`: chain-providers resume passes providers | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_provider_flags_and_resume_keep_providers` and `test/chain-peak.sh` case `chain-providers codex resume passes providers` |
| `test/chain-flow.sh`: chain-providers down after resume fresh retry PASS | `test/chain-peak.sh` case `chain-providers codex down after resume fresh retry PASS` |
| `test/chain-flow.sh`: chain-providers down after resume fresh retry none | `test/chain-peak.sh` case `chain-providers codex down after resume fresh retry none` |
| `test/chain-flow.sh`: chain skips tester for Tester none header | `agentkit/tests/chain/test_stage_plan.py::StagePlanTest::test_tester_none_header_skips_test_unless_stages_name_it` |
| `test/chain-flow.sh`: chain runs tester when Stages names test despite Tester none | `agentkit/tests/chain/test_stage_plan.py::StagePlanTest::test_tester_none_header_skips_test_unless_stages_name_it` |
| `test/chain-flow.sh`: chain timings summary lists the chain | `agentkit/tests/chain/test_timings.py::TimingsSummaryTest::test_aggregates_stage_groups_and_median` |
| `test/chain-flow.sh`: chain timings rerun appends rows | `agentkit/tests/chain/test_timings.py::TimingsSummaryTest::test_append_timing_keeps_existing_rows` |
| `test/chain-flow.sh`: chain timings gate rerun failure skips stale code row | `agentkit/tests/chain/test_timings.py::TimingsSummaryTest::test_gate_only_rerun_failure_adds_no_stale_code_row` |
| `test/chain-flow.sh`: chain timings table records stage wall time | remaining e2e assertion in `test/chain-flow.sh` checks each stage row and total wall time |
| `test/chain-flow.sh`: chain skips tester for S low brief | `agentkit/tests/chain/test_stage_plan.py::StagePlanTest::test_should_run_test_policy` |
| `test/chain-flow.sh`: chain runs tester for S high brief | `agentkit/tests/chain/test_stage_plan.py::StagePlanTest::test_should_run_test_policy` |
| `test/chain-flow.sh`: chain tester flag forces S low | `agentkit/tests/chain/test_stage_plan.py::StagePlanTest::test_stage_plan_matrix` |
| `test/chain-rebase.sh`: catch-up off: logged, branch untouched | remaining e2e `test/chain-cli.sh` case `repo .agent-kit.toml chain.catch_up=off skips catch-up` |

All other `chain-rebase` e2e outcomes remain in `test/chain-rebase.sh` (related scenarios merged into one chain run, original check names kept): clean catch-up with Verify/review on the rebased tree, conflict resolution including a space/glob filename and base-side brief text, staged-index restore and 10-character conflict markers, catch-up merge/commit/push/uncommitted/remote-detection outcomes, conflict recovery, marker and config precedence, base-moved retries, and absent/stale tracking refs.

## Deferred suites

Untouched slow suites left for a follow-up brief (outside this task's PM scope): `chain-replace-verify-2` (175 s), `chain-reviewers` (108 s), `chain-cli` (99 s), `chain-admission-2` (97 s), `forge` (96 s), `check-reuse` (~148 s), and the remaining `chain-*` / `pipeline-*` suites noted in the Input.
