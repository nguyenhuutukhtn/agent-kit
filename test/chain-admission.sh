#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on workspace, admission (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'chain workspace fix snapshot'; then
reset_case; workspace_state 1; REVIEWER=deepseek REVIEW_VERDICT=FIX FIX_PATH="$T/worktree/tracked"; export REVIEW_VERDICT FIX_PATH; run_chain; name='chain workspace fix snapshot'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'tracked |'; unset FIX_PATH
fi
if case_wanted 'chain nonworkspace unchanged'; then
reset_case; rm -f build/tasks/task.json; REVIEWER=deepseek; makebrief 'pwd -P > "$T/nonws-cwd"'; run_chain; name='chain nonworkspace unchanged'; check test "$code" -eq 0; check test "$(cat "$T/nonws-cwd")" = "$(pwd -P)"; check not_contains "$T/review-1.argv" "in $T/worktree,"
fi
if case_wanted 'chain docs brief verify cwd'; then
reset_case; rm -f build/tasks/task.json; mkdir -p docs/tasks subdir; printf '## Verify\nVerify cwd: subdir\n- pwd -P > "$T/docs-task-cwd"\n' > docs/tasks/brief.md; "$SOURCE/bin/agent-chain" task --brief docs/tasks/brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='chain docs brief verify cwd'; check test "$code" -eq 0; check test "$(cat "$T/docs-task-cwd")" = "$(cd "$T/repo/subdir" && pwd -P)"; rm -f docs/tasks/brief.md
fi
if case_wanted 'chain installed layout finds lib'; then
# Installed layout: bin/agent-chain is copied to a prefix with no lib/, so the shared parser and
# safefile must come from AGENT_KIT_LIB (install.sh copies lib/*.py to ~/.local/share/agent-kit/lib).
reset_case; rm -f build/tasks/task.json; mkdir -p "$T/inst/bin" "$T/inst-share/lib" "$T/inst-share/agentkit"; inst_lib="$T/inst-share/lib"; (cd "$SOURCE" && find agentkit -name '*.py' -not -path 'agentkit/tests/*' -print0 | tar cf - --null -T -) | tar xf - -C "$T/inst-share"; cp "$SOURCE/bin/agent-chain" "$T/inst/bin/agent-chain"; cp "$SOURCE"/lib/chain-*.sh "$SOURCE/lib/brief.py" "$SOURCE/lib/brief_lint.py" "$SOURCE/lib/safefile.py" "$SOURCE/lib/hostlock.py" "$SOURCE/lib/chain_registry.py" "$SOURCE/lib/pipeline.py" "$SOURCE/lib/runstatus.py" "$SOURCE/lib/models.py" "$SOURCE/lib/config.py" "$SOURCE/lib/verify.py" "$SOURCE/lib/verify_run.py" "$SOURCE/lib/provider.py" "$inst_lib/"; AGENT_KIT_SHARE="$SOURCE" AGENT_KIT_LIB="$inst_lib" "$T/inst/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='chain installed layout finds lib'; check test "$code" -eq 0; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'installed layout agent-chain renders code prompt'; then
reset_case; rm -f build/tasks/task.json
INST_HOME="$T/installed-home"; rm -rf "$INST_HOME"; mkdir -p "$INST_HOME"
env HOME="$INST_HOME" CODEX_HOME="$INST_HOME/.codex" bash "$SOURCE/install.sh" >/dev/null 2>&1
HOME="$INST_HOME" "$INST_HOME/.local/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>&1; code=$?
name='installed layout agent-chain renders code prompt'; check test "$code" -eq 0; check test -f "$INST_HOME/.local/share/agent-kit/share/prompts/code"; check count_is agent-agy 1; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'parallel admission race'; then
reset_case; rm -f build/tasks/task.json; rm -rf "$AGENT_RUNS_DIR/chains"
# Capture both directory snapshots before either admission writes when the lock is absent.
mkdir -p "$T/race-python"
cat > "$T/race-python/sitecustomize.py" <<'PYRACE'
import os, time
original = os.listdir
def delayed(path):
    result = original(path)
    if str(path).endswith('/chains'):
        time.sleep(0.8)
    return result
os.listdir = delayed
PYRACE
rm -f "$T/race-gate" "$T/raceA.status" "$T/raceB.status"; CODER_GATE="$T/race-gate" PYTHONPATH="$T/race-python${PYTHONPATH:+:$PYTHONPATH}"; export CODER_GATE PYTHONPATH
( "$SOURCE/bin/agent-chain" raceA --brief brief.md --reviewer deepseek -- agent-agy raceA prompt >"$T/raceA.out" 2>&1; echo $? >"$T/raceA.status" ) & race_a=$!
( "$SOURCE/bin/agent-chain" raceB --brief brief.md --reviewer deepseek -- agent-agy raceB prompt >"$T/raceB.out" 2>&1; echo $? >"$T/raceB.status" ) & race_b=$!
# The refused chain exits at once; the admitted one holds in its coder until the gate opens.
race_one_done() { [[ -s $T/raceA.status || -s $T/raceB.status ]]; }
wait_for 120 race_one_done; touch "$T/race-gate"
wait "$race_a"; wait "$race_b"; race_a_status=$(cat "$T/raceA.status"); race_b_status=$(cat "$T/raceB.status")
unset CODER_GATE PYTHONPATH
name='parallel admission race'; check race_results_ok
fi
if case_wanted 'non-git workspace reaches coder and ready | agy coder without --model gets agy-gemini pool | non-git workspace refuses symlinked same worktree | non-git workspace admits distinct worktree while live | workspace wait prints workspace report path | workspace refuses shared second worktree'; then
# Workspace root is not a repository; tasks use independent external worktrees.
mkdir -p "$T/workspace/build/tasks"
git -C "$T/worktree" worktree add -q -b workspace-second "$T/worktree-second" HEAD
ln -s "$T/worktree" "$T/worktree-link"
for task in wsA wsB wsSame; do
    wt="$T/worktree"; [[ $task == wsB ]] && wt="$T/worktree-second"
    [[ $task == wsSame ]] && wt="$T/worktree-link/"
    python3 - "$T/workspace/build/tasks/$task.json" "$wt" <<'PYWORKSPACE'
import json, sys
with open(sys.argv[1], 'w') as f:
    json.dump({'base': 'dev', 'repos': [{'repo': 'app', 'worktree': sys.argv[2]}]}, f)
PYWORKSPACE
done
printf 'Owns: `alpha/`\n\n## Verify\n- true\n' > "$T/workspace/a.md"
printf 'Owns: `beta/`\n\n## Verify\n- true\n' > "$T/workspace/b.md"
: > "$T/calls"
( cd "$T/workspace" && "$SOURCE/bin/agent-chain" wsA --brief a.md --reviewer deepseek -- agent-agy wsA --model gemini-4-hydrogen-high prompt >"$T/ws-ready.out" 2>&1 ); ws_ready=$?
name='non-git workspace reaches coder and ready'; check test "$ws_ready" -eq 0; check contains "$T/calls" 'agent-agy'; check contains "$T/workspace/build/logs/wsA.chain.md" 'State: READY'
rm -rf "$AGENT_RUNS_DIR/chains"
rm -f "$T/ws-gate"
( cd "$T/workspace" && MAX_WORKERS=2 CODER_GATE="$T/ws-gate" "$SOURCE/bin/agent-chain" wsA --brief a.md --reviewer deepseek -- agent-agy wsA prompt >"$T/wsA.out" 2>&1 ) & ws_pid=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/chains/wsA.json"
wsA_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool"))' "$AGENT_RUNS_DIR/chains/wsA.json")
name='agy coder without --model gets agy-gemini pool'; check test "$wsA_pool" = "agy-gemini"
( cd "$T/workspace" && MAX_WORKERS=2 "$SOURCE/bin/agent-chain" wsSame --brief b.md --reviewer deepseek -- agent-agy wsSame --model claude-sonnet-5-5-medium prompt >"$T/wsSame.out" 2>&1 ); ws_same=$?
name='non-git workspace refuses symlinked same worktree'; check test "$ws_same" -eq 2; check contains "$T/wsSame.out" 'needs its own worktree'
( cd "$T/workspace" && MAX_WORKERS=2 "$SOURCE/bin/agent-chain" wsB --brief b.md --reviewer deepseek -- agent-agy wsB --model claude-sonnet-5-5-medium prompt >"$T/wsB.out" 2>&1 ); ws_b=$?
name='non-git workspace admits distinct worktree while live'; check test "$ws_b" -eq 0; check kill -0 "$ws_pid"; check contains "$T/workspace/build/logs/wsB.chain.md" 'State: READY'
touch "$T/ws-gate"; wait "$ws_pid"; ws_a=$?; check test "$ws_a" -eq 0
ws_wait=$("$SOURCE/bin/agent-chain" --wait wsA --minutes 1); ws_wait_status=$?
name='workspace wait prints workspace report path'; check test "$ws_wait_status" -eq 0; check test "$ws_wait" = "$(printf 'wsA READY\nchain: %s/build/logs/wsA.chain.md' "$T/workspace")"

# Each task has two repos; their first worktrees differ but their second is shared.
git -C "$T/worktree" worktree add -q -b workspace-third "$T/worktree-third" HEAD
python3 - "$T/workspace/build/tasks" "$T/worktree" "$T/worktree-second" "$T/worktree-third" <<'PYMULTI'
import json, os, sys
state_dir, first, shared, third = sys.argv[1:]
for ident, wt in [('multiA', first), ('multiB', third)]:
    with open(os.path.join(state_dir, ident + '.json'), 'w') as f:
        json.dump({'base': 'dev', 'repos': [{'repo': 'first', 'worktree': wt}, {'repo': 'shared', 'worktree': shared}]}, f)
PYMULTI
printf 'Owns: `alpha/`\n\n## Verify\nVerify cwd: first\n- true\n' > "$T/workspace/multi-a.md"
printf 'Owns: `beta/`\n\n## Verify\nVerify cwd: first\n- true\n' > "$T/workspace/multi-b.md"
rm -rf "$AGENT_RUNS_DIR/chains"
rm -f "$T/multi-gate"
( cd "$T/workspace" && MAX_WORKERS=2 CODER_GATE="$T/multi-gate" "$SOURCE/bin/agent-chain" multiA --brief multi-a.md --reviewer deepseek -- agent-agy multiA --model gemini-4-hydrogen-high prompt >"$T/multiA.out" 2>&1 ) & multi_pid=$!
wait_for 60 test -f "$AGENT_RUNS_DIR/chains/multiA.json"
( cd "$T/workspace" && MAX_WORKERS=2 "$SOURCE/bin/agent-chain" multiB --brief multi-b.md --reviewer deepseek -- agent-agy multiB --model claude-sonnet-5-5-medium prompt >"$T/multiB.out" 2>&1 ); multi_status=$?
name='workspace refuses shared second worktree'; check test "$multi_status" -eq 2; check contains "$T/multiB.out" 'needs its own worktree'; check kill -0 "$multi_pid"
touch "$T/multi-gate"; wait "$multi_pid"; multi_a=$?; check test "$multi_a" -eq 0
fi
if case_wanted 'chain phase captures'; then
# Capture the registry from inside each stage, including the fix Verify.
reset_case; CAPTURE_PHASE=1; export CAPTURE_PHASE
makebrief 'cat "$AGENT_RUNS_DIR/chains/task.json" >> "$T/verify-phases.jsonl"; echo >> "$T/verify-phases.jsonl"; : tracked'
REVIEW_VERDICT=FIX FIX_PATH=tracked; export REVIEW_VERDICT FIX_PATH
run_chain; name='chain phase captures'; check test "$code" -eq 0
python3 - "$T" "$AGENT_RUNS_DIR" <<'PYPHASE' || failed=$((failed+1))
import json, os, sys
root, runs = sys.argv[1:]
assert json.load(open(os.path.join(root, 'coder-phase.json')))['phase'] == 'coding'
records = [json.loads(line) for line in open(os.path.join(root, 'verify-phases.jsonl'))]
assert [r['phase'] for r in records] == ['verify', 'verify-fix']
command = 'cat "$AGENT_RUNS_DIR/chains/task.json" >> "$T/verify-phases.jsonl"; echo >> "$T/verify-phases.jsonl"; : tracked'
assert all(r['phase_detail'] == command and r['phase_started'] for r in records)
assert json.load(open(os.path.join(runs, 'chains', 'task.json')))['phase'] == 'done'
PYPHASE
unset CAPTURE_PHASE FIX_PATH

fi
if case_wanted 'resumed coder inherits quota pool from run record'; then
# Resumed coder inherits quota pool of recorded run.
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'gpt-6-luna', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last "x" >"$T/resume-codex.out" 2>&1; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool"))' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder inherits quota pool from run record'; check test "$resume_code" -eq 0; check test "$task_pool" = "codex"
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"

fi
if case_wanted 'resumed coder ignores foreign cwd record'; then
# Foreign-cwd record falls back to tool-default (empty for codex).
reset_case; rm -rf "$AGENT_RUNS_DIR/chains"
mkdir -p "$T/other-repo"
python3 - "$AGENT_RUNS_DIR/resumedTask.run.json" "$T/other-repo" <<'PYRECORD'
import json, sys
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    json.dump({'model': 'gpt-6-luna', 'cwd': sys.argv[2]}, f)
PYRECORD
"$SOURCE/bin/agent-chain" resumedTask --brief brief.md --reviewer deepseek -- agent-codex resumedTask --resume last "x" >"$T/resume-foreign.out" 2>"$T/resume-foreign.err"; resume_code=$?
task_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/resumedTask.json")
name='resumed coder ignores foreign cwd record'; check test "$resume_code" -eq 0; check test -z "$task_pool"; check contains "$T/resume-foreign.err" 'ignoring registry of resumedTask from another repo'
rm -f "$AGENT_RUNS_DIR/resumedTask.run.json"

fi
suite_done
