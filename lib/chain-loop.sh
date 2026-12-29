# agent-chain module: fork/join and fix-round loop, check, final rebase and finish. Sourced by bin/agent-chain; defines chain_flow_loop() only, sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
# Refresh TESTER_ADDED from the snapshots taken around the tester run.
refresh_tester_added() {
    local -a ws_flag=()
    [[ ${MULTI:-False} == True ]] && ws_flag=(--workspace)
    local round
    round=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tester-edits "$PRIVATE/tester-before.json" "$PRIVATE/before.json" "${ws_flag[@]+"${ws_flag[@]}"}" 2>/dev/null) || round=
    # Keep paths from earlier test rounds: a later run that adds nothing must not erase them.
    [[ -z $round ]] || TESTER_ADDED="${TESTER_ADDED:+$TESTER_ADDED, }$round"
}
chain_flow_loop() {
    collect_test_result() {
        if [[ -f $PRIVATE/test.result ]]; then
            TEST_VERDICT=$(sed -n '1p' "$PRIVATE/test.result")
            TEST_CMD=$(sed -n '2p' "$PRIVATE/test.result")
            TEST_ERR=$(sed -n '3p' "$PRIVATE/test.result")
        else
            TEST_VERDICT=none
        fi
        tree "$PRIVATE/before.json" || { STATE='NEEDS-PM: cannot read tree'; finish; }
    }
# Fork/join and fix-round loop: (test || review) -> join -> [fix -> verify -> ...] -> check
if [[ $NO_REVIEW == 1 ]]; then
    p_stage test skipped --edge no-review
    p_stage review skipped --edge no-review
    if [[ $QUALITY_ENABLED == 1 ]]; then
        p_stage quality skipped --edge no-review
        QUALITY_VERDICT=skipped
        QUALITY_SKIP_EDGE=no-review
    fi
    p_stage join skipped --edge no-review
    TEST_VERDICT=skipped
    VERDICT=none
elif [[ $PLAN_RUN_TEST == 0 && $PLAN_RUN_REVIEW == 0 && $QUALITY_MODE == off ]]; then
    p_stage test skipped --edge "$PLAN_TEST_SKIP_EDGE"
    p_stage review skipped --edge "$PLAN_REVIEW_SKIP_EDGE"
    p_stage join skipped --edge not-in-stages
    TEST_VERDICT=skipped
    VERDICT=none
else
    while true; do
        SHOULD_TEST=$PLAN_RUN_TEST

        if [[ $RUN_FORK_STAGE == 1 ]]; then
            RUN_TEST=0
            RUN_REVIEW=$PLAN_RUN_REVIEW
            TEST_ERR=
            if [[ $SKIP_REVIEW_RERUN == 1 ]]; then
                RUN_REVIEW=0
                SKIP_REVIEW_RERUN=0
                if [[ $PLAN_RUN_REVIEW == 1 ]]; then
                    VERDICT=none
                    [[ -f $OUT ]] && VERDICT=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" verdict PASS,FIX "$OUT")
                    VERDICT=${VERDICT:-none}; timing_add review --zero --note reused
                else
                    VERDICT=skipped
                fi
            elif [[ $RUN_REVIEW == 0 ]]; then
                VERDICT=skipped
                p_stage review skipped --edge "$PLAN_REVIEW_SKIP_EDGE"
            fi
            if [[ $SHOULD_TEST == 1 ]]; then
                if [[ $FORCE_RETEST == 1 || -z $LAST_TEST_PASS_TREE || $LAST_TEST_PASS_TREE != "$CURRENT_TREE_HASH" ]]; then
                    RUN_TEST=1
                else
                    TEST_VERDICT=PASS; timing_add test --zero --note reused
                fi
            else
                TEST_VERDICT=skipped
                p_stage test skipped --edge "$PLAN_TEST_SKIP_EDGE"
            fi
            FORCE_RETEST=0
            if [[ $RUN_TEST == 1 && $SMOKE_DONE == 0 ]]; then
                SMOKE_DONE=1
                SMOKE_BASE=$(resolve_base_branch)
                SMOKE_OUT=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tester-smoke "$BRIEF" "$WORKTREE" "$SMOKE_BASE" "$ROOT" "$PRIVATE/repos.json" 2>&1); SMOKE_RC=$?
                if [[ $SMOKE_RC -ne 0 ]]; then
                    TEST_HELD_HARNESS=1
                    TEST_HARNESS_REASON=$SMOKE_OUT
                    [[ $TEST_HARNESS_REASON == harness:* ]] || TEST_HARNESS_REASON="harness: $TEST_HARNESS_REASON"
                    p_stage test held --started now --ended now --edge harness --question "$TEST_HARNESS_REASON" --tree "${CURRENT_TREE_HASH:-__NULL__}"
                    printf 'Tester smoke fault: %s\n' "$TEST_HARNESS_REASON" >> "$LOG"
                    TEST_VERDICT=held
                    RUN_TEST=0
                fi
            fi
            cp "$PRIVATE/verified.json" "$PRIVATE/before.json" || { STATE='NEEDS-PM: cannot read tree'; finish; }; cp "$PRIVATE/before.json" "$PRIVATE/tester-before.json" 2>/dev/null || true

            if [[ $RUN_TEST == 1 && $RUN_REVIEW == 1 ]]; then
                rm -f "$PRIVATE/test.result" "$PRIVATE/test.log"
                # The tester may write tests: finish it first, re-baseline the tree guard, then review the result.
                run_tester "$PRIVATE/test.result" || true
                if [[ -f $PRIVATE/test.log ]]; then cat "$PRIVATE/test.log" >> "$LOG"; fi
                collect_test_result; refresh_tester_added
                run_review || true
            elif [[ $RUN_REVIEW == 1 ]]; then
                run_review || true
            elif [[ $RUN_TEST == 1 ]]; then
                rm -f "$PRIVATE/test.result" "$PRIVATE/test.log"
                run_tester "$PRIVATE/test.result"
                if [[ -f $PRIVATE/test.log ]]; then cat "$PRIVATE/test.log" >> "$LOG"; fi
                collect_test_result; refresh_tester_added
            fi
            if [[ $TEST_VERDICT == PASS ]]; then
                LAST_TEST_PASS_TREE=$CURRENT_TREE_HASH
                record_stage_tree test "$PRIVATE/verified.json" >/dev/null || true
            fi
            if [[ $VERDICT == PASS ]]; then
                record_stage_tree review "$PRIVATE/verified.json" >/dev/null || true
            fi
            QUALITY_VERDICT=skipped
            QUALITY_ERROR=
            QUALITY_SKIP_EDGE=
            QUALITY_DIFF=
            : > "$QUALITY_BLOCK_FILE"
            : > "$QUALITY_FINDINGS"
            if [[ $QUALITY_MODE != off ]]; then quality_base_note "$(resolve_base_branch)"
                QUALITY_DIFF=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" diff-lines "$ROOT" "$WORKTREE" "$(resolve_base_branch)" 2>"$PRIVATE/diff-lines.err") || {
                    QUALITY_DIFF=
                    cat "$PRIVATE/diff-lines.err" >> "$LOG"
                    QUALITY_ERROR="NEEDS-PM: cannot measure quality diff: $(head -1 "$PRIVATE/diff-lines.err" | cut -c1-200)"
                    p_stage quality fail --ended now --edge quality-error
                }
                if [[ -z $QUALITY_ERROR ]]; then
                    if [[ $QUALITY_MODE == threshold && $QUALITY_DIFF -le $QUALITY_DIFF_LIMIT ]]; then
                        p_stage quality skipped --started now --ended now --inc-attempt --edge diff-below-threshold --diff-lines "$QUALITY_DIFF"
                        QUALITY_VERDICT=skipped
                        QUALITY_SKIP_EDGE=diff-below-threshold
                    else
                        run_quality "$QUALITY_DIFF" || true
                    fi
                fi
            fi
            if [[ $QUALITY_ENABLED == 1 && $QUALITY_MODE != off && -z $QUALITY_ERROR ]]; then
                if run_tier1; then
                    TIER1_DONE=1
                    if [[ -s $PRIVATE/tier1.block ]]; then cat "$PRIVATE/tier1.block" >> "$QUALITY_BLOCK_FILE"; QUALITY_VERDICT=FIX; fi
                else
                    QUALITY_ERROR="NEEDS-PM: quality tier 1 failed: ${QUALITY_T1_CAUSE:-}"
                fi
            fi
        else
            # Rerun from join/check: restore verdicts from pipeline/out files if needed.
            if [[ $RUN_JOIN_STAGE == 1 ]]; then
                if [[ $PLAN_RUN_REVIEW == 1 ]]; then
                    VERDICT=none
                    [[ -f $OUT ]] && VERDICT=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" verdict PASS,FIX "$OUT")
                    VERDICT=${VERDICT:-none}
                else
                    VERDICT=skipped
                fi
                if [[ $SHOULD_TEST == 1 ]]; then
                    TEST_VERDICT=none
                    [[ -f $TEST_OUT ]] && TEST_VERDICT=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" verdict PASS,FAIL "$TEST_OUT")
                    TEST_VERDICT=${TEST_VERDICT:-none}
                else
                    TEST_VERDICT=skipped
                fi
                REVIEW_ERROR=
                REVIEW_TREE_ERR=
                QUALITY_ERROR=
                QUALITY_VERDICT=skipped
                if [[ $QUALITY_MODE != off ]]; then
                    q_prior=$("$AGENT_KIT_PYTHON" -c 'import sys; sys.path.insert(0, sys.argv[1]); import pipeline; r = pipeline.read_pipeline(sys.argv[2]) or {}; print(next((s.get("status") or "" for s in r.get("stages", []) if isinstance(s, dict) and s.get("name") == "quality"), ""))' "$LIB" "$ID" 2>/dev/null) || q_prior=
                    if [[ $q_prior != skipped ]]; then
                        QUALITY_VERDICT=none
                        if [[ ( $q_prior == pass || $q_prior == fail ) && -f $ROOT/$QUALITY_OUT ]]; then
                            QUALITY_VERDICT=$("$AGENT_KIT_PYTHON" - "$LIB" "$ROOT/$QUALITY_OUT" <<'PYQRESTORE'
import sys
sys.path.insert(0, sys.argv[1])
import quality
with open(sys.argv[2], encoding='utf-8', errors='replace') as f:
    parsed = quality.parse_quality_output(f.read())
print(parsed['verdict'])
PYQRESTORE
) || QUALITY_VERDICT=MISSING
                            if [[ $q_prior == fail && $QUALITY_VERDICT == PASS ]]; then QUALITY_VERDICT=FIX; fi
                        fi
                        if [[ $QUALITY_VERDICT != PASS && $QUALITY_VERDICT != FIX ]]; then
                            QUALITY_ERROR='NEEDS-PM: no quality verdict (reviewer output, VERDICT line and Impact section required)'
                        fi
                    fi
                fi
            fi
        fi

        if [[ $RUN_JOIN_STAGE == 0 ]]; then
            break
        fi

        p_stage join running --started now --ended __NULL__ --inc-attempt --edge __NULL__ --tree "${CURRENT_TREE_HASH:-__NULL__}"
        if [[ -n ${REVIEW_TREE_ERR:-} ]]; then
            p_stage join fail --ended now --edge tree-changed
            STATE=$REVIEW_TREE_ERR; finish
        fi
        if [[ ${RUN_TEST:-0} == 1 ]]; then
            check_tree; join_ts=$?
            if [[ $join_ts -eq 2 ]]; then p_stage join fail --ended now --edge tree-error; STATE='NEEDS-PM: cannot read tree'; finish; fi
            if [[ $join_ts -ne 0 ]]; then p_stage join fail --ended now --edge tree-changed; STATE='NEEDS-PM: reviewer changed the tree'; finish; fi
        fi
        if [[ $TEST_VERDICT == template-error || $TEST_VERDICT == route-error || $TEST_VERDICT == declined ]]; then
            p_stage join fail --ended now --edge "$TEST_VERDICT"
            STATE="NEEDS-PM: ${TEST_ERR:-tester stage failed}"; finish
        fi
        if [[ -n ${REVIEW_ERROR:-} ]]; then
            p_stage join fail --ended now --edge review-error
            STATE=$REVIEW_ERROR; finish
        fi
        if [[ -n ${QUALITY_ERROR:-} ]]; then
            p_stage join fail --ended now --edge quality-error
            STATE=$QUALITY_ERROR; finish
        fi
        if [[ $TEST_VERDICT == held ]]; then
            p_stage join held --ended now --edge harness --question "$TEST_HARNESS_REASON" --tree "${CURRENT_TREE_HASH:-__NULL__}"
            STATE="NEEDS-PM: $TEST_HARNESS_REASON"
            finish
        fi

        RL_BLOCKS=0
        if [[ $VERDICT == PASS || $VERDICT == FIX ]]; then
            # Severity decides: only BLOCK findings (and unlevelled lines, the safe default) make FIX.
            RL_OTHER=0 RL_UNLEV=0
            read -r RL_BLOCKS RL_OTHER RL_UNLEV < <("$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" read "$ID-review.out" | "$AGENT_KIT_PYTHON" "$LIB/review_levels.py" classify "$RLDIR" "$FIX_ROUNDS" "$ROOT" "$PRIVATE/repos.json" "$WORKTREE" "$(resolve_base_branch)")
            RL_BLOCKS=${RL_BLOCKS:-0} RL_OTHER=${RL_OTHER:-0}
            if (( RL_BLOCKS > 0 )); then VERDICT=FIX
            elif grep -qE '^([-*] )?DESIGN:|^MISSING:' "$OUT"; then VERDICT=FIX
            elif [[ $VERDICT == FIX ]] && (( RL_OTHER > 0 )); then VERDICT=PASS; fi
        fi
        CUR_FINDINGS_COUNT=0
        if [[ $VERDICT == FIX || ( $QUALITY_MODE != off && ${QUALITY_VERDICT:-} == FIX ) ]]; then
            : > "$FINDINGS"
            if [[ $VERDICT == FIX ]]; then
                cp "$RLDIR/rl.block" "$FINDINGS" 2>/dev/null || : > "$FINDINGS"
            fi
            if [[ $QUALITY_MODE != off && ${QUALITY_VERDICT:-} == FIX && -s $QUALITY_BLOCK_FILE ]]; then
                cat "$QUALITY_BLOCK_FILE" >> "$FINDINGS"
            fi
            if [[ -s $FINDINGS ]]; then VERDICT=FIX; fi
            safe_write "$ID.chain-findings.txt" < "$FINDINGS" || { p_stage join fail --ended now --edge route-error; STATE='NEEDS-PM: route failed'; finish; }
            if grep -q '^MISSING:' "$OUT" || "$AGENT_KIT_PYTHON" - "$FINDINGS" "$ID-review.diff" <<'PYMISSING'
import re, sys
for line in open(sys.argv[1], encoding='utf-8'):
    match = re.match(r'^(.*):[0-9]+ — ', line)
    if match:
        path = match.group(1)
        if re.search(r'(^|/)build/logs/', path) or path.rsplit('/', 1)[-1] == sys.argv[2]:
            sys.exit(0)
sys.exit(1)
PYMISSING
            then p_stage join fail --ended now --edge review-input-missing; STATE='NEEDS-PM: review input missing'; finish; fi
            if grep -qE '^([-*] )?DESIGN:' "$OUT"; then p_stage join fail --ended now --edge design-finding; STATE='NEEDS-PM: design finding'; finish; fi
            if [[ ! -s $FINDINGS ]]; then
                if [[ $FIX_ROUNDS -ge $MAX_FIX_ROUNDS && $REPLACE == 1 ]]; then
                    p_stage join fail --ended now --edge budget-exhausted
                    STATE='NEEDS-PM: FIX after one fix round'; finish
                fi
                p_stage join fail --ended now --edge imprecise-fix
                STATE='NEEDS-PM: FIX without precise findings'; finish
            fi
            CUR_FINDINGS_COUNT=$(wc -l < "$FINDINGS" | tr -d ' ')
        fi

        if [[ $TEST_VERDICT == none ]]; then
            p_stage join fail --ended now --edge no-tester-verdict
            STATE='NEEDS-PM: no tester verdict'; finish
        fi

        if [[ ( $VERDICT == PASS || $VERDICT == skipped ) && ( $TEST_VERDICT == PASS || $TEST_VERDICT == skipped ) && ( $QUALITY_MODE == off || ${QUALITY_VERDICT:-} == PASS || ${QUALITY_VERDICT:-} == skipped ) ]]; then
            record_stage_tree join "$PRIVATE/verified.json" >/dev/null || true
            p_stage join pass --ended now --edge pass --tree "${CURRENT_TREE_HASH:-__NULL__}"
            break
        fi

        JOIN_EDGE=review-fix
        if [[ $QUALITY_MODE != off && ${QUALITY_VERDICT:-} == FIX ]]; then JOIN_EDGE=quality-block; fi
        if [[ $TEST_VERDICT == FAIL && $VERDICT == FIX ]]; then JOIN_EDGE=both-fail
        elif [[ $TEST_VERDICT == FAIL ]]; then JOIN_EDGE=tester-fail; fi
        p_stage join fail --ended now --edge "$JOIN_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"

        # Fix budget enforcement
        if (( FIX_ROUNDS >= MAX_FIX_ROUNDS )); then
            if [[ $VERDICT == FIX && $RL_BLOCKS -gt 0 ]]; then
                STATE="NEEDS-PM: BLOCK after $MAX_FIX_ROUNDS fix rounds"
            elif [[ $MAX_FIX_ROUNDS == 1 ]]; then
                if [[ $TEST_VERDICT == FAIL && $VERDICT != FIX ]]; then
                    STATE='NEEDS-PM: tester FAIL after one fix round'
                else
                    STATE='NEEDS-PM: FIX after one fix round'
                fi
            else
                if [[ $TEST_VERDICT == FAIL && $VERDICT != FIX ]]; then
                    STATE="NEEDS-PM: tester FAIL after $MAX_FIX_ROUNDS fix rounds"
                else
                    STATE="NEEDS-PM: FIX after $MAX_FIX_ROUNDS fix rounds"
                fi
            fi
            finish
        fi

        if DIVERGE_WHY=$("$AGENT_KIT_PYTHON" "$LIB/review_levels.py" diverge "$RLDIR" "$DIVERGE_PCT"); then
            echo "Fix rounds diverging: $DIVERGE_WHY" >> "$LOG"
            STATE='NEEDS-PM: fix rounds diverging'; finish
        fi

        # Build and save fix prompt from template for every fix round
        FIX_BASE=$(resolve_base_branch)
        FIX_FINDINGS_FILE=none
        FIX_RESULT_FILE=none
        FIX_INSTRUCTIONS=""
        if [[ $TEST_VERDICT == FAIL && $VERDICT == FIX && -s $FINDINGS ]]; then
            FIX_FINDINGS_FILE="$ROOT/build/logs/$ID.chain-findings.txt"
            FIX_RESULT_FILE="$ROOT/build/logs/$ID-test.out"
            FIX_INSTRUCTIONS="Both tester and reviewer failed. Fix every failing acceptance item in $FIX_RESULT_FILE and every review finding in $FIX_FINDINGS_FILE: $(cat "$FINDINGS")"
        elif [[ $TEST_VERDICT == FAIL ]]; then
            FIX_RESULT_FILE="$ROOT/build/logs/$ID-test.out"
            FIX_INSTRUCTIONS="Tester failed for $ID. Read $FIX_RESULT_FILE and fix every failing acceptance item."
        else
            FIX_FINDINGS_FILE="$ROOT/build/logs/$ID.chain-findings.txt"
            FIX_INSTRUCTIONS="Review returned FIX for $ID. Fix every review finding listed in $FIX_FINDINGS_FILE: $(cat "$FINDINGS")"
        fi
        if [[ -s $PRIVATE/verify-fail.prev ]]; then
            FIX_INSTRUCTIONS="$FIX_INSTRUCTIONS Failing Verify tests (full output build/logs/$ID.verify.log): $(tr '\n' ';' < "$PRIVATE/verify-fail.prev")"
        fi
        FIX_VERIFY_LINES=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print("\n".join(l for l,_ in json.load(open(sys.argv[1])) if l.strip() and not l.lstrip().startswith("#")))' "$VERIFY_PAIRS" 2>/dev/null) || FIX_VERIFY_LINES=
        "$AGENT_KIT_PYTHON" - "$ID" "$BRIEF" "$FIX_BASE" "$WORKTREE" "$FIX_FINDINGS_FILE" "$FIX_RESULT_FILE" "$FIX_INSTRUCTIONS" "$PRIVATE/fix.ctx.json" "$FIX_VERIFY_LINES" <<'PYFIXCTX'
import json, sys
ctx = {
    'id': sys.argv[1], 'brief': sys.argv[2], 'base': sys.argv[3], 'worktree': sys.argv[4],
    'findings_file': sys.argv[5], 'result_file': sys.argv[6], 'fix_instructions': sys.argv[7],
    'verify_lines': sys.argv[9],
}
with open(sys.argv[8], 'w', encoding='utf-8') as f:
    json.dump(ctx, f)
PYFIXCTX
        if ! render_and_save_prompt fix "$PRIVATE/fix.prompt" "$PRIVATE/fix.ctx.json"; then
            p_stage code fail --ended now --edge template-error
            STATE="NEEDS-PM: $TPL_ERR"
            finish
        fi
        FIX_PROMPT=$(cat "$PRIVATE/fix.prompt")

        if (( FIX_ROUNDS == 0 )); then
            # Fix round 1
            if [[ $AUTO_CODER == 1 ]]; then
                FIX1_JSON=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" pick-route coding "$BRIEF_SIZE" "$BRIEF_RISK" "$ID" 2>>"$LOG") || FIX1_JSON=""
                if [[ -z $FIX1_JSON ]]; then
                    p_stage code fail --ended now --edge no-route
                    STATE='NEEDS-PM: no coding route available'
                    finish
                fi
                eval "$("$AGENT_KIT_PYTHON" - "$FIX1_JSON" "$PRIVATE/coder.base.json" <<'PYPICKFIX1'
import json, shlex, sys
pick = json.loads(sys.argv[1])
with open(sys.argv[2], 'w', encoding='utf-8') as f:
    json.dump(pick['argv'], f)
print('FIX1_TOOL=' + shlex.quote(pick['tool']))
print('FIX1_MODEL=' + shlex.quote(pick['id']))
print('FIX1_NAME=' + shlex.quote(pick['name']))
print('FIX1_FAMILY=' + shlex.quote(pick['family']))
print('FIX1_ACCOUNT=' + shlex.quote(pick['account']))
print('FIX1_PROVIDER=' + shlex.quote(pick['provider']))
print('FIX1_ASK=' + ('1' if pick.get('ask') else '0'))
print('FIX1_NOTE=' + shlex.quote(pick.get('note') or ''))
PYPICKFIX1
)"
                if [[ $FIX1_ASK == 1 ]]; then
                    if ! wait_for_ask_approval code "$FIX1_TOOL" "$FIX1_MODEL" "$FIX1_ACCOUNT" "$FIX1_NAME" "$FIX1_NOTE"; then
                        p_stage code fail --ended now --edge ask-declined
                        STATE='NEEDS-PM: route pick declined for code'
                        finish
                    fi
                fi
                FIX_ROUNDS=1
                PREV_FINDINGS_COUNT=$CUR_FINDINGS_COUNT
                CUR_CODER_TOOL=$FIX1_TOOL
                CUR_CODER_MODEL=$FIX1_MODEL
                CUR_CODER_NAME=$FIX1_NAME
                CUR_CODER_FAMILY=$FIX1_FAMILY
                ACCOUNT=$FIX1_ACCOUNT
                PROVIDER=$FIX1_PROVIDER
                prepare_fix_snapshot
                mark_entry_fix_started
                FIX1_EDGE=fix-round-1
                if [[ $TEST_VERDICT == FAIL ]]; then
                    FORCE_RETEST=1
                    FIX1_EDGE=tester-fail
                fi
                "$AGENT_KIT_PYTHON" - "$PRIVATE/coder.base.json" "$PRIVATE/fix.prompt" "$PRIVATE/fix1.cmd.json" <<'PYATFIX'
import json, sys
argv = json.load(open(sys.argv[1], encoding='utf-8')) + [open(sys.argv[2], encoding='utf-8').read()]
with open(sys.argv[3], 'w', encoding='utf-8') as f:
    json.dump(argv, f)
PYATFIX
                run_coder_with_held "$PRIVATE/fix1.cmd.json" fix "$FIX1_EDGE" 0
                if [[ $CODER_EXIT -ne 0 ]]; then
                    p_stage code fail --ended now --edge fix-failed
                    STATE='NEEDS-PM: fix failed'; finish
                fi
                run_acceptance_gate
                p_stage code pass --ended now --edge "$FIX1_EDGE"
            else
                FIX_ROUNDS=1
                PREV_FINDINGS_COUNT=$CUR_FINDINGS_COUNT
                prepare_fix_snapshot
                mark_entry_fix_started
                if [[ $TEST_VERDICT == FAIL ]]; then
                    FORCE_RETEST=1
                    "$AGENT_KIT_PYTHON" - "$LIB" "$ROOT" "$ID" "$FIX_PROMPT" "$PRIVATE/coder.cmd.json" "$PRIVATE/fix1.cmd.json" <<'PYTFIX'
import json, sys
sys.path.insert(0, sys.argv[1])
import pipeline
orig = json.load(open(sys.argv[5], encoding='utf-8'))
resumed = pipeline.build_resume_cmd(orig, sys.argv[2], sys.argv[3], sys.argv[4])
with open(sys.argv[6], 'w', encoding='utf-8') as f:
    json.dump(resumed, f)
PYTFIX
                    run_coder_with_held "$PRIVATE/fix1.cmd.json" fix tester-fail 0
                    if [[ $CODER_EXIT -ne 0 ]]; then
                        p_stage code fail --ended now --edge fix-failed
                        STATE='NEEDS-PM: fix failed'; finish
                    fi
                    run_acceptance_gate
                    p_stage code pass --ended now --edge tester-fail
                else
                    p_stage code running --agent "$CUR_CODER_TOOL" --model "${CUR_CODER_MODEL:-__NULL__}" --account "${ACCOUNT:-__NULL__}" --started now --ended __NULL__ --inc-attempt --edge fix-round-1 --question __NULL__ --state running --fix-rounds "$FIX_ROUNDS"
                    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" fix || true
                    FIX_FP=$(tree_fingerprint); CAP_CONTINUED=0
                    route_attempt "$PRIVATE/route.out"; ROUTE_STATUS=$?
                    if [[ $ROUTE_STATUS -eq 124 ]] && cap_continue "$FIX_FP"; then ROUTE_STATUS=0; fi
                    if [[ $ROUTE_STATUS -ne 0 ]]; then
                        ROUTE_REASON="$(route_reason)"
                        case $ROUTE_REASON in
                            'deepcode start failed'*|'deepcode resume failed'*)
                                printf 'Fix start failed; retrying route\n' >>"$LOG"
                                route_attempt "$PRIVATE/route.out"; ROUTE_STATUS=$?
                                if [[ $ROUTE_STATUS -eq 124 ]] && cap_continue "$FIX_FP"; then ROUTE_STATUS=0; fi
                                if [[ $ROUTE_STATUS -ne 0 ]]; then ROUTE_REASON="$(route_reason)"; fi
                                ;;
                        esac
                    fi
                    if [[ $ROUTE_STATUS -ne 0 ]]; then
                        p_stage code fail --ended now --edge route-failed
                        STATE="NEEDS-PM: route failed (exit $ROUTE_STATUS: $ROUTE_REASON)"; finish
                    fi
                    if [[ ${CAP_CONTINUED:-0} == 1 ]]; then FIX_ST=0; else
                        WAIT_OUT=$(agent-status "$ID" --wait 2>&1); FIX_ST=$?
                        printf '%s\n' "$WAIT_OUT" >>"$LOG"
                        if [[ $FIX_ST -eq 124 ]] || [[ $FIX_ST -eq 1 && $(printf '%s\n' "$WAIT_OUT" | head -n1) == "$ID exit 124"* ]]; then
                            cap_continue "$FIX_FP" && FIX_ST=0
                        fi
                    fi
                    if [[ $FIX_ST -ne 0 ]]; then
                        p_stage code fail --ended now --edge fix-failed
                        STATE='NEEDS-PM: fix failed'; finish
                    fi
                    run_acceptance_gate
                    p_stage code pass --ended now --edge fix-round-1
                fi
            fi
            finish_fix_snapshot
            VERIFY_EDGE=fix-round-1
            run_verify_stage verify-fix "$PRIVATE/postfix.json"
            cp "$PRIVATE/postfix.json" "$PRIVATE/verified.json" || { STATE='NEEDS-PM: cannot read tree'; finish; }
            RUN_FORK_STAGE=1
            RUN_JOIN_STAGE=1
            continue
        else
            # Fix round 2 (MAX_FIX_ROUNDS == 2, FIX_ROUNDS == 1)
            if [[ $TEST_VERDICT != FAIL ]]; then
                if (( PREV_FINDINGS_COUNT > 0 && CUR_FINDINGS_COUNT >= PREV_FINDINGS_COUNT )); then
                    STATE="NEEDS-PM: FIX findings did not decrease ($CUR_FINDINGS_COUNT vs $PREV_FINDINGS_COUNT)"
                    finish
                fi
            fi
            ESC_ERR="$PRIVATE/esc.err"
            ESC_ASK=0 ESC_NOTE="" ESC_ACCOUNT="" ESC_FAMILY=""
            if [[ $AUTO_CODER == 1 ]]; then
                ESC_JSON=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" pick-route coding "$BRIEF_SIZE" high "$ID" --escalate-tool "$CUR_CODER_TOOL" --escalate-model "$CUR_CODER_MODEL" --escalate-name "${CUR_CODER_NAME:-}" 2>"$ESC_ERR"); ESC_RC=$?
            else
                ESC_JSON=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" escalate "$CUR_CODER_TOOL" "$CUR_CODER_MODEL" "$PROVIDER" "$FIX_MIN" "$ID" 2>"$ESC_ERR"); ESC_RC=$?
            fi
            if [[ $ESC_RC -ne 0 || -z $ESC_JSON ]]; then
                STATE='NEEDS-PM: no higher coder available for round 2'
                finish
            fi
            eval "$("$AGENT_KIT_PYTHON" - "$ESC_JSON" <<'PYESCINFO'
import json, shlex, sys
d = json.loads(sys.argv[1])
print('ESC_TOOL=' + shlex.quote(d.get('tool') or ''))
print('ESC_MODEL=' + shlex.quote(d.get('id') or ''))
print('ESC_NAME=' + shlex.quote(d.get('name') or ''))
print('ESC_ACCOUNT=' + shlex.quote(d.get('account') or ''))
print('ESC_FAMILY=' + shlex.quote(d.get('family') or ''))
print('ESC_ASK=' + ('1' if d.get('ask') else '0'))
print('ESC_NOTE=' + shlex.quote(d.get('note') or ''))
PYESCINFO
)"
            if [[ $ESC_ASK == 1 ]]; then
                if ! wait_for_ask_approval code "$ESC_TOOL" "$ESC_MODEL" "$ESC_ACCOUNT" "$ESC_NAME" "$ESC_NOTE"; then
                    p_stage code fail --ended now --edge ask-declined
                    STATE='NEEDS-PM: route pick declined for code'
                    finish
                fi
            fi
            FIX_ROUNDS=2
            PREV_FINDINGS_COUNT=$CUR_FINDINGS_COUNT
            CUR_CODER_TOOL=$ESC_TOOL
            CUR_CODER_MODEL=$ESC_MODEL
            CUR_CODER_NAME=$ESC_NAME
            [[ -z $ESC_ACCOUNT ]] || ACCOUNT=$ESC_ACCOUNT
            [[ -z $ESC_FAMILY ]] || CUR_CODER_FAMILY=$ESC_FAMILY
            echo "Escalating round 2 coder to $ESC_NAME ($ESC_TOOL/$ESC_MODEL)" >> "$LOG"
            prepare_fix_snapshot
            mark_entry_fix_started
            if [[ $TEST_VERDICT == FAIL ]]; then FORCE_RETEST=1; fi
            "$AGENT_KIT_PYTHON" - "$ESC_JSON" "$PRIVATE/fix.prompt" "$PRIVATE/fix2.cmd.json" <<'PYESCCMD'
import json, sys
data = json.loads(sys.argv[1])
prompt = open(sys.argv[2], encoding='utf-8').read()
argv = list(data["argv"]) + [prompt]
with open(sys.argv[3], "w", encoding="utf-8") as f:
    json.dump(argv, f)
PYESCCMD
            run_coder_with_held "$PRIVATE/fix2.cmd.json" fix fix-round-2-escalated 0
            if [[ $CODER_EXIT -ne 0 ]]; then
                p_stage code fail --ended now --edge fix-round-2-failed
                STATE="NEEDS-PM: escalated coder exit $CODER_EXIT"; finish
            fi
            run_acceptance_gate
            p_stage code pass --ended now --edge fix-round-2-escalated
            finish_fix_snapshot
            VERIFY_EDGE=fix-round-2
            run_verify_stage verify-fix "$PRIVATE/postfix.json"
            cp "$PRIVATE/postfix.json" "$PRIVATE/verified.json" || { STATE='NEEDS-PM: cannot read tree'; finish; }
            RUN_FORK_STAGE=1
            RUN_JOIN_STAGE=1
            continue
        fi
    done
fi

# Check stage: the full check runs once per tree; a recorded pass (same HEAD + tree) is reused.
if [[ $PLAN_RUN_CHECK == 0 ]]; then
    p_stage check skipped --edge "$PLAN_CHECK_SKIP_EDGE"
else
    tree "$PRIVATE/check-tree.json" || { p_stage check fail --started now --ended now --edge tree-error; STATE='NEEDS-PM: cannot read tree'; finish; }
    CURRENT_TREE_HASH=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tree-hash "$PRIVATE/check-tree.json") || CURRENT_TREE_HASH=
    if [[ $QUALITY_ENABLED == 1 ]]; then
        # Normally tier 1 already ran before join (BLOCK takes the fix round); a rerun from check runs it here.
        if [[ ${TIER1_DONE:-0} != 1 ]]; then
            run_tier1 || {
                p_stage check fail --started now --ended now --inc-attempt --edge quality-error --tree "$CURRENT_TREE_HASH"
                STATE="NEEDS-PM: quality tier 1 failed: ${QUALITY_T1_CAUSE:-}"; finish
            }
            QUALITY_DIFF=$QUALITY_DIFF_T1
        else
            : > "$PRIVATE/tier1.block"
        fi
        if [[ -s $PRIVATE/tier1.block ]]; then
            p_stage check fail --started now --ended now --inc-attempt --edge quality-block --tree "$CURRENT_TREE_HASH" --diff-lines "$QUALITY_DIFF"
            STATE='NEEDS-PM: quality BLOCK in check'; finish
        fi
    fi
    # The chain cache only covers a rerun on the same uncommitted tree and HEAD; any other case asks
    # `agent-task check`, which reuses the repo record for a clean HEAD and records its own pass.
    CHECK_HEADS= CHECK_SHORT=
    read -r CHECK_HEADS CHECK_SHORT < <("$AGENT_KIT_PYTHON" -c 'import json,subprocess,sys
r=json.load(open(sys.argv[1])) or [{"worktree":sys.argv[2]}]
h=lambda e,*a: subprocess.check_output(["git","-C",e["worktree"],"rev-parse",*a,"HEAD"],text=True).strip()
print(",".join(h(e) for e in r), ",".join(h(e,"--short") for e in r))' "$PRIVATE/repos.json" "$WORKTREE" 2>/dev/null) || true
    CACHE_DAY=
    [[ -z $CHECK_HEADS ]] || CACHE_DAY=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" check-cache-get "$ID" "$REPO" "$CURRENT_TREE_HASH" "$CHECK_HEADS" 2>/dev/null) || CACHE_DAY=
    if [[ -n $CACHE_DAY ]]; then
        p_stage check pass --started now --ended now --inc-attempt --edge check-reuse --tree "$CURRENT_TREE_HASH"
        echo "check reused ($CHECK_SHORT, $CACHE_DAY)" >> "$LOG"
    else
        p_stage check running --started now --ended __NULL__ --inc-attempt --edge __NULL__ --tree "$CURRENT_TREE_HASH"
        "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" check || true
        agent-task check "$ID" >"$PRIVATE/check.out" 2>&1; CHECK_RC=$?
        cat "$PRIVATE/check.out" >> "$LOG"
        [[ $CHECK_RC -ne 0 || -z $CHECK_HEADS ]] || "$AGENT_KIT_PYTHON" "$LIB/pipeline.py" check-cache-set "$ID" "$REPO" "$CURRENT_TREE_HASH" 0 "$CHECK_HEADS" || true
        if [[ $CHECK_RC -ne 0 ]]; then
            p_stage check fail --ended now --edge check-fail --tree "$CURRENT_TREE_HASH"
            STATE="NEEDS-PM: check failed (exit $CHECK_RC)"
            finish
        fi
        CHECK_EDGE=pass
        if grep -q '^check reused (' "$PRIVATE/check.out"; then CHECK_EDGE=check-reuse; fi
        record_stage_tree check "$PRIVATE/check-tree.json" >/dev/null || true
        p_stage check pass --ended now --edge "$CHECK_EDGE" --tree "$CURRENT_TREE_HASH"
    fi
fi

# The base may have moved while the chain ran (or a rerun from a later stage skipped the rebase): catch up, then Verify and review rerun.
rc=2; [[ $CATCH_UP == off ]] || { rebase_probe; rc=$?; }
if [[ $rc -eq 1 ]]; then rebase_block "$REBASE_ERR"; fi
if [[ $rc -eq 0 && $REBASE_BEHIND -gt 0 ]]; then
    if chain_py rebase moved-block "$REBASE_BEHIND" "${AGENT_CHAIN_REBASE_RETRY:-0}"; then rebase_block "base moved again after ${AGENT_CHAIN_REBASE_RETRY} retries; still behind $REBASE_REF"; fi
    echo "Rebase: base moved during the chain; rerunning from rebase" >> "$LOG"
    safe_write "$ID.chain.log" < "$LOG" || true
    AGENT_CHAIN_REBASE_RETRY=$(( ${AGENT_CHAIN_REBASE_RETRY:-0} + 1 )) AGENT_CHAIN_DETACHED=1 exec "$0" --rerun "$ID" --from rebase
fi
if [[ $NO_REVIEW == 1 ]]; then
    STATE='READY (no review)'
elif (( FIX_ROUNDS == 1 )); then
    STATE='READY (1 fix round)'
elif (( FIX_ROUNDS >= 2 )); then
    STATE="READY ($FIX_ROUNDS fix rounds)"
else
    STATE=READY
fi
finish
}
