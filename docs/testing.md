# Testing: e2e pruning and timings

Scope: `run`, `chain-flow`, `chain-rebase` and `agentkit/tests/` unit coverage (PM decision 2026-12-29).

Table: suite, cases before, cases after, seconds before, seconds after. Before seconds are the Input numbers from `docs/tasks/AK-test-prune.md`; after seconds are single-suite runs in the worker environment (each suite passing alone). The `run` suite was not edited, so its after-seconds is this passing run. `chain-flow` and `chain-rebase` share the parallel child runner in `test/chain-lib.sh` (`run_cases_parallel`) with a fresh repo per child; `chain-rebase` merges related scenarios into the same chain run while all 34 original named checks stay except `catch-up off`, which is covered by `chain-cli`; `chain-flow` keeps e2e smoke cases for precise and bulleted backticked findings (including the deepseek coder fix-round `--minutes 60` assertion), both `DESIGN:` forms, and the chain timings table assertion for every stage row and total wall time.

| Suite | Cases before | Cases after | Seconds before | Seconds after |
| --- | ---: | ---: | ---: | ---: |
| `run` | 380 | 380 | 264 | 273.5 |
| `chain-flow` | 25 | 8 | 139 | 24.7 |
| `chain-rebase` | 34 | 33 | 168 | 34.3 |
| Sum | 439 | 421 | 571 | 332.5 |
| `chain-replace-verify-2` | 25 | 14 | 214 | 36 |
| `check-reuse` | 30 | 23 | 163 | 38 |
| `chain-reviewers` | 22 | 9 | 142 | 13 |
| `chain-cli` | 38 | 33 | 123 | 37 |
| `chain-admission-2` | 81 | 36 | 113 | 24 |
| `forge` | 81 | 75 | 126 | 39 |
| Sum (prune-b) | 277 | 190 | 881 | 187 |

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
