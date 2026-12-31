# agent-chain module: stage sequencing up to the fork/join loop. Sourced by bin/agent-chain; defines start helpers and chain_flow_start() only, sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"

# Validate rerun or replacement admission, classify replacement tree mode, and acquire replace lock.
# Globals: RERUN, REPLACE, ID, FROM_STAGE, WORKTREE, ROOT, PRIVATE, LIB, AGENT_KIT_PYTHON, ADMIT_MODE, RERUN_ALSO_RESET, RERUN_PLAN_NEXT, CURRENT_TREE_HASH, REPLACE_LOCK, TREE_MODE, REPLACE_NEXT, REPLACE_REASON, POST_FIX, PM_FIX_STATE (read/write)
# Arguments: None
admit_rerun_or_replace() {
    ADMIT_MODE=normal
    RERUN_ALSO_RESET=
    RERUN_PLAN_NEXT=
    if [[ $RERUN == 1 ]]; then
        tree "$PRIVATE/current.json" || { echo 'agent-chain: cannot read tree' >&2; exit 2; }
        CURRENT_TREE_HASH=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tree-hash "$PRIVATE/current.json") || exit 2
        RERUN_ALSO_RESET=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" validate-rerun "$ID" "$FROM_STAGE" "$CURRENT_TREE_HASH" "$PRIVATE/entry.json" "${WORKTREE:-$ROOT}") || exit 2
        local also_json
        also_json=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.dumps([x for x in sys.argv[1].split(",") if x]))' "$RERUN_ALSO_RESET")
        chain_transition "$(printf '{"id":%s,"stage":"rerun","event":"plan","from_stage":%s,"also_reset":%s}' "$(json_string "$ID")" "$(json_string "$FROM_STAGE")" "$also_json")" || exit 2
        RERUN_PLAN_NEXT=$TR_NEXT
        case $FROM_STAGE in
            code|verify|gate|test|review)
                agent-stop "$ID-review" >>"$PRIVATE/stop.log" 2>&1 || true
                agent-stop "$ID-test" >>"$PRIVATE/stop.log" 2>&1 || true
                ;;
        esac
        ADMIT_MODE=rerun
    fi
    if [[ $REPLACE != 1 ]]; then return 0; fi
    REPLACE_LOCK="${AGENT_RUNS_DIR:-$HOME/.agent-runs}/chains/$ID.replacing"
    if [[ ${AGENT_CHAIN_DETACHED:-0} == 1 ]]; then
        TREE_MODE=${AGENT_CHAIN_TREE_MODE:?}
        POST_FIX=${AGENT_CHAIN_POST_FIX:-0}
        PM_FIX_STATE=${AGENT_CHAIN_PM_FIX_STATE:-}
        REPLACE_NEXT=${AGENT_CHAIN_REPLACE_NEXT:-}
        unset AGENT_CHAIN_TREE_MODE AGENT_CHAIN_POST_FIX AGENT_CHAIN_PM_FIX_STATE AGENT_CHAIN_REPLACE_NEXT
        tree "$PRIVATE/current.json" || { echo 'agent-chain: cannot read tree' >&2; exit 2; }
        ADMIT_MODE=replace
        return 0
    fi
    "$AGENT_KIT_PYTHON" - "$$" "$REPLACE_LOCK" "$LIB" "$ID" <<'PYLOCK' || { REPLACE_LOCK=; exit 2; }
import json, os, shutil, subprocess, sys
sys.path.insert(0, sys.argv[3]); import chain_registry
pid, path, ident = int(sys.argv[1]), sys.argv[2], sys.argv[4]
def refuse():
    print('agent-chain: replacement already in progress', file=sys.stderr); sys.exit(2)
with chain_registry.record_lock(ident):
    try:
        os.mkdir(path)
    except FileExistsError:
        if os.path.islink(path) or not os.path.isdir(path): refuse()
        try:
            with open(os.path.join(path, 'owner'), encoding='utf-8') as f: old_pid, old_start = json.load(f)
            old_pid = int(old_pid)
        except (OSError, ValueError, TypeError): refuse()
        alive = False
        if old_pid > 1 and isinstance(old_start, str) and old_start:
            try:
                os.kill(old_pid, 0)
            except (ProcessLookupError, OverflowError): pass
            except PermissionError: alive = True
            except OSError: alive = True
            else:
                current_start = chain_registry.process_start(old_pid)
                alive = current_start is None or current_start == old_start
                if alive and current_start:
                    try:
                        state = subprocess.check_output(['ps', '-o', 'stat=', '-p', str(old_pid)], text=True).strip()
                        if state.startswith('Z'): alive = False
                    except (OSError, subprocess.SubprocessError): pass
        if alive: refuse()
        shutil.rmtree(path)
        os.mkdir(path)
    started = chain_registry.process_start(pid)
    if not started:
        os.rmdir(path); refuse()
    with open(os.path.join(path, 'owner'), 'w', encoding='utf-8') as f: json.dump([pid, started], f)
PYLOCK
    tree "$PRIVATE/current.json" || { echo 'agent-chain: cannot read tree' >&2; exit 2; }
    local replace_payload
    replace_payload=$("$AGENT_KIT_PYTHON" -c 'import json,os,sys; sys.path.insert(0,sys.argv[1]); import chain_registry as r; st=r.read(os.path.join(r.DIRECTORY,sys.argv[2]+".json")).get("state",""); en=json.load(open(sys.argv[3])); cur=json.load(open(sys.argv[4])); print(json.dumps({"id":sys.argv[2],"stage":"replace","event":"classify","state":st,"tree_matches":en["tree"]==cur,"coder_failed":en.get("coder_failed") is True,"fix_ran":en.get("fix_ran") is True,"coder_exit":en.get("coder_exit",""),"coder_changed_tree":en.get("coder_changed_tree") is True,"verify_passed":en.get("verify_passed",True) is not False}))' "$LIB" "$ID" "$PRIVATE/entry.json" "$PRIVATE/current.json" 2>/dev/null) || { echo 'agent-chain: cannot read review checkpoint' >&2; exit 2; }
    chain_transition "$replace_payload" || { echo 'agent-chain: cannot read review checkpoint' >&2; exit 2; }
    if [[ $TR_EDGE == cap-refused ]]; then
        echo 'agent-chain: coder hit its cap and left the tree unchanged; nothing to verify' >&2
        exit 2
    fi
    TREE_MODE=${TR_EDGE%%:*}
    REPLACE_REASON=${TR_EDGE#*:}
    REPLACE_NEXT=$TR_NEXT
    POST_FIX=0
    [[ $TREE_MODE != post-fix ]] || POST_FIX=1
    PM_FIX_STATE=
    if [[ $TREE_MODE == pm-fix ]]; then
        PM_FIX_STATE=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.loads(sys.argv[1]).get("state",""))' "$replace_payload" 2>/dev/null) || PM_FIX_STATE=
    fi
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" stop-review "$ID" || exit 2
    agent-stop "$ID-review" >>"$PRIVATE/stop.log" 2>&1 || true
    "$AGENT_KIT_PYTHON" - "$LIB" "$ID-review" <<'PYWAITSTOP' || { echo 'agent-chain: review run did not stop' >&2; exit 2; }
import sys, time
sys.path.insert(0, sys.argv[1]); import runstatus
deadline = time.monotonic() + 10
while True:
    record = runstatus.read_record(sys.argv[2])
    if not record or runstatus.derive(record) != 'running': break
    if time.monotonic() >= deadline: sys.exit(1)
    time.sleep(.1)
PYWAITSTOP
    "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" archive "$ID" "$REPLACE_REASON" || { echo 'agent-chain: cannot archive review attempt' >&2; exit 2; }
    ADMIT_MODE=replace
}

# Spawn the detached chain child process and wait for registration, or wait on handoff inside the child.
# Globals: DETACH, PRIVATE, LIB, ID, ROOT, ORIGINAL_DIR, CHAIN_SCRIPT, ORIGINAL_ARGS, TREE_MODE, POST_FIX, PM_FIX_STATE, REPLACE_NEXT, AGENT_KIT_PYTHON (read/write)
# Arguments: None
launch_detached_chain() {
    if [[ $DETACH == 1 ]]; then
        # Forward admission warnings (Owns overlap) before the launcher exits; the detached child must not repeat them.
        if [[ -f $PRIVATE/admission.err ]]; then grep '^agent-chain: warning' "$PRIVATE/admission.err" >&2 || true; rm -f "$PRIVATE/admission.err"; fi
        AGENT_CHAIN_TREE_MODE=${TREE_MODE:-} AGENT_CHAIN_POST_FIX=${POST_FIX:-0} AGENT_CHAIN_PM_FIX_STATE=${PM_FIX_STATE:-} AGENT_CHAIN_REPLACE_NEXT=${REPLACE_NEXT:-} \
        "$AGENT_KIT_PYTHON" - "$LIB" "$ID" "$ROOT/build/logs/$ID.detach.log" "$ORIGINAL_DIR" "$CHAIN_SCRIPT" "${ORIGINAL_ARGS[@]}" <<'PYDETACH'
import os, signal, subprocess, sys, time
lib, ident, log, cwd, script, *args = sys.argv[1:]
sys.path.insert(0, lib)
import chain_registry as registry
import pipeline
# Remove only the launch option; coder arguments after -- are untouched.
try:
    stop = args.index('--')
except ValueError:
    stop = len(args)
for index in range(stop):
    if args[index] == '--detach':
        del args[index]
        break
path = os.path.join(registry.DIRECTORY, ident + '.json')
try:
    with open(log, 'a', encoding='utf-8') as output:
        child = subprocess.Popen([os.path.abspath(script)] + args, cwd=cwd,
            env=dict(os.environ, AGENT_CHAIN_DETACHED='1'), stdin=subprocess.DEVNULL,
            stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
    with registry.record_lock(ident):
        record = registry.read(path, check_live=False, project=False)
        record['pid'] = child.pid
        record['pid_start'] = registry.process_start(child.pid)
        if not record['pid_start']:
            raise RuntimeError('cannot determine detached process start time')
        registry.write(record)
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        current = registry.read(path, check_live=False, project=False)
        if current and current.get('pid') == child.pid:
            print('agent-chain: %s detached pid %s log %s' % (ident, child.pid, log))
            sys.exit(0)
        if child.poll() is not None: break
        time.sleep(.05)
    raise RuntimeError('detached chain did not register within 10 seconds')
except (OSError, RuntimeError, TypeError) as exc:
    if 'child' in locals():
        current = registry.read(path, check_live=False, project=False)
        if current and current.get('pid') == child.pid:
            print('agent-chain: %s detached pid %s log %s' % (ident, child.pid, log))
            sys.exit(0)
        try: os.killpg(child.pid, signal.SIGTERM)
        except OSError: pass
    record = registry.read(path, check_live=False, project=False)
    if record and record.get('state') == 'running':
        try:
            pipeline.mark_dead(ident, registry.chain_state.CHAIN_DIED, directory=registry.DIRECTORY, create=True)
        except OSError as error:
            print('agent-chain: pipeline mark_dead failed for %s: %s' % (ident, error), file=sys.stderr)
        record[registry.chain_state.STATE_FIELD] = registry.chain_state.LIFECYCLE_DONE
        registry.write(record)
    print('agent-chain: detach failed: %s' % exc, file=sys.stderr)
    sys.exit(2)
PYDETACH
        exit $?
    fi
    if [[ ${AGENT_CHAIN_DETACHED:-0} == 1 ]]; then
        "$AGENT_KIT_PYTHON" - "$LIB" "$ID" "$$" <<'PYDETACHED' || exit 2
import os, sys, time
sys.path.insert(0, sys.argv[1])
import chain_registry as registry
ident, pid = sys.argv[2], int(sys.argv[3])
path = os.path.join(registry.DIRECTORY, ident + '.json')
deadline = time.monotonic() + 10
while time.monotonic() < deadline:
    record = registry.read(path, check_live=False, project=False)
    if record and record.get('state') == 'running' and record.get('pid') == pid:
        sys.exit(0)
    time.sleep(.05)
print('agent-chain: detached admission handoff timed out', file=sys.stderr)
sys.exit(2)
PYDETACHED
        unset AGENT_CHAIN_DETACHED
    fi
}

# Derive stage execution flags from the rerun transition plan.
# Globals: FROM_STAGE, RERUN_PLAN_NEXT, PRIVATE, STATE, RUN_CODE_STAGE, RUN_VERIFY_STAGE, RUN_FORK_STAGE, RUN_JOIN_STAGE, FORCE_RETEST, SKIP_TEST_RERUN, SKIP_REVIEW_RERUN, RERUN_GATE_FIRST (read/write)
# Arguments: None
apply_rerun_plan() {
    RUN_FORK_STAGE=0
    RUN_JOIN_STAGE=0
    local next_csv=",$RERUN_PLAN_NEXT,"
    case $next_csv in *,code,*) RUN_CODE_STAGE=1 ;; esac
    case $next_csv in *,gate,*) RERUN_GATE_FIRST=1 ;; esac
    case $next_csv in *,verify,*) RUN_VERIFY_STAGE=1 ;; esac
    case $next_csv in *,test,*|*,review,*|*,quality,*) RUN_FORK_STAGE=1 ;; esac
    case $next_csv in *,join,*) RUN_JOIN_STAGE=1 ;; esac
    if [[ $FROM_STAGE == test || ( $FROM_STAGE == review && $next_csv == *,test,* ) ]]; then
        FORCE_RETEST=1
    elif [[ $FROM_STAGE == review ]]; then
        SKIP_TEST_RERUN=1
    elif [[ $FROM_STAGE == quality ]]; then
        SKIP_TEST_RERUN=1
        SKIP_REVIEW_RERUN=1
    fi
    if ! cp "$PRIVATE/current.json" "$PRIVATE/verified.json"; then
        chain_transition '{"stage":"join","event":"evaluate","join_tree_status":2}'
        STATE=$TR_STATE
        finish
    fi
}

# Run the code stage (skip, auto-route, explicit coder, exit check, and acceptance gate).
# Globals: PLAN_RUN_CODE, RERUN, AUTO_CODER, BRIEF_SIZE, BRIEF_RISK, ID, LOG, PRIVATE, LIB, BRIEF, WORKTREE, CATCHUP_NOTE, TPL_ERR, CODER_EXIT, CAP_CONTINUED, WORKSPACE_BASE, ENTRY_BASE, CURRENT_TREE_HASH, STATE, RUN_VERIFY_STAGE, CUR_CODER_TOOL, CUR_CODER_MODEL, CUR_CODER_NAME, CUR_CODER_FAMILY, ACCOUNT, PROVIDER, CODER_CMD, AGENT_KIT_PYTHON (read/write)
# Arguments: None
run_code_stage() {
    if [[ $PLAN_RUN_CODE == 0 ]]; then
        chain_transition '{"stage":"code","event":"skip","reason":"not-in-stages"}'
        p_stage code skipped --edge "$TR_EDGE"
        RUN_VERIFY_STAGE=0
        p_stage verify skipped --edge "$TR_EDGE"
        tree "$PRIVATE/verified.json" checkpoint || true
        CURRENT_TREE_HASH=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tree-hash "$PRIVATE/verified.json" 2>/dev/null || true)
        return 0
    fi
    local code_edge=__NULL__ code_base
    [[ $RERUN == 1 ]] && code_edge=rerun
    precode_catch_up
    if [[ $AUTO_CODER == 1 ]]; then
        local pick_json
        pick_json=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" pick-route coding "$BRIEF_SIZE" "$BRIEF_RISK" "$ID" 2>>"$LOG") || pick_json=""
        if [[ -z $pick_json ]]; then
            chain_transition '{"stage":"code","event":"no-route"}'
            p_stage code fail --ended now --edge "$TR_EDGE"
            STATE=$TR_STATE
            finish
        fi
        eval "$("$AGENT_KIT_PYTHON" - "$pick_json" "$PRIVATE/coder.base.json" <<'PYPICKCODE'
import json, shlex, sys
pick = json.loads(sys.argv[1])
with open(sys.argv[2], 'w', encoding='utf-8') as f:
    json.dump(pick['argv'], f)
print('CUR_CODER_TOOL=' + shlex.quote(pick['tool']))
print('CUR_CODER_MODEL=' + shlex.quote(pick['id']))
print('CUR_CODER_NAME=' + shlex.quote(pick['name']))
print('CUR_CODER_FAMILY=' + shlex.quote(pick['family']))
print('ACCOUNT=' + shlex.quote(pick['account']))
print('PROVIDER=' + shlex.quote(pick['provider']))
print('PICK_ASK=' + ('1' if pick.get('ask') else '0'))
print('PICK_NOTE=' + shlex.quote(pick.get('note') or ''))
PYPICKCODE
        )"
        if [[ $PICK_ASK == 1 ]]; then
            if ! wait_for_ask_approval code "$CUR_CODER_TOOL" "$CUR_CODER_MODEL" "$ACCOUNT" "$CUR_CODER_NAME" "$PICK_NOTE"; then
                chain_transition '{"stage":"code","event":"ask-declined"}'
                p_stage code fail --ended now --edge "$TR_EDGE"
                STATE=$TR_STATE
                finish
            fi
        fi
        code_base=$(resolve_base_branch)
        "$AGENT_KIT_PYTHON" -c 'import json,sys; json.dump({"id":sys.argv[1],"brief":sys.argv[2],"base":sys.argv[3],"worktree":sys.argv[4]}, open(sys.argv[5],"w"))' "${ID}" "$BRIEF_PROMPT" "$code_base" "$WORKTREE" "$PRIVATE/code.ctx.json"
        if ! render_and_save_prompt code "$PRIVATE/code.prompt" "$PRIVATE/code.ctx.json" || ! printf '%s' "$CATCHUP_NOTE" >>"$PRIVATE/code.prompt"; then
            chain_transition "$(printf '{"stage":"code","event":"template-error","detail":%s}' "$(json_string "$TPL_ERR")")"
            p_stage code fail --ended now --edge "$TR_EDGE"
            STATE=$TR_STATE
            finish
        fi
        "$AGENT_KIT_PYTHON" - "$PRIVATE/coder.base.json" "$PRIVATE/code.prompt" "$PRIVATE/coder.cmd.json" <<'PYCODECMD'
import json, sys
argv = json.load(open(sys.argv[1], encoding='utf-8'))
prompt = open(sys.argv[2], encoding='utf-8').read()
with open(sys.argv[3], 'w', encoding='utf-8') as f:
    json.dump(argv + [prompt], f)
PYCODECMD
        CODER_CMD=$("$AGENT_KIT_PYTHON" -c 'import json,shlex,sys; print(" ".join(shlex.quote(x) for x in json.load(open(sys.argv[1]))))' "$PRIVATE/coder.cmd.json")
    fi
    run_coder_with_held "$PRIVATE/coder.cmd.json" coding "$code_edge" 1
    if [[ $CODER_EXIT -ne 0 ]]; then
        ENTRY_BASE=$WORKSPACE_BASE
        if [[ -n $ENTRY_BASE ]] || ENTRY_BASE=$(agent-kit config repo.base_branch); then
            tree "$PRIVATE/coder-failed.json" coder-failed || true
        fi
    fi
    chain_transition "$(printf '{"stage":"code","event":"exit","exit_code":%s,"cap_continued":%s}' "$CODER_EXIT" "$([[ ${CAP_CONTINUED:-0} == 1 ]] && echo true || echo false)")"
    if [[ $TR_TERMINAL == 1 ]]; then
        p_stage code fail --ended now --edge "$TR_EDGE"
        STATE=$TR_STATE
        finish
    fi
    tree "$PRIVATE/coded.json" || true
    if [[ -f $PRIVATE/coded.json ]]; then
        CURRENT_TREE_HASH=$(record_stage_tree code "$PRIVATE/coded.json") || CURRENT_TREE_HASH=
    fi
    run_acceptance_gate
    chain_transition '{"stage":"code","event":"pass"}'
    p_stage code pass --ended now --edge "$TR_EDGE" --tree "${CURRENT_TREE_HASH:-__NULL__}"
}

# Run post-replacement Verify (pm-fix, changed tree, coder-failed, or post-fix) before review.
# Globals: TREE_MODE, PM_FIX_STATE, FIX_ROUNDS, PRIVATE, LOG, CODER_EXIT, VERIFY_EDGE, POST_FIX, CURRENT_TREE_HASH, REPLACE_NEXT, STATE, LIB, AGENT_KIT_PYTHON (read/write)
# Arguments: None
run_replace_verify() {
    CODER_EXIT=$RESTORED_EXIT
    if [[ $TREE_MODE == pm-fix ]]; then
        echo "Replacement: rerunning Verify after PM fix ($PM_FIX_STATE)" >>"$LOG"
        FIX_ROUNDS=$((FIX_ROUNDS > 0 ? FIX_ROUNDS : 1))
        if ! refresh_checkpoint "$PRIVATE/current.json" pm-fix "" "$FIX_ROUNDS"; then
            chain_transition '{"stage":"fix","event":"prepare-error","kind":"save-state"}'
            STATE=$TR_STATE
            finish
        fi
        "$AGENT_KIT_PYTHON" - "$PRIVATE/entry.json" <<'PYPMFIX' || { chain_transition '{"stage":"fix","event":"prepare-error","kind":"save-state"}'; STATE=$TR_STATE; finish; }
import json, os, sys, tempfile
path = sys.argv[1]
with open(path) as f: entry = json.load(f)
entry.update(fix_ran=True, fix_rounds=max(1, int(entry.get('fix_rounds') or 0)), verify_passed=False)
fd, temp = tempfile.mkstemp(dir=os.path.dirname(path), prefix='.entry-')
try:
    with os.fdopen(fd, 'w') as f: json.dump(entry, f)
    os.replace(temp, path)
finally:
    if os.path.exists(temp): os.unlink(temp)
PYPMFIX
    fi
    local need_reverify=0
    if [[ ",${REPLACE_NEXT:-}," == *,verify,* ]] || [[ $TREE_MODE == changed ]] || "$AGENT_KIT_PYTHON" -c 'import json,sys; sys.exit(not (json.load(open(sys.argv[1])).get("verify_passed", True) is False))' "$PRIVATE/entry.json"; then
        need_reverify=1
    fi
    if [[ $need_reverify == 1 ]]; then
        if [[ $TREE_MODE == changed ]]; then
            echo 'Replacement: rerunning Verify on changed tree' >>"$LOG"
        elif [[ $TREE_MODE == coder-failed ]]; then
            echo "Replacement: running Verify after coder exit $CODER_EXIT" >>"$LOG"
        elif [[ $TREE_MODE != pm-fix ]]; then
            echo 'Replacement: rerunning Verify after verify failed' >>"$LOG"
        fi
        VERIFY_EDGE=rerun
        run_verify_stage verify "$PRIVATE/reverified.json"
        if ! cp "$PRIVATE/reverified.json" "$PRIVATE/current.json"; then
            chain_transition '{"stage":"join","event":"evaluate","join_tree_status":2}'
            STATE=$TR_STATE
            finish
        fi
        POST_FIX=0
    fi
    if [[ ${POST_FIX:-0} == 1 ]]; then
        # The saved checkpoint predates the fix round: verify the post-fix tree before reviewing it.
        echo 'Replacement: tree differs from checkpoint after fix round; rerunning Verify' >>"$LOG"
        run_verify_stage verify-fix "$PRIVATE/postfix.json"
        if ! cp "$PRIVATE/postfix.json" "$PRIVATE/current.json"; then
            chain_transition '{"stage":"join","event":"evaluate","join_tree_status":2}'
            STATE=$TR_STATE
            finish
        fi
    fi
    if ! cp "$PRIVATE/current.json" "$PRIVATE/verified.json"; then
        chain_transition '{"stage":"join","event":"evaluate","join_tree_status":2}'
        STATE=$TR_STATE
        finish
    fi
    CURRENT_TREE_HASH=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" tree-hash "$PRIVATE/verified.json") || CURRENT_TREE_HASH=
}

# Sequence admission, initial code, rebase, and verify stages up to the fork/join loop.
# Globals: REPLACE, RERUN, REPLACE_LOCK, PRIVATE, LIB, ID, REPO, ADMISSION_ROOT, POOL, BRIEF, MAX_WORKERS, ROOT, ADMISSION_ROOTS, ADMIT_MODE, REVIEWER, ACCOUNT, MULTI, LOG, FINDINGS, STATE, VERDICT, TEST_VERDICT, QUALITY_VERDICT, QUALITY_DIFF, QUALITY_SKIP_EDGE, REVIEW_CMD, TEST_CMD, CODER_EXIT, TESTER_ADDED, FIX_ROUNDS, PREV_FINDINGS_COUNT, CURRENT_TREE_HASH, POLL_S, HELD_POLL_S, CODER_CMD, FROM_STAGE, RERUN_ALSO_RESET, CUR_CODER_TOOL, CUR_CODER_MODEL, CUR_CODER_NAME, CUR_CODER_FAMILY, RESTORED_EXIT, WORKSPACE_BASE, ENTRY_BASE, REBASE_REQUESTED, RERUN_GATE_FIRST, RUN_CODE_STAGE, RUN_VERIFY_STAGE, RUN_FORK_STAGE, RUN_JOIN_STAGE, FORCE_RETEST, SKIP_TEST_RERUN, SKIP_REVIEW_RERUN, LAST_TEST_PASS_TREE, SMOKE_DONE, TEST_HELD_HARNESS, TEST_HARNESS_REASON, TEST_ERROR, AGENT_KIT_PYTHON (read/write)
# Arguments: "$@" coder command arguments
chain_flow_start() {
    admit_rerun_or_replace
    if [[ ${AGENT_CHAIN_DETACHED:-0} != 1 ]] && ! AGENT_HOSTLOCK_LABEL=$ID "$AGENT_KIT_PYTHON" "$LIB/hostlock.py" run chains -- "$AGENT_KIT_PYTHON" "$LIB/chain_registry.py" admit "$ID" "$REPO" "$ADMISSION_ROOT" "$$" "$POOL" "$BRIEF" "$MAX_WORKERS" "$ROOT" "$ADMISSION_ROOTS" "$ADMIT_MODE" "$REVIEWER" "$ACCOUNT" 2>"$PRIVATE/admission.err"; then
        local admission_first
        admission_first=$(sed '/^hostlock: waiting /d' "$PRIVATE/admission.err" | sed -n '1p')
        if [[ $admission_first == agent-chain:* ]]; then printf '%s\n' "$admission_first" >&2
        else cat "$PRIVATE/admission.err" >&2; fi
        exit 2
    fi
    if [[ $REPLACE == 0 && $RERUN == 0 && ${AGENT_CHAIN_DETACHED:-0} != 1 ]]; then p_init; fi
    launch_detached_chain
    if [[ -n ${REPLACE_LOCK:-} ]]; then rm -rf "$REPLACE_LOCK"; REPLACE_LOCK=; fi
    [[ ! -f $PRIVATE/admission.err ]] || cat "$PRIVATE/admission.err" >&2
    export AGENT_CHAIN_OWNER="$ID"
    MULTI=$("$AGENT_KIT_PYTHON" -c 'import json,sys;print(len(json.load(open(sys.argv[1])))>1)' "$PRIVATE/repos.json")
    : >"$LOG"; : >"$FINDINGS"
    if [[ $REPLACE == 1 || $RERUN == 1 ]]; then
        if [[ ${RERUN_BRIEF_SNAPSHOT:-0} == 1 ]]; then safe_write "$ID.brief.md" <"$RECORDED_BRIEF" || exit 6; BRIEF=$SNAPSHOT_BRIEF; fi
        "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" read "$ID.chain.log" >"$LOG" 2>/dev/null || : >"$LOG"
        [[ -z ${RERUN_BRIEF_NOTE:-} ]] || echo "$RERUN_BRIEF_NOTE" >>"$LOG"
    else
        rm -f "${AGENT_RUNS_DIR:-$HOME/.agent-runs}/chains/$ID.entry"
        "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID.brief.md" >/dev/null 2>&1 || true
        if [[ -f $BRIEF ]]; then safe_write "$ID.brief.md" <"$BRIEF" || exit 6; fi
        "$AGENT_KIT_PYTHON" "$SAFEFILE" --root "$ROOT" remove "$ID.verify-pass.json" >/dev/null 2>&1 || true
        safe_write "$ID.chain.log" <"$LOG" || exit 6
        safe_write "$ID.chain.md" </dev/null || exit 6
    fi
    safe_write "$ID.chain-findings.txt" <"$FINDINGS" || exit 6
    STATE= VERDICT=none TEST_VERDICT= QUALITY_VERDICT= QUALITY_DIFF= QUALITY_SKIP_EDGE= REVIEW_CMD=none TEST_CMD=none CODER_EXIT=not-run TESTER_ADDED=
    FIX_ROUNDS=${RESTORED_FIX_ROUNDS:-0}
    PREV_FINDINGS_COUNT=${RESTORED_LAST_FINDINGS:-0}
    CURRENT_TREE_HASH=${CURRENT_TREE_HASH:-}
    POLL_S=${AGENT_CHAIN_POLL_SECONDS:-0.2}; HELD_POLL_S=${AGENT_CHAIN_HELD_POLL_SECONDS:-1.5}
    if [[ $# -gt 0 ]]; then printf -v CODER_CMD '%q ' "$@"; else CODER_CMD=auto; fi
    "$AGENT_KIT_PYTHON" - "$PRIVATE/coder.cmd.json" "$@" <<'PYCMD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump(sys.argv[2:], f)
PYCMD
    if [[ $RERUN == 1 ]]; then
        p_reset "$FROM_STAGE" "$RERUN_ALSO_RESET" || exit $?
        CODER_EXIT=$RESTORED_EXIT
    elif [[ $REPLACE == 1 ]]; then
        if [[ ! -f "${AGENT_RUNS_DIR:-$HOME/.agent-runs}/chains/$ID.pipeline.json" ]]; then
            p_init
            p_stage code pass --agent "$CUR_CODER_TOOL" --model "${CUR_CODER_MODEL:-__NULL__}" --account "${ACCOUNT:-__NULL__}" --inc-attempt
            p_stage verify pass --inc-attempt
        else
            p_reset review || exit $?
        fi
    fi
    RUN_CODE_STAGE=0 RUN_VERIFY_STAGE=0 RUN_FORK_STAGE=1 RUN_JOIN_STAGE=1
    FORCE_RETEST=0 SKIP_TEST_RERUN=0 SKIP_REVIEW_RERUN=0 RERUN_GATE_FIRST=0
    if [[ $REPLACE == 0 && $RERUN == 0 ]]; then
        RUN_CODE_STAGE=1; RUN_VERIFY_STAGE=1
        ENTRY_BASE=$WORKSPACE_BASE
        [[ -n $ENTRY_BASE ]] || ENTRY_BASE=$(agent-kit config repo.base_branch 2>/dev/null || true)
        tree "$PRIVATE/initial.json" initial || true
    elif [[ $RERUN == 1 ]]; then
        apply_rerun_plan
    fi
    [[ $RUN_CODE_STAGE != 1 ]] || run_code_stage
    REBASE_WIP_MESSAGE='agent-chain: WIP before rebase'
    if [[ $RERUN == 1 && $RERUN_GATE_FIRST == 1 ]]; then
        echo "Rerun: acceptance gate" >>"$LOG"
        run_acceptance_gate
        p_stage code pass --ended now --edge gate-rerun --tree "${CURRENT_TREE_HASH:-__NULL__}"
    fi
    if [[ $RUN_VERIFY_STAGE == 1 || $REBASE_REQUESTED == 1 ]]; then
        RUN_VERIFY_STAGE=1
        run_rebase_stage
    fi
    if [[ $RUN_VERIFY_STAGE == 1 ]]; then
        VERIFY_EDGE=__NULL__
        [[ $RERUN == 1 ]] && VERIFY_EDGE=rerun
        if [[ $RERUN == 1 ]]; then run_verify_stage verify "$PRIVATE/verified.json"
        else run_verify_stage verify "$PRIVATE/verified.json" checkpoint; fi
    fi
    commit_catchup_merge; REBASE_UNDO=
    [[ $REPLACE != 1 ]] || run_replace_verify
    LAST_TEST_PASS_TREE=
    if [[ $RERUN == 1 && $SKIP_TEST_RERUN == 1 ]]; then LAST_TEST_PASS_TREE=$CURRENT_TREE_HASH; fi
    SMOKE_DONE=0 TEST_HELD_HARNESS=0 TEST_HARNESS_REASON= TEST_ERROR=
}
