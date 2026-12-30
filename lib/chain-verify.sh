# agent-chain module: Verify stage and acceptance gate. Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
verify_setting() { # $1 = config key, $2 = default; a non-integer or missing value falls back
    local v; v=$(review_config "$1" 2>/dev/null) || v=
    [[ $v =~ ^[0-9]+$ ]] && { [[ $1 != verify.parallel || $v -ge 1 ]] || v=$2; } || v=$2
    echo "$v"
}
verify() {
    local verify_path=$PATH
    if [[ -f "$WORKTREE/bin/agent-kit" && -f "$WORKTREE/lib/config.py" ]]; then verify_path="$WORKTREE/bin:$PATH"; fi
    if [[ $1 == verify ]]; then : | safe_write "$ID.verify.log" || return 1; fi; rm -f "$PRIVATE/verify-detail"
    local reuse=0
    [[ ${RERUN:-0} == 1 ]] && reuse=1
    PATH="$verify_path" "$AGENT_KIT_PYTHON" "$LIB/verify.py" "$VERIFY_PAIRS" "$VERIFY_MIN" "$LOG" "${AGENT_CHAIN_VERIFY_SECONDS:-}" "$LIB/hostlock.py" "$ID" "$PRIVATE/flaky" "$1" "$LIB/chain_registry.py" "$LOCK_CLASS" "${AGENT_CHAIN_LOCK_WAIT_SECONDS:-$(( $(verify_setting verify.lock_wait_minutes 60) * 60 ))}" "$ROOT/build/logs/$ID.verify-pass.json" "$ROOT/build/logs/$ID.verify.log" "build/logs/$ID.verify.log" "$(verify_setting verify.parallel 3)" "$(verify_setting verify.retry_max_minutes 3)" "$(grep -qiE '^Verify-serial:[[:space:]]*yes' "$BRIEF" 2>/dev/null && echo yes || echo no)" "$LIB/verify_run.py" "$PRIVATE/verify-detail" "$reuse"
}

run_acceptance_gate() {
    local gate_start; gate_start=$(timing_now)
    if [[ ${CAP_CONTINUED:-0} == 1 ]]; then
        CAP_CONTINUED=0; echo 'Acceptance gate skipped: worker hit its cap; Verify judges the tree' >> "$LOG"; timing_add gate --zero --note skipped; return
    fi
    local reason GATE_WORKTREE=$WORKTREE
    # Workspace Owns are workspace-relative; the outside-Owns check only applies to a single repo.
    [[ $("$AGENT_KIT_PYTHON" -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' "$PRIVATE/repos.json" 2>/dev/null || echo 0) -eq 0 ]] || GATE_WORKTREE=""
    reason=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" acceptance-gate "$BRIEF" "$ROOT" "$ID" "$GATE_WORKTREE" "${GATE_WORKTREE:-$ROOT}" 2>>"$LOG")
    local rc=$?
    if [[ $rc -ne 0 ]]; then
        [[ -n $reason ]] || reason="acceptance gate error. Rule: Map report items 1-to-1 to brief Output items by ID/number or in order (wording may differ), each with concrete evidence (file path, line reference, or code span) and none marked not done."
        echo "Acceptance gate failed: $reason" >> "$LOG"
        timing_add gate --start "$gate_start" --note fail
        chain_transition "$(printf '{"stage":"gate","event":"result","passed":false,"reason":%s}' "$(json_string "$reason")")"
        p_stage code fail --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
        STATE=$TR_STATE
        finish
    fi
    timing_add gate --start "$gate_start" --note pass
}

run_verify_stage() { # $1 = phase (verify|verify-fix), $2 = snapshot_path, $3 = save_checkpoint_mode (optional)
    local vphase=$1 snap_path=$2 cp_mode=${3:-}
    p_stage verify running --started now --ended __NULL__ --inc-attempt --edge "${VERIFY_EDGE:-__NULL__}" --state running
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" "$vphase" || true
    if "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" read "$ID.verify-fail.txt" > "$PRIVATE/verify-fail.prev" 2>/dev/null; then "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID.verify-fail.txt" >/dev/null 2>&1 || true; else rm -f "$PRIVATE/verify-fail.prev"; fi
    FAILED=$(verify "$vphase"); VERIFY_STATUS=$?
    local vdetail=""
    [[ ! -s $PRIVATE/verify-detail ]] || vdetail=$(cat "$PRIVATE/verify-detail")
    if ! safe_write "$ID.chain.log" < "$LOG"; then
        chain_transition '{"stage":"verify","event":"result","status":0,"infra_error":"cannot save Verify evidence"}'
        p_stage verify fail --ended now
        STATE=$TR_STATE
        finish
    fi
    if [[ -n $cp_mode ]]; then
        ENTRY_BASE=$WORKSPACE_BASE
        if [[ -z $ENTRY_BASE ]] && ! ENTRY_BASE=$(agent-kit config repo.base_branch); then
            chain_transition '{"stage":"verify","event":"result","status":0,"infra_error":"cannot read base branch"}'
            p_stage verify fail --ended now
            STATE=$TR_STATE
            finish
        fi
        local actual_mode=$cp_mode
        [[ $VERIFY_STATUS == 0 ]] || actual_mode=failed-checkpoint
        if ! tree "$snap_path" "$actual_mode"; then
            chain_transition "$(printf '{"stage":"verify","event":"result","status":%s,"phase":%s,"failed":%s,"detail":%s,"infra_error":"cannot save review state"}' "$VERIFY_STATUS" "$(json_string "$vphase")" "$(json_string "$FAILED")" "$(json_string "$vdetail")")"
            p_stage verify fail --ended now
            STATE=$TR_STATE
            finish
        fi
    else
        if ! tree "$snap_path"; then
            chain_transition '{"stage":"verify","event":"result","status":0,"infra_error":"cannot save review state"}'
            p_stage verify fail --ended now
            STATE=$TR_STATE
            finish
        fi
    fi
    CURRENT_TREE_HASH=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tree-hash "$snap_path") || CURRENT_TREE_HASH=
    chain_transition "$(printf '{"stage":"verify","event":"result","status":%s,"phase":%s,"failed":%s,"detail":%s}' "$VERIFY_STATUS" "$(json_string "$vphase")" "$(json_string "$FAILED")" "$(json_string "$vdetail")")"
    if [[ $TR_TERMINAL == 1 ]]; then
        # The fix worker and the PM see the same failing test lines the report names.
        p_stage verify fail --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
        STATE=$TR_STATE
        finish
    fi
    if [[ -z $cp_mode ]]; then
        if ! refresh_checkpoint "$snap_path" verified verify "$FIX_ROUNDS" "$PREV_FINDINGS_COUNT"; then
            chain_transition '{"stage":"verify","event":"result","status":0,"infra_error":"cannot save review state"}'
            STATE=$TR_STATE
            finish
        fi
    fi
    p_stage verify pass --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
}
