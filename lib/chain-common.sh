# agent-chain module: shared helpers. Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
# Run one pure helper module from agentkit.chain with the kit root first on sys.path.
# Arguments: $1 module name (rebase|review), $2... arguments for that module's CLI
chain_py() {
    local module=$1
    shift
    # Not `python -m`: that puts cwd first, so a worktree with its own agentkit/ would shadow this kit's modules.
    "$AGENT_KIT_PYTHON" -c 'import runpy, sys; sys.path[0] = sys.argv.pop(1); runpy.run_module(sys.argv.pop(1), run_name="__main__", alter_sys=True)' \
        "$(dirname "$LIB")" "agentkit.chain.$module" "$@"
}
validate_spec() {
    local flag_name=$1 spec=$2
    case $spec in
     none) [[ $NO_REVIEW == 1 ]] || { echo "agent-chain: invalid ${flag_name#--}: $spec (accepted: deepseek|minimax|opencode|opencode:<model|key>|codex:<model|key>|agy:<model|key>|claude:<model|key>)" >&2; return 2; } ;;
     deepseek|minimax|opencode|opencode:?*|codex:?*|agy:?*|claude:?*) ;;
     codex|agy|claude) echo "agent-chain: invalid ${flag_name#--}: $spec (use $spec:<model|key>)" >&2; return 2 ;;
     *) echo "agent-chain: invalid ${flag_name#--}: $spec (accepted: deepseek|minimax|opencode|opencode:<model|key>|codex:<model|key>|agy:<model|key>|claude:<model|key>)" >&2; return 2 ;;
    esac
    case $spec in
        opencode)
            [[ -f "$LIB/models.py" ]] || { echo "agent-chain: registry loader missing; run install.sh to update agent-kit" >&2; return 2; }
            "$AGENT_KIT_PYTHON" - "$LIB" "$flag_name" <<'PYOPENCODE' || return 2
import sys
sys.path.insert(0, sys.argv[1])
from models import load_registry, RegistryError
try:
    row = load_registry().get('model.opencode-deploy')
    if row is None:
        raise ValueError('registry row opencode-deploy is missing')
    if row.get('status') != 'active':
        raise ValueError('registry row opencode-deploy is not active')
except (RegistryError, ValueError) as exc:
    print('agent-chain: ' + sys.argv[2] + ' opencode: ' + str(exc), file=sys.stderr)
    sys.exit(2)
PYOPENCODE
            printf '%s' "$spec"
            ;;
        opencode:*|codex:*|agy:*|claude:*)
            [[ -f "$LIB/models.py" ]] || { echo "agent-chain: registry loader missing; run install.sh to update agent-kit" >&2; return 2; }
            local resolve_err resolved resolve_msg
            resolve_err=$(mktemp "${TMPDIR:-/tmp}/agent-chain.resolve.XXXXXX") || return 2
            if ! resolved=$("$AGENT_KIT_PYTHON" "$LIB/models.py" resolve --tool "${spec%%:*}" --name "${spec#*:}" 2>"$resolve_err"); then
                resolve_msg=$(head -n 1 "$resolve_err")
                rm -f "$resolve_err"
                echo "agent-chain: $flag_name $spec: $resolve_msg" >&2
                return 2
            fi
            rm -f "$resolve_err"
            printf '%s:%s' "${spec%%:*}" "$resolved"
            ;;
        *)
            printf '%s' "$spec"
            ;;
    esac
}

check_deepseek_peak() {
    local flag_name=$1
    [[ -f "$LIB/models.py" ]] || { echo "agent-chain: registry loader missing; run install.sh to update agent-kit" >&2; return 2; }
    local peak_err peak_out peak_rc peak_name peak_msg
    peak_err=$(mktemp "${TMPDIR:-/tmp}/agent-chain.peak.XXXXXX") || return 2
    peak_out=$("$AGENT_KIT_PYTHON" "$LIB/models.py" peak --tool deepseek 2>"$peak_err"); peak_rc=$?
    if [[ $peak_rc -eq 0 ]]; then
        rm -f "$peak_err"
        peak_name=${peak_out#peak }
        [[ -n $peak_name ]] || peak_name=deepseek
        echo "agent-chain: $flag_name deepseek is in a peak window ($peak_name); ask the user, then pass --allow-peak, or pick another reviewer" >&2
        return 2
    elif [[ $peak_rc -ne 1 ]]; then
        peak_msg=$(head -n 1 "$peak_err")
        rm -f "$peak_err"
        echo "agent-chain: $flag_name deepseek: $peak_msg" >&2
        return 2
    fi
    rm -f "$peak_err"
}

review_config() { if [[ $REPLACE == 1 || $RERUN == 1 ]]; then (cd "$RESTORED_ROOT" && agent-kit config "$1"); else agent-kit config "$1"; fi; }

safe_write() { "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" write "$1"; }
safe_append() { "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" append "$1"; }

# Run a launcher with stdout and stderr saved separately so a refused start can be labelled.
# Globals: CAPTURE_OUT, CAPTURE_ERROR, CAPTURE_EXIT (written)
# Arguments: $1 output prefix (writes <prefix>.out and <prefix>.err), $2... command and arguments
# Outputs: <prefix>.out and <prefix>.err files
# Returns: the launcher exit status
capture_launch() {
    local prefix=$1
    shift
    CAPTURE_OUT=$prefix.out
    CAPTURE_ERROR=$prefix.err
    CAPTURE_EXIT=0
    "$@" >"$CAPTURE_OUT" 2>"$CAPTURE_ERROR" || CAPTURE_EXIT=$?
    return "$CAPTURE_EXIT"
}

# Print a regular log file's byte size, or 0 when it is missing or not regular.
# Arguments: $1 log file path
# Outputs: byte offset used to ignore earlier output for the same id
log_byte_offset() {
    local path=$1 size=0
    [[ -f $path ]] || { printf '0'; return 0; }
    size=$(wc -c < "$path" 2>/dev/null | tr -d ' ') || size=0
    printf '%s' "$size"
}

# Print up to 1 MiB of a log file after a byte offset, resetting a replaced shorter log.
# Arguments: $1 log file path, $2 byte offset recorded before the run
# Outputs: the current run's log bytes
log_bytes_after() {
    local path=$1 offset=$2 size=0
    [[ -f $path ]] || return 0
    size=$(wc -c < "$path" 2>/dev/null | tr -d ' ') || size=0
    # A shorter log means this run replaced it, so read from byte 0.
    (( size < offset )) && offset=0
    # Cap the read at 1 MiB so oversized logs only inspect their prefix.
    tail -c +"$((offset + 1))" "$path" 2>/dev/null | head -c 1048576 || true
}

# Write stdin to a build/logs file with secrets redacted through lib/redact.py.
# Globals: LIB (read)
# Arguments: $1 repo-relative output path
# Outputs: redacted file in build/logs
# Returns: 0 when written, non-zero on a write error
redact_to_log() {
    "$AGENT_KIT_PYTHON" -c 'import sys; sys.path.insert(0, sys.argv[1]); import redact; sys.stdout.write(redact.redact(sys.stdin.read(), limit=None))' "$LIB" | safe_write "$1"
}

# Print one short user-facing text line with secrets redacted through lib/redact.py.
# Globals: LIB (read)
# Arguments: $1 text to redact
# Outputs: redacted text without a trailing newline
redact_line() {
    printf '%s' "$1" | "$AGENT_KIT_PYTHON" "$LIB/redact.py"
}

parse_spec_agent_model() {
    local spec=$1
    case $spec in
        deepseek) SPEC_AGENT=deepseek; SPEC_MODEL=deepseek-v4.1-flash ;;
        opencode) SPEC_AGENT=opencode; SPEC_MODEL=opencode-deploy ;;
        opencode:*) SPEC_AGENT=opencode; SPEC_MODEL=${spec#opencode:} ;;
        minimax) SPEC_AGENT=codex; SPEC_MODEL=minimax/minimax-m3.1-flash ;;
        codex:*|agy:*|claude:*) SPEC_AGENT=${spec%%:*}; SPEC_MODEL=${spec#*:} ;;
        *) SPEC_AGENT=; SPEC_MODEL= ;;
    esac
}

p_stage() { "$AGENT_KIT_PYTHON" "$LIB/pipeline.py" stage "$ID" "$@" || true; }
p_top() { "$AGENT_KIT_PYTHON" "$LIB/pipeline.py" top "$ID" "$@" || true; }

# Format one string as a JSON string literal (bash 3.2 safe).
# Arguments: $1 raw string
# Outputs: JSON-quoted string literal
json_string() {
    local text=$1
    text=${text//\\/\\\\}
    text=${text//\"/\\\"}
    text=${text//$'\n'/\\n}
    text=${text//$'\r'/\\r}
    text=${text//$'\t'/\\t}
    printf '"%s"' "$text"
}

# Decide the next chain stage via pipeline.py transition and export TR_EDGE, TR_NEXT, TR_TERMINAL, TR_STATE.
# Globals: LIB, PRIVATE, AGENT_KIT_PYTHON (read); TR_EDGE, TR_NEXT, TR_TERMINAL, TR_STATE (written)
# Arguments: $1 JSON event payload
# Returns: 0 on success, non-zero on transition failure
chain_transition() {
    local event_file output temp_file=0
    if [[ -n ${PRIVATE:-} && -d ${PRIVATE:-} ]]; then
        event_file="$PRIVATE/transition.json"
    else
        event_file=$(mktemp "${TMPDIR:-/tmp}/agent-chain.transition.XXXXXX") || return 2
        temp_file=1
    fi
    printf '%s\n' "$1" >"$event_file"
    output=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" transition "$event_file") || { [[ $temp_file == 1 ]] && rm -f "$event_file"; return 2; }
    [[ $temp_file == 1 ]] && rm -f "$event_file"
    eval "$("$AGENT_KIT_PYTHON" -c 'import json,shlex,sys; d=json.loads(sys.argv[1]); print("TR_EDGE="+shlex.quote(d["edge"])+" TR_NEXT="+shlex.quote(",".join(d["next"]))+" TR_TERMINAL="+("1" if d["terminal"] else "0")+" TR_STATE="+shlex.quote(d["state"] or ""))' "$output")"
}
# Append one timing row for this chain.
# Arguments: stage and flags passed to pipeline timing-add (--start, --end, --note, --zero).
timing_add() { "$AGENT_KIT_PYTHON" "$LIB/pipeline.py" timing-add "$ID" "$@" || true; }
# Print the current UTC timestamp for timing starts.
timing_now() { date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true; }
p_init() {
    if [[ $QUALITY_ENABLED == 1 ]]; then "$AGENT_KIT_PYTHON" "$LIB/pipeline.py" init "$ID" --quality || true
    else "$AGENT_KIT_PYTHON" "$LIB/pipeline.py" init "$ID" || true; fi
}

resolve_base_branch() {
    local b=$WORKSPACE_BASE
    if [[ -z $b && ( $REPLACE == 1 || $RERUN == 1 ) && -f $PRIVATE/entry.json ]]; then
        b=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("base_branch") or "")' "$PRIVATE/entry.json" 2>/dev/null) || b=""
    fi
    [[ -n $b ]] || b=${ENTRY_BASE:-}
    [[ -n $b ]] || b=$(agent-kit config repo.base_branch 2>/dev/null || true)
    [[ -n $b ]] || b=main
    printf '%s' "$b"
}

render_and_save_prompt() { # $1 = stage (code|fix|test|review), $2 = out_file, $3 = ctx_json
    local pstage=$1 pout=$2 pctx=$3
    TPL_ERR=""
    if ! "$AGENT_KIT_PYTHON" "$LIB/pipeline.py" render-prompt "$pstage" "$ROOT" "$pout" "$pctx" 2>"$PRIVATE/tpl.$pstage.err"; then
        TPL_ERR=$(head -n 1 "$PRIVATE/tpl.$pstage.err")
        [[ -n $TPL_ERR ]] || TPL_ERR="failed to render prompt template for $pstage"
        printf '%s\n' "$TPL_ERR" >&2
        printf '%s\n' "$TPL_ERR" >> "$LOG"
        return 1
    fi
    safe_write "$ID.$pstage.prompt" < "$pout" || true
    return 0
}

wait_for_ask_approval() { # $1 = stage, $2 = agent, $3 = model, $4 = account, $5 = pick_name, $6 = note
    local astage=$1 aagent=$2 amodel=$3 aacct=$4 aname=$5 anote=$6
    local q_text qinfo wait_inbox wait_ask_mtime cur_q cur_unans cur_inbox cur_ans_mtime ans_text ans_word
    q_text="Approve ask=yes pick for $astage: $aname ($aagent/${amodel:-default})?"
    if [[ -n $anote ]]; then q_text="$q_text $anote"; fi
    q_text="$q_text Answer with agent-answer $ID to launch."
    qinfo=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" question-state "$ROOT" "$ID") || qinfo='{"inbox_lines":0}'
    wait_inbox=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.loads(sys.argv[1]).get("inbox_lines") or 0)' "$qinfo")
    printf '%s\n' "$q_text" | safe_write "$ID.ask" || true
    qinfo=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" question-state "$ROOT" "$ID") || qinfo='{"ask_mtime":0}'
    wait_ask_mtime=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.loads(sys.argv[1]).get("ask_mtime") or 0)' "$qinfo")
    p_stage "$astage" held --agent "${aagent:-__NULL__}" --model "${amodel:-__NULL__}" --account "${aacct:-__NULL__}" --started now --ended __NULL__ --edge ask-route --question "$q_text" --state held
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" held "$q_text" || true
    while true; do
        sleep "$POLL_S"
        cur_q=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" question-state "$ROOT" "$ID") || cur_q='{"unanswered":false}'
        cur_unans=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print("1" if json.loads(sys.argv[1]).get("unanswered") else "0")' "$cur_q")
        cur_inbox=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.loads(sys.argv[1]).get("inbox_lines") or 0)' "$cur_q")
        cur_ans_mtime=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.loads(sys.argv[1]).get("answer_mtime") or 0)' "$cur_q")
        if [[ $cur_unans == 0 || $cur_inbox -gt $wait_inbox ]] || [[ $cur_ans_mtime -ge $wait_ask_mtime && $cur_ans_mtime -gt 0 ]]; then
            break
        fi
    done
    if [[ -e "$ROOT/build/logs/$ID.ask" ]]; then
        "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID.ask" >/dev/null 2>&1 || true
    fi
    ans_text=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" read-answer "$ROOT" "$ID" "$wait_inbox" 2>/dev/null) || ans_text=""
    ans_word=$(printf '%s' "$ans_text" | tr '[:upper:]' '[:lower:]' | awk '{print $1}')
    case "$ans_word" in
        no|deny|reject|cancel|abort)
            return 1
            ;;
    esac
    p_stage "$astage" running --agent "${aagent:-__NULL__}" --model "${amodel:-__NULL__}" --account "${aacct:-__NULL__}" --edge approved-ask --question __NULL__ --state running
    return 0
}

finish() {
    if [[ ${REVIEW_ACTIVE:-0} == 1 ]]; then "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" review-end "$ID" cap "${VERDICT:-none}" || true; REVIEW_ACTIVE=0; fi
    if [[ -n ${TIMER_PID:-} ]]; then kill "$TIMER_PID" 2>/dev/null || true; wait "$TIMER_PID" 2>/dev/null || true; TIMER_PID=; fi
    if [[ -n ${TEST_PID:-} ]]; then kill "$TEST_PID" 2>/dev/null || true; wait "$TEST_PID" 2>/dev/null || true; TEST_PID=; fi
    if [[ -n ${CODER_PID:-} ]]; then kill "$CODER_PID" 2>/dev/null || true; wait "$CODER_PID" 2>/dev/null || true; CODER_PID=; fi
    local unanswered=0 undo_flag=0 is_ready=0 qjson
    if [[ ${CHAIN_OUTCOME:-} == ready ]]; then is_ready=1; fi
    if [[ $is_ready == 1 && -e "$ROOT/build/logs/$ID.ask" ]]; then
        qjson=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" question-state "$ROOT" "$ID" 2>/dev/null) || qjson='{}'
        if "$AGENT_KIT_PYTHON" -c 'import json,sys; sys.exit(0 if json.loads(sys.argv[1]).get("unanswered") else 1)' "$qjson" 2>/dev/null; then
            unanswered=1
        fi
    fi
    if [[ -n $REBASE_UNDO && ( $is_ready == 0 || $unanswered == 1 ) ]]; then
        rebase_undo
        undo_flag=1
    fi
    if chain_transition "$(printf '{"id":%s,"stage":"final","event":"finalize","pending_state":%s,"ready":%s,"unanswered_question":%s,"rebase_undo":%s,"rebase_files":%s}' "$(json_string "$ID")" "$(json_string "$STATE")" "$([[ $is_ready == 1 ]] && echo true || echo false)" "$([[ $unanswered == 1 ]] && echo true || echo false)" "$([[ $undo_flag == 1 ]] && echo true || echo false)" "$(json_string "${REBASE_FILES:-}")")"; then
        STATE=$TR_STATE
        [[ $TR_EDGE == ready ]] && is_ready=1 || is_ready=0
    fi
    if [[ -n ${REBASE_TIMING_START:-} ]]; then rebase_timing_done "${REBASE_TIMING_NOTE:-failed}"; fi
    local state_reason=$STATE; [[ $is_ready == 1 ]] && state_reason=__NULL__
    local test_label=${TEST_VERDICT:-}
    case ${TEST_ERROR:-} in *"(nostart:"*) test_label=nostart ;; esac
    p_top --state "$STATE" --reason "$state_reason" --fix-rounds "${FIX_ROUNDS:-0}" --tree "${CURRENT_TREE_HASH:-__NULL__}" --head "$(git -C "${WORKTREE:-$ROOT}" rev-parse HEAD 2>/dev/null || echo __NULL__)"
    safe_write "$ID.chain.log" < "$LOG" || true
    safe_write "$ID.chain-findings.txt" < "$FINDINGS" || true
    { printf '# Chain %s\n\nState: %s\nCoder: `%s`\nCoder exit: %s\nReviewer: `%s`\nVerdict: %s\n' "$ID" "$STATE" "$CODER_CMD" "$CODER_EXIT" "$REVIEW_CMD" "$VERDICT"; if [[ -n $REBASE_NOTE ]]; then printf 'Rebase: %s\n' "$REBASE_NOTE"; fi; if [[ $NO_REVIEW == 1 ]]; then printf 'review: skipped (Lane: quick)\n'; fi; if [[ ${TEST_VERDICT:-} == skipped ]]; then if [[ ${PLAN_TEST_SKIP_EDGE:-} == size-S ]]; then printf 'tester: skipped (Size S, Risk low)\n'; else printf 'test: skipped (%s)\n' "${PLAN_TEST_SKIP_EDGE:-skipped}"; fi; elif [[ -n ${TEST_VERDICT:-} ]]; then printf 'Tester: `%s`\nTest verdict: %s\n' "${TEST_CMD:-none}" "$test_label"; fi; if [[ -n ${TESTER_ADDED:-} ]]; then printf 'Tester added: %s\n' "$TESTER_ADDED"; fi; if [[ $QUALITY_ENABLED == 1 ]]; then if [[ ${QUALITY_VERDICT:-} == skipped ]]; then printf 'quality: skipped (%s, %s changed lines)\n' "${QUALITY_SKIP_EDGE:-skipped}" "${QUALITY_DIFF:-0}"; elif [[ -n ${QUALITY_VERDICT:-} && ${QUALITY_VERDICT:-} != none ]]; then printf 'Quality verdict: %s\n' "$QUALITY_VERDICT"; fi; fi; printf '\n'; if [[ -s $PRIVATE/flaky ]]; then printf 'Flaky: '; paste -sd, "$PRIVATE/flaky" | sed 's/,/, /g'; fi; cat "$LOG"; "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" attempt-summary "$ID"; if [[ $QUALITY_ENABLED == 1 && -s $QUALITY_FINDINGS ]]; then printf '\nQuality findings:\n'; cat "$QUALITY_FINDINGS"; fi; printf '\nFindings:\n'; cat "$FINDINGS"; "$AGENT_KIT_PYTHON" "$LIB/review_levels.py" summary "$RLDIR" "$STATE"; printf '\nReviewer output:\n'; "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" read "$ID-review.out" 2>/dev/null || true; if [[ -n ${TEST_VERDICT:-} && ${TEST_VERDICT:-} != skipped ]]; then printf '\nTester output:\n'; "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" read "$ID-test.out" 2>/dev/null || true; fi; printf '\nFix round diff stat:\n'; cat "${FIX_STAT:-/dev/null}"; "$AGENT_KIT_PYTHON" "$LIB/pipeline.py" timing-table "$ID"; } | safe_write "$ID.chain.md" || true
    printf '%s chain %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$STATE" | safe_append "$ID.pm" || true
    level=warn; [[ $is_ready == 1 ]] && level=ok
    agent-notify "$ID chain $STATE" agent-chain --level "$level" >>"$LOG" 2>&1 || true
    safe_write "$ID.chain.log" < "$LOG" || true
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" finish "$ID" "$STATE"
    [[ $is_ready == 1 ]] && exit 0
    exit 6
}
