#!/usr/bin/env bash
# Offline acceptance tests for the AK-pipeline-core state machine, HELD, acceptance gate,
# check reuse, --rerun, fork/join (test || review), fix budget, and round-2 escalation.
export AGENT_KIT_JAIL=off
set -uo pipefail

SOURCE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-test.XXXXXX")
export AGENT_AGY_ACCOUNTS_DIR="$T/no-agy-accounts"
export AGENT_KIT_NO_ADDENDUM=1
export AGENT_AGY_NO_MODEL_CHECK=1
export AGENT_RUNS_DIR="$T/runs"
export AGENT_KIT_CACHE="$T/cache"
export AGENT_KIT_MODELS="$T/models.toml"
export AGENT_KIT_NOW=2026-11-26T11:00:00Z
export AGENT_NOTIFY=0
export AGENT_CHAIN_POLL_SECONDS=0.1
export AGENT_CHAIN_WAIT_POLL_SECONDS=0.1
export AGENT_CHAIN_WAIT_REGISTER_SECONDS=5
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/bin" "$T/runs" "$T/cache" "$T/repo"
export T SOURCE

# Isolated models override ensuring active coding_high hierarchy for escalation tests.
cat > "$AGENT_KIT_MODELS" <<'TOML'
[routing]
coding_high = ["codex-sol", "codex-terra", "deepseek-flash", "luna-relay"]
TOML

# Initialize main test repo on branch main with origin remote.
cd "$T/repo" || exit 1
git init -q
git config user.email test@example.com
git config user.name test
printf 'v1\n' > app.txt
printf 'other\n' > other.txt
git add app.txt other.txt
git commit -qm init
git branch -M main
git remote add origin "$T/repo"
git update-ref refs/remotes/origin/main HEAD

# Real config.py for agent-kit config, plus simple root helper.
cat > "$T/bin/agent-kit" <<'SH'
#!/usr/bin/env bash
if [[ $1 == root ]]; then
    pwd
    [[ ${2:-} != --both ]] || echo repo
    exit 0
fi
if [[ $1 == config ]]; then
    shift
    exec python3 "$SOURCE/lib/config.py" "$@"
fi
exit 2
SH
chmod +x "$T/bin/agent-kit"

# Fake agent-task that counts `check` invocations.
cat > "$T/bin/agent-task" <<'SH'
#!/usr/bin/env bash
if [[ $1 == check ]]; then
    id=$2
    n=0
    [[ -f "$T/task-check-count.$id" ]] && n=$(cat "$T/task-check-count.$id")
    n=$((n + 1))
    echo "$n" > "$T/task-check-count.$id"
    echo "CHECK PASS $id (#$n)"
    exit "${FAKE_TASK_CHECK_FAIL:-0}"
fi
exit 0
SH
chmod +x "$T/bin/agent-task"

# Fake agent-status & agent-notify & agent-route & worker wrappers.
cat > "$T/bin/fake" <<'SH'
#!/usr/bin/env bash
name=${0##*/}
printf '%s' "$name" >> "$T/calls"
for arg in "$@"; do printf '\t%s' "$arg" >> "$T/calls"; done
printf '\n' >> "$T/calls"

case "$name" in
    agent-notify|agent-status)
        exit 0
        ;;
    agent-route)
        id=$1
        findings=$2
        n=0; [[ -f "$T/route-count.$id" ]] && n=$(cat "$T/route-count.$id")
        n=$((n + 1)); echo "$n" > "$T/route-count.$id"
        cp "$findings" "$T/routed.$id.$n"
        if [[ -n ${FAKE_FIX_TOUCH:-} ]]; then
            printf 'fix-%s\n' "$n" >> "$FAKE_FIX_TOUCH"
        fi
        exit 0
        ;;
    agent-agy|agent-codex|agent-deepseek|agent-claude|agent-opencode)
        id=$1
        shift
        role=""
        model=""
        is_resume=0
        prompt=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --role) role=$2; shift 2 ;;
                --model) model=$2; shift 2 ;;
                --resume) is_resume=1; shift 2 ;;
                --minutes|--effort|--provider|--providers|--account|--sandbox|--preset) shift 2 ;;
                --allow-claude|--jail) shift ;;
                *) prompt=$1; shift ;;
            esac
        done
        mkdir -p build/logs
        if [[ "$id" == *-test || "$role" == qc ]]; then
            base_id=${id%-test}
            n=0; [[ -f "$T/test-count.$base_id" ]] && n=$(cat "$T/test-count.$base_id")
            n=$((n + 1)); echo "$n" > "$T/test-count.$base_id"
            printf '%s\n' "$prompt" > "$T/test-prompt.$base_id.$n"
            printf '%s\t%s\n' "$name" "$model" > "$T/test-runner.$base_id.$n"
            [[ -z ${FAKE_TEST_SLEEP:-} ]] || sleep "$FAKE_TEST_SLEEP"
            verdict=${FAKE_TEST_VERDICT:-PASS}
            if [[ $n -eq 2 && -n ${FAKE_TEST_VERDICT_2:-} ]]; then verdict=$FAKE_TEST_VERDICT_2; fi
            if [[ $n -ge 3 && -n ${FAKE_TEST_VERDICT_3:-} ]]; then verdict=$FAKE_TEST_VERDICT_3; fi
            if [[ $verdict == FAIL ]]; then
                printf 'Acceptance check failed: expected updated output\nVERDICT: FAIL\n' > "build/logs/$id.out"
            elif [[ $verdict == PASS ]]; then
                printf 'All acceptance checks passed\nVERDICT: PASS\n' > "build/logs/$id.out"
            else
                printf 'No verdict produced\n' > "build/logs/$id.out"
            fi
            exit 0
        fi
        if [[ "$id" == *-review || "$role" == review ]]; then
            base_id=${id%-review}
            n=0; [[ -f "$T/review-count.$base_id" ]] && n=$(cat "$T/review-count.$base_id")
            n=$((n + 1)); echo "$n" > "$T/review-count.$base_id"
            printf '%s\n' "$prompt" > "$T/review-prompt.$base_id.$n"
            if [[ -n ${FAKE_REVIEW_GATE:-} ]]; then
                printf 'review waiting\n' > "build/logs/$id.out"
                while [[ ! -e "$FAKE_REVIEW_GATE" ]]; do sleep 0.05; done
            fi
            [[ -z ${FAKE_REVIEW_SLEEP:-} ]] || sleep "$FAKE_REVIEW_SLEEP"
            verdict=${FAKE_REVIEW_VERDICT:-PASS}
            if [[ $n -eq 2 && -n ${FAKE_REVIEW_VERDICT_2:-} ]]; then verdict=$FAKE_REVIEW_VERDICT_2; fi
            if [[ $n -ge 3 && -n ${FAKE_REVIEW_VERDICT_3:-} ]]; then verdict=$FAKE_REVIEW_VERDICT_3; fi
            {
                echo 'session: rev-sess'
                case "$verdict" in
                    PASS) echo 'VERDICT: PASS' ;;
                    FIX2) printf 'app.txt:1 — fix first issue\napp.txt:2 — fix second issue\nVERDICT: FIX\n' ;;
                    FIX1) printf 'app.txt:1 — fix remaining issue\nVERDICT: FIX\n' ;;
                    FIX3) printf 'app.txt:1 — one\napp.txt:2 — two\napp.txt:3 — three\nVERDICT: FIX\n' ;;
                    DESIGN) printf 'DESIGN: needs architecture choice\nVERDICT: FIX\n' ;;
                    IMPRECISE) printf 'Something looks off\nVERDICT: FIX\n' ;;
                esac
            } > "build/logs/$id.out"
            echo 'session: rev-sess' >> "build/logs/$id.log"
            exit 0
        fi
        # Coder invocation
        n=0; [[ -f "$T/coder-count.$id" ]] && n=$(cat "$T/coder-count.$id")
        n=$((n + 1)); echo "$n" > "$T/coder-count.$id"
        printf '%s\t%s\t%s\n' "$name" "$model" "$is_resume" > "$T/coder-meta.$id.$n"
        printf '%s\n' "$prompt" > "$T/coder-prompt.$id.$n"
        [[ -z ${FAKE_CODER_SLEEP:-} ]] || sleep "$FAKE_CODER_SLEEP"
        # Scenario: coder asks question with --no-wait and exits immediately
        if [[ ${FAKE_CODER_ASK_NOWAIT:-0} == 1 && $n -eq 1 ]]; then
            "$SOURCE/bin/agent-ask" "$id" --no-wait "Which storage backend?" >/dev/null
            exit 0
        fi
        if [[ ${FAKE_CODER_ASK_NOWAIT:-0} == 1 && $n -ge 2 ]]; then
            inbox_reply=$("$SOURCE/bin/agent-ask" "$id" --inbox)
            printf '%s\n' "$inbox_reply" > "$T/coder-inbox.$id"
        fi
        if [[ -n ${FAKE_CODER_TOUCH_ON_RESUME:-} && $n -ge 2 ]]; then
            printf 'resumed-%s\n' "$n" >> "$FAKE_CODER_TOUCH_ON_RESUME"
        fi
        if [[ -n ${FAKE_CODER_REPORT:-} ]]; then
            printf '%b' "$FAKE_CODER_REPORT" > "build/logs/$id.out"
        fi
        exit "${FAKE_CODER_EXIT:-0}"
        ;;
esac
SH
chmod +x "$T/bin/fake"
for x in agent-agy agent-codex agent-deepseek agent-claude agent-opencode agent-route agent-status agent-notify; do
    ln -s fake "$T/bin/$x"
done
export PATH="$T/bin:$SOURCE/bin:$PATH"

FAIL=0
ok() {
    local label=$1 cond=$2
    if [[ $cond == 1 ]]; then
        printf 'ok   %s\n' "$label"
    else
        printf 'FAIL %s\n' "$label"
        FAIL=1
    fi
}

reset_repo() {
    git checkout -q -- app.txt other.txt
    rm -f .agent-kit.toml
    rm -rf build/logs
    mkdir -p build/logs
    rm -f "$T/calls" "$T"/task-check-count.* "$T"/route-count.* "$T"/test-count.* "$T"/review-count.* "$T"/coder-count.*
    rm -f "$AGENT_RUNS_DIR"/chains/*.json "$AGENT_RUNS_DIR"/chains/*.entry "$AGENT_RUNS_DIR"/chains/*.pipeline.json "$AGENT_RUNS_DIR"/chains/*.check.json
    unset FAKE_TASK_CHECK_FAIL FAKE_FIX_TOUCH FAKE_TEST_SLEEP FAKE_TEST_VERDICT FAKE_TEST_VERDICT_2 FAKE_TEST_VERDICT_3
    unset FAKE_REVIEW_GATE FAKE_REVIEW_SLEEP FAKE_REVIEW_VERDICT FAKE_REVIEW_VERDICT_2 FAKE_REVIEW_VERDICT_3
    unset FAKE_CODER_SLEEP FAKE_CODER_ASK_NOWAIT FAKE_CODER_TOUCH_ON_RESUME FAKE_CODER_REPORT FAKE_CODER_EXIT
}

# ==============================================================================
# 1. Passing fake-agent chain: pipeline.json shows code, verify, review, check pass; READY; S-size skips test
# ==============================================================================
reset_repo
cat > "$T/brief-s.md" <<'MD'
# S1 — Small task
Size: S · Owns: `app.txt`

## Output
- Add greeting output
- Pass verification check

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Add greeting output — implemented in app.txt:1\n- Pass verification check — verified by true exit 0\n'
"$SOURCE/bin/agent-chain" S1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy S1 --model gemini-4-hydrogen-high prompt >"$T/s1.out" 2>"$T/s1.err"
rc=$?
python3 - "$AGENT_RUNS_DIR/chains/S1.pipeline.json" <<'PY' && p1_ok=1 || p1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
assert p['id'] == 'S1', p
assert p['state'] == 'READY', p
assert p['fix_rounds'] == 0, p
assert isinstance(p['tree'], str) and len(p['tree']) == 64, p
stages = {s['name']: s for s in p['stages']}
assert [s['name'] for s in p['stages']] == ['code', 'verify', 'test', 'review', 'join', 'check']
for name in ('code', 'verify', 'review', 'join', 'check'):
    assert stages[name]['status'] == 'pass', (name, stages[name])
    assert stages[name]['started'] and stages[name]['ended'], (name, stages[name])
    assert stages[name]['attempt'] >= 1, (name, stages[name])
assert stages['test']['status'] == 'skipped', stages['test']
assert stages['code']['agent'] == 'agy' and stages['code']['model'] == 'gemini-4-hydrogen-high', stages['code']
assert stages['review']['agent'] == 'deepseek', stages['review']
for s in p['stages']:
    for key in ('name', 'status', 'agent', 'model', 'account', 'started', 'ended', 'attempt', 'edge', 'question'):
        assert key in s, (s, key)
PY
ok "S-size passing chain: code, verify, review, check pass; test skipped; READY" "$([[ $rc -eq 0 && $p1_ok -eq 1 && ! -f "$T/test-count.S1" ]] && echo 1 || echo 0)"

# ==============================================================================
# 2. Acceptance gate: missing mapping for an Output bullet -> NEEDS-PM
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — implemented in app.txt:1\n'
"$SOURCE/bin/agent-chain" S2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy S2 prompt >"$T/s2.out" 2>"$T/s2.err"
rc=$?
p2_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"])' "$AGENT_RUNS_DIR/chains/S2.pipeline.json")
p2_code=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; print(s["code"]["status"], s["code"]["edge"])' "$AGENT_RUNS_DIR/chains/S2.pipeline.json")
ok "acceptance gate rejects missing Output bullet mapping -> NEEDS-PM" "$([[ $rc -eq 6 && $p2_state == NEEDS-PM:* && $p2_code == "fail acceptance-gate" ]] && echo 1 || echo 0)"

reset_repo
export FAKE_CODER_REPORT='- Add greeting output\n- Pass verification check — TODO\n'
"$SOURCE/bin/agent-chain" S2b --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy S2b prompt >"$T/s2b.out" 2>"$T/s2b.err"
rc=$?
ok "acceptance gate rejects placeholder / missing evidence -> NEEDS-PM" "$([[ $rc -eq 6 ]] && echo 1 || echo 0)"

# ==============================================================================
# 3. Check stage reuse on unchanged tree; reruns on changed tree
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" CHK1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy CHK1 prompt >"$T/chk1.out" 2>&1
rc1=$?
c1=$(cat "$T/task-check-count.CHK1")
e1=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["check"]["edge"])' "$AGENT_RUNS_DIR/chains/CHK1.pipeline.json")

"$SOURCE/bin/agent-chain" CHK1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy CHK1 prompt >"$T/chk2.out" 2>&1
rc2=$?
c2=$(cat "$T/task-check-count.CHK1")
e2=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["check"]["edge"])' "$AGENT_RUNS_DIR/chains/CHK1.pipeline.json")

printf 'changed\n' >> app.txt
"$SOURCE/bin/agent-chain" CHK1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy CHK1 prompt >"$T/chk3.out" 2>&1
rc3=$?
c3=$(cat "$T/task-check-count.CHK1")
e3=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["check"]["edge"])' "$AGENT_RUNS_DIR/chains/CHK1.pipeline.json")
ok "check runs once on unchanged tree (check-reuse) and reruns on changed tree" "$([[ $rc1 -eq 0 && $rc2 -eq 0 && $rc3 -eq 0 && $c1 -eq 1 && $c2 -eq 1 && $e2 == check-reuse && $c3 -eq 2 && $e3 == pass ]] && echo 1 || echo 0)"

# ==============================================================================
# 4. --rerun --from review: matching tree works; different tree refuses naming stage & both hashes
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" RR1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy RR1 prompt >"$T/rr1.out" 2>&1
rec_tree=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tree"])' "$AGENT_RUNS_DIR/chains/RR1.pipeline.json")
"$SOURCE/bin/agent-chain" --rerun RR1 --from review >"$T/rr2.out" 2>"$T/rr2.err"
rc_same=$?
rr_coder_cnt=$(cat "$T/coder-count.RR1")
rr_rev_cnt=$(cat "$T/review-count.RR1")
ok "--rerun --from review with matching tree skips code/verify and succeeds" "$([[ $rc_same -eq 0 && $rr_coder_cnt -eq 1 && $rr_rev_cnt -eq 2 ]] && echo 1 || echo 0)"

printf 'diverged\n' >> app.txt
"$SOURCE/bin/agent-chain" --rerun RR1 --from review >"$T/rr3.out" 2>"$T/rr3.err"
rc_diff=$?
err_diff=$(cat "$T/rr3.err")
# Must name an upstream stage (code or verify) and both 64-char hex hashes (recorded + current).
python3 - "$err_diff" "$rec_tree" <<'PY' && diff_msg_ok=1 || diff_msg_ok=0
import re, sys
msg, rec = sys.argv[1], sys.argv[2]
assert ('code' in msg or 'verify' in msg), msg
hashes = re.findall(r'[0-9a-f]{64}', msg)
assert len(hashes) >= 2 and rec in hashes and hashes[0] != hashes[1], (msg, hashes, rec)
PY
ok "--rerun --from review refuses changed tree naming upstream stage and both hashes" "$([[ $rc_diff -eq 2 && $diff_msg_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 5. Chain killed mid-review -> --wait reports NEEDS-PM naming review; --rerun --from review recovers
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
GATE="$T/kill-review-gate"
rm -f "$GATE"
FAKE_REVIEW_GATE="$GATE" "$SOURCE/bin/agent-chain" KILL1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy KILL1 prompt >"$T/kill1.out" 2>&1 &
kpid=$!
tries=0
while [[ $tries -lt 150 ]]; do
    if [[ -f "$AGENT_RUNS_DIR/chains/KILL1.pipeline.json" ]] && python3 -c 'import json,sys; s={x["name"]:x["status"] for x in json.load(open(sys.argv[1]))["stages"]}; sys.exit(0 if s.get("review")=="running" else 1)' "$AGENT_RUNS_DIR/chains/KILL1.pipeline.json" 2>/dev/null; then
        break
    fi
    sleep 0.05; tries=$((tries + 1))
done
kill -9 "$kpid" 2>/dev/null || true
wait "$kpid" 2>/dev/null || true
wait_out=$("$SOURCE/bin/agent-chain" --wait KILL1 --minutes 1 2>&1)
wait_rc=$?
touch "$GATE"
sleep 0.2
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
tries=0
while [[ $tries -lt 150 ]]; do
    if [[ -f "$AGENT_RUNS_DIR/chains/HELD1.pipeline.json" ]] && python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; sys.exit(0 if s["code"]["status"]=="held" and "storage backend" in (s["code"].get("question") or "") else 1)' "$AGENT_RUNS_DIR/chains/HELD1.pipeline.json" 2>/dev/null; then
        break
    fi
    sleep 0.05; tries=$((tries + 1))
done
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
wait "$hpid"
held_rc=$?
held_final=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; print(p["state"], s["code"]["status"], s["code"]["attempt"])' "$AGENT_RUNS_DIR/chains/HELD1.pipeline.json")
inbox_saw=$(cat "$T/coder-inbox.HELD1" 2>/dev/null || true)
git worktree remove --force "$T/wt-other" >/dev/null 2>&1 || true
ok "HELD >= 5s while another chain runs; post-exit agent-answer resumes coder -> READY" "$([[ $held_wait_rc -eq 4 && "$held_wait_out" == *"Which storage backend?"* && $other_rc -eq 0 && $held_duration -ge 5 && $still_held == 1 && $held_rc -eq 0 && "$held_final" == "READY pass 2" && "$inbox_saw" == *"Use sqlite"* ]] && echo 1 || echo 0)"

# ==============================================================================
# 7. M-size passing chain: test and review overlap in time, join, check, READY;
#    concurrent reader loop sees valid JSON on every read; tester gets Acceptance only (never diff)
# ==============================================================================
reset_repo
cat > "$T/brief-m.md" <<'MD'
# M1 — Medium feature
Size: M · Owns: `app.txt`

## Acceptance
- Endpoint returns 200 with JSON payload

## Output
- Implement JSON endpoint in app.txt

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_SLEEP=0.8
export FAKE_REVIEW_SLEEP=0.8

# Start concurrent JSON reader loop while chain executes.
python3 - "$AGENT_RUNS_DIR/chains/M1.pipeline.json" "$T/reader.stop" "$T/reader.res" <<'PYREAD' &
import json, os, sys, time
path, stop_file, res_file = sys.argv[1:4]
reads = 0
errors = []
while not os.path.exists(stop_file):
    try:
        with open(path, encoding='utf-8') as f:
            data = json.load(f)
        if not isinstance(data, dict) or 'stages' not in data:
            errors.append('bad schema')
        reads += 1
    except FileNotFoundError:
        pass
    except Exception as exc:
        errors.append(str(exc))
    time.sleep(0.002)
with open(res_file, 'w') as f:
    json.dump({'reads': reads, 'errors': errors}, f)
PYREAD
rpid=$!

"$SOURCE/bin/agent-chain" M1 --brief "$T/brief-m.md" --reviewer deepseek --tester codex:terra -- agent-agy M1 prompt >"$T/m1.out" 2>"$T/m1.err"
m1_rc=$?
touch "$T/reader.stop"
wait "$rpid"

python3 - "$AGENT_RUNS_DIR/chains/M1.pipeline.json" "$T/test-prompt.M1.1" "$T/test-runner.M1.1" "$T/reader.res" <<'PY' && m1_ok=1 || m1_ok=0
import datetime, json, sys
p = json.load(open(sys.argv[1]))
tprompt = open(sys.argv[2]).read()
trunner = open(sys.argv[3]).read().strip()
reader = json.load(open(sys.argv[4]))
assert p['state'] == 'READY', p
s = {x['name']: x for x in p['stages']}
for name in ('code', 'verify', 'test', 'review', 'join', 'check'):
    assert s[name]['status'] == 'pass', (name, s[name])
ts = lambda v: datetime.datetime.fromisoformat(v)
# test and review overlap in time: both started before either ended!
assert ts(s['test']['started']) < ts(s['review']['ended']), (s['test'], s['review'])
assert ts(s['review']['started']) < ts(s['test']['ended']), (s['test'], s['review'])
assert ts(s['join']['started']) >= ts(s['test']['ended']), (s['join'], s['test'])
assert ts(s['join']['started']) >= ts(s['review']['ended']), (s['join'], s['review'])
# Tester got Acceptance, never diff, and used --tester codex:terra
assert 'Endpoint returns 200 with JSON payload' in tprompt, tprompt
assert 'review.diff' not in tprompt and 'git diff' not in tprompt.lower().replace('never inspect git diff', ''), tprompt
assert trunner == 'agent-codex\tgpt-6.1-terra', trunner
assert reader['reads'] >= 20 and not reader['errors'], reader
PY
ok "M-size chain: test||review overlap, Acceptance-only tester, join->check->READY, concurrent reader valid JSON" "$([[ $m1_rc -eq 0 && $m1_ok -eq 1 ]] && echo 1 || echo 0)"

# Risk: high on S-size brief also runs test
reset_repo
cat > "$T/brief-rh.md" <<'MD'
# RH1 — High risk S task
Size: S · Risk: high · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" RH1 --brief "$T/brief-rh.md" --reviewer deepseek -- agent-agy RH1 prompt >"$T/rh1.out" 2>&1
rh_rc=$?
rh_test=$(python3 -c 'import json,sys; s={x["name"]:x["status"] for x in json.load(open(sys.argv[1]))["stages"]}; print(s["test"])' "$AGENT_RUNS_DIR/chains/RH1.pipeline.json")
ok "Risk: high brief runs test stage even on Size: S" "$([[ $rh_rc -eq 0 && $rh_test == pass ]] && echo 1 || echo 0)"

# ==============================================================================
# 8. Tester FAIL -> coder receives result file -> fixed -> test and review rerun -> READY; fix_rounds = 1
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=PASS
export FAKE_CODER_TOUCH_ON_RESUME=app.txt
"$SOURCE/bin/agent-chain" TF1 --brief "$T/brief-m.md" --reviewer deepseek -- agent-agy TF1 prompt >"$T/tf1.out" 2>"$T/tf1.err"
tf_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/TF1.pipeline.json" "$T/coder-prompt.TF1.2" "$T/test-count.TF1" "$T/review-count.TF1" <<'PY' && tf_ok=1 || tf_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
prompt2 = open(sys.argv[2]).read()
tcnt = int(open(sys.argv[3]).read().strip())
rcnt = int(open(sys.argv[4]).read().strip())
assert p['state'] == 'READY (1 fix round)', p
assert p['fix_rounds'] == 1, p
assert 'build/logs/TF1-test.out' in prompt2, prompt2
assert tcnt == 2 and rcnt == 2, (tcnt, rcnt)
s = {x['name']: x['status'] for x in p['stages']}
assert all(s[k] == 'pass' for k in ('code', 'verify', 'test', 'review', 'join', 'check')), s
PY
ok "Tester FAIL -> coder gets result file -> fixed -> test & review rerun -> READY (fix_rounds=1)" "$([[ $tf_rc -eq 0 && $tf_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 9. Tester and reviewer disagree -> FAIL wins, join waits for both before deciding
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
# Subcase A: reviewer finishes fast with PASS; tester takes 0.8s and FAILS (with second tester FAIL -> NEEDS-PM so join decision is visible).
export FAKE_REVIEW_SLEEP=0.05
export FAKE_TEST_SLEEP=0.7
export FAKE_REVIEW_VERDICT=PASS
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=FAIL
"$SOURCE/bin/agent-chain" DIS1 --brief "$T/brief-m.md" --reviewer deepseek -- agent-agy DIS1 prompt >"$T/dis1.out" 2>&1
dis1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/DIS1.pipeline.json" <<'PY' && dis1_ok=1 || dis1_ok=0
import datetime, json, sys
p = json.load(open(sys.argv[1]))
assert p['state'] == 'NEEDS-PM: tester FAIL after one fix round', p
assert p['fix_rounds'] == 1, p
s = {x['name']: x for x in p['stages']}
ts = lambda v: datetime.datetime.fromisoformat(v)
assert s['review']['status'] == 'pass' and s['test']['status'] == 'fail', s
assert s['join']['status'] == 'fail', s['join']
assert ts(s['join']['started']) >= ts(s['test']['ended']), (s['join'], s['test'])
assert ts(s['join']['started']) >= ts(s['review']['ended']), (s['join'], s['review'])
PY
ok "Tester FAIL vs Reviewer PASS: FAIL wins and join waits for both" "$([[ $dis1_rc -eq 6 && $dis1_ok -eq 1 ]] && echo 1 || echo 0)"
# --replace-reviewer from 'NEEDS-PM: tester FAIL after one fix round'
unset FAKE_TEST_SLEEP FAKE_REVIEW_SLEEP
export FAKE_TEST_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" --replace-reviewer DIS1 --reviewer deepseek >"$T/dis1-swap.out" 2>&1
dis1_swap_rc=$?
dis1_swap_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/DIS1.pipeline.json")
ok "--replace-reviewer succeeds from 'NEEDS-PM: tester FAIL after one fix round'" "$([[ $dis1_swap_rc -eq 0 && "$dis1_swap_state" == "READY (1 fix round)" ]] && echo 1 || echo 0)"

# Subcase B: tester finishes fast with PASS; reviewer takes 0.7s and returns DESIGN (FAIL).
reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_SLEEP=0.05
export FAKE_REVIEW_SLEEP=0.7
export FAKE_TEST_VERDICT=PASS
export FAKE_REVIEW_VERDICT=DESIGN
"$SOURCE/bin/agent-chain" DIS2 --brief "$T/brief-m.md" --reviewer deepseek -- agent-agy DIS2 prompt >"$T/dis2.out" 2>&1
dis2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/DIS2.pipeline.json" <<'PY' && dis2_ok=1 || dis2_ok=0
import datetime, json, sys
p = json.load(open(sys.argv[1]))
assert p['state'] == 'NEEDS-PM: design finding', p
s = {x['name']: x for x in p['stages']}
ts = lambda v: datetime.datetime.fromisoformat(v)
assert s['test']['status'] == 'pass' and s['review']['status'] == 'fail', s
assert ts(s['join']['started']) >= ts(s['test']['ended']), (s['join'], s['test'])
assert ts(s['join']['started']) >= ts(s['review']['ended']), (s['join'], s['review'])
PY
ok "Tester PASS vs Reviewer DESIGN: FAIL wins and join waits for both" "$([[ $dis2_rc -eq 6 && $dis2_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 10. Fix budget: default 1 stops on 2nd review FIX; max_fix_rounds=2 escalates on fewer findings,
#     rejects equal/more findings, rejects when no higher coder exists, rejects invalid config 3 / x.
# ==============================================================================
# 10a. Default budget 1: second review FIX -> NEEDS-PM
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
"$SOURCE/bin/agent-chain" B1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-codex B1 --model gpt-6.1-terra prompt >"$T/b1.out" 2>&1
b1_rc=$?
b1_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"], p["fix_rounds"])' "$AGENT_RUNS_DIR/chains/B1.pipeline.json")
ok "default budget 1: second review FIX -> NEEDS-PM" "$([[ $b1_rc -eq 6 && "$b1_state" == "NEEDS-PM: FIX after one fix round 1" ]] && echo 1 || echo 0)"

# 10b. max_fix_rounds = 2: 2 findings -> 1 finding -> escalates codex-terra -> codex-sol -> READY (2 fix rounds)
reset_repo
printf '[chain]\nmax_fix_rounds = 2\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" B2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-codex B2 --model gpt-6.1-terra prompt >"$T/b2.out" 2>"$T/b2.err"
b2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/B2.pipeline.json" "$T/coder-meta.B2.2" <<'PY' && b2_ok=1 || b2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta2 = open(sys.argv[2]).read().strip()
assert p['state'] == 'READY (2 fix rounds)', p
assert p['fix_rounds'] == 2, p
s = {x['name']: x for x in p['stages']}
assert s['code']['model'] == 'gpt-6.1-sol', s['code']
assert meta2.startswith('agent-codex\tgpt-6.1-sol\t'), meta2
PY
ok "max_fix_rounds=2: fewer findings runs round 2 with escalated coder (codex-sol) -> READY" "$([[ $b2_rc -eq 0 && $b2_ok -eq 1 ]] && echo 1 || echo 0)"

# 10c. max_fix_rounds = 2: equal findings (2 -> 2) -> NEEDS-PM (no round 2)
reset_repo
printf '[chain]\nmax_fix_rounds = 2\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX2
"$SOURCE/bin/agent-chain" B2EQ --brief "$T/brief-s.md" --reviewer deepseek -- agent-codex B2EQ --model gpt-6.1-terra prompt >"$T/b2eq.out" 2>&1
b2eq_rc=$?
b2eq_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"], p["fix_rounds"])' "$AGENT_RUNS_DIR/chains/B2EQ.pipeline.json")
ok "max_fix_rounds=2: equal findings (2 -> 2) -> NEEDS-PM without round 2" "$([[ $b2eq_rc -eq 6 && "$b2eq_state" == *"did not decrease"* && "$b2eq_state" == *" 1" ]] && echo 1 || echo 0)"
# --replace-reviewer from 'NEEDS-PM: FIX findings did not decrease (2 vs 2)'
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" --replace-reviewer B2EQ --reviewer deepseek >"$T/b2eq-swap.out" 2>&1
b2eq_swap_rc=$?
b2eq_swap_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/B2EQ.pipeline.json")
ok "--replace-reviewer succeeds from 'NEEDS-PM: FIX findings did not decrease (N vs M)'" "$([[ $b2eq_swap_rc -eq 0 && "$b2eq_swap_state" == "READY (1 fix round)" ]] && echo 1 || echo 0)"

# 10d. max_fix_rounds = 2: already at highest coding_high model (codex-sol) -> NEEDS-PM
reset_repo
printf '[chain]\nmax_fix_rounds = 2\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
"$SOURCE/bin/agent-chain" B2TOP --brief "$T/brief-s.md" --reviewer deepseek -- agent-codex B2TOP --model gpt-6.1-sol prompt >"$T/b2top.out" 2>&1
b2top_rc=$?
b2top_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/B2TOP.pipeline.json")
ok "max_fix_rounds=2: no higher coder above codex-sol -> NEEDS-PM" "$([[ $b2top_rc -eq 6 && "$b2top_state" == "NEEDS-PM: no higher coder available for round 2" ]] && echo 1 || echo 0)"

# 10e. Invalid chain.max_fix_rounds (3 and x) rejected with exact diagnostic
reset_repo
REPO_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$T/repo")
for bad in '3' '"x"' 'x'; do
    printf '[chain]\nmax_fix_rounds = %s\n' "$bad" > .agent-kit.toml
    "$SOURCE/bin/agent-chain" BADCFG --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy BADCFG prompt >"$T/bad.out" 2>"$T/bad.err"
    brc=$?
    berr=$(cat "$T/bad.err")
    ok "chain.max_fix_rounds = $bad rejected with file:line diagnostic" "$([[ $brc -eq 2 && "$berr" == *"$REPO_REAL/.agent-kit.toml:2: chain.max_fix_rounds: expected 1..2"* ]] && echo 1 || echo 0)"
done

# 10f. max_fix_rounds = 2: tester-only FAIL in round 1 + tester FAIL after round 1 -> runs round 2 escalated coder without findings-count comparison
reset_repo
printf '[chain]\nmax_fix_rounds = 2\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_REVIEW_VERDICT=PASS
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=FAIL
export FAKE_TEST_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" B2TF --brief "$T/brief-m.md" --reviewer deepseek -- agent-codex B2TF --model gpt-6.1-terra prompt >"$T/b2tf.out" 2>"$T/b2tf.err"
b2tf_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/B2TF.pipeline.json" "$T/coder-meta.B2TF.3" "$T/coder-prompt.B2TF.3" "$T/test-count.B2TF" <<'PY' && b2tf_ok=1 || b2tf_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta3 = open(sys.argv[2]).read().strip()
prompt3 = open(sys.argv[3]).read()
tcnt = int(open(sys.argv[4]).read().strip())
assert p['state'] == 'READY (2 fix rounds)', p
assert p['fix_rounds'] == 2, p
s = {x['name']: x for x in p['stages']}
assert s['code']['model'] == 'gpt-6.1-sol', s['code']
assert meta3.startswith('agent-codex\tgpt-6.1-sol\t'), meta3
assert 'build/logs/B2TF-test.out' in prompt3, prompt3
assert tcnt == 3, tcnt
PY
ok "max_fix_rounds=2: tester FAIL runs round 2 with escalated coder -> READY (2 fix rounds)" "$([[ $b2tf_rc -eq 0 && $b2tf_ok -eq 1 ]] && echo 1 || echo 0)"

# 10g. max_fix_rounds = 2: tester FAIL persists through round 2 -> NEEDS-PM: tester FAIL after 2 fix rounds
reset_repo
printf '[chain]\nmax_fix_rounds = 2\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_REVIEW_VERDICT=PASS
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=FAIL
export FAKE_TEST_VERDICT_3=FAIL
"$SOURCE/bin/agent-chain" B2TF2 --brief "$T/brief-m.md" --reviewer deepseek -- agent-codex B2TF2 --model gpt-6.1-terra prompt >"$T/b2tf2.out" 2>"$T/b2tf2.err"
b2tf2_rc=$?
b2tf2_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"], p["fix_rounds"])' "$AGENT_RUNS_DIR/chains/B2TF2.pipeline.json")
ok "max_fix_rounds=2: tester FAIL after round 2 -> NEEDS-PM: tester FAIL after 2 fix rounds" "$([[ $b2tf2_rc -eq 6 && "$b2tf2_state" == "NEEDS-PM: tester FAIL after 2 fix rounds 2" ]] && echo 1 || echo 0)"

# 10h. max_fix_rounds = 2: round 1 tester-only FAIL (PREV_FINDINGS_COUNT=0), post-round-1 review FIX -> runs round 2 instead of 'did not decrease'
reset_repo
printf '[chain]\nmax_fix_rounds = 2\n' > .agent-kit.toml
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=PASS
export FAKE_TEST_VERDICT_3=PASS
export FAKE_REVIEW_VERDICT=PASS
export FAKE_REVIEW_VERDICT_2=FIX1
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" B2TR --brief "$T/brief-m.md" --reviewer deepseek -- agent-codex B2TR --model gpt-6.1-terra prompt >"$T/b2tr.out" 2>"$T/b2tr.err"
b2tr_rc=$?
b2tr_state=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["state"], p["fix_rounds"])' "$AGENT_RUNS_DIR/chains/B2TR.pipeline.json")
ok "max_fix_rounds=2: tester-only round 1 then review FIX runs round 2 -> READY (2 fix rounds)" "$([[ $b2tr_rc -eq 0 && "$b2tr_state" == "READY (2 fix rounds) 2" ]] && echo 1 || echo 0)"

# 11. Pool queue wait contract check
python3 - "$SOURCE/lib" <<'PY' && pw_ok=1 || pw_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
pipeline.init_pipeline('PW1')
p = pipeline.set_pool_wait('PW1', 'code', agent='codex', model='gpt-6.1-terra')
s = {x['name']: x for x in p['stages']}
assert s['code']['status'] == 'pending' and s['code']['edge'] == 'pool-wait', s['code']
PY
ok "pool queue wait records status=pending edge=pool-wait" "$pw_ok"

# 12. --replace-reviewer accepts prefix-matched findings-did-not-decrease and tester terminal states
python3 - "$SOURCE/lib" <<'PY' && reg_ok=1 || reg_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import chain_registry as cr
for s in (
    'NEEDS-PM: FIX findings did not decrease (2 vs 2)',
    'NEEDS-PM: tester FAIL after one fix round',
    'NEEDS-PM: tester FAIL after 2 fix rounds',
):
    assert cr.review_verdict_state(s), s
    assert cr.replaceable(s), s
assert cr.replaceable('NEEDS-PM: no tester verdict')
assert not cr.review_verdict_state('NEEDS-PM: check failed (exit 1)')
assert not cr.replaceable('NEEDS-PM: check failed (exit 1)')
PY
ok "chain_registry review_verdict_state/replaceable accept findings-did-not-decrease and tester states" "$reg_ok"

# 12a. End-to-end --replace-reviewer from 'NEEDS-PM: no tester verdict'
reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_REVIEW_VERDICT=PASS
export FAKE_TEST_VERDICT=NONE
"$SOURCE/bin/agent-chain" REP3 --brief "$T/brief-m.md" --reviewer deepseek -- agent-agy REP3 prompt >"$T/rep3.out" 2>&1
rep3_rc=$?
rep3_before=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/REP3.pipeline.json")
export FAKE_TEST_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" --replace-reviewer REP3 --reviewer deepseek >"$T/rep3-swap.out" 2>&1
rep3_swap_rc=$?
rep3_after=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/REP3.pipeline.json")
ok "--replace-reviewer succeeds from 'NEEDS-PM: no tester verdict'" "$([[ $rep3_rc -eq 6 && "$rep3_before" == "NEEDS-PM: no tester verdict" && $rep3_swap_rc -eq 0 && "$rep3_after" == "READY" ]] && echo 1 || echo 0)"

exit "$FAIL"
