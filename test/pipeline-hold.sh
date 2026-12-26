#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline held and killed-in-review recovery
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 5. Chain killed mid-review -> --wait reports NEEDS-PM naming review; --rerun --from review recovers
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
GATE="$T/kill-review-gate"
rm -f "$GATE"
FAKE_REVIEW_GATE="$GATE" "$SOURCE/bin/agent-chain" KILL1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy KILL1 prompt >"$T/kill1.out" 2>&1 &
kpid=$!
wait_for 120 pipeline_stage_is KILL1 review running
kill -9 "$kpid" 2>/dev/null || true
wait_pid "$kpid" 30 2>/dev/null || true
wait_out=$("$SOURCE/bin/agent-chain" --wait KILL1 --minutes 1 2>&1)
wait_rc=$?
touch "$GATE"
kill_review_done() {
    if pgrep -f 'KILL1-review' >/dev/null 2>&1; then
        grep -q 'VERDICT: PASS' "$T/repo/build/logs/KILL1-review.out" 2>/dev/null
    else
        return 0
    fi
}
wait_for 120 kill_review_done
"$SOURCE/bin/agent-chain" --rerun KILL1 --from review >"$T/kill-rec.out" 2>"$T/kill-rec.err"
rec_rc=$?
rec_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/KILL1.pipeline.json")
ok "killed mid-review: --wait reports NEEDS-PM naming review; --rerun --from review recovers" "$([[ $wait_rc -eq 6 && "$wait_out" == *"NEEDS-PM"* && "$wait_out" == *"review"* && $rec_rc -eq 0 && $rec_state == READY ]] && echo 1 || echo 0)"

# ==============================================================================
# 6. Question while coding: HELD >= 5s while another chain runs; agent-answer after coder exited resumes -> READY
# ==============================================================================
reset_repo
git worktree add -q -b task/OTHER "$T/wt-other" HEAD
cat > "$T/brief-held.md" <<'MD'
# HELD1 — Held chain
Size: S · Owns: `app.txt`

## Output
- Follow PM answer from inbox

## Verify
```sh
true
```
MD
cat > "$T/brief-other.md" <<'MD'
# OTHER1 — Concurrent chain
Size: S · Owns: `other.txt`

## Verify
```sh
true
```
MD
export FAKE_CODER_ASK_NOWAIT=1
export FAKE_CODER_REPORT='- Follow PM answer from inbox — read PM-ANSWER from agent-ask --inbox and completed app.txt\n'
"$SOURCE/bin/agent-chain" HELD1 --brief "$T/brief-held.md" --reviewer deepseek -- agent-agy HELD1 --model gemini-4-hydrogen-high prompt >"$T/held1.out" 2>"$T/held1.err" &
hpid=$!

# Wait until HELD1 enters held state (coder has already exited!).
wait_for 120 pipeline_stage_is HELD1 code held "storage backend"
held_start=$(date +%s)
held_wait_out=$("$SOURCE/bin/agent-chain" --wait HELD1 --minutes 1 2>&1)
held_wait_rc=$?

# Run OTHER1 on separate worktree + separate pool (codex) while HELD1 is held.
(cd "$T/wt-other" && FAKE_CODER_ASK_NOWAIT=0 FAKE_CODER_REPORT="" "$SOURCE/bin/agent-chain" OTHER1 --brief "$T/brief-other.md" --reviewer deepseek -- agent-codex OTHER1 --model gpt-6.1-terra prompt >"$T/other1.out" 2>"$T/other1.err")
other_rc=$?

# Ensure HELD1 stayed held for >= 5 seconds and has not reached READY while unanswered.
while (( $(date +%s) - held_start < 5 )); do sleep 0.2; done
held_duration=$(( $(date +%s) - held_start ))
still_held=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; print("1" if p["state"]=="held" and s["code"]["status"]=="held" else "0")' "$AGENT_RUNS_DIR/chains/HELD1.pipeline.json")

# Answer AFTER the coder exited -> chain resumes coder, coder reads inbox, chain reaches READY.
"$SOURCE/bin/agent-answer" HELD1 "Use sqlite" >"$T/ans.out" 2>&1
wait_pid "$hpid" 180
held_rc=$?
held_final=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; print(p["state"], s["code"]["status"], s["code"]["attempt"])' "$AGENT_RUNS_DIR/chains/HELD1.pipeline.json")
inbox_saw=$(cat "$T/coder-inbox.HELD1" 2>/dev/null || true)
git worktree remove --force "$T/wt-other" >/dev/null 2>&1 || true
ok "HELD >= 5s while another chain runs; post-exit agent-answer resumes coder -> READY" "$([[ $held_wait_rc -eq 4 && "$held_wait_out" == *"Which storage backend?"* && $other_rc -eq 0 && $held_duration -ge 5 && $still_held == 1 && $held_rc -eq 0 && "$held_final" == "READY pass 2" && "$inbox_saw" == *"Use sqlite"* ]] && echo 1 || echo 0)"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
