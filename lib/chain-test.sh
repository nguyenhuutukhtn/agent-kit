# agent-chain module: tester stage. Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
# Run the tester stage for the active task and record its verdict or refused start.
# Globals: ID, ROOT, WORKTREE, PRIVATE, LIB, TEST_OUT, TESTER, TESTER_AGENT, TESTER_MODEL, TESTER_ACCOUNT (read)
# Arguments: $1 result file path
# Outputs: writes the tester prompt, result file and a nostart launch log under build/logs
# Returns: 0 after recording the stage result
run_tester() { # $1 = result file path
    local res_file=$1
    local acc_text tprompt t_provider_flags t_verdict t_base t_pick_json t_pick_ask t_pick_name t_pick_note t_cmd_str
    local t_log_offset t_exit t_nostart_first t_nostart_error
    local -a t_args
    local t_agent=$TESTER_AGENT t_model=$TESTER_MODEL t_account=$TESTER_ACCOUNT t_spec=$TESTER
    local t_use_pick=0
    if [[ $AUTO_TESTER == 1 ]]; then
        t_pick_json=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" pick-route qc "$BRIEF_SIZE" "$BRIEF_RISK" "$ID-test" 2>>"$PRIVATE/test.log") || t_pick_json=""
        if [[ -z $t_pick_json ]]; then
            chain_transition '{"stage":"test","event":"no-route"}'
            p_stage test fail --ended now --edge "$TR_EDGE"
            printf 'route-error\nnone\nno qc route available\n' > "$res_file"
            return 1
        fi
        eval "$("$AGENT_KIT_PYTHON" - "$t_pick_json" "$PRIVATE/test.argv.json" <<'PYPICKTEST'
import json, shlex, sys
pick = json.loads(sys.argv[1])
with open(sys.argv[2], 'w', encoding='utf-8') as f:
    json.dump(pick['argv'], f)
print('t_agent=' + shlex.quote(pick['tool']))
print('t_model=' + shlex.quote(pick['id']))
print('t_account=' + shlex.quote(pick['account']))
print('t_spec=' + shlex.quote(pick['spec']))
print('t_pick_name=' + shlex.quote(pick['name']))
print('t_pick_ask=' + ('1' if pick.get('ask') else '0'))
print('t_pick_note=' + shlex.quote(pick.get('note') or ''))
PYPICKTEST
)"
        t_use_pick=1
        if [[ $t_pick_ask == 1 ]]; then
            if ! wait_for_ask_approval test "$t_agent" "$t_model" "$t_account" "$t_pick_name" "$t_pick_note"; then
                chain_transition '{"stage":"test","event":"ask-declined"}'
                p_stage test fail --ended now --edge "$TR_EDGE"
                printf 'declined\nnone\nroute pick declined for test\n' > "$res_file"
                return 1
            fi
        fi
    fi
    t_base=$(resolve_base_branch)
    acc_text=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" acceptance-text "$BRIEF" 2>/dev/null) || acc_text=""
    "$AGENT_KIT_PYTHON" - "$ID" "$BRIEF_PROMPT" "$t_base" "$WORKTREE" "$acc_text" "$PRIVATE/test.ctx.json" <<'PYTESTCTX'
import json, sys
ctx = {'id': sys.argv[1], 'brief': sys.argv[2], 'base': sys.argv[3], 'worktree': sys.argv[4], 'acceptance': sys.argv[5]}
with open(sys.argv[6], 'w', encoding='utf-8') as f:
    json.dump(ctx, f)
PYTESTCTX
    if ! render_and_save_prompt test "$PRIVATE/test.prompt" "$PRIVATE/test.ctx.json"; then
        chain_transition '{"stage":"test","event":"template-error"}'
        p_stage test fail --ended now --edge "$TR_EDGE"
        printf 'template-error\nnone\n%s\n' "$TPL_ERR" > "$res_file"
        return 1
    fi
    tprompt=$(cat "$PRIVATE/test.prompt")
    p_stage test running --agent "${t_agent:-__NULL__}" --model "${t_model:-__NULL__}" --account "${t_account:-__NULL__}" --started now --ended __NULL__ --inc-attempt --edge __NULL__ --tree "${CURRENT_TREE_HASH:-__NULL__}"
    if [[ -e $TEST_OUT || -L $TEST_OUT ]]; then
        "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID-test.out" >/dev/null 2>&1 || true
    fi
    if [[ -e $ROOT/build/logs/$ID-test.launch.log || -L $ROOT/build/logs/$ID-test.launch.log ]]; then
        "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID-test.launch.log" >/dev/null 2>&1 || true
    fi
    if [[ $t_use_pick == 1 ]]; then
        t_cmd_str=$("$AGENT_KIT_PYTHON" - "$PRIVATE/test.argv.json" "$PRIVATE/test.prompt" <<'PYTCMDSTR'
import json, shlex, sys
argv = json.load(open(sys.argv[1], encoding='utf-8')) + [open(sys.argv[2], encoding='utf-8').read()]
print(' '.join(shlex.quote(a) for a in argv))
PYTCMDSTR
)
        t_args=("$AGENT_KIT_PYTHON" -c 'import json,os,sys; argv=json.load(open(sys.argv[1],encoding="utf-8"))+[open(sys.argv[2],encoding="utf-8").read()]; os.execvp(argv[0], argv)' "$PRIVATE/test.argv.json" "$PRIVATE/test.prompt")
    else
        t_provider_flags=""
        case $t_spec in
            deepseek) t_provider_flags=$("$AGENT_KIT_PYTHON" "$LIB/models.py" provider-flags --tool deepseek 2>/dev/null) || t_provider_flags="" ;;
            codex:*) t_provider_flags=$("$AGENT_KIT_PYTHON" "$LIB/models.py" provider-flags --tool codex --model "${t_spec#codex:}" 2>/dev/null) || t_provider_flags="" ;;
        esac
        case $t_spec in
            deepseek) t_args=(agent-deepseek "$ID-test" --role qc --effort "$EFFORT" --minutes "$REVIEW_MIN"); [[ -n $t_provider_flags ]] && t_args+=($t_provider_flags); t_args+=("$tprompt") ;;
            opencode) t_args=(agent-opencode "$ID-test" --role qc --minutes "$REVIEW_MIN" "$tprompt") ;;
            opencode:*) t_args=(agent-opencode "$ID-test" --model "${t_spec#opencode:}" --role qc --minutes "$REVIEW_MIN" "$tprompt") ;;
            minimax) t_args=(agent-codex "$ID-test" --provider vercel --sandbox read-only --role qc --minutes "$REVIEW_MIN" "$tprompt") ;;
            agy:*) t_args=(agent-agy "$ID-test" --model "${t_spec#agy:}" --role qc --minutes "$REVIEW_MIN"); [[ ${t_spec#agy:} == claude-* ]] && t_args+=(--allow-claude); t_args+=("$tprompt") ;;
            claude:*) t_args=(agent-claude "$ID-test" --model "${t_spec#claude:}" --role review --minutes "$REVIEW_MIN" "$tprompt") ;;
            codex:*) t_args=(agent-codex "$ID-test" --model "${t_spec#codex:}" --role qc --minutes "$REVIEW_MIN"); [[ $EFFORT_GIVEN == 1 ]] && t_args+=(--effort "$EFFORT"); [[ -n $t_provider_flags ]] && t_args+=($t_provider_flags); t_args+=("$tprompt") ;;
        esac
        printf -v t_cmd_str '%q ' "${t_args[@]}"
    fi
    t_log_offset=$(log_byte_offset "$ROOT/build/logs/$ID-test.log") || t_log_offset=0
    capture_launch "$PRIVATE/test.launch" "${t_args[@]}" || true
    t_exit=$CAPTURE_EXIT
    cat "$CAPTURE_OUT" "$CAPTURE_ERROR" >>"$PRIVATE/test.log"
    t_verdict=none
    if [[ -f $TEST_OUT ]]; then
        t_verdict=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" verdict PASS,FAIL "$TEST_OUT")
        t_verdict=${t_verdict:-none}
    fi
    t_nostart_error=
    local t_out_exists=0 t_stdout_nonempty=0 t_stderr_nonempty=0
    [[ -e $TEST_OUT || -L $TEST_OUT ]] && t_out_exists=1
    [[ -s $CAPTURE_OUT ]] && t_stdout_nonempty=1
    [[ -s $CAPTURE_ERROR ]] && t_stderr_nonempty=1
    local t_nostart_flag=false
    if [[ $t_verdict == none ]] && log_bytes_after "$ROOT/build/logs/$ID-test.log" "$t_log_offset" | chain_py review nostart "$t_exit" "$t_out_exists" "$t_spec" "$t_stdout_nonempty" "$t_stderr_nonempty"; then
        cat "$CAPTURE_OUT" "$CAPTURE_ERROR" | redact_to_log "$ID-test.launch.log" || true
        t_nostart_first=$(head -n 1 "$CAPTURE_ERROR" 2>/dev/null || true)
        t_nostart_first=$(redact_line "$t_nostart_first")
        t_nostart_error="no tester verdict (nostart: $t_nostart_first; launch log build/logs/$ID-test.launch.log)"
        t_nostart_flag=true
    fi
    chain_transition "$(printf '{"stage":"test","event":"result","verdict":%s,"nostart":%s}' "$(json_string "$t_verdict")" "$t_nostart_flag")"
    if [[ $t_verdict == PASS ]]; then
        p_stage test pass --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
    else
        p_stage test fail --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
    fi
    if [[ -n $t_nostart_error ]]; then
        printf 'route-error\n%s\n%s\n' "$t_cmd_str" "$t_nostart_error" > "$res_file"
    else
        printf '%s\n%s\n' "$t_verdict" "$t_cmd_str" > "$res_file"
    fi
}
