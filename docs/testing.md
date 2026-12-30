# Testing: e2e pruning and timings

Scope: `run`, `chain-flow`, `chain-rebase` and `agentkit/tests/` unit coverage (PM decision 2026-12-29).

Table: suite, cases before, cases after, seconds before, seconds after. Before seconds are the Input numbers from `docs/tasks/AK-test-prune.md`; after seconds are single-suite runs in the worker environment (each suite passing alone). The `run` suite before and after seconds are single-suite runs measured in this session (312 s before, 67 s after, 21.5 %; the edited suite passes alone). `chain-flow` and `chain-rebase` share the parallel child runner in `test/chain-lib.sh` (`run_cases_parallel`) with a fresh repo per child; `chain-rebase` merges related scenarios into the same chain run while all 34 original named checks stay except `catch-up off`, which is covered by `chain-cli`; `chain-flow` keeps e2e smoke cases for precise and bulleted backticked findings (including the deepseek coder fix-round `--minutes 60` assertion), both `DESIGN:` forms, and the chain timings table assertion for every stage row and total wall time.

| Suite | Cases before | Cases after | Seconds before | Seconds after |
| --- | ---: | ---: | ---: | ---: |
| `run` | 380 | 171 | 312 | 67 |
| `chain-flow` | 25 | 8 | 139 | 24.7 |
| `chain-rebase` | 34 | 33 | 168 | 34.3 |
| Sum | 439 | 212 | 619 | 126 |
| `chain-replace-verify-2` | 25 | 14 | 214 | 36 |
| `check-reuse` | 30 | 23 | 163 | 38 |
| `chain-reviewers` | 22 | 9 | 142 | 13 |
| `chain-cli` | 38 | 33 | 123 | 37 |
| `chain-admission-2` | 81 | 36 | 113 | 24 |
| `forge` | 81 | 75 | 126 | 39 |
| Sum (prune-b) | 277 | 190 | 881 | 187 |

After sum 126 s is 20.4% of the 619 s before sum (79.6% cut); the `run` suite alone is 67 s against 312 s before (21.5%, within the 50% ceiling). `bash test/unit.sh` runs 693 tests including the new supervisor tests added by this task: `agentkit/tests/supervisor/test_run_helpers.py`, `agentkit/tests/supervisor/test_netcheck_approvals.py`, `agentkit/tests/supervisor/test_agy_migrated.py`, `agentkit/tests/supervisor/test_usage_migrated.py`, `agentkit/tests/supervisor/test_provider_migrated.py` and `agentkit/tests/supervisor/test_workspace_migrated.py` (together about 0.6 s).

For `AK-test-prune-b` (`Sum (prune-b)`), the six suites dropped from 881 s before to 187 s after (21.2% of before, 78.8% cut, well within the 60% ceiling; measured sequentially in one session with `agent-brief verify AK-test-prune-b <n>`). (The earlier `AK-test-prune` `Sum` row above was 571 s before to 332.5 s after, 58.2% of before.) `chain-replace-verify-2`, `chain-reviewers`, `chain-cli`, and `chain-admission-2` run their remaining e2e cases in parallel via `run_cases_parallel` (`test/chain-lib.sh`); `check-reuse` and `forge` copy a single pre-built template git repo per suite (`cp -a`) and run isolated test groups in parallel.

New pure helpers moved out of shell (behaviour preserved): `agentkit/chain/rebase.py` (catch-up method, pre-coder marker, base-moved retry decision, conflict markers, fetch source, merge-in-progress files, pure base-brief section rendering in `other_briefs_text` with git I/O in `lib/chain-rebase.sh`) is called from `lib/chain-rebase.sh` and `lib/chain-loop.sh`; `agentkit/chain/review.py` (pure byte-buffer `review_session` with file slicing in `lib/chain-review.sh`, start-failure marker and retry decision, missing-verdict message, `review_cmd_args` and `review_resume_args`) is called from `lib/chain-review.sh`; `agentkit/chain/fix.py` (`failed_marker_from_bytes`, `route_last_line_from_text`, `should_retry_route_reason`, `is_fix_cap_exit`, `coder_failure_state`) is called from `lib/chain-fix.sh`, `lib/chain-loop.sh` and `lib/chain-flow.sh`; `agentkit/chain/rerun.py` (`replace_capped_coder_allowed`) is called from `lib/chain-flow.sh`; `agentkit/chain/check_reuse.py` (`parse_select_line`, `merge_tree_error`, `shared_paths_error`, `suites_disjoint_error`) is called from `lib/task-check.sh`. Both `agentkit/chain/rebase.py::other_briefs_text` and `agentkit/chain/review.py::review_session` perform no subprocess or file I/O.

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
| `test/chain-replace-verify-2.sh`: entry without verify_passed counts as verified | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_replaceable_entry_flags_and_missing_verify_passed` |
| `test/chain-replace-verify-2.sh`: replacement after route failure with fix_ran | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_replaceable_after_route_failure_with_fix_ran` and remaining e2e `test/chain-replace-verify-2.sh` case `replacement after fix verifies and reviews post-fix tree` |
| `test/chain-replace-verify-2.sh`: fix round refreshes the checkpoint | remaining e2e `test/chain-replace-verify-2.sh` case `replacement after fix verifies and reviews post-fix tree` |
| `test/chain-replace-verify-2.sh`: rerun switching codex+effort to opencode succeeds | `agentkit/tests/chain/test_rerun.py::RerunTest::test_rerun_effort_drops_restored_effort_when_reviewer_changes` |
| `test/chain-replace-verify-2.sh`: rerun without flags keeps reviewer and effort | `agentkit/tests/chain/test_rerun.py::RerunTest::test_rerun_effort_drops_restored_effort_when_reviewer_changes` |
| `test/chain-replace-verify-2.sh`: fix cap on async path goes to Verify | `agentkit/tests/chain/test_fix.py::FixPolicyTest::test_fix_cap_continue_retry_and_async_paths` |
| `test/chain-replace-verify-2.sh`: async fix worker exit 1 with a changed tree is fix failed | `agentkit/tests/chain/test_fix.py::FixPolicyTest::test_fix_cap_continue_retry_and_async_paths` |
| `test/chain-replace-verify-2.sh`: rerun --from verify with unchanged tree after cap still refuses | `agentkit/tests/chain/test_state.py::StateTest::test_validate_rerun_capped_coder_with_edits_continues_to_verify` |
| `test/chain-replace-verify-2.sh`: rerun --from verify after capped coder with changed tree proceeds | `agentkit/tests/chain/test_rerun.py::RerunTest::test_validate_rerun_capped_coder_changed_tree_proceeds` |
| `test/chain-replace-verify-2.sh`: rerun --from verify after cap where the coder itself edited proceeds | `agentkit/tests/chain/test_state.py::StateTest::test_validate_rerun_capped_coder_with_edits_continues_to_verify` |
| `test/chain-replace-verify-2.sh`: replace after cap where the coder itself edited proceeds to Verify | `agentkit/tests/chain/test_rerun.py::RerunTest::test_replace_capped_coder_eligibility` |
| `test/chain-reviewers.sh`: chain reviewer argv | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_cmd_args_all_reviewers` |
| `test/chain-reviewers.sh`: chain codex terra alias resolves | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_reviewer_alias_resolution_and_wrong_tool` |
| `test/chain-reviewers.sh`: chain agy sonnet-55 alias resolves with allow-claude | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_reviewer_alias_resolution_and_wrong_tool` and `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_cmd_args_all_reviewers` |
| `test/chain-reviewers.sh`: chain claude reviewer argv | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_cmd_args_all_reviewers` |
| `test/chain-reviewers.sh`: chain claude reviewer resume | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_resume_args_all_reviewers` and remaining e2e `test/chain-reviewers.sh` case `chain codex reviewer resume` |
| `test/chain-reviewers.sh`: chain agy reviewer argv | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_cmd_args_all_reviewers` |
| `test/chain-reviewers.sh`: chain agy reviewer claude flag | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_cmd_args_all_reviewers` |
| `test/chain-reviewers.sh`: chain agy reviewer diff file | remaining e2e `test/chain-reviewers.sh` cases `chain opencode reviewer diff file` and `chain tester files reach reviewer without tree-changed` |
| `test/chain-reviewers.sh`: chain agy reviewer changed the tree | remaining e2e `test/chain-reviewers.sh` case `chain reviewer edit after tester still caught` |
| `test/chain-reviewers.sh`: chain agy reviewer resume | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_resume_args_all_reviewers` and remaining e2e `test/chain-reviewers.sh` case `chain codex reviewer resume` |
| `test/chain-reviewers.sh`: chain opencode pass | remaining e2e `test/chain-reviewers.sh` case `chain opencode reviewer diff file` and `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_cmd_args_all_reviewers` |
| `test/chain-reviewers.sh`: chain opencode explicit review minutes | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_cmd_args_all_reviewers` |
| `test/chain-reviewers.sh`: chain agy tester refused | `agentkit/tests/chain/test_tester.py::TesterTest::test_agy_tester_route_refused_explicit_and_derived_specs` |
| `test/chain-cli.sh`: chain route start failure names exit and reason | `agentkit/tests/chain/test_fix.py::FixPolicyTest::test_route_start_failure_reason_and_retry` |
| `test/chain-cli.sh`: chain old out marker not read as route reason | `agentkit/tests/chain/test_fix.py::FixPolicyTest::test_failed_marker_ignores_stale_output_before_offset` |
| `test/chain-cli.sh`: chain reviewer changed the tree needs pm | remaining e2e `test/chain-reviewers.sh` case `chain reviewer edit after tester still caught` |
| `test/chain-cli.sh`: chain red verify after fix needs pm | remaining e2e `test/chain-replace-verify-2.sh` case `replacement after fix red verify needs pm` |
| `test/chain-cli.sh`: chain stops on coder interrupted | `agentkit/tests/chain/test_fix.py::FixPolicyTest::test_coder_failure_state_message` |
| `test/chain-admission-2.sh`: parallel refuses max_workers | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_limits_roots_and_owns` |
| `test/chain-admission-2.sh`: parallel refuses legacy same root | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_limits_roots_and_owns` |
| `test/chain-admission-2.sh`: overlapping Owns starts with one warning naming chain and path | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_limits_roots_and_owns` |
| `test/chain-admission-2.sh`: glob lib/task-*.sh does not overlap lib/quality.py | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_limits_roots_and_owns` |
| `test/chain-admission-2.sh`: glob lib/task-*.sh overlaps lib/task-start.sh | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_limits_roots_and_owns` |
| `test/chain-admission-2.sh`: parallel allows disjoint owns | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_limits_roots_and_owns` |
| `test/chain-admission-2.sh`: parallel refuses same pool | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_limits_roots_and_owns` |
| `test/chain-admission-2.sh`: parallel ignores owns annotations | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_limits_roots_and_owns` |
| `test/chain-admission-2.sh`: parallel expands owns braces | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_limits_roots_and_owns` |
| `test/chain-admission-2.sh`: default config admits three chains on different pools | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: opencode-free admits three and refuses fourth | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: codex refuses second with pool limit and running id | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: codex limit counts running chain in another repo | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: user pool_limits codex = 2 admits second and refuses third | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: agy-gemini refuses second chain on same account | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: agy-gemini admits five distinct active accounts and refuses sixth | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: explicit pool_limits overrides account count | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: parallel refuses this chain unknown pool | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: parallel refuses other chain unknown pool | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: parallel ignores dead record | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: parallel ignores recycled pid | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_admit_pool_limits_accounts_and_liveness` |
| `test/chain-admission-2.sh`: wait unknown id | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait no ID prints usage | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait invalid arguments print usage | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait picks up delayed registration | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait plain returns old terminal record at once | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait new ignores old terminal record | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait new takes the flag before the ids | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait new reports a recent terminal record | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait new keeps polling a running record | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait new picks up the relaunched record | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait new reports a record rewritten during the wait | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait new reports a chain that went terminal after it began | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait new reports other ids before exiting on a stale one | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_states_new_flag_and_delayed` |
| `test/chain-admission-2.sh`: wait new keeps waiting while a replacement is live | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_dead_registration_and_questions` |
| `test/chain-admission-2.sh`: wait persists dead chain | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_dead_registration_and_questions` |
| `test/chain-admission-2.sh`: wait registration value | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_dead_registration_and_questions` |
| `test/chain-admission-2.sh`: wait reports dead when persistence fails | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_dead_registration_and_questions` |
| `test/chain-admission-2.sh`: wait persists reused pid | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_dead_registration_and_questions` |
| `test/chain-admission-2.sh`: wait returns on question | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_wait_dead_registration_and_questions` |
| `test/chain-admission-2.sh`: registry incomplete arguments | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_phase_and_incomplete_arguments` |
| `test/chain-admission-2.sh`: phase ignores | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_phase_and_incomplete_arguments` |
| `test/chain-admission-2.sh`: phase preserves finished bytes | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_phase_and_incomplete_arguments` |
| `test/chain-admission-2.sh`: phase sanitizes and caps detail | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_phase_and_incomplete_arguments` |
| `test/chain-admission-2.sh`: phase clears absent detail | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_phase_and_incomplete_arguments` |
| `test/chain-admission-2.sh`: stop resumes on failure and skips malformed pid | `agentkit/tests/test_chain_registry.py::ChainRegistryPolicyTest::test_stop_resumes_on_failure_and_skips_malformed_pid` |
| `test/check-reuse.sh`: config repo.check_ignore_paths default, validation, and array read | `agentkit/tests/shared/test_config_schema.py::ConfigSchemaTest::test_check_ignore_paths_default_validation_and_array` |
| `test/check-reuse.sh`: chain cache ignores a failed result or another HEAD | `agentkit/tests/chain/test_state.py::StateTest::test_check_cache` |
| `test/check-reuse.sh`: clean merge not reused when condition a fails (not a pure auto-merge) | `agentkit/tests/chain/test_check_reuse.py::CheckReusePolicyTest::test_clean_merge_rejects_non_pure_auto_merge` |
| `test/check-reuse.sh`: clean merge not reused when condition b fails (a path changed on both sides) | `agentkit/tests/chain/test_check_reuse.py::CheckReusePolicyTest::test_clean_merge_rejects_shared_changed_path` |
| `test/check-reuse.sh`: clean merge not reused when condition c fails (selected suites intersect) | `agentkit/tests/chain/test_check_reuse.py::CheckReusePolicyTest::test_clean_merge_rejects_intersecting_suites` |
| `test/check-reuse.sh`: clean merge not reused when condition c fails (SELECT all on main side) | `agentkit/tests/chain/test_check_reuse.py::CheckReusePolicyTest::test_clean_merge_rejects_select_all` |
| `test/check-reuse.sh`: clean merge not reused when condition c fails (SELECT all on task side) | `agentkit/tests/chain/test_check_reuse.py::CheckReusePolicyTest::test_clean_merge_rejects_select_all` |
| `test/forge.sh`: config defaults and four allowed agents | `agentkit/tests/shared/test_config_schema.py::ConfigSchemaTest::test_dump_snapshot_for_defaults_and_repo_config` |
| `test/forge.sh`: config max_workers default 0 and range >= 0 | `agentkit/tests/shared/test_config_schema.py::ConfigSchemaTest::test_max_workers_range_and_type` |
| `test/forge.sh`: invalid value and unknown key exit 2 with key | `agentkit/tests/shared/test_config_schema.py::ConfigSchemaTest::test_invalid_enum_and_unknown_cli_key_exit_2` |
| `test/forge.sh`: interior quote rejected | `agentkit/tests/shared/test_config_schema.py::ConfigSchemaTest::test_unescaped_interior_quotes_rejected` |
| `test/forge.sh`: empty summary findings body | `agentkit/tests/chain/test_review.py::ReviewFlowTest::test_review_py_empty_summary_and_inline_demotion` |
| `test/forge.sh`: config pr.body default, full, and invalid value | `agentkit/tests/shared/test_config_schema.py::ConfigSchemaTest::test_pr_body_enum_values` |

All other `chain-rebase` e2e outcomes remain in `test/chain-rebase.sh` (related scenarios merged into one chain run, original check names kept): clean catch-up with Verify/review on the rebased tree, conflict resolution including a space/glob filename and base-side brief text, staged-index restore and 10-character conflict markers, catch-up merge/commit/push/uncommitted/remote-detection outcomes, conflict recovery, marker and config precedence, base-moved retries, and absent/stale tracking refs.

## Deferred suites

Remaining slow `chain-*`, `pipeline-*`, and `check-reuse-2` suites not in `AK-test-prune` or `AK-test-prune-b` are left for follow-up briefs.

## Deleted run e2e cases (AK-run-suite-split)

Every deleted `test/run.sh` case is listed here with its replacement unit test (path::Class::method or path::test_name) or
remaining e2e case. The replacements exist under `agentkit/tests/` or in the remaining `test/run.sh` smoke cases; the
smoke cases kept include installed layout, FD9, live log, kill/cap, agent-stop, log symlink, token cap, the netcheck
round trip, workspace config, route, and the agy gate/quota smoke cases.

| Deleted e2e case | Replacement unit test or remaining e2e case |
| --- | --- |
| `test/run.sh`: agent-run role qc registry | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: agent-run role review registry | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: agent-run role after minutes | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_after_minutes` |
| `test/run.sh`: registry archive old ended, running and recent | `agentkit/tests/supervisor/test_bootstrap.py::BootstrapTest::test_archive_old_records_moves_only_old_ended_runs` |
| `test/run.sh`: registry archive failures do not block launch | `agentkit/tests/supervisor/test_run_helpers.py::ArchiveEdgeTest::test_archive_failure_does_not_raise_or_drop_record` |
| `test/run.sh`: registry archive preserves previous records | `agentkit/tests/supervisor/test_run_helpers.py::ArchiveEdgeTest::test_archive_collision_preserves_previous_record_name` |
| `test/run.sh`: agent-run registry model | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: agent-run registry effort | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: agent-run registry capMinutes | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: agent-run registry omits empty model/effort | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_plain_record_omits_model_and_effort_and_keeps_order` |
| `test/run.sh`: agent-run registry unchanged without extras | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_plain_record_omits_model_and_effort_and_keeps_order` |
| `test/run.sh`: agent-run accepts empty extras | `agentkit/tests/supervisor/test_registry.py::RegistryTest::test_record_extra_validation` |
| `test/run.sh`: agent-run registry JSON valid with activity keys | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_activity_record_is_valid_json` |
| `test/run.sh`: agent-run effort without model keeps model absent | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_effort_without_model_keeps_model_absent` |
| `test/run.sh`: brief registry | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: brief copy | `agentkit/tests/supervisor/test_logs.py::LogsTest::test_publish_and_copy_operations` |
| `test/run.sh`: review brief registry | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: no brief key | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_plain_record_omits_model_and_effort_and_keeps_order` |
| `test/run.sh`: control characters keep registry JSON valid | `agentkit/tests/supervisor/test_registry.py::RegistryTest::test_write_record_escapes_and_is_atomic` |
| `test/run.sh`: fresh Codex launcher exits 0 under /bin/bash | `agentkit/tests/test_worker_codex.py::ArgvAndDefaults::test_defaults_argv_prompt_and_cleanup` |
| `test/run.sh`: agent-codex role reaches registry | `agentkit/tests/test_worker_codex.py::ArgvAndDefaults::test_role_model_effort_minutes_and_read_only` |
| `test/run.sh`: fresh Codex registry written | `agentkit/tests/supervisor/test_registry.py::RegistryTest::test_write_record_escapes_and_is_atomic` |
| `test/run.sh`: codex registry model and effort | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: codex registry launcher | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: codex registry capMinutes from --minutes default | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_plain_record_omits_model_and_effort_and_keeps_order` |
| `test/run.sh`: codex launcher installed copy | `agentkit/tests/test_worker_codex.py::ArgvAndDefaults::test_defaults_argv_prompt_and_cleanup` |
| `test/run.sh`: resume Codex launcher exits 0 under /bin/bash | `agentkit/tests/test_worker_codex.py::Resume::test_last_reads_last_valid_thread_id` |
| `test/run.sh`: resume keeps task ID registry | `agentkit/tests/test_worker_codex.py::Resume::test_last_reads_last_valid_thread_id` |
| `test/run.sh`: resume argv has -s before resume session id | `agentkit/tests/test_worker_codex.py::Resume::test_carries_fields_and_provider` |
| `test/run.sh`: codex killed status | `agentkit/tests/test_worker_codex_post.py::PostRun::test_killed_marker_and_status_pass_through` |
| `test/run.sh`: codex killed marker | `agentkit/tests/test_worker_codex_post.py::PostRun::test_killed_marker_and_status_pass_through` |
| `test/run.sh`: codex stale marker ignored | `agentkit/tests/test_worker_codex_post.py::PostRun::test_killed_marker_and_status_pass_through` |
| `test/run.sh`: gradle argv has no home writable root | `agentkit/tests/test_worker_codex_post.py::CacheFlags::test_gradle_args_and_refusals` |
| `test/run.sh`: gradle argv sets local user home | `agentkit/tests/test_worker_codex_post.py::CacheFlags::test_gradle_args_and_refusals` |
| `test/run.sh`: gradle argv sets read-only dependency cache | `agentkit/tests/test_worker_codex_post.py::CacheFlags::test_gradle_args_and_refusals` |
| `test/run.sh`: gradle seeds wrapper distribution | `agentkit/tests/test_worker_codex_post.py::CacheFlags::test_gradle_args_and_refusals` |
| `test/run.sh`: gradle with read-only refused | `agentkit/tests/test_worker_codex_post.py::CacheFlags::test_gradle_args_and_refusals` |
| `test/run.sh`: build/gradle-home symlink refused | `agentkit/tests/test_worker_codex_post.py::CacheFlags::test_gradle_args_and_refusals` |
| `test/run.sh`: bad netcheck config exits 2 naming entry | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_validate_net_check_entry_and_empty_pin` |
| `test/run.sh`: empty pin set config error | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_validate_net_check_entry_and_empty_pin` |
| `test/run.sh`: repository directory in PATH refused | `agentkit/tests/supervisor/test_netcheck.py::NetcheckTest::test_path_contains_repo_detects_direct_and_symlinked_entries` |
| `test/run.sh`: entry changed since approval refused | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_approve_summary_and_snapshot_states` |
| `test/run.sh`: changed since approval refused | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_approve_summary_and_snapshot_states` |
| `test/run.sh`: re-approved changed check runs | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_approve_summary_and_snapshot_states` |
| `test/run.sh`: netcheck timeout returns 124 | `agentkit/tests/supervisor/test_netcheck.py::NetcheckTest::test_run_net_check_scrubs_env_caps_tail_and_handles_timeout_and_missing` |
| `test/run.sh`: edited pinned node_modules directory refused | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_edited_directory_member_and_approval_snapshot_execution` |
| `test/run.sh`: check executes only from approval snapshot | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_edited_directory_member_and_approval_snapshot_execution` |
| `test/run.sh`: outside symlink in pinned dir refused | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_manifest_refusals_and_absolute_warning` |
| `test/run.sh`: hardlinked pinned file refused | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_manifest_refusals_and_absolute_warning` |
| `test/run.sh`: FIFO pinned file refused without hanging | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_manifest_refusals_and_absolute_warning` |
| `test/run.sh`: absolute repository path warning printed | `agentkit/tests/supervisor/test_netcheck_approvals.py::NetcheckApprovalTest::test_manifest_refusals_and_absolute_warning` |
| `test/run.sh`: pm symlink not followed | `agentkit/tests/supervisor/test_logs.py::LogsTest::test_append_refusals_release_safe_appends` |
| `test/run.sh`: pm hardlink not written | `agentkit/tests/supervisor/test_logs.py::LogsTest::test_append_refusals_release_safe_appends` |
| `test/run.sh`: deepseek no-flags argv and footer | `agentkit/tests/test_worker_base.py::AgentRunArgv::test_fresh_argv` |
| `test/run.sh`: deepseek no-flags effort env | `agentkit/tests/test_worker_base.py::AgentRunArgv::test_ambient_worker_env_cleared` |
| `test/run.sh`: deepseek no-flags model env | `agentkit/tests/test_worker_base.py::AgentRunArgv::test_ambient_worker_env_cleared` |
| `test/run.sh`: deepseek ambient env cleared | `agentkit/tests/test_worker_base.py::AgentRunArgv::test_ambient_worker_env_cleared` |
| `test/run.sh`: deepseek registry agent | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: deepseek registry launcher | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: deepseek argv | `agentkit/tests/test_worker_base.py::AgentRunArgv::test_fresh_argv` |
| `test/run.sh`: deepseek effort env | `agentkit/tests/test_worker_base.py::Resume::test_carries_model_effort_cap_provider` |
| `test/run.sh`: deepseek model env | `agentkit/tests/test_worker_base.py::Resume::test_carries_model_effort_cap_provider` |
| `test/run.sh`: deepseek registry model and effort | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: deepseek registry capMinutes | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: deepseek new footer | `agentkit/tests/test_worker_base.py::PostRun::test_out_is_log_plus_usage_and_ledger` |
| `test/run.sh`: deepseek resume-only argv | `agentkit/tests/test_worker_base.py::Resume::test_last_uses_last_valid_session_line` |
| `test/run.sh`: deepseek resume argv | `agentkit/tests/test_worker_base.py::Resume::test_explicit_flags_win` |
| `test/run.sh`: deepseek resume footer | `agentkit/tests/test_worker_base.py::PostRun::test_out_is_log_plus_usage_and_ledger` |
| `test/run.sh`: GLM preset | `agentkit/tests/test_worker_adapters.py::GlmRow::test_preset_model_env_and_override` |
| `test/run.sh`: GLM worker env cleared | `agentkit/tests/test_worker_adapters.py::GlmRow::test_preset_model_env_and_override` |
| `test/run.sh`: GLM registry agent | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: GLM registry keeps preset model | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: GLM model override | `agentkit/tests/test_worker_adapters.py::GlmRow::test_preset_model_env_and_override` |
| `test/run.sh`: GLM override reaches registry | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: qwen model reaches registry | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: qwen passes -m to the CLI | `agentkit/tests/test_worker_adapters.py::Qwen::test_exec_argv` |
| `test/run.sh`: qwen omits model when not passed | `agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_plain_record_omits_model_and_effort_and_keeps_order` |
| `test/run.sh`: deepseek preserves exit | `agentkit/tests/test_worker_base.py::ExitCodes::test_worker_status_passes_through` |
| `test/run.sh`: deepseek exit still footers | `agentkit/tests/test_worker_base.py::ExitCodes::test_worker_status_passes_through` |
| `test/run.sh`: deepseek out overwritten | `agentkit/tests/test_worker_base.py::PostRun::test_out_is_log_plus_usage_and_ledger` |
| `test/run.sh`: deepseek picks footer-matching session | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_scan_picks_newest_footer_match_since_start` |
| `test/run.sh`: deepseek killed status | `agentkit/tests/test_worker_base.py::ExitCodes::test_124_gets_killed_marker_not_failed` |
| `test/run.sh`: deepseek killed marker | `agentkit/tests/test_worker_base.py::ExitCodes::test_124_gets_killed_marker_not_failed` |
| `test/run.sh`: deepseek killed is not a start failure | `agentkit/tests/test_worker_base.py::ExitCodes::test_124_gets_killed_marker_not_failed` |
| `test/run.sh`: deepseek stale marker ignored | `agentkit/tests/test_worker_base.py::PostRun::test_out_is_log_plus_usage_and_ledger` |
| `test/run.sh`: deepseek start failure invents no session | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_start_failure_marker_and_no_session` |
| `test/run.sh`: deepseek start failure marker | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_start_failure_marker_and_no_session` |
| `test/run.sh`: deepseek start failure usage line | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_start_failure_marker_and_no_session` |
| `test/run.sh`: deepseek start failure keeps exit | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_start_failure_marker_and_no_session` |
| `test/run.sh`: deepseek resume failure marker | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_resume_of_unknown_session` |
| `test/run.sh`: deepseek resume failure records no session | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_resume_of_unknown_session` |
| `test/run.sh`: deepseek resume failure keeps exit | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_resume_of_unknown_session` |
| `test/run.sh`: deepseek from subdir footers | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_scan_picks_newest_footer_match_since_start` |
| `test/run.sh`: deepseek legacy session footer | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_scan_picks_newest_footer_match_since_start` |
| `test/run.sh`: deepseek run failed provider error marker | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_run_failure_marker_uses_elapsed` |
| `test/run.sh`: deepseek run failed provider error detail | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_run_failure_classes` |
| `test/run.sh`: deepseek run failed provider error session | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_run_failure_marker_uses_elapsed` |
| `test/run.sh`: deepseek run failed provider error keeps exit | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_run_failure_marker_uses_elapsed` |
| `test/run.sh`: deepseek run failed emits no start failed marker | `agentkit/tests/test_worker_adapters.py::DeepseekSessions::test_run_failure_marker_uses_elapsed` |
| `test/run.sh`: deepseek usage line from session index | `agentkit/tests/supervisor/test_usage_migrated.py::UsageMigratedTest::test_deepseek_session_index_and_no_api_key_leak` |
| `test/run.sh`: usage never leaks api key | `agentkit/tests/supervisor/test_usage_migrated.py::UsageMigratedTest::test_deepseek_session_index_and_no_api_key_leak` |
| `test/run.sh`: registry records usage | `agentkit/tests/supervisor/test_usage_migrated.py::UsageMigratedTest::test_deepseek_session_index_and_no_api_key_leak` |
| `test/run.sh`: deepseek direct cache fields win | `agentkit/tests/supervisor/test_usage_migrated.py::UsageMigratedTest::test_direct_cache_fields_and_resume_delta` |
| `test/run.sh`: deepseek resume usage is delta | `agentkit/tests/supervisor/test_usage_migrated.py::UsageMigratedTest::test_direct_cache_fields_and_resume_delta` |
| `test/run.sh`: codex usage line starts its own line | `agentkit/tests/test_worker_codex_post.py::PostRun::test_result_normalization_and_failover_append` |
| `test/run.sh`: codex usage sums turns after resume marker | `agentkit/tests/supervisor/test_usage_migrated.py::UsageMigratedTest::test_codex_turns_after_resume_marker` |
| `test/run.sh`: usage unavailable keeps exit status | `agentkit/tests/supervisor/test_usage_migrated.py::UsageMigratedTest::test_unavailable_line_and_no_completed_turn and agentkit/tests/test_worker_base.py::ExitCodes::test_worker_status_passes_through` |
| `test/run.sh`: deepseek provider exports endpoint | `agentkit/tests/test_worker_adapters.py::DeepseekProviders::test_profile_env_reaches_worker_only and agentkit/tests/supervisor/test_run_helpers.py::RegistryFieldsTest::test_role_and_activity_fields_recorded` |
| `test/run.sh`: codex provider config args | `agentkit/tests/test_worker_codex_post.py::ProviderProxy::test_provider_args_and_secret_env_reach_only_worker` |
| `test/run.sh`: provider profile must be private | `agentkit/tests/supervisor/test_provider_migrated.py::ProviderProfilesTest::test_privacy_symlink_missing_key_newline_and_unsafe_directory` |
| `test/run.sh`: unknown provider exits 2 | `agentkit/tests/supervisor/test_provider_migrated.py::ProviderProfilesTest::test_privacy_symlink_missing_key_newline_and_unsafe_directory` |
| `test/run.sh`: provider carried on resume | `agentkit/tests/test_worker_codex.py::Resume::test_carries_fields_and_provider` |
| `test/run.sh`: resume with other provider drops carried model | `agentkit/tests/test_worker_codex.py::Resume::test_explicit_flags_override_carried_and_other_provider_drops_model and agentkit/tests/test_worker_adapters.py::DeepseekProviders::test_model_carried_only_with_same_provider` |
| `test/run.sh`: deepseek provider carried on resume | `agentkit/tests/test_worker_adapters.py::DeepseekProviders::test_model_carried_only_with_same_provider and agentkit/tests/test_worker_base.py::Resume::test_carries_model_effort_cap_provider` |
| `test/run.sh`: provider key never leaks | `agentkit/tests/test_worker_adapters.py::DeepseekProviders::test_profile_env_reaches_worker_only and agentkit/tests/test_worker_codex_post.py::ProviderProxy::test_provider_args_and_secret_env_reach_only_worker` |
| `test/run.sh`: provider key hidden from xtrace | `agentkit/tests/test_worker_adapters.py::DeepseekProviders::test_profile_env_reaches_worker_only and agentkit/tests/test_worker_codex_post.py::ProviderProxy::test_provider_args_and_secret_env_reach_only_worker` |
| `test/run.sh`: provider bad names refused | `agentkit/tests/supervisor/test_provider_migrated.py::ProviderProfilesTest::test_invalid_and_reserved_names` |
| `test/run.sh`: provider unsafe profiles refused | `agentkit/tests/supervisor/test_provider_migrated.py::ProviderProfilesTest::test_privacy_symlink_missing_key_newline_and_unsafe_directory` |
| `test/run.sh`: provider refusal leaves no snapshot | `agentkit/tests/test_worker_base.py::ExitCodes::test_75_leaves_logs_untouched_and_drops_snapshot and agentkit/tests/test_worker_adapters.py::DeepseekProviders::test_profile_failure_exits_2` |
| `test/run.sh`: usage line reports provider | `agentkit/tests/supervisor/test_usage_migrated.py::UsageMigratedTest::test_deepseek_session_index_and_no_api_key_leak` |
| `test/run.sh`: resume keeps prior log lines | `agentkit/tests/supervisor/test_logs.py::LogsTest::test_fresh_rotation_and_resume_marker` |
| `test/run.sh`: resume registry restarts and ends | `agentkit/tests/supervisor/test_registry.py::RegistryTest::test_build_record_order_and_optional_fields` |
| `test/run.sh`: resume last skips empty session line | `agentkit/tests/test_worker_base.py::Resume::test_last_uses_last_valid_session_line` |
| `test/run.sh`: resume reuses first-run model and effort | `agentkit/tests/test_worker_base.py::Resume::test_carries_model_effort_cap_provider` |
| `test/run.sh`: resume flag overrides carried model | `agentkit/tests/test_worker_base.py::Resume::test_explicit_flags_win` |
| `test/run.sh`: resume inherits brief and role | `agentkit/tests/supervisor/test_registry.py::RegistryTest::test_carry_record_and_other_repo_guard` |
| `test/run.sh`: resume keeps launcher | `agentkit/tests/supervisor/test_registry.py::RegistryTest::test_carry_record_and_other_repo_guard` |
| `test/run.sh`: run append ignores other repo brief | `agentkit/tests/supervisor/test_registry.py::RegistryTest::test_carry_record_and_other_repo_guard` |
| `test/run.sh`: fresh run still truncates log | `agentkit/tests/supervisor/test_logs.py::LogsTest::test_fresh_rotation_and_resume_marker` |
| `test/run.sh`: resume symlinked log exits 75 | `agentkit/tests/supervisor/test_logs.py::LogsTest::test_append_refusals_release_safe_appends` |
| `test/run.sh`: refused resume has no worker exit inbox or notification | `agentkit/tests/test_worker_base.py::ExitCodes::test_75_leaves_logs_untouched_and_drops_snapshot` |
| `test/run.sh`: resume refuses running run | `agentkit/tests/supervisor/test_registry.py::RegistryTest::test_resume_live_pid` |
| `test/run.sh`: deepseek resume refused leaves outputs | `agentkit/tests/test_worker_base.py::ExitCodes::test_75_leaves_logs_untouched_and_drops_snapshot` |
| `test/run.sh`: codex resume refused leaves outputs | `agentkit/tests/test_worker_codex_post.py::PostRun::test_status_75_writes_nothing_and_publish_failure_exits_3` |
| `test/run.sh`: codex resume last uses thread id | `agentkit/tests/test_worker_codex.py::Resume::test_last_reads_last_valid_thread_id` |
| `test/run.sh`: codex resume reuses first-run model and effort | `agentkit/tests/test_worker_codex.py::Resume::test_carries_fields_and_provider` |
| `test/run.sh`: codex resume ignores registry from other repo | `agentkit/tests/test_worker_codex.py::Resume::test_other_repo_record_is_ignored` |
| `test/run.sh`: codex resume keeps read-only sandbox | `agentkit/tests/test_worker_codex.py::Resume::test_carries_fields_and_provider` |
| `test/run.sh`: codex resume keeps cache flags | `agentkit/tests/test_worker_codex_post.py::CacheFlags::test_resume_carries_cache_flags` |
| `test/run.sh`: workspace Codex skips git check | `agentkit/tests/supervisor/test_workspace_migrated.py::WorkspaceCodex::test_workspace_root_adds_skip_git_check_and_resume_ordering and agentkit/tests/test_worker_codex.py::JailAndLoopback::test_loopback_modes_and_workspace_root` |
| `test/run.sh`: workspace Codex resume ordering | `agentkit/tests/supervisor/test_workspace_migrated.py::WorkspaceCodex::test_workspace_root_adds_skip_git_check_and_resume_ordering` |
| `test/run.sh`: repo Codex keeps git check | `agentkit/tests/test_worker_codex.py::ArgvAndDefaults::test_defaults_argv_prompt_and_cleanup` |
| `test/run.sh`: agy quota needs agents.allowed | `agentkit/tests/test_worker_agy.py::Commands::test_quota_default_and_disallowed` |
| `test/run.sh`: agy quota prints usage | `agentkit/tests/test_worker_agy.py::Commands::test_quota_default_and_disallowed` |
| `test/run.sh`: agy quota unsets SSH vars | `agentkit/tests/test_worker_agy.py::Commands::test_quota_default_and_disallowed` |
| `test/run.sh`: agy launcher refuses claude models | `agentkit/tests/test_worker_agy.py::Parse::test_validation_messages` |
| `test/run.sh`: agy claude still refused without flag | `agentkit/tests/test_worker_agy.py::Parse::test_validation_messages` |
| `test/run.sh`: agy allow-claude rejects odd claude id | `agentkit/tests/test_worker_agy.py::Parse::test_validation_messages` |
| `test/run.sh`: agy launcher refuses model outside pattern | `agentkit/tests/test_worker_agy.py::Parse::test_validation_messages` |
| `test/run.sh`: agy launcher rejects unsafe allow | `agentkit/tests/test_worker_agy.py::RunFlow::test_addendum_preset_pnpm_and_unsafe_allow` |
| `test/run.sh`: agy blocked pm line and push | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_blocked_pm_line_notification_denied_exit_and_preset_rules` |
| `test/run.sh`: agy redacts denied summaries | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_redacts_secret_denied_summary_and_missing_redactor` |
| `test/run.sh`: agy missing redactor fails closed | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_redacts_secret_denied_summary_and_missing_redactor` |
| `test/run.sh`: agy missing redactor drops denied path | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_redacts_secret_denied_summary_and_missing_redactor` |
| `test/run.sh`: agy extracts command from denial | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_unknown_and_non_command_denials` |
| `test/run.sh`: agy no-wait question stops run | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_question_file_controls_run_and_resume` |
| `test/run.sh`: agy resume removes question | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_question_file_controls_run_and_resume` |
| `test/run.sh`: agy ignores stale question | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_stale_and_symlink_questions_are_ignored` |
| `test/run.sh`: agy ignores symlink question | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_stale_and_symlink_questions_are_ignored` |
| `test/run.sh`: agy warns on combined allow commands | `agentkit/tests/test_worker_agy.py::PureHelpers::test_parser_and_prompt_helpers` |
| `test/run.sh`: agy clean run pm line and push | `agentkit/tests/test_worker_agy.py::RunFlow::test_default_argv_prompt_out_record_and_ledger` |
| `test/run.sh`: agy no result pm line | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_no_result_event_exits_one_and_notes_pm` |
| `test/run.sh`: agy cap kill keeps killed status | `agentkit/tests/test_worker_base.py::ExitCodes::test_124_gets_killed_marker_not_failed` |
| `test/run.sh`: agy denied exits blocked | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_blocked_pm_line_notification_denied_exit_and_preset_rules and agentkit/tests/test_worker_agy.py::AutoResume::test_under_two_minutes_and_repeat_stops` |
| `test/run.sh`: agy preset rules and preamble | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_blocked_pm_line_notification_denied_exit_and_preset_rules and agentkit/tests/test_worker_agy.py::RunFlow::test_addendum_preset_pnpm_and_unsafe_allow` |
| `test/run.sh`: agy preamble forbids git -C | `agentkit/tests/test_worker_agy.py::RunFlow::test_addendum_preset_pnpm_and_unsafe_allow` |
| `test/run.sh`: agy adds brief verify rule | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_brief_rule_present_only_with_brief` |
| `test/run.sh`: agy no brief no verify rule | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_brief_rule_present_only_with_brief` |
| `test/run.sh`: agy denied resume reports command | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_resume_reports_previous_verdict_and_clean_ignores_it` |
| `test/run.sh`: agy clean resume ignores earlier denial | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_resume_reports_previous_verdict_and_clean_ignores_it` |
| `test/run.sh`: agy auto-resume continues after denial | `agentkit/tests/test_worker_agy.py::AutoResume::test_blocked_once_then_success` |
| `test/run.sh`: agy resume prompt says action | `agentkit/tests/test_worker_agy.py::AutoResume::test_blocked_once_then_success` |
| `test/run.sh`: agy auto-resume refused resume keeps verdict | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_auto_resume_prompt_timeout_and_refused_resume` |
| `test/run.sh`: agy auto-resume names done-state denial | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_done_state_denial_names_command` |
| `test/run.sh`: agy non-command denial ignores earlier command | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_unknown_and_non_command_denials` |
| `test/run.sh`: agy read_file denial names path | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_read_file_denial_names_path` |
| `test/run.sh`: agy unanswered ask status | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_question_lifecycle_parses` |
| `test/run.sh`: agy resume last names unanswered ask | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_resume_reports_previous_verdict_and_clean_ignores_it` |
| `test/run.sh`: agy ask with command denial no resume | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_question_lifecycle_parses` |
| `test/run.sh`: agy denied path survives empty step | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_question_lifecycle_parses` |
| `test/run.sh`: agy ask for other ID ignored | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_question_lifecycle_parses` |
| `test/run.sh`: agy ask answered not flagged | `agentkit/tests/supervisor/test_agy_migrated.py::ParseFlows::test_question_lifecycle_parses` |
| `test/run.sh`: agy auto-resume stops on repeat denial | `agentkit/tests/test_worker_agy.py::AutoResume::test_under_two_minutes_and_repeat_stops` |
| `test/run.sh`: agy auto-resume caps at limit | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_auto_resume_caps_off_and_no_conversation` |
| `test/run.sh`: agy auto-resume off | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_auto_resume_caps_off_and_no_conversation` |
| `test/run.sh`: agy auto-resume needs conversation | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_auto_resume_caps_off_and_no_conversation` |
| `test/run.sh`: agy auto-resume time budget | `agentkit/tests/test_worker_agy.py::AutoResume::test_under_two_minutes_and_repeat_stops and agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_auto_resume_prompt_timeout_and_refused_resume` |
| `test/run.sh`: agy auto-resume rejects bad value | `agentkit/tests/test_worker_agy.py::Parse::test_validation_messages` |
| `test/run.sh`: agy config allow rules | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_config_allow_rules_and_unsafe_rejected` |
| `test/run.sh`: agy config allow rejects unsafe | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_config_allow_rules_and_unsafe_rejected` |
| `test/run.sh`: agy launcher passes headless flags | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_headless_flags_prompt_argument_and_ssh_unset` |
| `test/run.sh`: agy launcher unsets SSH vars | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_headless_flags_prompt_argument_and_ssh_unset` |
| `test/run.sh`: agy launcher passes allow rules | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_headless_flags_prompt_argument_and_ssh_unset` |
| `test/run.sh`: agy launcher resume last | `agentkit/tests/test_worker_agy.py::RunFlow::test_resume_carries_fields_and_edit_only` |
| `test/run.sh`: agy resume ignores registry from other repo | `agentkit/tests/test_worker_agy.py::RunFlow::test_resume_claude_flag_and_other_repo` |
| `test/run.sh`: agy launcher resume bad id | `agentkit/tests/test_worker_agy.py::Parse::test_validation_messages` |
| `test/run.sh`: agy launcher writes out and usage | `agentkit/tests/test_worker_agy.py::RunFlow::test_default_argv_prompt_out_record_and_ledger` |
| `test/run.sh`: agy launcher prompt stays one argument | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_headless_flags_prompt_argument_and_ssh_unset` |
| `test/run.sh`: agy launcher no result event fails | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_no_result_event_exits_one_and_notes_pm` |
| `test/run.sh`: agy allow-claude ok runs agy | `agentkit/tests/test_worker_agy.py::RunFlow::test_resume_claude_flag_and_other_repo` |
| `test/run.sh`: agy allow-claude low weekly blocks | `agentkit/tests/test_worker_agy.py::RunFlow::test_claude_gate_and_model_check` |
| `test/run.sh`: agy allow-claude low five-hour blocks | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_claude_pool_five_hour_missing_and_failure` |
| `test/run.sh`: agy allow-claude missing row blocks | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_claude_pool_five_hour_missing_and_failure` |
| `test/run.sh`: agy allow-claude usage failure blocks | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_claude_pool_five_hour_missing_and_failure` |
| `test/run.sh`: agy allow-claude min-quota override | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_claude_min_quota_override_and_gemini_skips_quota` |
| `test/run.sh`: agy allow-claude gemini skips quota | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_claude_min_quota_override_and_gemini_skips_quota` |
| `test/run.sh`: agy installed denied | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_blocked_pm_line_notification_denied_exit_and_preset_rules and agentkit/tests/test_release_install.py::InstallTests::test_install_builds_release_switches_current_and_refreshes_compat` |
| `test/run.sh`: agy installed blocked pm line | `agentkit/tests/supervisor/test_agy_migrated.py::Flows::test_blocked_pm_line_notification_denied_exit_and_preset_rules` |
| `test/run.sh`: agy launcher installed copy | `agentkit/tests/test_release_install.py::InstallTests::test_install_builds_release_switches_current_and_refreshes_compat and agentkit/tests/test_worker_agy.py::RunFlow::test_default_argv_prompt_out_record_and_ledger` |
