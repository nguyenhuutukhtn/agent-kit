# agent-chain module: fork/join and fix-round loop, check, final rebase and finish. Sourced by bin/agent-chain; defines loop helpers and chain_flow_loop(), sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"

# Refresh TESTER_ADDED from the snapshots taken around the tester run.
# Globals: PRIVATE, LIB, MULTI, TESTER_ADDED, AGENT_KIT_PYTHON (read/write)
# Arguments: None
refresh_tester_added() {
    local -a ws_flag=()
    [[ ${MULTI:-False} == True ]] && ws_flag=(--workspace)
    local round
    round=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tester-edits "$PRIVATE/tester-before.json" "$PRIVATE/before.json" "${ws_flag[@]+"${ws_flag[@]}"}" 2>/dev/null) || round=
    # Keep paths from earlier test rounds: a later run that adds nothing must not erase them.
    [[ -z $round ]] || TESTER_ADDED="${TESTER_ADDED:+$TESTER_ADDED, }$round"
}

# Read the tester verdict file and snapshot the pre-review worktree state.
# Globals: PRIVATE, TEST_VERDICT, TEST_CMD, TEST_ERROR, STATE (read/write)
# Arguments: None
collect_test_result() {
    if [[ -f $PRIVATE/test.result ]]; then
        TEST_VERDICT=$(sed -n '1p' "$PRIVATE/test.result")
        TEST_CMD=$(sed -n '2p' "$PRIVATE/test.result")
        TEST_ERROR=$(sed -n '3p' "$PRIVATE/test.result")
    else
        TEST_VERDICT=none
    fi
    if ! tree "$PRIVATE/before.json"; then
        chain_transition '{"stage":"join","event":"evaluate","join_tree_status":2}'
        STATE=$TR_STATE
        finish
    fi
}

# Run the tester smoke pre-step once before the first test run.
# Globals: BRIEF, WORKTREE, PRIVATE, LIB, LOG, CURRENT_TREE_HASH, SMOKE_DONE, TEST_HELD_HARNESS, TEST_HARNESS_REASON, TEST_VERDICT, RUN_TEST, AGENT_KIT_PYTHON (read/write)
# Arguments: None
run_tester_smoke_once() {
    [[ $RUN_TEST == 1 && $SMOKE_DONE == 0 ]] || return 0
    SMOKE_DONE=1
    local smoke_base smoke_output smoke_status
    smoke_base=$(resolve_base_branch)
    smoke_output=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tester-smoke "$BRIEF" "$WORKTREE" "$smoke_base" "$ROOT" "$PRIVATE/repos.json" 2>&1)
    smoke_status=$?
    if [[ $smoke_status -ne 0 ]]; then
        TEST_HELD_HARNESS=1
        TEST_HARNESS_REASON=$smoke_output
        [[ $TEST_HARNESS_REASON == harness:* ]] || TEST_HARNESS_REASON="harness: $TEST_HARNESS_REASON"
        chain_transition '{"stage":"test","event":"smoke-fail"}'
        p_stage test held --started now --ended now --edge "$TR_EDGE" --question "$TEST_HARNESS_REASON" --tree "${CURRENT_TREE_HASH:-__NULL__}"
        printf 'Tester smoke fault: %s\n' "$TEST_HARNESS_REASON" >>"$LOG"
        TEST_VERDICT=held
        RUN_TEST=0
    fi
}

# Run quality diff measurement, optional quality review stage, and tier 1 checks.
# Globals: ROOT, WORKTREE, PRIVATE, LIB, LOG, QUALITY_MODE, QUALITY_ENABLED, QUALITY_DIFF_LIMIT, QUALITY_FINDINGS, QUALITY_BLOCK_FILE, QUALITY_VERDICT, QUALITY_ERROR, QUALITY_SKIP_EDGE, QUALITY_DIFF, TIER1_DONE, QUALITY_T1_CAUSE, AGENT_KIT_PYTHON (read/write)
# Arguments: None
run_fork_quality() {
    QUALITY_VERDICT=skipped
    QUALITY_ERROR=
    QUALITY_SKIP_EDGE=
    QUALITY_DIFF=
    : >"$QUALITY_BLOCK_FILE"
    : >"$QUALITY_FINDINGS"
    if [[ $QUALITY_MODE != off ]]; then
        quality_base_note "$(resolve_base_branch)"
        local diff_detail
        QUALITY_DIFF=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" diff-lines "$ROOT" "$WORKTREE" "$(resolve_base_branch)" 2>"$PRIVATE/diff-lines.err") || {
            QUALITY_DIFF=
            cat "$PRIVATE/diff-lines.err" >>"$LOG"
            diff_detail=$(head -1 "$PRIVATE/diff-lines.err" | cut -c1-200)
            chain_transition "$(printf '{"stage":"quality","event":"error","cause":"diff-error","detail":%s}' "$(json_string "$diff_detail")")"
            QUALITY_ERROR=$TR_STATE
            p_stage quality fail --ended now --edge "$TR_EDGE"
        }
        if [[ -z $QUALITY_ERROR ]]; then
            if [[ $QUALITY_MODE == threshold && $QUALITY_DIFF -le $QUALITY_DIFF_LIMIT ]]; then
                chain_transition '{"stage":"quality","event":"skip","reason":"diff-below-threshold"}'
                p_stage quality skipped --started now --ended now --inc-attempt --edge "$TR_EDGE" --diff-lines "$QUALITY_DIFF"
                QUALITY_VERDICT=skipped
                QUALITY_SKIP_EDGE=$TR_EDGE
            else
                run_quality "$QUALITY_DIFF" || true
            fi
        fi
    fi
    if [[ $QUALITY_ENABLED == 1 && $QUALITY_MODE != off && -z $QUALITY_ERROR ]]; then
        if run_tier1; then
            TIER1_DONE=1
            if [[ -s $PRIVATE/tier1.block ]]; then
                cat "$PRIVATE/tier1.block" >>"$QUALITY_BLOCK_FILE"
                QUALITY_VERDICT=FIX
            fi
        else
            chain_transition "$(printf '{"stage":"quality","event":"error","cause":"tier1-error","detail":%s}' "$(json_string "${QUALITY_T1_CAUSE:-}")")"
            QUALITY_ERROR=$TR_STATE
        fi
    fi
}

# Restore saved verdicts when rerunning from join or check.
# Globals: PLAN_RUN_REVIEW, PLAN_RUN_TEST, OUT, TEST_OUT, ROOT, QUALITY_OUT, QUALITY_MODE, ID, LIB, AGENT_KIT_PYTHON, VERDICT, TEST_VERDICT, REVIEW_ERROR, REVIEW_TREE_ERROR, QUALITY_ERROR, QUALITY_VERDICT, TR_STATE (read/write)
# Arguments: $1 should_test flag (0 or 1)
restore_fork_verdicts() {
    local should_test=$1
    if [[ $PLAN_RUN_REVIEW == 1 ]]; then
        VERDICT=none
        [[ -f $OUT ]] && VERDICT=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" verdict PASS,FIX "$OUT")
        VERDICT=${VERDICT:-none}
    else
        VERDICT=skipped
    fi
    if [[ $should_test == 1 ]]; then
        TEST_VERDICT=none
        [[ -f $TEST_OUT ]] && TEST_VERDICT=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" verdict PASS,FAIL "$TEST_OUT")
        TEST_VERDICT=${TEST_VERDICT:-none}
    else
        TEST_VERDICT=skipped
    fi
    REVIEW_ERROR=
    REVIEW_TREE_ERROR=
    QUALITY_ERROR=
    QUALITY_VERDICT=skipped
    if [[ $QUALITY_MODE != off ]]; then
        local prior_status
        prior_status=$("$AGENT_KIT_PYTHON" -c 'import sys; sys.path.insert(0, sys.argv[1]); import pipeline; r = pipeline.read_pipeline(sys.argv[2]) or {}; print(next((s.get("status") or "" for s in r.get("stages", []) if isinstance(s, dict) and s.get("name") == "quality"), ""))' "$LIB" "$ID" 2>/dev/null) || prior_status=
        if [[ $prior_status != skipped ]]; then
            QUALITY_VERDICT=none
            if [[ ( $prior_status == pass || $prior_status == fail ) && -f $ROOT/$QUALITY_OUT ]]; then
                QUALITY_VERDICT=$("$AGENT_KIT_PYTHON" - "$LIB" "$ROOT/$QUALITY_OUT" <<'PYQRESTORE'
import sys
sys.path.insert(0, sys.argv[1])
import quality
with open(sys.argv[2], encoding='utf-8', errors='replace') as f:
    parsed = quality.parse_quality_output(f.read())
print(parsed['verdict'])
PYQRESTORE
                ) || QUALITY_VERDICT=MISSING
                if [[ $prior_status == fail && $QUALITY_VERDICT == PASS ]]; then QUALITY_VERDICT=FIX; fi
            fi
            if [[ $QUALITY_VERDICT != PASS && $QUALITY_VERDICT != FIX ]]; then
                chain_transition '{"stage":"quality","event":"error","cause":"restore-no-verdict"}'
                QUALITY_ERROR=$TR_STATE
            fi
        fi
    fi
}

# Execute test, review, and quality stages for one fork iteration or restore verdicts on rerun.
# Globals: RUN_FORK_STAGE, PLAN_RUN_TEST, PLAN_RUN_REVIEW, SKIP_REVIEW_RERUN, FORCE_RETEST, LAST_TEST_PASS_TREE, CURRENT_TREE_HASH, OUT, RUN_JOIN_STAGE, PRIVATE, LIB, LOG, AGENT_KIT_PYTHON (read/write)
# Arguments: None
run_fork_stages() {
    local should_test=$PLAN_RUN_TEST
    if [[ $RUN_FORK_STAGE != 1 ]]; then
        [[ $RUN_JOIN_STAGE != 1 ]] || restore_fork_verdicts "$should_test"
        return 0
    fi
    RUN_TEST=0
    RUN_REVIEW=$PLAN_RUN_REVIEW
    TEST_ERROR=
    if [[ $SKIP_REVIEW_RERUN == 1 ]]; then
        RUN_REVIEW=0
        SKIP_REVIEW_RERUN=0
        if [[ $PLAN_RUN_REVIEW == 1 ]]; then
            VERDICT=none
            [[ -f $OUT ]] && VERDICT=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" verdict PASS,FIX "$OUT")
            VERDICT=${VERDICT:-none}
            timing_add review --zero --note reused
        else
            VERDICT=skipped
        fi
    elif [[ $RUN_REVIEW == 0 ]]; then
        VERDICT=skipped
        chain_transition "$(printf '{"stage":"review","event":"skip","reason":%s}' "$(json_string "$PLAN_REVIEW_SKIP_EDGE")")"
        p_stage review skipped --edge "$TR_EDGE"
    fi
    if [[ $should_test == 1 ]]; then
        if [[ $FORCE_RETEST == 1 || -z $LAST_TEST_PASS_TREE || $LAST_TEST_PASS_TREE != "$CURRENT_TREE_HASH" ]]; then
            RUN_TEST=1
        else
            TEST_VERDICT=PASS
            timing_add test --zero --note reused
        fi
    else
        TEST_VERDICT=skipped
        chain_transition "$(printf '{"stage":"test","event":"skip","reason":%s}' "$(json_string "$PLAN_TEST_SKIP_EDGE")")"
        p_stage test skipped --edge "$TR_EDGE"
    fi
    FORCE_RETEST=0
    run_tester_smoke_once
    if ! cp "$PRIVATE/verified.json" "$PRIVATE/before.json"; then
        chain_transition '{"stage":"join","event":"evaluate","join_tree_status":2}'
        STATE=$TR_STATE
        finish
    fi
    cp "$PRIVATE/before.json" "$PRIVATE/tester-before.json" 2>/dev/null || true

    if [[ $RUN_TEST == 1 && $RUN_REVIEW == 1 ]]; then
        rm -f "$PRIVATE/test.result" "$PRIVATE/test.log"
        # The tester may write tests: finish it first, re-baseline the tree guard, then review the result.
        run_tester "$PRIVATE/test.result" || true
        [[ ! -f $PRIVATE/test.log ]] || cat "$PRIVATE/test.log" >>"$LOG"
        collect_test_result
        refresh_tester_added
        run_review || true
    elif [[ $RUN_REVIEW == 1 ]]; then
        run_review || true
    elif [[ $RUN_TEST == 1 ]]; then
        rm -f "$PRIVATE/test.result" "$PRIVATE/test.log"
        run_tester "$PRIVATE/test.result" || true
        [[ ! -f $PRIVATE/test.log ]] || cat "$PRIVATE/test.log" >>"$LOG"
        collect_test_result
        refresh_tester_added
    fi
    if [[ $TEST_VERDICT == PASS ]]; then
        LAST_TEST_PASS_TREE=$CURRENT_TREE_HASH
        record_stage_tree test "$PRIVATE/verified.json" >/dev/null || true
    fi
    if [[ $VERDICT == PASS ]]; then
        record_stage_tree review "$PRIVATE/verified.json" >/dev/null || true
    fi
    run_fork_quality
}

# Classify review findings, populate FINDINGS, and return join evaluation metadata.
# Globals: VERDICT, OUT, RLDIR, FIX_ROUNDS, ROOT, PRIVATE, WORKTREE, LIB, FINDINGS, QUALITY_MODE, QUALITY_VERDICT, QUALITY_BLOCK_FILE, ID, AGENT_KIT_PYTHON, RL_BLOCKS, RL_OTHER, HAS_DESIGN, HAS_MISSING, MISSING_INPUT, FINDINGS_WRITE_FAILED, CUR_FINDINGS_COUNT (read/write)
# Arguments: None
prepare_join_findings() {
    RL_BLOCKS=0
    RL_OTHER=0
    HAS_DESIGN=0
    HAS_MISSING=0
    MISSING_INPUT=0
    FINDINGS_WRITE_FAILED=0
    CUR_FINDINGS_COUNT=0
    local rl_unlev=0
    if [[ $VERDICT == PASS || $VERDICT == FIX ]]; then
        # Severity decides: only BLOCK findings (and unlevelled lines, the safe default) make FIX.
        read -r RL_BLOCKS RL_OTHER rl_unlev < <("$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" read "$ID-review.out" | "$AGENT_KIT_PYTHON" "$LIB/review_levels.py" classify "$RLDIR" "$FIX_ROUNDS" "$ROOT" "$PRIVATE/repos.json" "$WORKTREE" "$(resolve_base_branch)")
        RL_BLOCKS=${RL_BLOCKS:-0}
        RL_OTHER=${RL_OTHER:-0}
    fi
    grep -qE '^([-*] )?DESIGN:' "$OUT" 2>/dev/null && HAS_DESIGN=1 || true
    grep -q '^MISSING:' "$OUT" 2>/dev/null && HAS_MISSING=1 || true
    local effective_verdict=$VERDICT
    if (( RL_BLOCKS > 0 )) || [[ $HAS_DESIGN == 1 || $HAS_MISSING == 1 ]]; then
        effective_verdict=FIX
    elif [[ $VERDICT == FIX ]] && (( RL_OTHER > 0 )); then
        effective_verdict=PASS
    fi
    VERDICT=$effective_verdict
    if [[ $VERDICT == FIX || ( $QUALITY_MODE != off && ${QUALITY_VERDICT:-} == FIX ) ]]; then
        : >"$FINDINGS"
        if [[ $VERDICT == FIX ]]; then
            cp "$RLDIR/rl.block" "$FINDINGS" 2>/dev/null || : >"$FINDINGS"
        fi
        CUR_FINDINGS_COUNT=0
        pick_fix_findings
        if [[ -s $FINDINGS ]]; then VERDICT=FIX; fi
        if ! safe_write "$ID.chain-findings.txt" <"$FINDINGS"; then
            FINDINGS_WRITE_FAILED=1
            return 0
        fi
        if [[ $HAS_MISSING == 1 ]] || "$AGENT_KIT_PYTHON" - "$FINDINGS" "$ID-review.diff" <<'PYMISSING'
import re, sys
for line in open(sys.argv[1], encoding='utf-8'):
    match = re.match(r'^(.*):[0-9]+ — ', line)
    if match:
        path = match.group(1)
        if re.search(r'(^|/)build/logs/', path) or path.rsplit('/', 1)[-1] == sys.argv[2]:
            sys.exit(0)
sys.exit(1)
PYMISSING
        then
            MISSING_INPUT=1
        fi
    fi
}

# Evaluate the join stage through transitions.py; returns 0 to run fix round, 1 to proceed to check.
# Globals: ID, CURRENT_TREE_HASH, RUN_TEST, REVIEW_TREE_ERROR, TEST_VERDICT, TEST_ERROR, TEST_HARNESS_REASON, REVIEW_ERROR, QUALITY_ERROR, QUALITY_MODE, QUALITY_VERDICT, VERDICT, RL_BLOCKS, RL_OTHER, HAS_DESIGN, HAS_MISSING, MISSING_INPUT, FINDINGS, FINDINGS_WRITE_FAILED, FIX_ROUNDS, MAX_FIX_ROUNDS, REPLACE, RLDIR, DIVERGE_PCT, PREV_FINDINGS_COUNT, CUR_FINDINGS_COUNT, LOG, STATE, LIB, PRIVATE, AGENT_KIT_PYTHON (read/write)
# Arguments: None
# Returns: 0 when a fix round should run, 1 when join passed and loop should exit
run_join_step() {
    p_stage join running --started now --ended __NULL__ --inc-attempt --edge __NULL__ --tree "${CURRENT_TREE_HASH:-__NULL__}"
    local join_tree_status=0 diverge_reason="" is_diverging=false findings_nonempty=false
    if [[ -z ${REVIEW_TREE_ERROR:-} && ${RUN_TEST:-0} == 1 ]]; then
        check_tree
        join_tree_status=$?
    fi
    if [[ -z ${REVIEW_TREE_ERROR:-} && $join_tree_status -eq 0 && $TEST_VERDICT != template-error && $TEST_VERDICT != route-error && $TEST_VERDICT != declined && -z ${REVIEW_ERROR:-} && -z ${QUALITY_ERROR:-} && $TEST_VERDICT != held ]]; then
        prepare_join_findings
        [[ -s $FINDINGS ]] && findings_nonempty=true
        if (( FIX_ROUNDS < MAX_FIX_ROUNDS )); then
            if diverge_reason=$("$AGENT_KIT_PYTHON" "$LIB/review_levels.py" diverge "$RLDIR" "$DIVERGE_PCT" 2>/dev/null); then
                is_diverging=true
            fi
        fi
    fi
    local payload
    payload=$(printf '{"id":%s,"stage":"join","event":"evaluate","review_tree_err":%s,"join_tree_status":%s,"test_verdict":%s,"test_err":%s,"test_harness_reason":%s,"review_error":%s,"quality_error":%s,"quality_mode":%s,"quality_verdict":%s,"verdict":%s,"rl_blocks":%s,"rl_other":%s,"has_design":%s,"has_missing":%s,"missing_input":%s,"findings_nonempty":%s,"findings_write_failed":%s,"fix_rounds":%s,"max_fix_rounds":%s,"replace":%s,"diverging":%s,"prev_findings_count":%s,"cur_findings_count":%s}' \
        "$(json_string "$ID")" "$(json_string "${REVIEW_TREE_ERROR:-}")" "$join_tree_status" \
        "$(json_string "${TEST_VERDICT:-}")" "$(json_string "${TEST_ERROR:-}")" "$(json_string "${TEST_HARNESS_REASON:-}")" \
        "$(json_string "${REVIEW_ERROR:-}")" "$(json_string "${QUALITY_ERROR:-}")" "$(json_string "${QUALITY_MODE:-off}")" \
        "$(json_string "${QUALITY_VERDICT:-}")" "$(json_string "${VERDICT:-none}")" "${RL_BLOCKS:-0}" "${RL_OTHER:-0}" \
        "$([[ ${HAS_DESIGN:-0} == 1 ]] && echo true || echo false)" \
        "$([[ ${HAS_MISSING:-0} == 1 ]] && echo true || echo false)" \
        "$([[ ${MISSING_INPUT:-0} == 1 ]] && echo true || echo false)" \
        "$findings_nonempty" "$([[ ${FINDINGS_WRITE_FAILED:-0} == 1 ]] && echo true || echo false)" \
        "$FIX_ROUNDS" "$MAX_FIX_ROUNDS" "$([[ $REPLACE == 1 ]] && echo true || echo false)" \
        "$is_diverging" "$PREV_FINDINGS_COUNT" "${CUR_FINDINGS_COUNT:-0}")
    chain_transition "$payload"
    if [[ $TR_TERMINAL == 1 ]]; then
        case ${TR_EDGE%%:*} in
            tree-changed|tree-error|template-error|route-error|declined|review-error|quality-error|review-input-missing|design-finding|budget-exhausted|imprecise-fix|no-tester-verdict)
                p_stage join fail --ended now --edge "${TR_EDGE%%:*}" ;;
            harness)
                p_stage join held --ended now --edge "$TR_EDGE" --question "$TEST_HARNESS_REASON" --tree "${CURRENT_TREE_HASH:-__NULL__}" ;;
            *)
                p_stage join fail --ended now --edge "${TR_EDGE%%:*}" --tree "${CURRENT_TREE_HASH:-__NULL__}" ;;
        esac
        if [[ $TR_EDGE == *:diverging ]]; then
            echo "Fix rounds diverging: $diverge_reason" >>"$LOG"
        fi
        STATE=$TR_STATE
        finish
    fi
    if [[ $TR_NEXT == check ]]; then
        if [[ $VERDICT == FIX ]]; then VERDICT=PASS; fi
        record_stage_tree join "$PRIVATE/verified.json" >/dev/null || true
        p_stage join pass --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
        return 1
    fi
    p_stage join fail --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
    return 0
}

# Build and render the fix prompt for round 1 or escalated round 2/3.
# Globals: ID, BRIEF, WORKTREE, ROOT, PRIVATE, FINDINGS, TEST_VERDICT, VERDICT, VERIFY_PAIRS, TPL_ERR, FIX_PROMPT, AGENT_KIT_PYTHON (read/write)
# Arguments: None
build_fix_prompt() {
    local fix_base fix_findings_file=none fix_result_file=none fix_instructions="" verify_lines=""
    fix_base=$(resolve_base_branch)
    if [[ $TEST_VERDICT == FAIL && $VERDICT == FIX && -s $FINDINGS ]]; then
        fix_findings_file="$ROOT/build/logs/$ID.chain-findings.txt"
        fix_result_file="$ROOT/build/logs/$ID-test.out"
        fix_instructions="Both tester and reviewer failed. Fix every failing acceptance item in $fix_result_file and every review finding in $fix_findings_file: $(cat "$FINDINGS")"
    elif [[ $TEST_VERDICT == FAIL ]]; then
        fix_result_file="$ROOT/build/logs/$ID-test.out"
        fix_instructions="Tester failed for $ID. Read $fix_result_file and fix every failing acceptance item."
    else
        fix_findings_file="$ROOT/build/logs/$ID.chain-findings.txt"
        fix_instructions="Review returned FIX for $ID. Fix every review finding listed in $fix_findings_file: $(cat "$FINDINGS")"
    fi
    if [[ -s $PRIVATE/verify-fail.prev ]]; then
        fix_instructions="$fix_instructions Failing Verify tests (full output build/logs/$ID.verify.log): $(tr '\n' ';' <"$PRIVATE/verify-fail.prev")"
    fi
    verify_lines=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print("\n".join(l for l,_ in json.load(open(sys.argv[1])) if l.strip() and not l.lstrip().startswith("#")))' "$VERIFY_PAIRS" 2>/dev/null) || verify_lines=
    printf '{"id":%s,"brief":%s,"base":%s,"worktree":%s,"findings_file":%s,"result_file":%s,"fix_instructions":%s,"verify_lines":%s}\n' \
        "$(json_string "$ID")" "$(json_string "$BRIEF_PROMPT")" "$(json_string "$fix_base")" "$(json_string "$WORKTREE")" \
        "$(json_string "$fix_findings_file")" "$(json_string "$fix_result_file")" \
        "$(json_string "$fix_instructions")" "$(json_string "$verify_lines")" >"$PRIVATE/fix.ctx.json"
    if ! render_and_save_prompt fix "$PRIVATE/fix.prompt" "$PRIVATE/fix.ctx.json"; then
        chain_transition "$(printf '{"stage":"fix","event":"template-error","detail":%s}' "$(json_string "$TPL_ERR")")"
        p_stage code fail --ended now --edge "$TR_EDGE"
        STATE=$TR_STATE
        finish
    fi
    FIX_PROMPT=$(cat "$PRIVATE/fix.prompt")
}

# Run fix round 1 with an auto-picked coding route.
# Globals: BRIEF_SIZE, BRIEF_RISK, ID, LOG, PRIVATE, LIB, TEST_VERDICT, CUR_FINDINGS_COUNT, FIX_ROUNDS, PREV_FINDINGS_COUNT, CUR_CODER_TOOL, CUR_CODER_MODEL, CUR_CODER_NAME, CUR_CODER_FAMILY, ACCOUNT, PROVIDER, FORCE_RETEST, CODER_EXIT, STATE, AGENT_KIT_PYTHON (read/write)
# Arguments: None
run_fix_round_1_auto() {
    local fix1_json
    fix1_json=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" pick-route coding "$BRIEF_SIZE" "$BRIEF_RISK" "$ID" 2>>"$LOG") || fix1_json=""
    if [[ -z $fix1_json ]]; then
        chain_transition '{"stage":"fix","event":"no-route"}'
        p_stage code fail --ended now --edge "$TR_EDGE"
        STATE=$TR_STATE
        finish
    fi
    eval "$("$AGENT_KIT_PYTHON" - "$fix1_json" "$PRIVATE/coder.base.json" <<'PYPICKFIX1'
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
            chain_transition '{"stage":"fix","event":"ask-declined"}'
            p_stage code fail --ended now --edge "$TR_EDGE"
            STATE=$TR_STATE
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
    local fix1_edge=fix-round-1
    if [[ $TEST_VERDICT == FAIL ]]; then
        FORCE_RETEST=1
        fix1_edge=tester-fail
    fi
    "$AGENT_KIT_PYTHON" - "$PRIVATE/coder.base.json" "$PRIVATE/fix.prompt" "$PRIVATE/fix1.cmd.json" <<'PYATFIX'
import json, sys
argv = json.load(open(sys.argv[1], encoding='utf-8')) + [open(sys.argv[2], encoding='utf-8').read()]
with open(sys.argv[3], 'w', encoding='utf-8') as f:
    json.dump(argv, f)
PYATFIX
    run_coder_with_held "$PRIVATE/fix1.cmd.json" fix "$fix1_edge" 0
    chain_transition "$(printf '{"stage":"fix","event":"result","round":1,"exit_code":%s,"test_verdict":%s}' "$CODER_EXIT" "$(json_string "$TEST_VERDICT")")"
    finish_fix_stage_result
}

# Run fix round 1 (auto-coder, tester resume, or agent-route) and return when complete.
# Globals: AUTO_CODER, ID, LOG, PRIVATE, LIB, ROOT, TEST_VERDICT, CUR_FINDINGS_COUNT, FIX_ROUNDS, PREV_FINDINGS_COUNT, CUR_CODER_TOOL, CUR_CODER_MODEL, ACCOUNT, FORCE_RETEST, FIX_PROMPT, CODER_EXIT, STATE, AGENT_KIT_PYTHON (read/write)
# Arguments: None
run_fix_round_1() {
    if [[ $AUTO_CODER == 1 ]]; then
        run_fix_round_1_auto
        return 0
    fi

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
        chain_transition "$(printf '{"stage":"fix","event":"result","round":1,"exit_code":%s,"test_verdict":"FAIL"}' "$CODER_EXIT")"
        if [[ $TR_TERMINAL == 1 ]]; then
            p_stage code fail --ended now --edge "$TR_EDGE"
            STATE=$TR_STATE
            finish
        fi
        run_acceptance_gate
        p_stage code pass --ended now --edge "$TR_EDGE"
        return 0
    fi

    p_stage code running --agent "$CUR_CODER_TOOL" --model "${CUR_CODER_MODEL:-__NULL__}" --account "${ACCOUNT:-__NULL__}" --started now --ended __NULL__ --inc-attempt --edge fix-round-1 --question __NULL__ --state running --fix-rounds "$FIX_ROUNDS"
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" fix || true
    local fix_fp route_status route_reason wait_output fix_status
    fix_fp=$(tree_fingerprint)
    CAP_CONTINUED=0
    route_attempt "$PRIVATE/route.out"
    route_status=$?
    if [[ $route_status -eq 124 ]] && cap_continue "$fix_fp"; then route_status=0; fi
    if [[ $route_status -ne 0 ]]; then
        route_reason="$(route_reason)"
        if chain_py fix should-retry-route "$route_reason"; then
            printf 'Fix start failed; retrying route\n' >>"$LOG"
            route_attempt "$PRIVATE/route.out"
            route_status=$?
            if [[ $route_status -eq 124 ]] && cap_continue "$fix_fp"; then route_status=0; fi
            if [[ $route_status -ne 0 ]]; then route_reason="$(route_reason)"; fi
        fi
    fi
    if [[ $route_status -ne 0 ]]; then
        chain_transition "$(printf '{"stage":"fix","event":"route-failed","exit_code":%s,"reason":%s}' "$route_status" "$(json_string "${route_reason:-}")")"
        p_stage code fail --ended now --edge "$TR_EDGE"
        STATE=$TR_STATE
        finish
    fi
    if [[ ${CAP_CONTINUED:-0} == 1 ]]; then
        fix_status=0
    else
        wait_output=$(agent-status "$ID" --wait 2>&1)
        fix_status=$?
        printf '%s\n' "$wait_output" >>"$LOG"
        if printf '%s\n' "$wait_output" | chain_py fix is-cap-exit "$fix_status" "$ID"; then
            cap_continue "$fix_fp" && fix_status=0
        fi
    fi
    chain_transition "$(printf '{"stage":"fix","event":"result","round":1,"exit_code":%s,"test_verdict":%s}' "$fix_status" "$(json_string "$TEST_VERDICT")")"
    finish_fix_stage_result
}

# Run one fix round (round 1 or escalated round 2/3) and re-run Verify.
# Globals: FIX_ROUNDS, VERIFY_EDGE, PRIVATE, STATE (read/write)
# Arguments: None
run_fix_round() {
    build_fix_prompt
    if (( FIX_ROUNDS == 0 )); then
        run_fix_round_1
        VERIFY_EDGE=fix-round-1
    else
        run_escalated_fix_round
        return 0
    fi
    finish_fix_snapshot
    finish_fix_verify
}

# Run the check stage (tier 1 if not done, check cache, agent-task check).
# Globals: PLAN_RUN_CHECK, PLAN_CHECK_SKIP_EDGE, PRIVATE, LIB, CURRENT_TREE_HASH, QUALITY_ENABLED, TIER1_DONE, QUALITY_DIFF_T1, QUALITY_DIFF, QUALITY_T1_CAUSE, WORKTREE, ID, REPO, LOG, STATE, AGENT_KIT_PYTHON (read/write)
# Arguments: None
run_check_stage() {
    if [[ $PLAN_RUN_CHECK == 0 ]]; then
        chain_transition "$(printf '{"stage":"check","event":"skip","reason":%s}' "$(json_string "$PLAN_CHECK_SKIP_EDGE")")"
        p_stage check skipped --edge "$TR_EDGE"
        return 0
    fi
    if ! tree "$PRIVATE/check-tree.json"; then
        chain_transition '{"stage":"check","event":"tree-error"}'
        p_stage check fail --started now --ended now --edge "$TR_EDGE"
        STATE=$TR_STATE
        finish
    fi
    CURRENT_TREE_HASH=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tree-hash "$PRIVATE/check-tree.json") || CURRENT_TREE_HASH=
    if [[ $QUALITY_ENABLED == 1 ]]; then
        # Normally tier 1 already ran before join (BLOCK takes the fix round); a rerun from check runs it here.
        if [[ ${TIER1_DONE:-0} != 1 ]]; then
            if ! run_tier1; then
                chain_transition "$(printf '{"stage":"check","event":"tier1-error","cause":%s}' "$(json_string "${QUALITY_T1_CAUSE:-}")")"
                p_stage check fail --started now --ended now --inc-attempt --edge "$TR_EDGE" --tree "$CURRENT_TREE_HASH"
                STATE=$TR_STATE
                finish
            fi
            QUALITY_DIFF=$QUALITY_DIFF_T1
        else
            : >"$PRIVATE/tier1.block"
        fi
        if [[ -s $PRIVATE/tier1.block ]]; then
            chain_transition '{"stage":"check","event":"tier1-block"}'
            p_stage check fail --started now --ended now --inc-attempt --edge "$TR_EDGE" --tree "$CURRENT_TREE_HASH" --diff-lines "$QUALITY_DIFF"
            STATE=$TR_STATE
            finish
        fi
    fi
    # The chain cache only covers a rerun on the same uncommitted tree and HEAD; any other case asks
    # `agent-task check`, which reuses the repo record for a clean HEAD and records its own pass.
    local check_heads="" check_short="" cache_day="" check_status reused_output=false check_skipped=false
    read -r check_heads check_short < <("$AGENT_KIT_PYTHON" -c 'import json,subprocess,sys
r=json.load(open(sys.argv[1])) or [{"worktree":sys.argv[2]}]
h=lambda e,*a: subprocess.check_output(["git","-C",e["worktree"],"rev-parse",*a,"HEAD"],text=True).strip()
print(",".join(h(e) for e in r), ",".join(h(e,"--short") for e in r))' "$PRIVATE/repos.json" "$WORKTREE" 2>/dev/null) || true
    [[ -z $check_heads ]] || cache_day=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" check-cache-get "$ID" "$REPO" "$CURRENT_TREE_HASH" "$check_heads" 2>/dev/null) || cache_day=
    if [[ -n $cache_day ]]; then
        chain_transition '{"stage":"check","event":"cache-hit"}'
        p_stage check pass --started now --ended now --inc-attempt --edge "$TR_EDGE" --tree "$CURRENT_TREE_HASH"
        echo "check reused ($check_short, $cache_day)" >>"$LOG"
        return 0
    fi
    p_stage check running --started now --ended __NULL__ --inc-attempt --edge __NULL__ --tree "${CURRENT_TREE_HASH:-__NULL__}"
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" check || true
    agent-task check "$ID" >"$PRIVATE/check.out" 2>&1
    check_status=$?
    cat "$PRIVATE/check.out" >>"$LOG"
    if grep -q '^check skipped: no code change' "$PRIVATE/check.out"; then check_skipped=true; fi
    if [[ $check_status -eq 0 && -n $check_heads && $check_skipped != true ]]; then
        "$AGENT_KIT_PYTHON" "$LIB/pipeline.py" check-cache-set "$ID" "$REPO" "$CURRENT_TREE_HASH" 0 "$check_heads" || true
    fi
    if grep -q '^check reused (' "$PRIVATE/check.out"; then reused_output=true; fi
    chain_transition "$(printf '{"stage":"check","event":"result","exit_code":%s,"reused_output":%s}' "$check_status" "$reused_output")"
    if [[ $TR_TERMINAL == 1 ]]; then
        p_stage check fail --ended now --edge "$TR_EDGE" --tree "$CURRENT_TREE_HASH"
        STATE=$TR_STATE
        finish
    fi
    record_stage_tree check "$PRIVATE/check-tree.json" >/dev/null || true
    p_stage check pass --ended now --edge "$TR_EDGE" --tree "$CURRENT_TREE_HASH"
}

# Run the post-check rebase probe and emit the final READY state.
# Globals: CATCH_UP, REBASE_BEHIND, REBASE_REF, REBASE_ERR, LOG, ID, NO_REVIEW, FIX_ROUNDS, CHAIN_OUTCOME, STATE (read/write)
# Arguments: None
finish_post_check() {
    local probe_code=2
    [[ $CATCH_UP == off ]] || { rebase_probe; probe_code=$?; }
    chain_transition "$(printf '{"stage":"rebase","event":"post-check","probe_rc":%s,"behind":%s,"retry":%s,"rebase_ref":%s,"rebase_err":%s}' \
        "$probe_code" "${REBASE_BEHIND:-0}" "${AGENT_CHAIN_REBASE_RETRY:-0}" "$(json_string "${REBASE_REF:-}")" "$(json_string "${REBASE_ERR:-}")")"
    if [[ $TR_TERMINAL == 1 ]]; then
        REBASE_TIMING_NOTE=blocked
        rebase_undo
        p_stage code fail --ended now --edge "$TR_EDGE"
        STATE=$TR_STATE
        finish
    fi
    if [[ $TR_NEXT == rebase ]]; then
        echo "Rebase: base moved during the chain; rerunning from rebase" >>"$LOG"
        safe_write "$ID.chain.log" <"$LOG" || true
        AGENT_CHAIN_REBASE_RETRY=$((${AGENT_CHAIN_REBASE_RETRY:-0} + 1)) AGENT_CHAIN_DETACHED=1 exec "$0" --rerun "$ID" --from rebase
    fi
    chain_transition "$(printf '{"stage":"final","event":"ready","no_review":%s,"fix_rounds":%s}' "$([[ $NO_REVIEW == 1 ]] && echo true || echo false)" "$FIX_ROUNDS")"
    CHAIN_OUTCOME=ready
    STATE=$TR_STATE
    finish
}

# Drive the fork/join, fix-round, check, and final rebase stages to completion.
# Globals: NO_REVIEW, PLAN_RUN_TEST, PLAN_RUN_REVIEW, PLAN_TEST_SKIP_EDGE, PLAN_REVIEW_SKIP_EDGE, QUALITY_MODE, QUALITY_ENABLED, QUALITY_VERDICT, QUALITY_SKIP_EDGE, TEST_VERDICT, VERDICT (read/write)
# Arguments: None
chain_flow_loop() {
    chain_transition "$(printf '{"stage":"fork","event":"enter","no_review":%s,"run_test":%s,"run_review":%s,"quality_mode":%s}' \
        "$([[ $NO_REVIEW == 1 ]] && echo true || echo false)" \
        "$([[ $PLAN_RUN_TEST == 1 ]] && echo true || echo false)" \
        "$([[ $PLAN_RUN_REVIEW == 1 ]] && echo true || echo false)" \
        "$(json_string "${QUALITY_MODE:-off}")")"
    if [[ $TR_EDGE == no-review ]]; then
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
    elif [[ $TR_EDGE == not-in-stages ]]; then
        p_stage test skipped --edge "$PLAN_TEST_SKIP_EDGE"
        p_stage review skipped --edge "$PLAN_REVIEW_SKIP_EDGE"
        p_stage join skipped --edge not-in-stages
        TEST_VERDICT=skipped
        VERDICT=none
    else
        while true; do
            run_fork_stages
            [[ $RUN_JOIN_STAGE == 1 ]] || break
            run_join_step || break
            run_fix_round
        done
    fi
    run_check_stage
    finish_post_check
}
