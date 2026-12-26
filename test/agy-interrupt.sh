#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Shell tests for agy stream interruption auto-resume and exit mapping.
# Usage: bash test/agy-interrupt.sh
export AGENT_NOTIFY=0  # tests never fire real desktop notifications or sounds
export AGENT_KIT_NO_ADDENDUM=1  # launchers skip the registry prompt addendum
export AGENT_AGY_NO_MODEL_CHECK=1
export AGENT_NOTIFY_CHILD_TIMEOUT=0.2
export AGENT_RUN_WATCHDOG_INTERVAL=0.05
export AGENT_RUN_NETWATCH_INTERVAL=0.02
export LANG="${LANG:-C.UTF-8}"
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export AGENT_AGY_ACCOUNTS_DIR="$T/no-agy-accounts"
export AGENT_RUNS_DIR="$T/runs"
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }

REPO="$(cd "$T" && mkdir repo && cd repo && git init -q && pwd -P)"
printf '[agents]\nallowed = ["agy"]\n' >"$REPO/.agent-kit.toml"
mkdir -p "$REPO/build/logs"

AGY_BIN="$T/agy-bin"; mkdir -p "$AGY_BIN"
AGY_STATE="$T/agy-state.json"
export AGY_STATE
echo "[]" > "$AGY_STATE"
cat >"$AGY_BIN/agy" <<'EOF'
#!/usr/bin/env python3
import json, os, sys, time

if len(sys.argv) >= 3 and sys.argv[1] == "-p" and sys.argv[2] == "/usage":
    print("Claude and GPT models\tWeekly Limit Remaining\t90%\tsoon")
    raise SystemExit(0)

state_path = os.environ["AGY_STATE"]
records = []
if os.path.exists(state_path):
    try:
        records = json.load(open(state_path, encoding="utf-8"))
    except Exception:
        records = []
records.append({
    "argv": sys.argv[1:],
})
with open(state_path, "w", encoding="utf-8") as handle:
    json.dump(records, handle)

seq_str = os.environ.get("AGY_SEQ", "success")
seq = [x.strip() for x in seq_str.split(",") if x.strip()]
call_idx = len(records) - 1
item = seq[call_idx] if call_idx < len(seq) else "success"

conv_id = "deed7d17-9163-4b25-8b59-bde69923239c"

if item == "interrupt":
    print(json.dumps({
        "event": "result",
        "result": {
            "conversation_id": conv_id,
            "status": "ERROR",
            "response": "Now write the report:\n...",
            "error": "The stream was interrupted. Please continue the task you were working on.",
            "duration_seconds": 222.86,
            "num_turns": 1,
            "usage": {
                "input_tokens": 41080,
                "output_tokens": 10789,
                "thinking_tokens": 0,
                "cache_read_tokens": 241313,
                "total_tokens": 51869
            },
            "finished_reason": "error"
        }
    }))
    raise SystemExit(0)
elif item == "interrupt_then_success":
    print(json.dumps({
        "event": "result",
        "result": {
            "conversation_id": conv_id,
            "status": "ERROR",
            "response": "Interrupted draft response",
            "error": "The stream was interrupted. Please continue the task you were working on.",
            "usage": {"input_tokens": 100, "output_tokens": 20, "thinking_tokens": 0, "cache_read_tokens": 50}
        }
    }))
    print(json.dumps({
        "event": "result",
        "result": {
            "conversation_id": conv_id,
            "status": "SUCCESS",
            "response": "Final success response",
            "usage": {"input_tokens": 200, "output_tokens": 50, "thinking_tokens": 20, "cache_read_tokens": 160}
        }
    }))
    raise SystemExit(0)
elif item == "interrupt_hang":
    print(json.dumps({
        "event": "result",
        "result": {
            "conversation_id": conv_id,
            "status": "ERROR",
            "response": "Interrupted draft response",
            "error": "The stream was interrupted. Please continue the task you were working on.",
            "usage": {"input_tokens": 100, "output_tokens": 20, "thinking_tokens": 0, "cache_read_tokens": 50}
        }
    }))
    sys.stdout.flush()
    time.sleep(30)
    raise SystemExit(0)
elif item.startswith("error:") or item == "other":
    err_msg = item[6:] if item.startswith("error:") else "Quota exceeded"
    print(json.dumps({
        "event": "result",
        "result": {
            "conversation_id": conv_id,
            "status": "ERROR",
            "response": "Other error response",
            "error": err_msg,
            "duration_seconds": 10.0,
            "num_turns": 1,
            "usage": {
                "input_tokens": 100,
                "output_tokens": 30,
                "thinking_tokens": 10,
                "cache_read_tokens": 80
            }
        }
    }))
    raise SystemExit(0)
else:
    print(json.dumps({
        "event": "result",
        "result": {
            "conversation_id": conv_id,
            "status": "SUCCESS",
            "response": "Final success response",
            "duration_seconds": 15.0,
            "num_turns": 1,
            "usage": {
                "input_tokens": 200,
                "output_tokens": 50,
                "thinking_tokens": 20,
                "cache_read_tokens": 160
            }
        }
    }))
    raise SystemExit(0)
EOF
chmod +x "$AGY_BIN/agy"

# 1. interrupt,success: exit 0; stub called twice, second call has --conversation <same id> and the resume prompt; .pm has auto-resume 1/2; .out ends with the second run's response.
echo "[]" > "$AGY_STATE"
(cd "$REPO" && env AGY_SEQ="interrupt,success" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" INT-SUCC "test prompt" >/dev/null 2>&1); st=$?
calls=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")
c2_conv=$(python3 -c 'import json,sys; argv=json.load(open(sys.argv[1]))[1]["argv"]; print(argv[argv.index("--conversation")+1] if "--conversation" in argv else "missing")' "$AGY_STATE")
c2_prompt=$(python3 -c 'import json,sys; argv=json.load(open(sys.argv[1]))[1]["argv"]; p=argv[argv.index("-p")+1] if "-p" in argv else ""; print("found" if "The stream was interrupted. Continue the task from where you stopped; do not redo finished steps." in p else "missing")' "$AGY_STATE")
pm_resume=$(grep -c 'worker stream interrupted (auto-resume 1/2)' "$REPO/build/logs/INT-SUCC.pm" || true)
out_ends=$(python3 -c 'import sys; lines=[line.strip() for line in open(sys.argv[1]).readlines() if line.strip()]; print("ok" if len(lines)>=2 and lines[-2]=="Final success response" and lines[-1].startswith("usage:") else f"bad:{lines}")' "$REPO/build/logs/INT-SUCC.out")
ok "interrupt,success exits 0" "$st" "0"
ok "interrupt,success called twice" "$calls" "2"
ok "interrupt,success call 2 has same conv id" "$c2_conv" "deed7d17-9163-4b25-8b59-bde69923239c"
ok "interrupt,success call 2 has resume prompt" "$c2_prompt" "found"
ok "interrupt,success pm has auto-resume 1/2" "$pm_resume" "1"
ok "interrupt,success out ends with second response" "$out_ends" "ok"

# 2. interrupt,interrupt,interrupt with default --auto-resume 2: exit 7; 3 calls; .out has agy: stream interrupted:; .pm last line names --resume last.
echo "[]" > "$AGY_STATE"
(cd "$REPO" && env AGY_SEQ="interrupt,interrupt,interrupt" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" INT-FAIL "test prompt" >/dev/null 2>&1); st=$?
calls=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")
has_stream_interrupted=$(grep -c 'agy: stream interrupted:' "$REPO/build/logs/INT-FAIL.out" || true)
pm_last=$(tail -n 1 "$REPO/build/logs/INT-FAIL.pm")
pm_has_resume_last=$(echo "$pm_last" | grep -c -- '--resume last' || true)
reg_status=$(python3 -c "import json; print(json.load(open('$AGENT_RUNS_DIR/INT-FAIL.run.json'))['status'])")
ok "interrupt,interrupt,interrupt exits 7" "$st" "7"
ok "interrupt,interrupt,interrupt called 3 times" "$calls" "3"
ok "interrupt,interrupt,interrupt out has agy: stream interrupted:" "$has_stream_interrupted" "1"
ok "interrupt,interrupt,interrupt pm last line names --resume last" "$pm_has_resume_last" "1"
ok "interrupt,interrupt,interrupt registry status has interrupted" "$reg_status" "interrupted: The stream was interrupted. Please continue the task you were working on."

# 3. --auto-resume 0 with interrupt: exit 7 after 1 call.
echo "[]" > "$AGY_STATE"
(cd "$REPO" && env AGY_SEQ="interrupt" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" INT-NORES --auto-resume 0 "test prompt" >/dev/null 2>&1); st=$?
calls=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")
ok "auto-resume 0 with interrupt exits 7" "$st" "7"
ok "auto-resume 0 called 1 time" "$calls" "1"

# 4. other ERROR (error":"Quota exceeded"): 1 call, .out has agy error: Quota exceeded, exit as today (0).
echo "[]" > "$AGY_STATE"
(cd "$REPO" && env AGY_SEQ="error:Quota exceeded" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" INT-QUOTA "test prompt" >/dev/null 2>&1); st=$?
calls=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")
has_quota_err=$(grep -c 'agy error: Quota exceeded' "$REPO/build/logs/INT-QUOTA.out" || true)
ok "other ERROR exits 0" "$st" "0"
ok "other ERROR called 1 time" "$calls" "1"
ok "other ERROR out has agy error: Quota exceeded" "$has_quota_err" "1"

# 5. success only: exit 0, 1 call, no agy: error line (regression).
echo "[]" > "$AGY_STATE"
(cd "$REPO" && env AGY_SEQ="success" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" INT-PLAIN "test prompt" >/dev/null 2>&1); st=$?
calls=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")
has_agy_err=$(grep -c '^agy' "$REPO/build/logs/INT-PLAIN.out" || true)
ok "success only exits 0" "$st" "0"
ok "success only called 1 time" "$calls" "1"
ok "success only has no agy: line" "$has_agy_err" "0"

# 5b. error result followed by success result in same run: second result wins, exit 0, no marker.
echo "[]" > "$AGY_STATE"
(cd "$REPO" && env AGY_SEQ="interrupt_then_success" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" INT-THEN-SUCC "test prompt" >/dev/null 2>&1); st=$?
calls=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")
has_agy_err=$(grep -c 'agy: stream interrupted:' "$REPO/build/logs/INT-THEN-SUCC.out" || true)
reg_status=$(python3 -c "import json; print(json.load(open('$AGENT_RUNS_DIR/INT-THEN-SUCC.run.json'))['status'])")
ok "interrupt then success exits 0" "$st" "0"
ok "interrupt then success called 1 time" "$calls" "1"
ok "interrupt then success out has no interrupted line" "$has_agy_err" "0"
ok "interrupt then success registry status is exit 0" "$reg_status" "exit 0"

# 5c. under 2 min left: auto-resume skipped, exit 7 after 1 call.
echo "[]" > "$AGY_STATE"
(cd "$REPO" && env AGY_SEQ="interrupt" PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" INT-UNDER2 --minutes 1 "test prompt" >/dev/null 2>&1); st=$?
calls=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")
pm_last=$(tail -n 1 "$REPO/build/logs/INT-UNDER2.pm")
pm_has_resume_last=$(echo "$pm_last" | grep -c -- '--resume last' || true)
ok "under 2 min left with interrupt exits 7" "$st" "7"
ok "under 2 min left called 1 time" "$calls" "1"
ok "under 2 min left pm names --resume last" "$pm_has_resume_last" "1"

# 5d. watchdog cap kill keeping 124 while interruption marker exists.
echo "[]" > "$AGY_STATE"
(cd "$REPO" && env AGY_SEQ="interrupt_hang" AGENT_RUN_TEST_CAP_SECONDS=1 PATH="$AGY_BIN:$HERE/bin:$PATH" /bin/bash "$HERE/bin/agent-agy" INT-KILL --minutes 0 "test prompt" >/dev/null 2>&1); st=$?
calls=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")
reg_status=$(python3 -c "import json; print(json.load(open('$AGENT_RUNS_DIR/INT-KILL.run.json'))['status'][:7])")
ok "interrupted run killed at cap keeps exit 124" "$st" "124"
ok "interrupted run killed at cap registry status starts with killed:" "$reg_status" "killed:"

# 6. chain mapping: coder exit 7 -> NEEDS-PM: coder interrupted (resume); exit 3 -> coder exit 3.
# Running agent-chain requires >40 lines of setup (git origin, remotes, admission locks, chain registry, brief);
# test the mapping by verifying the dispatch lines in lib/chain-flow.sh as specified in the brief.
[[ -r $HERE/lib/chain-flow.sh ]] || { echo "FAIL: lib/chain-flow.sh missing" >&2; exit 1; }
has_chain_interrupted_map=$(grep -c "STATE='NEEDS-PM: coder interrupted (resume)'" "$HERE/lib/chain-flow.sh" || true)
has_chain_exit_map=$(grep -c 'STATE="NEEDS-PM: coder exit \$CODER_EXIT"' "$HERE/lib/chain-flow.sh" || true)
[[ $has_chain_interrupted_map -ge 1 && $has_chain_exit_map -ge 1 ]] || { echo "FAIL: chain coder exit mapping text not found in lib/chain-flow.sh" >&2; exit 1; }
ok "chain maps coder exit 7 to coder interrupted (resume)" "$has_chain_interrupted_map" "1"
ok "chain maps other non-zero coder exit to coder exit N" "$has_chain_exit_map" "1"

# Resuming a recorded Claude run requires explicit authorization.
echo '[]' > "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" bash "$HERE/bin/agent-agy" CLAUDE-RESUME --model claude-sonnet-4-6 --allow-claude 'test' >/dev/null 2>&1); st=$?
ok 'Claude initial run' "$st" 0
echo '[]' > "$AGY_STATE"
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" bash "$HERE/bin/agent-agy" CLAUDE-RESUME --resume last 'test' >"$T/claude-error" 2>&1); st=$?
ok 'Claude resume requires flag' "$st" 2
ok 'Claude resume did not call agy' "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$AGY_STATE")" 0
ok 'Claude resume explains flag' "$(grep -c 'previous run used claude-sonnet-4-6; pass --allow-claude (or --model)' "$T/claude-error")" 1
(cd "$REPO" && PATH="$AGY_BIN:$HERE/bin:$PATH" bash "$HERE/bin/agent-agy" CLAUDE-RESUME --resume last --allow-claude 'test' >/dev/null 2>&1); st=$?
ok 'Claude resume with flag' "$st" 0
ok 'Claude resume carries model' "$(python3 -c 'import json,sys; print(int(any("claude-sonnet-4-6" in r["argv"] for r in json.load(open(sys.argv[1])))))' "$AGY_STATE")" 1

if (( FAIL != 0 )); then
    exit 1
fi
exit 0
