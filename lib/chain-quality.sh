# agent-chain module: quality gate (tier 1 and quality stage). Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
# Log the fallback diff base once per chain.
# Arguments: $1 = base branch.
quality_base_note() {
    local branch=${1:-} out note
    [[ -n $branch ]] || return 0
    out=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" diff-base "$WORKTREE" "$branch" "" 0 1 2>/dev/null) || return 0
    note=$(printf '%s\n' "$out" | sed -n '2p')
    [[ -n $note && ${QUALITY_BASE_NOTE:-} != "$note" ]] || return 0
    QUALITY_BASE_NOTE=$note
    [[ ! -f $LOG ]] || printf '%s\n' "$note" >> "$LOG"
    return 0
}
run_tier1() { # tier 1 gate: findings -> QUALITY_FINDINGS, BLOCK lines -> $PRIVATE/tier1.block; sets QUALITY_DIFF_T1
    local t1_json
    quality_base_note "$(resolve_base_branch)"
    t1_json=$("$AGENT_KIT_PYTHON" "$LIB/quality.py" tier1 "$ROOT" "$WORKTREE" "$(resolve_base_branch)" 2>"$PRIVATE/tier1.err") || { cat "$PRIVATE/tier1.err" >> "$LOG"; QUALITY_T1_CAUSE=$(head -1 "$PRIVATE/tier1.err" | cut -c1-200); return 1; }
    printf '%s' "$t1_json" > "$PRIVATE/tier1.json"
    : > "$PRIVATE/tier1.block"
    "$AGENT_KIT_PYTHON" - "$PRIVATE/tier1.json" "$QUALITY_FINDINGS" "$PRIVATE/tier1.block" <<'PYT1' || true
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    data = json.load(f)
with open(sys.argv[2], 'a', encoding='utf-8') as q, open(sys.argv[3], 'w', encoding='utf-8') as block:
    for item in data.get('findings', []):
        line = str(item.get('text') or '')
        if not line:
            continue
        q.write(line + '\n')
        if item.get('level') == 'BLOCK':
            block.write(line + '\n')
PYT1
    QUALITY_DIFF_T1=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("changed_lines", 0))' "$PRIVATE/tier1.json" 2>/dev/null) || QUALITY_DIFF_T1=0
}

# Parse the quality output; sets q_verdict and returns non-zero when it yields no verdict.
quality_parse_result() {
    local q_parse_rc=0
    q_verdict=
    [[ -f $ROOT/$QUALITY_OUT ]] || return 1
    "$AGENT_KIT_PYTHON" - "$LIB" "$ROOT" "$ID" "$PRIVATE/quality.parsed.json" "$QUALITY_BLOCK_FILE" "$PRIVATE/quality-lines" <<'PYQPARSE' || q_parse_rc=$?
import json, os, sys
sys.path.insert(0, sys.argv[1])
import quality
path = os.path.join(sys.argv[2], 'build', 'logs', sys.argv[3] + '-quality.out')
with open(path, encoding='utf-8', errors='replace') as f:
    parsed = quality.parse_quality_output(f.read())
with open(sys.argv[4], 'w', encoding='utf-8') as f:
    json.dump(parsed, f)
with open(sys.argv[5], 'w', encoding='utf-8') as block, open(sys.argv[6], 'w', encoding='utf-8') as lines:
    for level in ('BLOCK', 'SHOULD', 'NOTE'):
        for line in parsed[level]:
            lines.write(line + '\n')
            if level == 'BLOCK':
                block.write(line + '\n')
PYQPARSE
    [[ $q_parse_rc -eq 0 ]] || return 1
    q_verdict=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("verdict") or "")' "$PRIVATE/quality.parsed.json" 2>/dev/null) || q_verdict=""
    [[ -n $q_verdict && $q_verdict != MISSING ]]
}

run_quality() { # $1 = measured changed lines
    local q_diff=$1 q_pick_json q_checklist q_base_branch q_tpl_err q_block_count q_not_family
    local Q_TOOL= Q_MODEL= Q_ACCOUNT= Q_SPEC= Q_NAME= Q_ASK=0 Q_NOTE=
    local q_retry=0 q_exclude= q_no_verdict=0 q_verdict=
    QUALITY_ERROR=
    QUALITY_VERDICT=none
    q_not_family=${CUR_CODER_FAMILY:-}
    if [[ -z $q_not_family && -n ${CUR_CODER_TOOL:-} ]]; then
        q_not_family=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" coder-family "$CUR_CODER_TOOL" "${CUR_CODER_MODEL:-}" "${PROVIDER:-}" 2>/dev/null) || q_not_family=""
    fi
    while true; do
        local -a q_pick_cmd
        q_pick_cmd=("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" pick-route review "$BRIEF_SIZE" "$BRIEF_RISK" "$ID-quality")
        if [[ -n $q_not_family ]]; then q_pick_cmd+=(--not-family "$q_not_family"); fi
        if [[ -n $q_exclude ]]; then q_pick_cmd+=(--exclude "$q_exclude"); fi
        q_pick_json=$("${q_pick_cmd[@]}" 2>>"$LOG") || q_pick_json=""
        if [[ -z $q_pick_json ]]; then
            local q_cause=no-route
            [[ $q_retry == 1 ]] && q_cause=no-verdict
            chain_transition "$(printf '{"stage":"quality","event":"error","cause":%s,"id":%s}' "$(json_string "$q_cause")" "$(json_string "$ID")")"
            QUALITY_ERROR=$TR_STATE
            p_stage quality fail --ended now --edge "$TR_EDGE" --diff-lines "$q_diff"
            return 1
        fi
        eval "$("$AGENT_KIT_PYTHON" - "$q_pick_json" "$PRIVATE/quality.argv.json" <<'PYPICKQ'
import json, shlex, sys
pick = json.loads(sys.argv[1])
with open(sys.argv[2], 'w', encoding='utf-8') as f:
    json.dump(pick['argv'], f)
print('Q_TOOL=' + shlex.quote(pick['tool']))
print('Q_MODEL=' + shlex.quote(pick['id']))
print('Q_ACCOUNT=' + shlex.quote(pick['account']))
print('Q_SPEC=' + shlex.quote(pick['spec']))
print('Q_NAME=' + shlex.quote(pick['name']))
print('Q_ASK=' + ('1' if pick.get('ask') else '0'))
print('Q_NOTE=' + shlex.quote(pick.get('note') or ''))
PYPICKQ
)"
        if [[ $Q_ASK == 1 ]]; then
            if ! wait_for_ask_approval quality "$Q_TOOL" "$Q_MODEL" "$Q_ACCOUNT" "$Q_NAME" "$Q_NOTE"; then
                chain_transition '{"stage":"quality","event":"error","cause":"ask-declined"}'
                QUALITY_ERROR=$TR_STATE
                p_stage quality fail --ended now --edge "$TR_EDGE" --diff-lines "$q_diff"
                return 1
            fi
        fi
        if [[ $REPLACE == 1 || $RERUN == 1 ]]; then
            q_base_branch=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("base_branch") or "")' "$PRIVATE/entry.json" 2>/dev/null) || q_base_branch=""
            [[ -n $q_base_branch ]] || q_base_branch=$(resolve_base_branch)
        elif [[ -n $WORKSPACE_BASE ]]; then q_base_branch=$WORKSPACE_BASE
        else q_base_branch=$ENTRY_BASE; fi
        [[ -n $q_base_branch ]] || q_base_branch=$(resolve_base_branch)
        q_checklist=$(mktemp "${TMPDIR:-/tmp}/agent-chain.qcheck.XXXXXX") || { chain_transition '{"stage":"quality","event":"error","cause":"checklist-error"}'; QUALITY_ERROR=$TR_STATE; p_stage quality fail --ended now --edge "$TR_EDGE" --diff-lines "$q_diff"; return 1; }
        if ! "$AGENT_KIT_PYTHON" "$LIB/quality.py" checklist "$ROOT" > "$q_checklist" 2>>"$LOG"; then
            rm -f "$q_checklist"
            chain_transition '{"stage":"quality","event":"error","cause":"checklist-error"}'
            QUALITY_ERROR=$TR_STATE
            p_stage quality fail --ended now --edge "$TR_EDGE" --diff-lines "$q_diff"
            return 1
        fi
        "$AGENT_KIT_PYTHON" - "${ID}" "$BRIEF_PROMPT" "$q_base_branch" "$WORKTREE" "$q_checklist" "$PRIVATE/quality.ctx.json" <<'PYQCTX'
import json, sys
with open(sys.argv[5], encoding='utf-8') as f:
    checklist = f.read()
ctx = {'id': sys.argv[1], 'brief': sys.argv[2], 'base': sys.argv[3], 'worktree': sys.argv[4],
       'checklist': checklist}
with open(sys.argv[6], 'w', encoding='utf-8') as f:
    json.dump(ctx, f)
PYQCTX
        rm -f "$q_checklist"
        if ! render_and_save_prompt quality "$PRIVATE/quality.prompt" "$PRIVATE/quality.ctx.json"; then
            chain_transition "$(printf '{"stage":"quality","event":"error","cause":"template-error","detail":%s}' "$(json_string "$TPL_ERR")")"
            QUALITY_ERROR=$TR_STATE
            p_stage quality fail --ended now --edge "$TR_EDGE" --diff-lines "$q_diff"
            return 1
        fi
        if [[ -e $ROOT/$QUALITY_OUT || -L $ROOT/$QUALITY_OUT ]]; then
            "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID-quality.out" >/dev/null 2>&1 || true
        fi
        p_stage quality running --agent "${Q_TOOL:-__NULL__}" --model "${Q_MODEL:-__NULL__}" --account "${Q_ACCOUNT:-__NULL__}" --started now --ended __NULL__ --inc-attempt --edge __NULL__ --tree "${CURRENT_TREE_HASH:-__NULL__}" --diff-lines "$q_diff"
        local -a QUALITY_ARGS
        QUALITY_ARGS=("$AGENT_KIT_PYTHON" -c 'import json,os,sys; argv=json.load(open(sys.argv[1],encoding="utf-8"))+[open(sys.argv[2],encoding="utf-8").read()]; os.execvp(argv[0], argv)' "$PRIVATE/quality.argv.json" "$PRIVATE/quality.prompt")
        "${QUALITY_ARGS[@]}" >>"$LOG" 2>&1 || true
        if ! check_tree; then
            chain_transition '{"stage":"quality","event":"error","cause":"tree-changed"}'
            QUALITY_ERROR=$TR_STATE
            p_stage quality fail --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}" --diff-lines "$q_diff"
            return 1
        fi
        q_no_verdict=0
        if ! quality_parse_result; then q_no_verdict=1; fi
        if [[ $q_no_verdict == 1 ]]; then
            if [[ $q_retry == 0 ]]; then
                q_retry=1
                q_exclude=$Q_NAME
                printf 'Quality route %s produced no verdict; retrying with next route\n' "$Q_NAME" >>"$LOG"
                continue
            fi
            chain_transition "$(printf '{"stage":"quality","event":"error","cause":"no-verdict","id":%s}' "$(json_string "$ID")")"
            QUALITY_ERROR=$TR_STATE
            p_stage quality fail --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}" --diff-lines "$q_diff"
            return 1
        fi
        if [[ -s $PRIVATE/quality-lines ]]; then cat "$PRIVATE/quality-lines" >> "$QUALITY_FINDINGS"; fi
        q_block_count=$(wc -l < "$QUALITY_BLOCK_FILE" | tr -d ' ')
        chain_transition "$(printf '{"stage":"quality","event":"result","verdict":%s,"block_count":%s}' "$(json_string "$q_verdict")" "$q_block_count")"
        if [[ $TR_EDGE == quality-block ]]; then
            QUALITY_VERDICT=FIX
            p_stage quality fail --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}" --diff-lines "$q_diff"
        else
            QUALITY_VERDICT=PASS
            record_stage_tree quality "$PRIVATE/verified.json" >/dev/null || true
            p_stage quality pass --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}" --diff-lines "$q_diff"
        fi
        return 0
    done
}
