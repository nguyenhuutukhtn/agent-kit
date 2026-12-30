# agent-chain module: coder runs and fix-round routing. Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
# Fingerprint of the working tree (tracked diff plus untracked files, build/logs ignored): did a worker change anything?
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
tree_fingerprint() {
    "$AGENT_KIT_PYTHON" - "$PRIVATE/repos.json" "${WORKTREE:-.}" <<'PYFP'
import hashlib, json, os, subprocess, sys
try: repos = [r['worktree'] for r in json.load(open(sys.argv[1]))]
except (OSError, ValueError, KeyError, TypeError): repos = []
h = hashlib.sha1()
for wt in repos or [sys.argv[2]]:
    ex = ['--', '.', ':(exclude)build/logs']
    h.update(subprocess.run(['git', '-C', wt, 'diff', 'HEAD'] + ex, capture_output=True).stdout)
    for name in sorted(subprocess.run(['git', '-C', wt, 'ls-files', '-o', '--exclude-standard', '-z'] + ex, capture_output=True).stdout.split(b'\0')):
        if not name: continue
        h.update(name)
        try: h.update(open(os.path.join(wt, os.fsdecode(name)), 'rb').read())
        except OSError: pass
print(h.hexdigest())
PYFP
}
# A worker killed by its cap (124) that changed the tree since $1 (a fingerprint) goes on to Verify.
cap_continue() {
    [[ $(tree_fingerprint) != "$1" ]] || return 1
    echo "Worker hit its cap (exit 124) with a changed tree; continuing to Verify" >> "$LOG"
    CAP_CONTINUED=1
}
# One question-state call per poll; prints shell-safe assignments read by eval.
poll_question_state() {
    local out
    out=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" question-state "$ROOT" "$ID" --shell) || out="QS_UNANSWERED=0; QS_QUESTION=''; QS_ASK_MTIME=0; QS_ANSWER_MTIME=0; QS_INBOX_LINES=0"
    eval "$out"
}
# Run a coder command JSON file with HELD question monitoring and post-exit answer resume.
run_coder_with_held() { # $1 = cmd json path, $2 = phase name (coding|fix), $3 = edge (optional), $4 = clear_stale_ask (1|0)
    local cmd_json=$1 phase_name=$2 stage_edge=${3:-__NULL__} clear_ask=${4:-0}
    local question_resumes=0 cap_seconds
    cap_seconds=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" question-wait-cap 2>/dev/null) || cap_seconds=1800
    [[ $cap_seconds =~ ^[0-9]+$ ]] || cap_seconds=1800
    if [[ $clear_ask == 1 ]]; then
        "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID.ask" >/dev/null 2>&1 || true
        "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID.answer" >/dev/null 2>&1 || true
    fi
    p_stage code running --agent "$CUR_CODER_TOOL" --model "${CUR_CODER_MODEL:-__NULL__}" --account "${ACCOUNT:-__NULL__}" --started now --ended __NULL__ --inc-attempt --edge "$stage_edge" --question __NULL__ --state running --fix-rounds "$FIX_ROUNDS"
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" "$phase_name" || true
    local fp_before; fp_before=$(tree_fingerprint)
    CAP_CONTINUED=0
    while true; do
        local pre_answer_mtime=0 pre_inbox_lines=0
        if [[ -e "$ROOT/build/logs/$ID.answer" || -e "$ROOT/build/logs/$ID.inbox" ]]; then
            poll_question_state
            pre_answer_mtime=$QS_ANSWER_MTIME
            pre_inbox_lines=$QS_INBOX_LINES
        fi
        "$AGENT_KIT_PYTHON" -c 'import json,os,sys; argv=json.load(open(sys.argv[1])); os.execvp(argv[0], argv)' "$cmd_json" >>"$LOG" 2>&1 &
        CODER_PID=$!
        local is_held=0
        while kill -0 "$CODER_PID" 2>/dev/null; do
            if [[ $is_held == 1 || -e "$ROOT/build/logs/$ID.ask" ]]; then
                poll_question_state
                if [[ $QS_UNANSWERED == 1 && $is_held == 0 ]]; then
                    is_held=1
                    p_stage code held --edge question --question "$QS_QUESTION" --state held
                    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" held "$QS_QUESTION" || true
                elif [[ $QS_UNANSWERED == 0 && $is_held == 1 ]]; then
                    is_held=0
                    pre_answer_mtime=$QS_ANSWER_MTIME
                    pre_inbox_lines=$QS_INBOX_LINES
                    p_stage code running --edge resumed-answer --question __NULL__ --state running
                    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" "$phase_name" || true
                fi
            fi
            if [[ $is_held == 1 ]]; then sleep "$HELD_POLL_S"; else sleep "$POLL_S"; fi
        done
        wait "$CODER_PID"; CODER_EXIT=$?; CODER_PID=
        local post_answered=0
        if [[ $is_held == 0 && ! -e "$ROOT/build/logs/$ID.ask" && -e "$ROOT/build/logs/$ID.answer" ]]; then
            poll_question_state
            if [[ $QS_ANSWER_MTIME -gt $pre_answer_mtime ]]; then
                post_answered=1
            fi
        fi
        if [[ $is_held == 1 || $post_answered == 1 || -e "$ROOT/build/logs/$ID.ask" ]]; then
            local wait_inbox wait_ask_mtime answer_inbox
            poll_question_state
            wait_inbox=$QS_INBOX_LINES
            wait_ask_mtime=$QS_ASK_MTIME
            answer_inbox=$pre_inbox_lines
            if [[ $QS_UNANSWERED == 1 && $is_held == 0 ]]; then
                p_stage code held --edge question --question "$QS_QUESTION" --state held
                "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" held "$QS_QUESTION" || true
            fi
            if (( question_resumes >= 1 )); then
                p_stage code fail --ended now --edge open-question --question "$QS_QUESTION"
                STATE='NEEDS-PM: worker ended with an open question'
                finish
            fi
            if [[ $QS_UNANSWERED == 1 ]]; then
                answer_inbox=$wait_inbox
                local wait_started; wait_started=$(date +%s)
                while true; do
                    sleep "$HELD_POLL_S"
                    poll_question_state
                    if [[ $QS_UNANSWERED == 0 || $QS_INBOX_LINES -gt $wait_inbox ]] || [[ $QS_ANSWER_MTIME -ge $wait_ask_mtime && $QS_ANSWER_MTIME -gt 0 ]]; then
                        break
                    fi
                    if (( $(date +%s) - wait_started >= cap_seconds )); then
                        p_stage code fail --ended now --edge open-question --question "$QS_QUESTION"
                        STATE='NEEDS-PM: worker ended with an open question'
                        finish
                    fi
                done
            fi
            if [[ -e "$ROOT/build/logs/$ID.ask" ]]; then
                "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID.ask" >/dev/null 2>&1 || true
            fi
            local ans_text resume_prompt
            ans_text=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" read-answer "$ROOT" "$ID" "$answer_inbox" 2>/dev/null) || ans_text=""
            if [[ -e "$ROOT/build/logs/$ID.answer" ]]; then
                "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID.answer" >/dev/null 2>&1 || true
            fi
            resume_prompt="PM answered your question. Run agent-ask $ID --inbox to read the answer, then continue and finish the task."
            if [[ -n $ans_text ]]; then
                resume_prompt="$resume_prompt PM-ANSWER: $ans_text"
            fi
            "$AGENT_KIT_PYTHON" - "$LIB" "$ROOT" "$ID" "$resume_prompt" "$cmd_json" <<'PYRES'
import json, sys
sys.path.insert(0, sys.argv[1])
import pipeline
orig = json.load(open(sys.argv[5], encoding='utf-8'))
resumed = pipeline.build_resume_cmd(orig, sys.argv[2], sys.argv[3], sys.argv[4])
with open(sys.argv[5], 'w', encoding='utf-8') as f:
    json.dump(resumed, f)
PYRES
            question_resumes=$((question_resumes + 1))
            p_stage code running --agent "$CUR_CODER_TOOL" --model "${CUR_CODER_MODEL:-__NULL__}" --account "${ACCOUNT:-__NULL__}" --ended __NULL__ --inc-attempt --edge resumed-answer --question __NULL__ --state running
            "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" phase "$ID" "$phase_name" || true
            continue
        fi
        break
    done
    # A worker killed by its wall-clock cap after editing still gets judged by Verify; an unchanged tree stays a failure.
    if [[ $CODER_EXIT -eq 124 ]] && cap_continue "$fp_before"; then CODER_EXIT=0; fi
    return "$CODER_EXIT"
}


# The route resumes the coder. A deepcode start/resume failure there gets exactly one retry, and a
# final failure states the exit status and the reason instead of a bare "route failed".
failed_marker() { # $1 = .out byte offset, $2 = .log byte offset, both recorded before the attempt
    "$AGENT_KIT_PYTHON" - "$ROOT" "$ID" "$1" "$2" <<'PY'
import os, sys
root, ident = sys.argv[1], sys.argv[2]
offsets = {'.out': int(sys.argv[3]), '.log': int(sys.argv[4])}
found = ''
# Each file is scanned only from its own offset, so a marker already present before the attempt (an
# earlier chain run, or an earlier attempt) can never be read as this attempt's reason. A file that
# shrank was replaced by this attempt, so all of it belongs to the attempt.
for suffix in ('.out', '.log'):
    path = os.path.join(root, 'build', 'logs', ident + suffix)
    try:
        with open(path, 'rb') as handle:
            offset = offsets[suffix]
            if os.fstat(handle.fileno()).st_size < offset:
                offset = 0
            data = handle.read(1024 * 1024)
    except OSError:
        continue
    position = 0
    for raw in data.splitlines(keepends=True):
        start, end = position, position + len(raw)
        position = end
        # .out is rewritten rather than appended, so the offset can fall inside a fresh line; that line
        # belongs to this attempt. A line ending exactly at the offset does not.
        if not (start >= offset or start < offset < end):
            continue
        line = raw.decode('utf-8', 'replace')
        if line.startswith('FAILED: '):
            found = ' '.join(line[len('FAILED: '):].split())
    if found:
        break
print(found[:160])
PY
}

route_last_line() {
    "$AGENT_KIT_PYTHON" - "$1" <<'PY'
import sys
try:
    with open(sys.argv[1], encoding='utf-8', errors='replace') as handle:
        lines = [' '.join(line.split()) for line in handle.read().splitlines() if line.strip()]
except OSError:
    lines = []
print((lines[-1] if lines else 'no output')[:160])
PY
}

log_size() { # $1 = file name under build/logs; a missing file is size 0
    "$AGENT_KIT_PYTHON" - "$ROOT" "$1" <<'PY'
import os, sys
try:
    print(os.stat(os.path.join(sys.argv[1], 'build', 'logs', sys.argv[2])).st_size)
except OSError:
    print(0)
PY
}

route_attempt() { # $1 = file receiving this attempt's output
    ROUTE_OUT_OFFSET="$(log_size "$ID.out")" || ROUTE_OUT_OFFSET=0
    ROUTE_LOG_OFFSET="$(log_size "$ID.log")" || ROUTE_LOG_OFFSET=0
    agent-route "$ID" "build/logs/$ID.chain-findings.txt" --minutes "$FIX_MIN" >"$1" 2>&1
    local status=$?
    cat "$1" >>"$LOG"
    return "$status"
}

route_reason() {
    local reason
    reason="$(failed_marker "$ROUTE_OUT_OFFSET" "$ROUTE_LOG_OFFSET")" || reason=""
    if [[ -z $reason ]]; then reason="$(route_last_line "$PRIVATE/route.out")" || reason=''; fi
    [[ -n $reason ]] || reason='no output'
    printf '%s' "$reason"
}

prepare_fix_snapshot() {
    FIX_STAT=$(mktemp "${TMPDIR:-/tmp}/agent-chain.stat.XXXXXX") || { STATE='NEEDS-PM: fix snapshot failed'; finish; }
    FIX_INDEX=$(mktemp "${TMPDIR:-/tmp}/agent-chain.index.XXXXXX") || { STATE='NEEDS-PM: fix snapshot failed'; finish; }
    rm -f "$FIX_INDEX" || { STATE='NEEDS-PM: fix snapshot failed'; finish; }
    "$AGENT_KIT_PYTHON" - "$PRIVATE/repos.json" "$WORKTREE" "$FIX_INDEX" <<'PYFIX' || { STATE='NEEDS-PM: fix snapshot failed'; finish; }
import json,os,subprocess,sys
repos=json.load(open(sys.argv[1])); repos=repos or [{'worktree':sys.argv[2]}]
for i,r in enumerate(repos):
 index=sys.argv[3]+'.'+str(i)
 subprocess.run(['git','read-tree','HEAD'],cwd=r['worktree'],env=dict(os.environ,GIT_INDEX_FILE=index),check=True)
 subprocess.run(['git','add','-A'],cwd=r['worktree'],env=dict(os.environ,GIT_INDEX_FILE=index),check=True)
PYFIX
    if [[ -n ${RLDIR:-} && -s ${FINDINGS:-} ]]; then
        "$AGENT_KIT_PYTHON" "$LIB/review_levels.py" drop-picked "$RLDIR" "$FINDINGS" || true
    fi
}

finish_fix_snapshot() {
    "$AGENT_KIT_PYTHON" - "$PRIVATE/repos.json" "$WORKTREE" "$FIX_STAT" "$FIX_INDEX" <<'PYSTAT' || { STATE='NEEDS-PM: fix snapshot failed'; finish; }
import json,os,subprocess,sys
repos=json.load(open(sys.argv[1])); repos=repos or [{'worktree':sys.argv[2]}]
with open(sys.argv[3],'w') as out:
 for i,r in enumerate(repos):
  wt=r['worktree']; env=dict(os.environ,GIT_INDEX_FILE=sys.argv[4]+'.'+str(i))
  if len(repos)>1: print('## %s (%s)' % (r.get('repo','repo'),wt),file=out)
  subprocess.run(['git','diff','--stat'],cwd=wt,env=env,stdout=out,check=True)
PYSTAT
}

mark_entry_fix_started() {
    "$AGENT_KIT_PYTHON" - "$ID" "$FIX_ROUNDS" "$PREV_FINDINGS_COUNT" <<'PYFIXENTRY' || { STATE='NEEDS-PM: cannot save fix state'; finish; }
import json, os, sys, tempfile
directory = os.path.join(os.environ.get('AGENT_RUNS_DIR') or os.path.expanduser('~/.agent-runs'), 'chains')
path = os.path.join(directory, sys.argv[1] + '.entry')
with open(path, encoding='utf-8') as f: entry = json.load(f)
entry['fix_ran'] = True
entry['fix_rounds'] = int(sys.argv[2])
entry['last_review_findings_count'] = int(sys.argv[3])
fd, temp = tempfile.mkstemp(dir=directory, prefix='.entry-')
try:
    with os.fdopen(fd, 'w', encoding='utf-8') as f: json.dump(entry, f)
    os.replace(temp, path)
finally:
    if os.path.exists(temp): os.unlink(temp)
PYFIXENTRY
}

# Populate $FINDINGS using fix triage (in-scope SHOULD/NOTE or PM override) and record CUR_FINDINGS_COUNT.
pick_fix_findings() {
    local include_review=0 triage_counts picked_count block_count owns_json="[]"
    local -a quality_flags=()
    [[ $VERDICT == FIX ]] && include_review=1
    if [[ $QUALITY_MODE != off && ${QUALITY_VERDICT:-} == FIX ]]; then
        [[ ! -s $QUALITY_BLOCK_FILE ]] || quality_flags+=(--quality-block "$QUALITY_BLOCK_FILE")
        [[ ! -s $QUALITY_FINDINGS ]] || quality_flags+=(--quality-findings "$QUALITY_FINDINGS")
    fi
    if [[ -n ${BRIEF:-} && -f ${BRIEF:-} ]]; then
        owns_json=$("$AGENT_KIT_PYTHON" -c 'import json,sys; sys.path.insert(0,sys.argv[1]); from agentkit.brief.markdown import header_segment; from agentkit.brief.owns import owns_paths; text=open(sys.argv[2],encoding="utf-8",errors="replace").read(); print(json.dumps(owns_paths(header_segment(text,"Owns") or "")))' "$(dirname "$LIB")" "$BRIEF" 2>/dev/null) || owns_json="[]"
    fi
    : > "$FINDINGS"
    if ! triage_counts=$(chain_py fix_triage pick "$ROOT" "$ID" "$RLDIR" "$PRIVATE/repos.json" "$WORKTREE" "$(resolve_base_branch)" "${FIX_SCOPE:-in-scope}" "$FINDINGS" --include-review "$include_review" --owns-json "$owns_json" "${quality_flags[@]+"${quality_flags[@]}"}" 2>>"$LOG"); then
        p_stage join fail --ended now --edge route-error
        STATE='NEEDS-PM: fix-pick triage failed'; finish
    fi
    read -r picked_count block_count <<<"$triage_counts"
    CUR_FINDINGS_COUNT=${block_count:-0}
}

# Run escalated fix round 2 or 3 (round 3 escalates if a higher tier exists, else reuses round 2 coder).
run_escalated_fix_round() {
    local next_round=$((FIX_ROUNDS + 1)) esc_stderr="$PRIVATE/esc.err" esc_json="" esc_rc=1
    local cmd_file="$PRIVATE/fix${next_round}.cmd.json"
    if [[ $TEST_VERDICT != FAIL ]]; then
        if (( PREV_FINDINGS_COUNT > 0 && CUR_FINDINGS_COUNT >= PREV_FINDINGS_COUNT )); then
            STATE="NEEDS-PM: FIX findings did not decrease ($CUR_FINDINGS_COUNT vs $PREV_FINDINGS_COUNT)"
            finish
        fi
    fi
    ESC_ASK=0 ESC_NOTE="" ESC_ACCOUNT="" ESC_FAMILY="" ESC_TOOL="" ESC_MODEL="" ESC_NAME=""
    if [[ $AUTO_CODER == 1 ]]; then
        esc_json=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" pick-route coding "$BRIEF_SIZE" high "$ID" --escalate-tool "$CUR_CODER_TOOL" --escalate-model "$CUR_CODER_MODEL" --escalate-name "${CUR_CODER_NAME:-}" 2>"$esc_stderr"); esc_rc=$?
    else
        esc_json=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" escalate "$CUR_CODER_TOOL" "$CUR_CODER_MODEL" "$PROVIDER" "$FIX_MIN" "$ID" 2>"$esc_stderr"); esc_rc=$?
    fi
    if [[ $esc_rc -eq 0 && -n $esc_json ]]; then
        eval "$(chain_py fix_triage escalation-vars "$esc_json")" || { STATE='NEEDS-PM: invalid escalation pick'; finish; }
        if [[ $ESC_ASK == 1 ]]; then
            if ! wait_for_ask_approval code "$ESC_TOOL" "$ESC_MODEL" "$ESC_ACCOUNT" "$ESC_NAME" "$ESC_NOTE"; then
                p_stage code fail --ended now --edge ask-declined
                STATE='NEEDS-PM: route pick declined for code'
                finish
            fi
        fi
        CUR_CODER_TOOL=$ESC_TOOL
        CUR_CODER_MODEL=$ESC_MODEL
        CUR_CODER_NAME=$ESC_NAME
        [[ -z $ESC_ACCOUNT ]] || ACCOUNT=$ESC_ACCOUNT
        [[ -z $ESC_FAMILY ]] || CUR_CODER_FAMILY=$ESC_FAMILY
        echo "Escalating round $next_round coder to $ESC_NAME ($ESC_TOOL/$ESC_MODEL)" >> "$LOG"
        chain_py fix_triage build-fix-command "$esc_json" "$PRIVATE/fix.prompt" "$cmd_file" --save-base "$PRIVATE/esc.argv.json" || { STATE='NEEDS-PM: cannot build escalated fix command'; finish; }
    elif (( next_round <= 2 )); then
        STATE='NEEDS-PM: no higher coder available for round 2'
        finish
    else
        echo "Continuing round $next_round with current coder ($CUR_CODER_TOOL/$CUR_CODER_MODEL)" >> "$LOG"
        if [[ -f $PRIVATE/esc.argv.json ]]; then
            chain_py fix_triage build-fix-command "$PRIVATE/esc.argv.json" "$PRIVATE/fix.prompt" "$cmd_file" --from-argv || { STATE='NEEDS-PM: cannot build round 3 fix command'; finish; }
        elif [[ -f $PRIVATE/coder.base.json ]]; then
            chain_py fix_triage build-fix-command "$PRIVATE/coder.base.json" "$PRIVATE/fix.prompt" "$cmd_file" --from-argv || { STATE='NEEDS-PM: cannot build round 3 fix command'; finish; }
        elif [[ -f $PRIVATE/coder.cmd.json ]]; then
            chain_py fix_triage build-fix-command "$PRIVATE/coder.cmd.json" "$PRIVATE/fix.prompt" "$cmd_file" --resume "$ROOT" "$ID" || { STATE='NEEDS-PM: cannot build round 3 fix command'; finish; }
        else
            STATE="NEEDS-PM: no coder available for round $next_round"
            finish
        fi
    fi
    FIX_ROUNDS=$next_round
    PREV_FINDINGS_COUNT=$CUR_FINDINGS_COUNT
    prepare_fix_snapshot
    mark_entry_fix_started
    if [[ $TEST_VERDICT == FAIL ]]; then FORCE_RETEST=1; fi
    run_coder_with_held "$cmd_file" fix "fix-round-${next_round}-escalated" 0
    if [[ $CODER_EXIT -ne 0 ]]; then
        p_stage code fail --ended now --edge "fix-round-${next_round}-failed"
        STATE="NEEDS-PM: escalated coder exit $CODER_EXIT"; finish
    fi
    run_acceptance_gate
    p_stage code pass --ended now --edge "fix-round-${next_round}-escalated"
    finish_fix_snapshot
    VERIFY_EDGE="fix-round-${next_round}"
    run_verify_stage verify-fix "$PRIVATE/postfix.json"
    cp "$PRIVATE/postfix.json" "$PRIVATE/verified.json" || { STATE='NEEDS-PM: cannot read tree'; finish; }
    RUN_FORK_STAGE=1
    RUN_JOIN_STAGE=1
}
