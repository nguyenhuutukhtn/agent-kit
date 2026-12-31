#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on effort, reviewers, opencode (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
REVIEWER_CASES=(
    'chain codex reviewer resume'
    'chain tester files reach reviewer without tree-changed'
    'chain reviewer edit after tester still caught'
    'chain hub brief reviewer and tester prompts use snapshot'
    'chain repo brief prompts keep passed path'
    'chain opencode reviewer diff file'
    'chain agy reviewer diff write failure'
    'chain agy coder passthrough'
    'chain wrong tool reviewer refused | chain agy reviewer bad model | chain trap leaves /dev/null alone'
    'chain reviewer quota refusal picks next route'
    'chain reviewer quota exhausted every route'
    'chain reviewer nostart labels and writes launch log'
    'chain tester nostart labels and writes launch log'
    'chain reviewer started run hits limit stays cap'
    'chain stale review log rotated and never read as verdict'
)
if [[ -z ${CHAIN_CASE:-} && -z ${REVIEWER_CASE_CHILD:-} ]]; then
    jobs=${REVIEWER_CASE_JOBS:-${#REVIEWER_CASES[@]}}
    run_cases_parallel "$SOURCE/test/chain-reviewers.sh" REVIEWER_CASE_CHILD "$jobs" "${REVIEWER_CASES[@]}"
    suite_done
fi
if case_wanted 'chain codex reviewer resume'; then
reset_case; REVIEWER=codex:gpt-6-luna REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain codex reviewer resume'; check test "$code" -eq 0; check count_is agent-codex 2; check resume_ok agent-codex
fi
if case_wanted 'chain wrong tool reviewer refused | chain agy reviewer bad model | chain trap leaves /dev/null alone'; then
reset_case; rm -f build/logs/task.chain.md; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:deepseek-flash -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; name='chain wrong tool reviewer refused'; check test "$code" -eq 2; check contains "$T/stderr" 'agent-chain: --reviewer codex:deepseek-flash: models: deepseek-flash is a deepseek model, not codex'; check test ! -s "$T/calls"; check test ! -e build/logs/task.chain.md
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer agy: -- agent-agy task prompt >/dev/null 2>&1; code=$?; name='chain agy reviewer bad model'; check test "$code" -eq 2
# The EXIT trap must not remove /dev/null when FIX_STAT/FIX_INDEX were never set: a brief without
# a Verify block fails after the trap is installed and still leaves /dev/null alone.
printf 'no verify block\n' > brief.md
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >/dev/null 2>"$T/trap.err"; code=$?
name='chain trap leaves /dev/null alone'; check trap_clean
fi
if case_wanted 'chain opencode reviewer diff file'; then
reset_case; oc_models; echo modified >> tracked; echo untracked > extra-file; REVIEWER=opencode; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-qwen task prompt >/dev/null 2>&1; code=$?; name='chain opencode reviewer diff file'; check test "$code" -eq 0; check count_is agent-opencode 1; check argv_ok 1 agent-opencode task-review --role review --minutes 75; check contains build/logs/task.chain.md 'opencode'; check contains build/logs/task.chain.md 'State: READY'; check contains build/logs/task-review.diff 'initialmodified'; check contains build/logs/task-review.diff 'extra-file'; check contains "$T/review-1.argv" 'build/logs/task-review.diff'; check contains "$T/review-1.argv" 'do not run git'; check not_contains "$T/review-1.argv" 'review git diff'; rm -f extra-file; rm -f "$AGENT_KIT_MODELS"
fi
if case_wanted 'chain agy reviewer diff write failure'; then
reset_case; mkdir -p build/logs; rm -f build/logs/task-review.diff; ln -s "$T/refused-diff" build/logs/task-review.diff; REVIEWER=agy:gemini-4-argon-medium; run_chain; name='chain agy reviewer diff write failure'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: cannot write review diff'; check test -s build/logs/task.chain.log; rm -f build/logs/task-review.diff
fi
if case_wanted 'chain agy coder passthrough'; then
reset_case; REVIEWER=deepseek; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-agy task --model gemini-4-argon-medium --preset worktree 'coder prompt' >/dev/null 2>&1; code=$?; name='chain agy coder passthrough'; check test "$code" -eq 0; check contains "$T/calls" "$(printf 'agent-agy\ttask\t--model\tgemini-4-argon-medium\t--preset\tworktree\tcoder prompt')"
fi
if case_wanted 'chain tester files reach reviewer without tree-changed'; then
reset_case; { printf 'Size: M\n'; cat brief.md; } > brief.m && mv brief.m brief.md; TEST_WRITE=tester-test.txt; export TEST_WRITE; REVIEWER=agy:gemini-4-argon-medium; EXTRA=(--tester codex:gpt-6-luna); run_chain; name='chain tester files reach reviewer without tree-changed'; check test "$code" -eq 0; check count_is agent-codex 1; check contains build/logs/task-review.diff 'tester-test.txt'; check not_contains build/logs/task.chain.md 'reviewer changed the tree'; rm -f tester-test.txt; unset TEST_WRITE
fi
if case_wanted 'chain reviewer edit after tester still caught'; then
reset_case; { printf 'Size: M\n'; cat brief.md; } > brief.m && mv brief.m brief.md; TEST_WRITE=tester-test.txt; export TEST_WRITE; CHANGE_TREE=1; export CHANGE_TREE; REVIEWER=agy:gemini-4-argon-medium; EXTRA=(--tester codex:gpt-6-luna); run_chain; name='chain reviewer edit after tester still caught'; check test "$code" -ne 0; check contains build/logs/task.chain.md 'reviewer changed the tree'; rm -f tester-test.txt; unset TEST_WRITE CHANGE_TREE; git checkout -- tracked
fi
if case_wanted 'chain hub brief reviewer and tester prompts use snapshot'; then
reset_case; mkdir -p "$T/hub/tasks"; { printf 'Size: M\n'; cat brief.md; } > "$T/hub/tasks/task.md"
"$SOURCE/bin/agent-chain" task --brief "$T/hub/tasks/task.md" --reviewer deepseek -- agent-agy task prompt >/dev/null 2>&1; code=$?
name='chain hub brief reviewer and tester prompts use snapshot'
check test "$code" -eq 0
check contains build/logs/task.review.prompt "Brief: $(pwd -P)/build/logs/task.brief.md"
check contains build/logs/task.test.prompt "Brief: $(pwd -P)/build/logs/task.brief.md"
check not_contains build/logs/task.review.prompt "$T/hub"
check not_contains build/logs/task.test.prompt "$T/hub"
check not_contains "$T/calls" "$T/hub"
fi
if case_wanted 'chain repo brief prompts keep passed path'; then
reset_case; EXTRA=(--tester codex:gpt-6-luna); run_chain; name='chain repo brief prompts keep passed path'
check test "$code" -eq 0
check contains build/logs/task.review.prompt "Brief: $(pwd -P)/brief.md"
check contains build/logs/task.test.prompt "Brief: $(pwd -P)/brief.md"
check not_contains build/logs/task.review.prompt "Brief: $(pwd -P)/build/logs/task.brief.md"
check not_contains build/logs/task.test.prompt "Brief: $(pwd -P)/build/logs/task.brief.md"
fi
# write route pick stub for the chain reviewer cases.
write_route_pick_stub() {
    rm -f "$T/bin/agent-route"
    cat > "$T/bin/agent-route" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/pick-calls"
if [[ ${1:-} != pick ]]; then exit 0; fi
python3 - "$PICK_MODE" <<'PY'
import json, sys
mode = sys.argv[1]
def cand(name, tool, model, family, launch):
    return {"name": name, "tool": tool, "id": model, "family": family,
            "cost_class": "subscription", "quota_pool": "agy-claude", "quota": "50%",
            "effort": "", "minutes": 15, "ask": "no", "account": "",
            "launch": launch, "note": ""}
sonnet = cand("agy-sonnet", "agy", "claude-sonnet-5-5-medium", "claude",
              "agent-agy <ID> --model claude-sonnet-5-5-medium --minutes 15")
if mode == "quota-next":
    cands = [sonnet,
             cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "deepseek",
                  "agent-deepseek <ID> --effort high --minutes 60")]
else:
    cands = [sonnet,
             cand("agy-opus", "agy", "claude-opus-5-5-medium", "claude",
                  "agent-agy <ID> --model claude-opus-5-5-medium --minutes 15")]
print(json.dumps({"role": "review", "size": "S", "risk": "low", "candidates": cands, "skipped": []}))
PY
SH
    chmod +x "$T/bin/agent-route"
}
# write quota next launchers for the chain reviewer cases.
write_quota_next_launchers() {
    rm -f "$T/bin/agent-agy"
    cat > "$T/bin/agent-agy" <<'SH'
#!/usr/bin/env bash
if [[ ${1:-} == task-review ]]; then
    printf 'agent-agy: Claude pool low (weekly=15%% five-hour=100%%, min=20%%): use real Claude\n' >&2
    exit 4
fi
exec "$T/bin/fake" "$@"
SH
    chmod +x "$T/bin/agent-agy"
    ln -sf fake "$T/bin/agent-deepseek"
}
# write quota all launchers for the chain reviewer cases.
write_quota_all_launchers() {
    rm -f "$T/bin/agent-agy"
    cat > "$T/bin/agent-agy" <<'SH'
#!/usr/bin/env bash
if [[ ${1:-} == task-review ]]; then
    if [[ " $* " == *" --model claude-opus-5-5-medium "* ]]; then
        printf 'default: claude weekly 0%% five-hour 100%%\n' >&2
    else
        printf 'agent-agy: Claude pool low (weekly=15%% five-hour=100%%, min=20%%): use real Claude\n' >&2
    fi
    exit 4
fi
exec "$T/bin/fake" "$@"
SH
    chmod +x "$T/bin/agent-agy"
}
# write a deepseek launcher whose task-review branch runs the given shell text.
write_deepseek_launcher() {
    rm -f "$T/bin/agent-deepseek"
    {
        cat <<'SH'
#!/usr/bin/env bash
name=${0##*/}
printf '%s' "$name" >> "$T/calls"
for arg in "$@"; do printf '\t%s' "$arg" >> "$T/calls"; done
printf '\n' >> "$T/calls"
if [[ ${1:-} == task-review ]]; then
SH
        printf '%s\n' "$1"
        cat <<'SH'
fi
exec "$T/bin/fake" "$@"
SH
    } > "$T/bin/agent-deepseek"
    chmod +x "$T/bin/agent-deepseek"
}
# write nostart launcher for the chain reviewer cases.
write_nostart_launcher() {
    write_deepseek_launcher '    printf "agent-deepseek: no usable account\n" >&2
    printf "api_key=supersecret\n" >&2
    exit 1'
}
# write cap launcher for the chain reviewer cases.
write_cap_launcher() {
    write_deepseek_launcher '    mkdir -p build/logs
    printf "session: abc\n" >> "build/logs/$1.log"
    exit 124'
}
# write tester nostart launcher for the chain reviewer cases.
write_tester_nostart_launcher() {
    rm -f "$T/bin/agent-deepseek"
    cat > "$T/bin/agent-deepseek" <<'SH'
#!/usr/bin/env bash
if [[ ${1:-} == task-test ]]; then
    printf 'agent-deepseek: tester refused before start\n' >&2
    printf 'token=supersecret\n' >&2
    exit 1
fi
exec "$T/bin/fake" "$@"
SH
    chmod +x "$T/bin/agent-deepseek"
}
# run chain auto for the chain reviewer cases.
run_chain_auto() {
    "$SOURCE/bin/agent-chain" task --brief brief.md --no-tester -- agent-agy task prompt >/dev/null 2>&1
    code=$?
}
if case_wanted 'chain reviewer quota refusal picks next route'; then
reset_case; write_route_pick_stub; write_quota_next_launchers
rm -f "$T/pick-calls" build/logs/task-review.launch.log
PICK_MODE=quota-next; export PICK_MODE
run_chain_auto
name='chain reviewer quota refusal picks next route'
check test "$code" -eq 0
check contains build/logs/task.chain.md 'State: READY'
check contains build/logs/task.chain.md '· quota ·'
check test "$(wc -l < "$T/pick-calls" | tr -d ' ')" -eq 2
check test ! -e build/logs/task-review.launch.log
check python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert [a["reviewer"] for a in r["review_attempts"]] == ["agy:claude-sonnet-5-5-medium", "deepseek"] and [a["end_reason"] for a in r["review_attempts"]] == ["quota", "verdict"], r["review_attempts"]' "$AGENT_RUNS_DIR/chains/task.json"
fi
if case_wanted 'chain reviewer quota exhausted every route'; then
reset_case; write_route_pick_stub; write_quota_all_launchers
rm -f "$T/pick-calls" build/logs/task-review.launch.log
{ printf '# T\nSize: M · Risk: high · Owns: tracked\n'; cat brief.md; } > brief.high && mv brief.high brief.md
PICK_MODE=quota-all; export PICK_MODE
run_chain_auto
name='chain reviewer quota exhausted every route'
check test "$code" -eq 6
check contains build/logs/task.chain.md 'State: NEEDS-PM: no reviewer: quota (agy-sonnet, agy-opus)'
check test "$(grep -c '· quota ·' build/logs/task.chain.md)" -eq 2
check python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert [a["end_reason"] for a in r["review_attempts"]] == ["quota", "quota"], r["review_attempts"]' "$AGENT_RUNS_DIR/chains/task.json"
check test "$(grep -c -- '--not-family gemini' "$T/pick-calls")" -eq "$(wc -l < "$T/pick-calls" | tr -d ' ')"
check test ! -e build/logs/task-review.launch.log
fi
if case_wanted 'chain reviewer nostart labels and writes launch log'; then
reset_case; write_nostart_launcher
rm -f build/logs/task-review.launch.log
REVIEWER=deepseek; export REVIEWER
run_chain
unset REVIEWER
name='chain reviewer nostart labels and writes launch log'
check test "$code" -eq 6
check contains build/logs/task.chain.md 'nostart'
check contains build/logs/task.chain.md 'agent-deepseek: no usable account'
check contains build/logs/task.chain.md '· nostart build/logs/task-review.launch.log ·'
check test -f build/logs/task-review.launch.log
check contains build/logs/task-review.launch.log 'agent-deepseek: no usable account'
check contains build/logs/task-review.launch.log 'api_key=***'
check not_contains build/logs/task-review.launch.log 'supersecret'
check not_contains "$T/calls" '--resume'
check count_is agent-deepseek 1
check not_contains build/logs/task.chain.md '· cap ·'
fi
if case_wanted 'chain tester nostart labels and writes launch log'; then
reset_case; write_tester_nostart_launcher
{ printf '# T\nSize: M\n'; cat brief.md; } > brief.m && mv brief.m brief.md
rm -f build/logs/task-test.launch.log build/logs/task-test.out
REVIEWER=deepseek; export REVIEWER
run_chain
unset REVIEWER
name='chain tester nostart labels and writes launch log'
check test "$code" -eq 6
check contains build/logs/task.chain.md 'Test verdict: nostart'
check contains build/logs/task.chain.md 'agent-deepseek: tester refused before start'
check contains build/logs/task.chain.md 'build/logs/task-test.launch.log'
check test -f build/logs/task-test.launch.log
check contains build/logs/task-test.launch.log 'token=***'
check not_contains build/logs/task-test.launch.log 'supersecret'
check test ! -e build/logs/task-test.out
fi
if case_wanted 'chain reviewer started run hits limit stays cap'; then
reset_case; write_cap_launcher
rm -f build/logs/task-review.launch.log
REVIEWER=deepseek; export REVIEWER
run_chain
unset REVIEWER
name='chain reviewer started run hits limit stays cap'
check test "$code" -eq 6
check contains build/logs/task.chain.md '· cap ·'
check not_contains build/logs/task.chain.md 'nostart'
check test ! -e build/logs/task-review.launch.log
check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict'
fi
if case_wanted 'chain stale review log rotated and never read as verdict'; then
# A silent reviewer writes nothing; like the worker it publishes the whole worker log to .out, so an
# unrotated stale log holding an old VERDICT: PASS would be read as this run's verdict.
reset_case
write_deepseek_launcher '    if [[ -f build/logs/$1.log ]]; then
        cp "build/logs/$1.log" "build/logs/$1.out"
    fi
    exit 0'
rm -f build/logs/task-review.*.log
mkdir -p build/logs
printf 'session: old\nVERDICT: PASS\n' > build/logs/task-review.log
REVIEWER=deepseek; export REVIEWER
run_chain
unset REVIEWER
name='chain stale review log rotated and never read as verdict'
check test "$code" -eq 6
check not_contains build/logs/task.chain.md 'State: READY'
check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict'
check contains build/logs/task-review.1.log 'VERDICT: PASS'
check test ! -e build/logs/task-review.log
rm -f build/logs/task-review.*.log
fi
suite_done
