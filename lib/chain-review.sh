# agent-chain module: review stage. Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
# Run the chain review stage for the active task: resolve the reviewer route and base commit,
# compute the deterministic impact list, render and run the review prompt (with timeout resume
# and provider-down retry), verify the worktree stayed clean, and record the stage verdict.
# Globals:
#   ID, ROOT, WORKTREE, PRIVATE, LIB, LOG, OUT, BRIEF, MULTI, REVIEWER, AUTO_REVIEWER, REPLACE,
#   RERUN, WORKSPACE_BASE, ENTRY_BASE, REBASE_REF, EFFORT, REVIEW_TARGET, REVIEW_MIN, DECISIONS,
#   CURRENT_TREE_HASH (read); REVIEW_ERROR, REVIEW_TREE_ERROR, VERDICT, BASE_BRANCH, BASE,
#   IMPACT_TEXT, IMPACT_PROMPT_FILE (written).
# Arguments:
#   None.
# Outputs:
#   Writes $ID.impact.md, $PRIVATE/impact.prompt, $PRIVATE/review.ctx.json, $PRIVATE/review.prompt
#   (and $ID-review.diff for file-tool reviewers); appends reviewer logs to $LOG.
# Returns:
#   0 when a PASS or FIX verdict is recorded; 1 on route, base, template, tree, or verdict errors.
run_review() {
REVIEW_ERROR=
REVIEW_TREE_ERROR=
VERDICT=none
local r_use_pick=0 r_pick_json="" r_pick_ask=0 r_pick_name="" r_pick_note="" r_pick_min=""
local review_min_default=$REVIEW_MIN
local r_tried="" r_review_retry=0 r_first_error=""
local -a r_excluded
r_excluded=()
# Print this run's PASS/FIX verdict when its result file exists.
verdict() { [[ -f $OUT ]] && "$AGENT_KIT_PYTHON" "$LIB/quality.py" verdict PASS,FIX "$OUT"; }
# Close the active review attempt as verdict when a result file holds one.
close_review_if_verdict() {
    VERDICT=$(verdict); VERDICT=${VERDICT:-none}
    if [[ $VERDICT != none && ${REVIEW_ACTIVE:-0} == 1 ]]; then
        "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" review-end "$ID" verdict "$VERDICT" || true
        REVIEW_ACTIVE=0
        if [[ -n ${TIMER_PID:-} ]]; then kill "$TIMER_PID" 2>/dev/null || true; wait "$TIMER_PID" 2>/dev/null || true; TIMER_PID=; fi
    fi
}
# Check the tree guard after a reviewer launch, keeping its two error messages.
review_check_tree() {
    check_tree; local ts=$?
    if [[ $ts -eq 2 ]]; then
        chain_transition '{"stage":"review","event":"error","cause":"tree-changed","detail":"cannot read tree"}'
        REVIEW_TREE_ERROR=$TR_STATE
        return 1
    fi
    if [[ $ts -ne 0 ]]; then
        chain_transition '{"stage":"review","event":"error","cause":"tree-changed","detail":"changed"}'
        REVIEW_TREE_ERROR=$TR_STATE
        return 1
    fi
    return 0
}
# Read the reviewer provider from its run record and probe provider health.
review_provider_status() {
    REVIEW_PROVIDER=$("$AGENT_KIT_PYTHON" - "${AGENT_RUNS_DIR:-$HOME/.agent-runs}/$ID-review.run.json" <<'PYPROVIDER'
import json, sys
try:
    with open(sys.argv[1]) as f: print(json.load(f).get("provider") or "default")
except (OSError, ValueError, AttributeError): print("default")
PYPROVIDER
)
    if "$AGENT_KIT_PYTHON" "$LIB/provider.py" status --name "$REVIEW_PROVIDER"; then REVIEW_DOWN=0; else REVIEW_DOWN=$?; fi
}
if [[ $REPLACE == 1 || $RERUN == 1 ]]; then BASE_BRANCH=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["base_branch"])' "$PRIVATE/entry.json") || { chain_transition '{"stage":"review","event":"error","cause":"cannot-read-base"}'; REVIEW_ERROR=$TR_STATE; p_stage review fail --ended now --edge "$TR_EDGE"; return 1; }; elif [[ -n $WORKSPACE_BASE ]]; then BASE_BRANCH=$WORKSPACE_BASE; else BASE_BRANCH=$ENTRY_BASE; fi
DIFF_BASE_OUT=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" diff-base "$WORKTREE" "$BASE_BRANCH" "${REBASE_REF:-}" "$([[ ${TEST_HELD_HARNESS:-0} == 1 ]] && echo 1 || echo 0)" 0 2>"$PRIVATE/diff-base.err") || {
    chain_transition '{"stage":"review","event":"error","cause":"cannot-determine-base"}'
    REVIEW_ERROR=$TR_STATE
    p_stage review fail --ended now --edge "$TR_EDGE"
    return 1
}
BASE=$(printf '%s\n' "$DIFF_BASE_OUT" | sed -n '1p')
DIFF_BASE_NOTE=$(printf '%s\n' "$DIFF_BASE_OUT" | sed -n '2p')
[[ -z $DIFF_BASE_NOTE ]] || printf '%s\n' "$DIFF_BASE_NOTE" >> "$LOG"
# Compute the deterministic impact list before launching the reviewer, failing open so an impact
# error never blocks a review run.
# Arguments:
#   None (reads ROOT, BASE_BRANCH, WORKTREE, PRIVATE, LIB, ID, LOG from run_review).
# Outputs:
#   Writes the full impact markdown to $ID.impact.md and the prompt block to $PRIVATE/impact.prompt;
#   sets IMPACT_TEXT and IMPACT_PROMPT_FILE; never exits non-zero.
IMPACT_TEXT=
IMPACT_PROMPT_FILE=$PRIVATE/impact.prompt
# Capture stderr to a file so its first line becomes the fail-open reason without polluting $LOG.
if IMPACT_TEXT=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" impact "$ROOT" "$BASE_BRANCH" "$WORKTREE" "$PRIVATE/repos.json" "$IMPACT_PROMPT_FILE" 2>"$PRIVATE/impact.err"); then
    :
else
    # Keep the unavailable banner single-line so it renders cleanly inside the review prompt.
    IMPACT_REASON=$(head -n 1 "$PRIVATE/impact.err" 2>/dev/null) || IMPACT_REASON=
    [[ -n $IMPACT_REASON ]] || IMPACT_REASON='impact failed'
    IMPACT_TEXT="Impact: unavailable ($IMPACT_REASON)"
    printf '%s\n' "$IMPACT_TEXT" > "$IMPACT_PROMPT_FILE"
fi
# Ignore safe_write errors so a failed log artifact write does not abort the review stage.
printf '%s\n' "$IMPACT_TEXT" | safe_write "$ID.impact.md" 2>>"$LOG" || true
DECISIONS_TEXT=""
if [[ -s $DECISIONS ]]; then
    DECISIONS_TEXT=$(printf '%s\n' "these are the user's signed decisions; do not propose against these"; cat "$DECISIONS")
fi
OUTSIDE_TEXT=""
[[ $MULTI == True || $("$AGENT_KIT_PYTHON" -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' "$PRIVATE/repos.json" 2>/dev/null || echo 0) -ne 0 ]] || OUTSIDE_TEXT=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" outside-owns "$BRIEF" "$WORKTREE" "$ID" 2>/dev/null | paste -sd, -) || OUTSIDE_TEXT=""
[[ -z $OUTSIDE_TEXT ]] || OUTSIDE_TEXT="Files changed outside Owns (the report's Outside Owns: line): $OUTSIDE_TEXT. Check each one is needed by the brief and correct."
if [[ -e $ROOT/build/logs/$ID-review.launch.log || -L $ROOT/build/logs/$ID-review.launch.log ]]; then
    "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID-review.launch.log" >/dev/null 2>&1 || true
fi
# Rotate the previous run's log through the supervisor helper so stale output is never read.
if ! "$AGENT_KIT_PYTHON" - "$(dirname "$LIB")" "$ROOT/build/logs/$ID-review.log" <<'PYROTATE'
import os, sys
sys.path.insert(0, sys.argv[1])
from agentkit.supervisor import logs
path = sys.argv[2]
directory = os.path.dirname(path) or "."
try:
    descriptor = os.open(directory, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
except FileNotFoundError:
    raise SystemExit(0)
try:
    logs._rotate_log(descriptor, os.path.basename(path))
finally:
    os.close(descriptor)
if os.path.lexists(path):
    raise SystemExit(1)
PYROTATE
then
    chain_transition '{"stage":"review","event":"error","cause":"cannot-rotate-log"}'
    REVIEW_ERROR=$TR_STATE
    p_stage review fail --ended now --edge "$TR_EDGE"
    return 1
fi
while true; do
REVIEW_MIN=$review_min_default
if [[ $AUTO_REVIEWER == 1 ]]; then
    local -a r_pick_cmd
    r_pick_cmd=("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" pick-route review "$BRIEF_SIZE" "$BRIEF_RISK" "$ID-review")
    if [[ $BRIEF_RISK == high && -n ${CUR_CODER_FAMILY:-} ]]; then
        r_pick_cmd+=(--not-family "$CUR_CODER_FAMILY")
    fi
    local r_ex
    for r_ex in ${r_excluded[@]+"${r_excluded[@]}"}; do r_pick_cmd+=(--exclude "$r_ex"); done
    r_pick_json=$("${r_pick_cmd[@]}" 2>>"$LOG") || r_pick_json=""
    if [[ -z $r_pick_json ]]; then
        chain_transition "$(printf '{"stage":"review","event":"error","cause":"no-route","quota_exhausted":%s,"tried":%s}' "$([[ $r_review_retry == 1 ]] && echo true || echo false)" "$(json_string "$r_tried")")"
        REVIEW_ERROR=$TR_STATE
        p_stage review fail --ended now --edge "$TR_EDGE"
        return 1
    fi
    eval "$("$AGENT_KIT_PYTHON" - "$r_pick_json" "$PRIVATE/review.argv.json" <<'PYPICKREV'
import json, shlex, sys
pick = json.loads(sys.argv[1])
with open(sys.argv[2], 'w', encoding='utf-8') as f:
    json.dump(pick['argv'], f)
print('REVIEWER_AGENT=' + shlex.quote(pick['tool']))
print('REVIEWER_MODEL=' + shlex.quote(pick['id']))
print('REVIEWER_ACCOUNT=' + shlex.quote(pick['account']))
print('REVIEWER=' + shlex.quote(pick['spec']))
print('r_pick_name=' + shlex.quote(pick['name']))
print('r_pick_ask=' + ('1' if pick.get('ask') else '0'))
print('r_pick_note=' + shlex.quote(pick.get('note') or ''))
print('r_pick_min=' + shlex.quote('' if pick.get('minutes') is None else str(pick['minutes'])))
PYPICKREV
)"
    r_use_pick=1
    if [[ -z $CLI_REVIEW_MIN && $CONFIG_CAP == 0 && -n $r_pick_min && $r_pick_min =~ ^[1-9][0-9]*$ ]]; then
        if (( r_pick_min > REVIEW_TARGET )); then REVIEW_MIN=$r_pick_min; fi
    fi
    if [[ $r_pick_ask == 1 ]]; then
        if ! wait_for_ask_approval review "$REVIEWER_AGENT" "$REVIEWER_MODEL" "$REVIEWER_ACCOUNT" "$r_pick_name" "$r_pick_note"; then
            chain_transition '{"stage":"review","event":"error","cause":"ask-declined"}'
            REVIEW_ERROR=$TR_STATE
            p_stage review fail --ended now --edge "$TR_EDGE"
            return 1
        fi
    fi
fi
REVIEW_SOURCE="review git diff $BASE and the untracked files in git status --short"
MULTI_SOURCE=
if [[ $MULTI == True ]]; then
    MULTI_SOURCE=$("$AGENT_KIT_PYTHON" - "$PRIVATE/repos.json" "$BASE_BRANCH" "$LIB" <<'PYREV' 2>>"$LOG"
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(sys.argv[3])))
from agentkit.chain.diffbase import resolve_diff_base
for r in json.load(open(sys.argv[1])):
 wt=r['worktree']; base, note = resolve_diff_base(wt, sys.argv[2])
 if note: print(note, file=sys.stderr)
 print('review worktree %s (%s), git diff %s and untracked files' % (wt,base,base))
PYREV
    ) || { chain_transition '{"stage":"review","event":"error","cause":"cannot-determine-base"}'; REVIEW_ERROR=$TR_STATE; p_stage review fail --ended now --edge "$TR_EDGE"; return 1; }
    REVIEW_SOURCE=$MULTI_SOURCE
elif [[ -n $WORKSPACE_BASE ]]; then printf -v REVIEW_WORKTREE '%q' "$WORKTREE"; REVIEW_SOURCE="in $REVIEW_WORKTREE, $REVIEW_SOURCE"; fi
if [[ $REVIEWER == agy:* || $REVIEWER == claude:* || $REVIEWER == opencode || $REVIEWER == opencode:* ]]; then
    if [[ $MULTI == True ]]; then
        "$AGENT_KIT_PYTHON" - "$PRIVATE/repos.json" "$BASE_BRANCH" "$LIB" <<'PYDIFF' 2>>"$LOG" | safe_write "$ID-review.diff" 2>>"$LOG" || { chain_transition '{"stage":"review","event":"error","cause":"cannot-write-diff"}'; REVIEW_ERROR=$TR_STATE; p_stage review fail --ended now --edge "$TR_EDGE"; return 1; }
import json, os, subprocess, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(sys.argv[3])))
from agentkit.chain.diffbase import resolve_diff_base
for r in json.load(open(sys.argv[1])):
 wt=r['worktree']; base, note = resolve_diff_base(wt, sys.argv[2])
 if note: print(note, file=sys.stderr)
 print('## %s (%s)' % (r['repo'],wt))
 sys.stdout.flush(); subprocess.run(['git','diff','--no-color','--no-ext-diff','--no-textconv',base],cwd=wt,check=True)
 print('\nUntracked files:'); subprocess.run(['git','ls-files','--others','--exclude-standard'],cwd=wt,check=True)
PYDIFF
    else
      ( cd "$WORKTREE" && git diff --no-color --no-ext-diff --no-textconv "$BASE" && printf '\nUntracked files:\n' && git ls-files --others --exclude-standard ) 2>>"$LOG" | safe_write "$ID-review.diff" 2>>"$LOG" || { chain_transition '{"stage":"review","event":"error","cause":"cannot-write-diff"}'; REVIEW_ERROR=$TR_STATE; p_stage review fail --ended now --edge "$TR_EDGE"; return 1; }
    fi
    printf -v REVIEW_DIFF '%q' "$ROOT/build/logs/$ID-review.diff"
    if [[ $MULTI == True ]]; then
        REVIEW_SOURCE="$MULTI_SOURCE"$'\n'"read $REVIEW_DIFF for the diff and untracked file list; use file tools to inspect files"
    else
        REVIEW_SOURCE="read $REVIEW_DIFF for the diff and untracked file list; use file tools to inspect files"
        if [[ -n $WORKSPACE_BASE ]]; then REVIEW_SOURCE="in $REVIEW_WORKTREE, $REVIEW_SOURCE"; fi
    fi
fi
# opencode reviewers get a jailed shell only when review.shell is true; otherwise they must not be told to run git.
if [[ $REVIEWER == opencode || $REVIEWER == opencode:* ]]; then
    OC_SHELL=$(review_config review.shell) || exit 2
    if [[ $OC_SHELL == true ]]; then REVIEW_SOURCE="$REVIEW_SOURCE; you may run git read commands (git diff, log, show, status) and the repo's tests in a jailed shell; do not modify files"
    else REVIEW_SOURCE="$REVIEW_SOURCE; do not run git"; fi
fi
if [[ $MULTI == True ]]; then REVIEW_SOURCE="$REVIEW_SOURCE"$'\n''Findings use paths relative to the workspace root: wt/<repo>@<branch>/path:line.'; fi
# Pass the impact prompt via file path (sys.argv[10]) rather than raw text to avoid ARG_MAX
# limits on large diffs; fail open if the file is missing or blank so template rendering succeeds.
"$AGENT_KIT_PYTHON" - "$ID" "$BRIEF_PROMPT" "$BASE_BRANCH" "$WORKTREE" "$REVIEW_SOURCE" "$REVIEW_TARGET" "$DECISIONS_TEXT" "$PRIVATE/review.ctx.json" "$OUTSIDE_TEXT" "$IMPACT_PROMPT_FILE" <<'PYREVCTX'
import json, sys
# Read the impact prompt file the shell wrote here so missing/empty artifacts degrade to a clear unavailable line.
try:
    with open(sys.argv[10], encoding='utf-8') as f:
        impact_text = f.read().strip()
except OSError:
    impact_text = 'Impact: unavailable (impact prompt missing)'
if not impact_text:
    impact_text = 'Impact: unavailable (empty impact)'
ctx = {
    'id': sys.argv[1], 'brief': sys.argv[2], 'base': sys.argv[3], 'worktree': sys.argv[4],
    'review_source': sys.argv[5], 'review_target': sys.argv[6], 'decisions': sys.argv[7], 'outside_owns': sys.argv[9],
    'impact': impact_text,
}
with open(sys.argv[8], 'w', encoding='utf-8') as f:
    json.dump(ctx, f)
PYREVCTX
if ! render_and_save_prompt review "$PRIVATE/review.prompt" "$PRIVATE/review.ctx.json"; then
    chain_transition "$(printf '{"stage":"review","event":"error","cause":"template-error","detail":%s}' "$(json_string "$TPL_ERR")")"
    REVIEW_ERROR=$TR_STATE
    p_stage review fail --ended now --edge "$TR_EDGE"
    return 1
fi
PROMPT=$(cat "$PRIVATE/review.prompt")
p_stage review running --agent "${REVIEWER_AGENT:-__NULL__}" --model "${REVIEWER_MODEL:-__NULL__}" --account "${REVIEWER_ACCOUNT:-__NULL__}" --started now --ended __NULL__ --inc-attempt --edge __NULL__ --tree "${CURRENT_TREE_HASH:-__NULL__}"
REVIEW_PROVIDER_FLAGS=""
if [[ $r_use_pick == 1 ]]; then
    REVIEW_CMD=$("$AGENT_KIT_PYTHON" - "$PRIVATE/review.argv.json" "$PRIVATE/review.prompt" <<'PYRCMDSTR'
import json, shlex, sys
argv = json.load(open(sys.argv[1], encoding='utf-8')) + [open(sys.argv[2], encoding='utf-8').read()]
print(' '.join(shlex.quote(a) for a in argv))
PYRCMDSTR
)
    REVIEW_ARGS=("$AGENT_KIT_PYTHON" -c 'import json,os,sys; argv=json.load(open(sys.argv[1],encoding="utf-8"))+[open(sys.argv[2],encoding="utf-8").read()]; os.execvp(argv[0], argv)' "$PRIVATE/review.argv.json" "$PRIVATE/review.prompt")
else
    case $REVIEWER in
     deepseek) REVIEW_PROVIDER_FLAGS=$("$AGENT_KIT_PYTHON" "$LIB/models.py" provider-flags --tool deepseek) || exit 2 ;;
     codex:*) REVIEW_PROVIDER_FLAGS=$("$AGENT_KIT_PYTHON" "$LIB/models.py" provider-flags --tool codex --model "${REVIEWER#codex:}") || exit 2 ;;
    esac
    REVIEW_ARGS=()
    while IFS= read -r -d '' review_arg; do REVIEW_ARGS+=("$review_arg"); done < <(
        printf '%s' "$PROMPT" | chain_py review cmd-args "$REVIEWER" "$ID" "$EFFORT" "$EFFORT_GIVEN" "$REVIEW_MIN" $REVIEW_PROVIDER_FLAGS
    )
    (( ${#REVIEW_ARGS[@]} > 0 )) || { chain_transition '{"stage":"review","event":"error","cause":"invalid-cmd"}'; REVIEW_ERROR=$TR_STATE; p_stage review fail --ended now --edge "$TR_EDGE"; return 1; }
    printf -v REVIEW_CMD '%q ' "${REVIEW_ARGS[@]}"
fi
# A review run only counts sessions it recorded itself: the log survives earlier chain runs for
# the same ID, and an old session ID must never be resumed (issue #114).
# Read the current run's slice of the review log and extract its last session id.
# Globals: ROOT (read), ID (read), REVIEWER (read)
# Arguments: $1 byte offset recorded before the review run
review_session() {
    log_bytes_after "$ROOT/build/logs/$ID-review.log" "$1" | chain_py review session 0 "$REVIEWER"
}
if [[ -e $OUT || -L $OUT ]]; then
    "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID-review.out" || { chain_transition '{"stage":"review","event":"error","cause":"no-verdict"}'; REVIEW_ERROR=$TR_STATE; p_stage review fail --ended now --edge "$TR_EDGE"; return 1; }
fi
REVIEW_LOG_OFFSET=$(log_byte_offset "$ROOT/build/logs/$ID-review.log") || REVIEW_LOG_OFFSET=0
REVIEW_STARTED=$("$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" review-start "$ID" "$REVIEWER" "$REVIEW_TARGET" "$REVIEW_MIN" "$EFFORT") || { chain_transition '{"stage":"review","event":"error","cause":"cannot-record-review"}'; REVIEW_ERROR=$TR_STATE; p_stage review fail --ended now --edge "$TR_EDGE"; return 1; }
REVIEW_ACTIVE=1
TIMER_DELAY=${AGENT_CHAIN_REVIEW_TARGET_SECONDS:-$((REVIEW_TARGET * 60))}
if [[ -n ${AGENT_CHAIN_REVIEW_TARGET_SECONDS:-} ]]; then
    "$AGENT_KIT_PYTHON" -c 'import math,sys; x=float(sys.argv[1]); sys.exit(not math.isfinite(x) or x <= 0)' "$TIMER_DELAY" 2>/dev/null || { chain_transition '{"stage":"review","event":"error","cause":"invalid-timer"}'; REVIEW_ERROR=$TR_STATE; p_stage review fail --ended now --edge "$TR_EDGE"; return 1; }
fi
"$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" review-timer "$ID" "$$" "$REVIEW_STARTED" "$TIMER_DELAY" & TIMER_PID=$!
capture_launch "$PRIVATE/review.launch" "${REVIEW_ARGS[@]}" || true
REVIEW_EXIT=$CAPTURE_EXIT
cat "$CAPTURE_OUT" "$CAPTURE_ERROR" >>"$LOG"
if [[ -f $CAPTURE_ERROR ]] && chain_py review quota "$REVIEW_EXIT" < "$CAPTURE_ERROR"; then
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" review-end "$ID" quota none || true
    REVIEW_ACTIVE=0
    if [[ -n ${TIMER_PID:-} ]]; then kill "$TIMER_PID" 2>/dev/null || true; wait "$TIMER_PID" 2>/dev/null || true; TIMER_PID=; fi
    r_tried="${r_tried:+$r_tried, }${r_pick_name:-$REVIEWER}"
    if [[ $AUTO_REVIEWER == 1 ]]; then
        r_excluded+=("$r_pick_name")
        r_review_retry=1
        continue
    fi
    chain_transition "$(printf '{"stage":"review","event":"error","cause":"quota","tried":%s}' "$(json_string "$r_tried")")"
    REVIEW_ERROR=$TR_STATE
    p_stage review fail --ended now --edge "$TR_EDGE"
    return 1
fi
local r_out_exists=0 r_stdout_nonempty=0 r_stderr_nonempty=0
[[ -e $OUT || -L $OUT ]] && r_out_exists=1
[[ -s $CAPTURE_OUT ]] && r_stdout_nonempty=1
[[ -s $CAPTURE_ERROR ]] && r_stderr_nonempty=1
if log_bytes_after "$ROOT/build/logs/$ID-review.log" "$REVIEW_LOG_OFFSET" | chain_py review nostart "$REVIEW_EXIT" "$r_out_exists" "$REVIEWER" "$r_stdout_nonempty" "$r_stderr_nonempty"; then
    cat "$CAPTURE_OUT" "$CAPTURE_ERROR" | redact_to_log "$ID-review.launch.log" || true
    r_first_error=$(head -n 1 "$CAPTURE_ERROR" 2>/dev/null || true)
    r_first_error=$(redact_line "$r_first_error")
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" review-end "$ID" "nostart build/logs/$ID-review.launch.log" none || true
    REVIEW_ACTIVE=0
    if [[ -n ${TIMER_PID:-} ]]; then kill "$TIMER_PID" 2>/dev/null || true; wait "$TIMER_PID" 2>/dev/null || true; TIMER_PID=; fi
    chain_transition "$(printf '{"stage":"review","event":"error","cause":"nostart","detail":%s,"launch_log":"build/logs/%s-review.launch.log"}' "$(json_string "$r_first_error")" "$ID")"
    REVIEW_ERROR=$TR_STATE
    p_stage review fail --ended now --edge "$TR_EDGE"
    return 1
fi
close_review_if_verdict
if ! review_check_tree; then
    if [[ ${REVIEW_ACTIVE:-0} == 1 ]]; then "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" review-end "$ID" cap "$VERDICT" || true; REVIEW_ACTIVE=0; fi
    if [[ -n ${TIMER_PID:-} ]]; then kill "$TIMER_PID" 2>/dev/null || true; wait "$TIMER_PID" 2>/dev/null || true; TIMER_PID=; fi
    p_stage review fail --ended now --edge tree-changed
    return 1
fi
VERDICT=$(verdict); VERDICT=${VERDICT:-none}
if [[ $VERDICT == none ]]; then
    RESUME=""
    REVIEW_FRESH_RETRY=0
    if [[ $REVIEWER == deepseek || $REVIEWER == codex:* ]]; then
        review_provider_status
        if [[ $REVIEW_DOWN == 3 ]]; then
            REVIEW_FRESH_RETRY=1
            printf 'Reviewer provider %s down; retrying fresh\n' "$REVIEW_PROVIDER" >>"$LOG"
            "${REVIEW_ARGS[@]}" >>"$LOG" 2>&1 || true
            close_review_if_verdict
            if ! review_check_tree; then p_stage review fail --ended now --edge tree-changed; return 1; fi
            VERDICT=$(verdict); VERDICT=${VERDICT:-none}
            if [[ $VERDICT == none ]]; then chain_transition '{"stage":"review","event":"error","cause":"no-verdict","provider_down":true}'; REVIEW_ERROR=$TR_STATE; fi
        fi
    fi
    if [[ -z $REVIEW_ERROR && $REVIEWER == deepseek ]]; then
        RESUME=$(review_session "$REVIEW_LOG_OFFSET")
        if [[ $VERDICT == none && -z $RESUME ]]; then
            # Only a recorded start failure is retried. No session without that marker means deepcode
            # ran and simply produced no verdict, so a second fresh run would just burn another call.
            START_FAILED=0
            if [[ -f $OUT ]] && chain_py review start-failed < "$OUT"; then START_FAILED=1; fi
            if chain_py review should-retry "$VERDICT" "$RESUME" "$START_FAILED"; then
                printf 'Reviewer start failed; retrying fresh\n' >>"$LOG"
                "${REVIEW_ARGS[@]}" >>"$LOG" 2>&1 || true
                close_review_if_verdict
                if ! review_check_tree; then p_stage review fail --ended now --edge tree-changed; return 1; fi
                VERDICT=$(verdict); VERDICT=${VERDICT:-none}
                if [[ $VERDICT == none ]]; then chain_transition '{"stage":"review","event":"error","cause":"no-verdict","start_failed":true}'; REVIEW_ERROR=$TR_STATE; fi
            fi
        fi
    fi
    # A resume only makes sense with a session recorded by this attempt; a refused start has none.
    if [[ -z $RESUME ]]; then RESUME=$(review_session "$REVIEW_LOG_OFFSET"); fi
    if [[ -z $REVIEW_ERROR && $VERDICT == none && -n $RESUME ]]; then
        RESUME_PROMPT='Time is up. Stop exploring; do not read more files. Write your findings from what you already read in the required format, last line exactly `VERDICT: PASS` or `VERDICT: FIX`.'
        RESUME_ARGS=()
        while IFS= read -r -d '' resume_arg; do RESUME_ARGS+=("$resume_arg"); done < <(
            printf '%s' "$RESUME_PROMPT" | chain_py review resume-args "$REVIEWER" "$ID" "$RESUME" $REVIEW_PROVIDER_FLAGS
        )
        ${RESUME_ARGS[@]+"${RESUME_ARGS[@]}"} >>"$LOG" 2>&1 || true
        close_review_if_verdict
        if ! review_check_tree; then p_stage review fail --ended now --edge tree-changed; return 1; fi
        VERDICT=$(verdict); VERDICT=${VERDICT:-none}
        if [[ ( $REVIEWER == deepseek || $REVIEWER == codex:* ) && $VERDICT == none && $REVIEW_FRESH_RETRY == 0 ]]; then
            review_provider_status
            if [[ $REVIEW_DOWN == 3 ]]; then
                printf 'Reviewer provider %s down after resume; retrying fresh\n' "$REVIEW_PROVIDER" >>"$LOG"
                "${REVIEW_ARGS[@]}" >>"$LOG" 2>&1 || true
                close_review_if_verdict
                if ! review_check_tree; then p_stage review fail --ended now --edge tree-changed; return 1; fi
                VERDICT=$(verdict); VERDICT=${VERDICT:-none}
                if [[ $VERDICT == none ]]; then chain_transition '{"stage":"review","event":"error","cause":"no-verdict","provider_down":true}'; REVIEW_ERROR=$TR_STATE; fi
            fi
        fi
    fi
fi
if [[ ${REVIEW_ACTIVE:-0} == 1 ]]; then
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" review-end "$ID" "$(if [[ $VERDICT == none ]]; then echo cap; else echo verdict; fi)" "$VERDICT" || true
    REVIEW_ACTIVE=0
fi
if [[ -n ${TIMER_PID:-} ]]; then kill "$TIMER_PID" 2>/dev/null || true; wait "$TIMER_PID" 2>/dev/null || true; TIMER_PID=; fi
if [[ -n $REVIEW_ERROR ]]; then
    p_stage review fail --ended now --edge no-verdict
    return 1
fi
if [[ $VERDICT == none ]]; then
    chain_transition '{"stage":"review","event":"error","cause":"no-verdict"}'
    REVIEW_ERROR=$TR_STATE
    p_stage review fail --ended now --edge "$TR_EDGE"
    return 1
fi
chain_transition "$(printf '{"stage":"review","event":"result","verdict":%s}' "$(json_string "$VERDICT")")"
if [[ $TR_EDGE == verdict-pass ]]; then
    p_stage review pass --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
else
    p_stage review fail --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
fi
return 0
done
}
