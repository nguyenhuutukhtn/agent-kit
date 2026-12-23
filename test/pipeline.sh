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
        if [[ ${1:-} == pick ]]; then
            shift
            if [[ -n ${FAKE_ROUTE_PICK_SCRIPT:-} && -x $FAKE_ROUTE_PICK_SCRIPT ]]; then
                exec "$FAKE_ROUTE_PICK_SCRIPT" "$@"
            fi
            exec python3 "$SOURCE/lib/models.py" pick "$@"
        fi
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
    agent-agy|agent-codex|agent-deepseek|agent-claude|agent-opencode|agent-glm|agent-qwen)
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
        if [[ -n $role ]]; then
            case "$name" in
                agent-opencode)
                    [[ $role == research || $role == review || $role == coding ]] || { echo 'agent-opencode: invalid role' >&2; exit 2; }
                    ;;
                agent-claude)
                    [[ $role == review || $role == coding ]] || { echo "invalid role: $role (review|coding)" >&2; exit 2; }
                    ;;
                *)
                    [[ $role == coding || $role == review || $role == qc || $role == research ]] || { echo "$name: invalid role: $role" >&2; exit 2; }
                    ;;
            esac
        fi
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
        if [[ "$id" == *-quality ]]; then
            base_id=${id%-quality}
            n=0; [[ -f "$T/quality-count.$base_id" ]] && n=$(cat "$T/quality-count.$base_id")
            n=$((n + 1)); echo "$n" > "$T/quality-count.$base_id"
            printf '%s\n' "$prompt" > "$T/quality-prompt.$base_id.$n"
            printf '%s\t%s\n' "$name" "$model" > "$T/quality-runner.$base_id.$n"
            verdict=${FAKE_QUALITY_VERDICT:-PASS}
            if [[ $n -eq 2 && -n ${FAKE_QUALITY_VERDICT_2:-} ]]; then verdict=$FAKE_QUALITY_VERDICT_2; fi
            {
                echo 'session: qual-sess'
                case "$verdict" in
                    PASS) printf 'Impact:\nnone\nVERDICT: PASS\n' ;;
                    SHOULD) printf 'Impact:\n- app.txt -> test/ok -> none\napp.txt:1 — SHOULD: dedupe helper\napp.txt:2 — NOTE: report note only\nVERDICT: PASS\n' ;;
                    BLOCK) printf 'Impact:\n- app.txt contract -> test/ok -> none\napp.txt:1 — BLOCK: contract consumer has no test\nVERDICT: FIX\n' ;;
                    BLOCK_SHOULD) printf 'Impact:\n- app.txt contract -> test/ok -> none\napp.txt:1 — BLOCK: contract consumer has no test\napp.txt:2 — SHOULD: also simplify\nVERDICT: FIX\n' ;;
                    FIXONLY) printf 'Impact:\nnone\nVERDICT: FIX\n' ;;
                    NOIMPACT) printf 'VERDICT: PASS\n' ;;
                    IMPACT) printf 'Impact:\n- app.txt -> app.txt:1 -> test/ok\nVERDICT: PASS\n' ;;
                esac
            } > "build/logs/$id.out"
            echo 'session: qual-sess' >> "build/logs/$id.log"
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
        if [[ -n ${FAKE_FIX_TOUCH:-} && $n -ge 2 ]]; then
            printf 'auto-fix-%s\n' "$n" >> "$FAKE_FIX_TOUCH"
        fi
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
for x in agent-agy agent-codex agent-deepseek agent-claude agent-opencode agent-glm agent-qwen agent-route agent-status agent-notify; do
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
    git update-ref refs/remotes/origin/main refs/heads/main
    rm -f .agent-kit.toml
    rm -rf build/logs docs/prompts docs/reports docs/custom test/accept.sh
    mkdir -p build/logs
    rm -f "$T/calls" "$T"/task-check-count.* "$T"/route-count.* "$T"/test-count.* "$T"/review-count.* "$T"/quality-count.* "$T"/quality-prompt.* "$T"/quality-runner.* "$T"/coder-count.* "$T"/pick-calls.log
    rm -f "$AGENT_RUNS_DIR"/chains/*.json "$AGENT_RUNS_DIR"/chains/*.entry "$AGENT_RUNS_DIR"/chains/*.pipeline.json "$AGENT_RUNS_DIR"/chains/*.check.json
    unset FAKE_TASK_CHECK_FAIL FAKE_FIX_TOUCH FAKE_TEST_SLEEP FAKE_TEST_VERDICT FAKE_TEST_VERDICT_2 FAKE_TEST_VERDICT_3
    unset FAKE_REVIEW_GATE FAKE_REVIEW_SLEEP FAKE_REVIEW_VERDICT FAKE_REVIEW_VERDICT_2 FAKE_REVIEW_VERDICT_3
    unset FAKE_QUALITY_VERDICT FAKE_QUALITY_VERDICT_2
    unset FAKE_CODER_SLEEP FAKE_CODER_ASK_NOWAIT FAKE_CODER_TOUCH_ON_RESUME FAKE_CODER_REPORT FAKE_CODER_EXIT
    unset FAKE_ROUTE_PICK_SCRIPT FAKE_PICK_ASK_CODE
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
# 4. --rerun --from review: matching tree skips Verify; changed tree reruns Verify then review
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" RR1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy RR1 prompt >"$T/rr1.out" 2>&1
"$SOURCE/bin/agent-chain" --rerun RR1 --from review >"$T/rr2.out" 2>"$T/rr2.err"
rc_same=$?
rr_coder_cnt=$(cat "$T/coder-count.RR1")
rr_rev_cnt=$(cat "$T/review-count.RR1")
rr_verify_attempt=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["verify"]["attempt"])' "$AGENT_RUNS_DIR/chains/RR1.pipeline.json")
ok "--rerun --from review with matching tree skips code/verify and succeeds" "$([[ $rc_same -eq 0 && $rr_coder_cnt -eq 1 && $rr_rev_cnt -eq 2 && $rr_verify_attempt -eq 1 ]] && echo 1 || echo 0)"

printf 'diverged\n' >> app.txt
"$SOURCE/bin/agent-chain" --rerun RR1 --from review >"$T/rr3.out" 2>"$T/rr3.err"
rc_diff=$?
rr3_ok=0
python3 - "$AGENT_RUNS_DIR/chains/RR1.pipeline.json" "$T/coder-count.RR1" "$T/review-count.RR1" <<'PY' && rr3_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['verify']['status'] == 'pass' and s['verify']['attempt'] == 2, s['verify']
assert s['review']['status'] == 'pass' and s['review']['attempt'] == 3, s['review']
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 3
PY
ok "--rerun --from review with changed tree reruns Verify then review without coder" "$([[ $rc_diff -eq 0 && $rr3_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
cat > "$T/brief-verify-fail.md" <<'MD'
# RVF — Verify fails after hand fix
Size: S · Owns: `app.txt`

## Output
- Add greeting output

## Verify
```sh
test -f okfile
```
MD
touch okfile
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n'
"$SOURCE/bin/agent-chain" RVF --brief "$T/brief-verify-fail.md" --reviewer deepseek -- agent-agy RVF prompt >"$T/rvf1.out" 2>&1
rvf_rc=$?
rm -f okfile
printf 'hand-fix\n' >> app.txt
"$SOURCE/bin/agent-chain" --rerun RVF --from review >"$T/rvf2.out" 2>&1
rvf_rerun_rc=$?
rvf_ok=0
python3 - "$AGENT_RUNS_DIR/chains/RVF.pipeline.json" "$T/coder-count.RVF" "$T/review-count.RVF" <<'PY' && rvf_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'].startswith('NEEDS-PM: verify failed:'), p['state']
assert s['verify']['status'] == 'fail' and s['verify']['attempt'] == 2, s['verify']
assert s['review']['status'] == 'pending', s['review']
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 1
PY
rm -f okfile
ok "changed tree + failing Verify stops before review" "$([[ $rvf_rc -eq 0 && $rvf_rerun_rc -eq 6 && $rvf_ok -eq 1 ]] && echo 1 || echo 0)"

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

# ==============================================================================
# 13. Prompt templates + brief-alone auto-route (--detach) -> READY; prompts saved
# ==============================================================================
cat > "$T/stub-route-pick.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/pick-calls.log"
role="" size="" risk="low" not_fam="" id="<ID>"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --role) role=$2; shift 2 ;;
        --size) size=$2; shift 2 ;;
        --risk) risk=$2; shift 2 ;;
        --not-family) not_fam=$2; shift 2 ;;
        --id) id=$2; shift 2 ;;
        --include-ask|--no-quota|--json) shift ;;
        *) shift ;;
    esac
done
python3 - "$role" "$size" "$risk" "$not_fam" "$id" "${FAKE_PICK_ASK_CODE:-0}" <<'PY'
import json, sys
role, size, risk, not_fam, ident, ask_code = sys.argv[1:7]
cands = []
if role == "coding":
    if ask_code == "1":
        cands = [{
            "rank": 1, "name": "codex-astra", "tool": "codex", "id": "gpt-6-astra",
            "family": "gpt", "cost_class": "scarce", "quota_pool": "codex",
            "quota": "90%", "effort": "medium", "minutes": 20, "ask": "yes",
            "account": "acc-ask",
            "launch": f"agent-codex {ident} --model gpt-6-astra --account acc-ask --minutes 20",
            "note": "Expensive tier requires approval.",
        }]
    elif risk == "high":
        cands = [
            {
                "rank": 1, "name": "codex-sol", "tool": "codex", "id": "gpt-6.1-sol",
                "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
                "quota": "85%", "effort": "medium", "minutes": 45, "ask": "no",
                "account": "acc-sol",
                "launch": f"agent-codex {ident} --model gpt-6.1-sol --account acc-sol --minutes 45",
                "note": "",
            },
            {
                "rank": 2, "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra",
                "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
                "quota": "85%", "effort": "medium", "minutes": 30, "ask": "no",
                "account": "acc-terra",
                "launch": f"agent-codex {ident} --model gpt-6.1-terra --account acc-terra --minutes 30",
                "note": "",
            },
        ]
    else:
        cands = [{
            "rank": 1, "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "85%", "effort": "medium", "minutes": 30, "ask": "no",
            "account": "acc-terra",
            "launch": f"agent-codex {ident} --model gpt-6.1-terra --account acc-terra --minutes 30",
            "note": "",
        }]
elif role == "qc":
    cands = [{
        "rank": 1, "name": "agy-hydrogen-high", "tool": "agy", "id": "gemini-4-hydrogen-high",
        "family": "gemini", "cost_class": "subscription", "quota_pool": "agy-gemini",
        "quota": "95%", "effort": "", "minutes": 20, "ask": "no",
        "account": "acc-qc",
        "launch": f"agent-agy {ident} --model gemini-4-hydrogen-high --account acc-qc --minutes 20",
        "note": "",
    }]
elif role == "review":
    if not_fam == "gpt":
        cands = [{
            "rank": 1, "name": "deepseek-flash", "tool": "deepseek", "id": "deepseek-v4.1-flash",
            "family": "deepseek", "cost_class": "pay-per-use", "quota_pool": "deepseek",
            "quota": "n/a", "effort": "high", "minutes": 60, "ask": "no",
            "account": "acc-ds",
            "launch": f"agent-deepseek {ident} --effort high --account acc-ds --minutes 60",
            "note": "",
        }]
    else:
        cands = [{
            "rank": 1, "name": "codex-luna", "tool": "codex", "id": "gpt-6-luna",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "80%", "effort": "medium", "minutes": 20, "ask": "no",
            "account": "acc-rev",
            "launch": f"agent-codex {ident} --model gpt-6-luna --account acc-rev --minutes 20",
            "note": "",
        }]
print(json.dumps({"role": role, "size": size, "risk": risk, "candidates": cands, "skipped": []}))
PY
SH
chmod +x "$T/stub-route-pick.sh"

reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
"$SOURCE/bin/agent-chain" AUTO1 --detach --brief "$T/brief-m.md" >"$T/auto1.out" 2>"$T/auto1.err"
auto1_det_rc=$?
"$SOURCE/bin/agent-chain" --wait AUTO1 --minutes 1 >"$T/auto1.wait" 2>&1
auto1_wait_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/AUTO1.pipeline.json" "$T/brief-m.md" "$T/repo/build/logs" <<'PY' && auto1_ok=1 || auto1_ok=0
import json, os, re, sys
p = json.load(open(sys.argv[1]))
brief, logs = sys.argv[2], sys.argv[3]
assert p['state'] == 'READY', p
s = {x['name']: x for x in p['stages']}
for name in ('code', 'verify', 'test', 'review', 'join', 'check'):
    assert s[name]['status'] == 'pass', (name, s[name])
assert s['code']['agent'] == 'codex' and s['code']['model'] == 'gpt-6.1-terra' and s['code']['account'] == 'acc-terra', s['code']
assert s['test']['agent'] == 'agy' and s['test']['model'] == 'gemini-4-hydrogen-high' and s['test']['account'] == 'acc-qc', s['test']
assert s['review']['agent'] == 'codex' and s['review']['model'] == 'gpt-6-luna' and s['review']['account'] == 'acc-rev', s['review']
for stage in ('code', 'test', 'review'):
    path = os.path.join(logs, f'AUTO1.{stage}.prompt')
    assert os.path.isfile(path), path
    txt = open(path, encoding='utf-8').read()
    assert brief in txt, (stage, txt)
    assert not re.search(r'\{\{[^}]+\}\}', txt), (stage, txt)
PY
ok "brief-alone --detach auto-route runs code/verify/test/review/check -> READY with saved prompts and recorded picks" "$([[ $auto1_det_rc -eq 0 && $auto1_wait_rc -eq 0 && $auto1_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 14. Repo override docs/prompts/review replaces shipped review template for that repo only
# ==============================================================================
reset_repo
mkdir -p docs/prompts
cat > docs/prompts/review <<'TPL'
REPO-CUSTOM-REVIEW-MARKER
Brief: {{brief}}
{{review_source}}
Base: {{base}}
TPL
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" OVR1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy OVR1 prompt >"$T/ovr1.out" 2>&1
ovr1_rc=$?
ovr1_has_custom=$(grep -c 'REPO-CUSTOM-REVIEW-MARKER' build/logs/OVR1.review.prompt || true)

# Second repo without docs/prompts/review must still use shipped review template
mkdir -p "$T/repo2"
(
    cd "$T/repo2" || exit 1
    git init -q
    git config user.email test@example.com
    git config user.name test
    printf 'v1\n' > app.txt
    git add app.txt && git commit -qm init
    git branch -M main
    git remote add origin "$T/repo2"
    git update-ref refs/remotes/origin/main HEAD
    "$SOURCE/bin/agent-chain" OVR2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy OVR2 prompt >"$T/ovr2.out" 2>&1
)
ovr2_rc=$?
ovr2_has_custom=$(grep -c 'REPO-CUSTOM-REVIEW-MARKER' "$T/repo2/build/logs/OVR2.review.prompt" || true)
ovr2_has_shipped=$(grep -c 'origin/main...HEAD' "$T/repo2/build/logs/OVR2.review.prompt" || true)
ok "docs/prompts/review overrides shipped review template for that repo only" "$([[ $ovr1_rc -eq 0 && $ovr1_has_custom -eq 1 && $ovr2_rc -eq 0 && $ovr2_has_custom -eq 0 && $ovr2_has_shipped -ge 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 15. Unknown placeholder in template fails stage start with <file>:<line>: unknown placeholder {{x}}
# ==============================================================================
reset_repo
mkdir -p docs/prompts
cat > docs/prompts/review <<'TPL'
Brief: {{brief}}
Line two ok
Bad placeholder here: {{x}}
TPL
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" BADTPL --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy BADTPL prompt >"$T/badtpl.out" 2>"$T/badtpl.err"
badtpl_rc=$?
badtpl_err=$(cat "$T/badtpl.err")
badtpl_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/BADTPL.pipeline.json")
ok "unknown placeholder {{x}} fails stage start with file:line diagnostic before launching reviewer" "$([[ $badtpl_rc -eq 6 && ! -f "$T/review-count.BADTPL" && "$badtpl_err" == *"docs/prompts/review:3: unknown placeholder {{x}}"* && "$badtpl_state" == *"docs/prompts/review:3: unknown placeholder {{x}}"* ]] && echo 1 || echo 0)"

# ==============================================================================
# 16. Fix prompt contains review findings file or tester result file, whichever triggered the round
# ==============================================================================
reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX1
export FAKE_REVIEW_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" FIXP1 --brief "$T/brief-s.md" >"$T/fixp1.out" 2>&1
fixp1_rc=$?
python3 - "$T/repo/build/logs/FIXP1.fix.prompt" <<'PY' && fixp1_ok=1 || fixp1_ok=0
import re, sys
txt = open(sys.argv[1], encoding='utf-8').read()
assert 'build/logs/FIXP1.chain-findings.txt' in txt, txt
assert 'build/logs/FIXP1-test.out' not in txt, txt
assert not re.search(r'\{\{[^}]+\}\}', txt), txt
PY

reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
export FAKE_TEST_VERDICT=FAIL
export FAKE_TEST_VERDICT_2=PASS
export FAKE_REVIEW_VERDICT=PASS
export FAKE_FIX_TOUCH=app.txt
"$SOURCE/bin/agent-chain" FIXP2 --brief "$T/brief-m.md" >"$T/fixp2.out" 2>&1
fixp2_rc=$?
python3 - "$T/repo/build/logs/FIXP2.fix.prompt" <<'PY' && fixp2_ok=1 || fixp2_ok=0
import re, sys
txt = open(sys.argv[1], encoding='utf-8').read()
assert 'build/logs/FIXP2-test.out' in txt, txt
assert 'build/logs/FIXP2.chain-findings.txt' not in txt, txt
assert not re.search(r'\{\{[^}]+\}\}', txt), txt
PY
ok "fix prompt contains review findings file or tester result file, whichever triggered the round" "$([[ $fixp1_rc -eq 0 && $fixp1_ok -eq 1 && $fixp2_rc -eq 0 && $fixp2_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 17. Stages header: M task with Stages: code, review skips test (not-in-stages); S with test runs test
# ==============================================================================
reset_repo
cat > "$T/brief-stages-m.md" <<'MD'
# STGM — M task skipping test
Size: M · Stages: code, review · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" STGM --brief "$T/brief-stages-m.md" --reviewer deepseek -- agent-agy STGM prompt >"$T/stgm.out" 2>&1
stgm_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/STGM.pipeline.json" <<'PY' && stgm_ok=1 || stgm_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['status'] == 'skipped' and s['test']['edge'] == 'not-in-stages', s['test']
assert s['review']['status'] == 'pass', s['review']
assert s['check']['status'] == 'skipped' and s['check']['edge'] == 'not-in-stages', s['check']
PY
ok "Stages: code, review on M task skips test (status=skipped, edge=not-in-stages)" "$([[ $stgm_rc -eq 0 && $stgm_ok -eq 1 && ! -f "$T/test-count.STGM" ]] && echo 1 || echo 0)"

reset_repo
cat > "$T/brief-stages-s.md" <<'MD'
# STGS — S task explicitly running test
Size: S · Stages: code, test, review, check, pr · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" STGS --brief "$T/brief-stages-s.md" --reviewer deepseek -- agent-agy STGS prompt >"$T/stgs.out" 2>&1
stgs_rc=$?
stgs_test=$(python3 -c 'import json,sys; s={x["name"]:x["status"] for x in json.load(open(sys.argv[1]))["stages"]}; print(s["test"])' "$AGENT_RUNS_DIR/chains/STGS.pipeline.json")
ok "Stages: code, test, review, check, pr on S task honors test" "$([[ $stgs_rc -eq 0 && $stgs_test == pass && -f "$T/test-count.STGS" ]] && echo 1 || echo 0)"

# ==============================================================================
# 17b. --no-tester flag and Stages header: skip test on M/risky, summary shows skipped;
#      header + flag match; defaults still run test for M/L/Risk high and skip for S
# ==============================================================================
reset_repo
cat > "$T/brief-nt-m.md" <<'MD'
# NTM — M task with --no-tester
Size: M · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" NTM --no-tester --brief "$T/brief-nt-m.md" --reviewer deepseek -- agent-agy NTM prompt >"$T/ntm.out" 2>"$T/ntm.err"
ntm_rc=$?
ntm_ok=0
python3 - "$AGENT_RUNS_DIR/chains/NTM.pipeline.json" <<'PY' && ntm_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x["name"]: x for x in p["stages"]}
assert p["state"] == "READY", p
assert s["test"]["status"] == "skipped" and s["test"]["edge"] == "no-tester", s["test"]
assert s["review"]["status"] == "pass" and s["join"]["status"] == "pass", s
PY
ntm_sum=$(cat build/logs/NTM.chain.md 2>/dev/null || true)
ok "--no-tester on M skips test (status=skipped, summary shows skipped not failed)" "$([[ $ntm_rc -eq 0 && $ntm_ok -eq 1 && ! -f "$T/test-count.NTM" && "$ntm_sum" == *"test: skipped (no-tester)"* && "$ntm_sum" != *"Test verdict: FAIL"* ]] && echo 1 || echo 0)"

reset_repo
cat > "$T/brief-nt-rh.md" <<'MD'
# NTRH — high-risk task with --no-tester
Size: S · Risk: high · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" NTRH --no-tester --brief "$T/brief-nt-rh.md" --reviewer deepseek -- agent-agy NTRH prompt >"$T/ntrh.out" 2>"$T/ntrh.err"
ntrh_rc=$?
ntrh_test=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["test"]["status"], s["test"]["edge"])' "$AGENT_RUNS_DIR/chains/NTRH.pipeline.json" 2>/dev/null || true)
ntrh_sum=$(cat build/logs/NTRH.chain.md 2>/dev/null || true)
ok "--no-tester on Risk: high skips test (status=skipped, summary shows skipped)" "$([[ $ntrh_rc -eq 0 && "$ntrh_test" == "skipped no-tester" && ! -f "$T/test-count.NTRH" && "$ntrh_sum" == *"test: skipped (no-tester)"* ]] && echo 1 || echo 0)"

reset_repo
cat > "$T/brief-nt-hdr.md" <<'MD'
# NTH — M task with Stages lacking test
Size: M · Stages: code, review · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" NTH --brief "$T/brief-nt-hdr.md" --reviewer deepseek -- agent-agy NTH prompt >"$T/nth.out" 2>"$T/nth.err"
nth_rc=$?
nth_test=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; print(s["test"]["status"], s["test"]["edge"])' "$AGENT_RUNS_DIR/chains/NTH.pipeline.json" 2>/dev/null || true)
nth_sum=$(cat build/logs/NTH.chain.md 2>/dev/null || true)
ok "Stages header lacking test on M skips test (status=skipped, summary shows skipped)" "$([[ $nth_rc -eq 0 && "$nth_test" == "skipped not-in-stages" && ! -f "$T/test-count.NTH" && "$nth_sum" == *"test: skipped (not-in-stages)"* ]] && echo 1 || echo 0)"

reset_repo
"$SOURCE/bin/agent-chain" NTB --no-tester --brief "$T/brief-nt-hdr.md" --reviewer deepseek -- agent-agy NTB prompt >"$T/ntb.out" 2>"$T/ntb.err"
ntb_rc=$?
ntb_test=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["test"]["status"], s["test"]["edge"])' "$AGENT_RUNS_DIR/chains/NTB.pipeline.json" 2>/dev/null || true)
ntb_sum=$(cat build/logs/NTB.chain.md 2>/dev/null || true)
ok "--no-tester with Stages header lacking test matches header-only result" "$([[ $ntb_rc -eq 0 && "$ntb_test" == "$nth_test" && "$ntb_sum" == *"test: skipped (not-in-stages)"* && ! -f "$T/test-count.NTB" ]] && echo 1 || echo 0)"

python3 - "$SOURCE/lib" <<'PY' && default_plan_ok=1 || default_plan_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
m = "Size: M · Owns: `app.txt`\n"
l = "Size: L · Owns: `app.txt`\n"
s = "Size: S · Owns: `app.txt`\n"
rh = "Size: S · Risk: high · Owns: `app.txt`\n"
assert pipeline.stage_plan(m)["run_test"] is True
assert pipeline.stage_plan(l)["run_test"] is True
assert pipeline.stage_plan(rh)["run_test"] is True
assert pipeline.stage_plan(s)["run_test"] is False
assert pipeline.stage_plan(s)["test_skip_edge"] == "size-S"
assert pipeline.stage_plan(m, no_tester=True)["run_test"] is False
assert pipeline.stage_plan(m, no_tester=True)["test_skip_edge"] == "no-tester"
assert pipeline.stage_plan(rh, no_tester=True)["run_test"] is False
assert pipeline.stage_plan("Size: M · Stages: code, review · Owns: `app.txt`\n")["run_test"] is False
PY
ok "default test policy unchanged; --no-tester and Stages override M/L/Risk high" "$default_plan_ok"

# ==============================================================================
# 18. Auto route: Risk high enforces different reviewer family; Risk low may match
# ==============================================================================
reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
cat > "$T/brief-auto-high.md" <<'MD'
# RHIGH — High risk auto route
Size: S · Risk: high · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" RHIGH --brief "$T/brief-auto-high.md" >"$T/rhigh.out" 2>&1
rhigh_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/RHIGH.pipeline.json" "$T/pick-calls.log" <<'PY' && rhigh_ok=1 || rhigh_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
picks = open(sys.argv[2]).read()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['code']['agent'] == 'codex', s['code']
assert s['review']['agent'] == 'deepseek', s['review']
assert '--role review' in picks and '--not-family gpt' in picks, picks
PY

reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
cat > "$T/brief-auto-low.md" <<'MD'
# RLOW — Low risk auto route
Size: S · Risk: low · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" RLOW --brief "$T/brief-auto-low.md" >"$T/rlow.out" 2>&1
rlow_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/RLOW.pipeline.json" "$T/pick-calls.log" <<'PY' && rlow_ok=1 || rlow_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
picks = open(sys.argv[2]).read()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['code']['agent'] == 'codex' and s['review']['agent'] == 'codex', (s['code'], s['review'])
assert '--not-family' not in picks, picks
PY
ok "Auto route: Risk high excludes coder family for reviewer; Risk low may match" "$([[ $rhigh_rc -eq 0 && $rhigh_ok -eq 1 && $rlow_rc -eq 0 && $rlow_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 19. Auto route: ask=yes holds stage with pick & question; other chain unaffected; agent-answer launches
# ==============================================================================
reset_repo
git worktree add -q -b task/OTHER2 "$T/wt-other2" HEAD
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_PICK_ASK_CODE=1
cat > "$T/brief-ask-route.md" <<'MD'
# ASKR1 — Ask-first route
Size: S · Owns: `app.txt`

## Verify
```sh
true
```
MD
"$SOURCE/bin/agent-chain" ASKR1 --detach --brief "$T/brief-ask-route.md" >"$T/askr1.out" 2>"$T/askr1.err"
askr_det_rc=$?

tries=0
while [[ $tries -lt 150 ]]; do
    if [[ -f "$AGENT_RUNS_DIR/chains/ASKR1.pipeline.json" ]] && python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; sys.exit(0 if s["code"]["status"]=="held" and "codex-astra" in (s["code"].get("question") or "") else 1)' "$AGENT_RUNS_DIR/chains/ASKR1.pipeline.json" 2>/dev/null; then
        break
    fi
    sleep 0.05; tries=$((tries + 1))
done
askr_wait_out=$("$SOURCE/bin/agent-chain" --wait ASKR1 --minutes 1 2>&1)
askr_wait_rc=$?
askr_pre_launched=$([[ -f "$T/coder-count.ASKR1" ]] && echo 1 || echo 0)

# Run another chain concurrently in another worktree while ASKR1 is held
(cd "$T/wt-other2" && FAKE_PICK_ASK_CODE=0 "$SOURCE/bin/agent-chain" OTHER2 --brief "$T/brief-other.md" --reviewer deepseek -- agent-codex OTHER2 --model gpt-6.1-terra prompt >"$T/other2.out" 2>"$T/other2.err")
other2_rc=$?

# Approve via agent-answer -> stage launches and finishes READY
"$SOURCE/bin/agent-answer" ASKR1 "yes" >"$T/askr1-ans.out" 2>&1
askr_done_out=$("$SOURCE/bin/agent-chain" --wait ASKR1 --minutes 1 2>&1)
askr_done_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/ASKR1.pipeline.json" "$T/coder-meta.ASKR1.1" <<'PY' && askr_ok=1 || askr_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta = open(sys.argv[2]).read().strip()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['code']['status'] == 'pass' and s['code']['agent'] == 'codex' and s['code']['model'] == 'gpt-6-astra' and s['code']['account'] == 'acc-ask', s['code']
assert meta.startswith('agent-codex\tgpt-6-astra\t'), meta
PY
git worktree remove --force "$T/wt-other2" >/dev/null 2>&1 || true
ok "ask=yes pick holds stage with pick & question; other chain unaffected; agent-answer launches -> READY" "$([[ $askr_det_rc -eq 0 && $askr_wait_rc -eq 4 && "$askr_wait_out" == *"codex-astra"* && $askr_pre_launched -eq 0 && $other2_rc -eq 0 && $askr_done_rc -eq 0 && $askr_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 20. Auto route: Fix round 2 picks coder one tier above round 1 (chain.max_fix_rounds = 2)
# ==============================================================================
reset_repo
printf '[chain]\nmax_fix_rounds = 2\n' > .agent-kit.toml
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-pick.sh"
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" AFIX2 --brief "$T/brief-s.md" >"$T/afix2.out" 2>"$T/afix2.err"
afix2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/AFIX2.pipeline.json" "$T/coder-meta.AFIX2.1" "$T/coder-meta.AFIX2.3" <<'PY' && afix2_ok=1 || afix2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta1 = open(sys.argv[2]).read().strip()
meta3 = open(sys.argv[3]).read().strip()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY (2 fix rounds)', p
assert p['fix_rounds'] == 2, p
assert meta1.startswith('agent-codex\tgpt-6.1-terra\t'), meta1
assert meta3.startswith('agent-codex\tgpt-6.1-sol\t'), meta3
assert s['code']['model'] == 'gpt-6.1-sol' and s['code']['account'] == 'acc-sol', s['code']
PY
ok "Auto route fix round 2 escalates coder one tier above round 1 (terra -> sol)" "$([[ $afix2_rc -eq 0 && $afix2_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 21. Tester smoke pre-step: missing acceptance script or ref -> test held (harness:), review still runs,
#     no tester FAIL / no fix round; complete harness runs tester normally
# ==============================================================================
reset_repo
cat > "$T/brief-smoke.md" <<'MD'
# SMK1 — Smoke harness test
Size: M · Owns: `app.txt`

## Acceptance
- Run `bash test/accept.sh` and assert exit 0

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Implement feature in app.txt — updated app.txt:1\n'
"$SOURCE/bin/agent-chain" SMK1 --brief "$T/brief-smoke.md" --reviewer deepseek -- agent-agy SMK1 prompt >"$T/smk1.out" 2>"$T/smk1.err"
smk1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMK1.pipeline.json" <<'PY' && smk1_ok=1 || smk1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['fix_rounds'] == 0, p
assert s['test']['status'] == 'held', s['test']
assert (s['test'].get('question') or '').startswith('harness:'), s['test']
assert 'test/accept.sh' in (s['test'].get('question') or ''), s['test']
assert s['review']['status'] == 'pass', s['review']
PY
ok "Tester smoke: missing acceptance script -> test held (harness:), review still runs, 0 fix rounds" "$([[ $smk1_rc -eq 6 && $smk1_ok -eq 1 && ! -f "$T/test-count.SMK1" && -f "$T/review-count.SMK1" ]] && echo 1 || echo 0)"

# Missing origin/main ref -> test held (harness:), review still runs (against local main), 0 fix rounds
reset_repo
mkdir -p test
printf '#!/usr/bin/env bash\nexit 0\n' > test/accept.sh
git update-ref -d refs/remotes/origin/main
export FAKE_CODER_REPORT='- Implement feature in app.txt — updated app.txt:1\n'
"$SOURCE/bin/agent-chain" SMK2 --brief "$T/brief-smoke.md" --reviewer deepseek -- agent-agy SMK2 prompt >"$T/smk2.out" 2>"$T/smk2.err"
smk2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMK2.pipeline.json" <<'PY' && smk2_ok=1 || smk2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['fix_rounds'] == 0, p
assert s['test']['status'] == 'held', s['test']
assert (s['test'].get('question') or '').startswith('harness:'), s['test']
assert 'refs/remotes/origin/main' in (s['test'].get('question') or ''), s['test']
assert s['review']['status'] == 'pass', s['review']
PY
ok "Tester smoke: missing ref -> test held (harness:), review still runs, 0 fix rounds" "$([[ $smk2_rc -eq 6 && $smk2_ok -eq 1 && ! -f "$T/test-count.SMK2" && -f "$T/review-count.SMK2" ]] && echo 1 || echo 0)"

# Complete harness -> tester runs normally and chain reaches READY
git update-ref refs/remotes/origin/main refs/heads/main
"$SOURCE/bin/agent-chain" SMK3 --brief "$T/brief-smoke.md" --reviewer deepseek -- agent-agy SMK3 prompt >"$T/smk3.out" 2>"$T/smk3.err"
smk3_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMK3.pipeline.json" <<'PY' && smk3_ok=1 || smk3_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['status'] == 'pass' and s['review']['status'] == 'pass', (s['test'], s['review'])
PY
ok "Tester smoke: complete harness -> tester runs normally -> READY" "$([[ $smk3_rc -eq 0 && $smk3_ok -eq 1 && -f "$T/test-count.SMK3" ]] && echo 1 || echo 0)"

# ==============================================================================
# 22. Escalation includes ask-first higher tiers even when non-ask candidates remain
# ==============================================================================
cat > "$T/stub-route-esc-ask.sh" <<'SH'
#!/usr/bin/env bash
role="" risk="low" include_ask=0 id="<ID>"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --role) role=$2; shift 2 ;;
        --risk) risk=$2; shift 2 ;;
        --id) id=$2; shift 2 ;;
        --include-ask) include_ask=1; shift ;;
        --size|--not-family) shift 2 ;;
        *) shift ;;
    esac
done
python3 - "$role" "$risk" "$include_ask" "$id" <<'PY'
import json, sys
role, risk, include_ask, ident = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4]
cands = []
if role == "coding":
    if risk == "high":
        if include_ask:
            cands.append({
                "rank": 1, "name": "codex-astra", "tool": "codex", "id": "gpt-6-astra",
                "family": "gpt", "cost_class": "scarce", "quota_pool": "codex",
                "quota": "90%", "effort": "medium", "minutes": 20, "ask": "yes",
                "account": "acc-astra",
                "launch": f"agent-codex {ident} --model gpt-6-astra --minutes 20",
                "note": "Scarce tier requires approval.",
            })
        cands.append({
            "rank": len(cands) + 1, "name": "codex-sol", "tool": "codex", "id": "gpt-6.1-sol",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "85%", "effort": "medium", "minutes": 45, "ask": "no",
            "account": "acc-sol",
            "launch": f"agent-codex {ident} --model gpt-6.1-sol --minutes 45",
            "note": "",
        })
    else:
        cands = [{
            "rank": 1, "name": "codex-sol", "tool": "codex", "id": "gpt-6.1-sol",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "85%", "effort": "medium", "minutes": 45, "ask": "no",
            "account": "acc-sol",
            "launch": f"agent-codex {ident} --model gpt-6.1-sol --minutes 45",
            "note": "",
        }]
elif role == "review":
    cands = [{
        "rank": 1, "name": "deepseek-flash", "tool": "deepseek", "id": "deepseek-v4.1-flash",
        "family": "deepseek", "cost_class": "pay-per-use", "quota_pool": "deepseek",
        "quota": "n/a", "effort": "high", "minutes": 60, "ask": "no",
        "account": "acc-ds",
        "launch": f"agent-deepseek {ident} --effort high --minutes 60",
        "note": "",
    }]
print(json.dumps({"role": role, "risk": risk, "candidates": cands, "skipped": []}))
PY
SH
chmod +x "$T/stub-route-esc-ask.sh"

reset_repo
printf '[chain]\nmax_fix_rounds = 2\n' > .agent-kit.toml
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-esc-ask.sh"
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX2
export FAKE_REVIEW_VERDICT_2=FIX1
export FAKE_REVIEW_VERDICT_3=PASS
"$SOURCE/bin/agent-chain" ESCASK --detach --brief "$T/brief-s.md" >"$T/escask.out" 2>"$T/escask.err"
escask_det_rc=$?
tries=0
while [[ $tries -lt 150 ]]; do
    if [[ -f "$AGENT_RUNS_DIR/chains/ESCASK.pipeline.json" ]] && python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; sys.exit(0 if s["code"]["status"]=="held" and "codex-astra" in (s["code"].get("question") or "") else 1)' "$AGENT_RUNS_DIR/chains/ESCASK.pipeline.json" 2>/dev/null; then
        break
    fi
    sleep 0.05; tries=$((tries + 1))
done
escask_held_ok=0
if python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; sys.exit(0 if s["code"]["status"]=="held" and "codex-astra" in (s["code"].get("question") or "") else 1)' "$AGENT_RUNS_DIR/chains/ESCASK.pipeline.json" 2>/dev/null; then
    escask_held_ok=1
fi
"$SOURCE/bin/agent-answer" ESCASK "yes" >"$T/escask-ans.out" 2>&1
"$SOURCE/bin/agent-chain" --wait ESCASK --minutes 1 >"$T/escask-wait.out" 2>&1
escask_wait_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/ESCASK.pipeline.json" "$T/coder-meta.ESCASK.3" <<'PY' && escask_ok=1 || escask_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta3 = open(sys.argv[2]).read().strip()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY (2 fix rounds)', p
assert s['code']['model'] == 'gpt-6-astra', s['code']
assert meta3.startswith('agent-codex\tgpt-6-astra\t'), meta3
PY
ok "Escalation includes ask-first higher tier (codex-sol -> codex-astra), holds for approval, launches on answer" "$([[ $escask_det_rc -eq 0 && $escask_held_ok -eq 1 && $escask_wait_rc -eq 0 && $escask_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 23. Escalation when current coder is absent from high-risk candidates never downgrades
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && esc_abs_ok=1 || esc_abs_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

def cand(name, tool, model_id, cost_class, ask=False):
    return {
        "name": name, "tool": tool, "id": model_id, "family": "gpt",
        "cost_class": cost_class, "account": "", "provider": "",
        "quota_pool": "codex", "effort": "", "minutes": 30, "ask": ask,
        "spec": f"{tool}:{model_id}", "launch": f"agent-{tool} X --model {model_id}",
        "argv": [f"agent-{tool}", "X", "--model", model_id], "note": "",
    }

# Case 1: codex-terra absent from high-risk candidates [codex-sol, deepseek-flash, luna-relay] -> codex-sol (not luna-relay)
cands_no_terra = [
    cand("codex-sol", "codex", "gpt-6.1-sol", "subscription"),
    cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "pay-per-use"),
    cand("luna-relay", "codex", "gpt-6-luna", "free-temp"),
]
picked = pipeline._select_escalation_candidate(cands_no_terra, "coding", "codex", "gpt-6.1-terra", "codex-terra")
assert picked is not None and picked["name"] == "codex-sol", picked

# Case 2: codex-sol (already top of coding_high) absent -> None (never downgrade to codex-terra/luna-relay)
cands_no_sol = [
    cand("codex-terra", "codex", "gpt-6.1-terra", "subscription"),
    cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "pay-per-use"),
    cand("luna-relay", "codex", "gpt-6-luna", "free-temp"),
]
assert pipeline._select_escalation_candidate(cands_no_sol, "coding", "codex", "gpt-6.1-sol", "codex-sol") is None

# Case 3: agy-hydrogen-high (subscription, not in coding_high) -> codex-terra (not luna-relay/deepseek-flash)
cands_full = [
    cand("codex-sol", "codex", "gpt-6.1-sol", "subscription"),
    cand("codex-terra", "codex", "gpt-6.1-terra", "subscription"),
    cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "pay-per-use"),
    cand("luna-relay", "codex", "gpt-6-luna", "free-temp"),
]
picked_agy = pipeline._select_escalation_candidate(cands_full, "coding", "agy", "gemini-4-hydrogen-high", "agy-hydrogen-high")
assert picked_agy is not None and picked_agy["name"] == "codex-terra", picked_agy

# Case 4: codex-astra (scarce, ask_first, not in coding_high) -> None (never downgrade to codex-sol/luna-relay)
assert pipeline._select_escalation_candidate(cands_full, "coding", "codex", "gpt-6-astra", "codex-astra") is None
PY
ok "Escalation with current coder absent from high-risk list picks explicit higher tier and never downgrades" "$esc_abs_ok"

# ==============================================================================
# 24. Fix round 1 picks coding route fresh when round starts (changed availability + ask=yes)
# ==============================================================================
cat > "$T/stub-route-fix1-change.sh" <<'SH'
#!/usr/bin/env bash
role="" id="<ID>"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --role) role=$2; shift 2 ;;
        --id) id=$2; shift 2 ;;
        --size|--risk|--not-family) shift 2 ;;
        *) shift ;;
    esac
done
n=0
if [[ $role == coding ]]; then
    [[ -f "$T/fix1-pick-count" ]] && n=$(cat "$T/fix1-pick-count")
    n=$((n + 1))
    echo "$n" > "$T/fix1-pick-count"
fi
python3 - "$role" "$id" "$n" <<'PY'
import json, sys
role, ident, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
if role == "coding":
    if n == 1:
        cands = [{
            "rank": 1, "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra",
            "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
            "quota": "85%", "effort": "medium", "minutes": 30, "ask": "no",
            "account": "acc-terra",
            "launch": f"agent-codex {ident} --model gpt-6.1-terra --minutes 30",
            "note": "",
        }]
    else:
        cands = [{
            "rank": 1, "name": "codex-astra", "tool": "codex", "id": "gpt-6-astra",
            "family": "gpt", "cost_class": "scarce", "quota_pool": "codex",
            "quota": "90%", "effort": "medium", "minutes": 20, "ask": "yes",
            "account": "acc-fix1-ask",
            "launch": f"agent-codex {ident} --model gpt-6-astra --minutes 20",
            "note": "Availability shifted before fix round 1.",
        }]
elif role == "review":
    cands = [{
        "rank": 1, "name": "deepseek-flash", "tool": "deepseek", "id": "deepseek-v4.1-flash",
        "family": "deepseek", "cost_class": "pay-per-use", "quota_pool": "deepseek",
        "quota": "n/a", "effort": "high", "minutes": 60, "ask": "no",
        "account": "acc-ds",
        "launch": f"agent-deepseek {ident} --effort high --minutes 60",
        "note": "",
    }]
else:
    cands = []
print(json.dumps({"role": role, "candidates": cands, "skipped": []}))
PY
SH
chmod +x "$T/stub-route-fix1-change.sh"

reset_repo
rm -f "$T/fix1-pick-count"
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-fix1-change.sh"
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
export FAKE_REVIEW_VERDICT=FIX1
export FAKE_REVIEW_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" FIX1PICK --detach --brief "$T/brief-s.md" >"$T/fix1pick.out" 2>"$T/fix1pick.err"
fix1pick_det_rc=$?
tries=0
while [[ $tries -lt 150 ]]; do
    if [[ -f "$AGENT_RUNS_DIR/chains/FIX1PICK.pipeline.json" ]] && python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; sys.exit(0 if s["code"]["status"]=="held" and "codex-astra" in (s["code"].get("question") or "") else 1)' "$AGENT_RUNS_DIR/chains/FIX1PICK.pipeline.json" 2>/dev/null; then
        break
    fi
    sleep 0.05; tries=$((tries + 1))
done
fix1pick_held_ok=0
if python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); s={x["name"]:x for x in p["stages"]}; sys.exit(0 if s["code"]["status"]=="held" and "codex-astra" in (s["code"].get("question") or "") else 1)' "$AGENT_RUNS_DIR/chains/FIX1PICK.pipeline.json" 2>/dev/null; then
    fix1pick_held_ok=1
fi
"$SOURCE/bin/agent-answer" FIX1PICK "yes" >"$T/fix1pick-ans.out" 2>&1
"$SOURCE/bin/agent-chain" --wait FIX1PICK --minutes 1 >"$T/fix1pick-wait.out" 2>&1
fix1pick_wait_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/FIX1PICK.pipeline.json" "$T/coder-meta.FIX1PICK.1" "$T/coder-meta.FIX1PICK.2" <<'PY' && fix1pick_ok=1 || fix1pick_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
meta1 = open(sys.argv[2]).read().strip()
meta2 = open(sys.argv[3]).read().strip()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY (1 fix round)', p
assert meta1.startswith('agent-codex\tgpt-6.1-terra\t'), meta1
assert meta2.startswith('agent-codex\tgpt-6-astra\t'), meta2
assert s['code']['model'] == 'gpt-6-astra' and s['code']['account'] == 'acc-fix1-ask', s['code']
PY
ok "Fix round 1 re-picks coding route at round start (respects changed availability and ask=yes)" "$([[ $fix1pick_det_rc -eq 0 && $fix1pick_held_ok -eq 1 && $fix1pick_wait_rc -eq 0 && $fix1pick_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 25. Tester smoke: checks harness stubs/commands beyond agent-task and checks scripts only in worktree
# ==============================================================================
reset_repo
mkdir -p test
printf '#!/usr/bin/env bash\nexit 0\n' > test/accept.sh
cat > "$T/brief-smoke-stub.md" <<'MD'
# SMKSTUB — Harness stub requirement test
Size: M · Stubs: missing-harness-stub · Owns: `app.txt`

## Acceptance
- Run `bash test/accept.sh` using `test/stubs/fake-svc`

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Implement feature in app.txt — updated app.txt:1\n'
"$SOURCE/bin/agent-chain" SMKSTUB --brief "$T/brief-smoke-stub.md" --reviewer deepseek -- agent-agy SMKSTUB prompt >"$T/smkstub.out" 2>"$T/smkstub.err"
smkstub_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMKSTUB.pipeline.json" <<'PY' && smkstub_ok=1 || smkstub_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['fix_rounds'] == 0, p
assert s['test']['status'] == 'held', s['test']
q = s['test'].get('question') or ''
assert q.startswith('harness:') and ('fake-svc' in q or 'missing-harness-stub' in q), s['test']
assert s['review']['status'] == 'pass', s['review']
PY
ok "Tester smoke: missing acceptance harness stub/command -> test held (harness:), 0 fix rounds" "$([[ $smkstub_rc -eq 6 && $smkstub_ok -eq 1 && ! -f "$T/test-count.SMKSTUB" ]] && echo 1 || echo 0)"

# Worktree vs root: script present only in root must NOT let smoke pass when absent in tester's worktree
git worktree add -q -b task/SMKWT "$T/wt-smk" HEAD
rm -f "$T/wt-smk/test/accept.sh"
python3 - "$SOURCE/lib" "$T/brief-smoke.md" "$T/wt-smk" "$T/repo" <<'PY' && smkwt_ok=1 || smkwt_ok=0
import os, sys
sys.path.insert(0, sys.argv[1])
import pipeline
brief, wt, root = sys.argv[2], sys.argv[3], sys.argv[4]
assert os.path.isfile(os.path.join(root, 'test/accept.sh'))
assert not os.path.isfile(os.path.join(wt, 'test/accept.sh'))
ok_smoke, reason = pipeline.tester_smoke(brief, wt, 'main', root=root)
assert not ok_smoke, (ok_smoke, reason)
assert reason.startswith('harness:') and 'test/accept.sh' in reason, reason
PY
git worktree remove --force "$T/wt-smk" >/dev/null 2>&1 || true
ok "Tester smoke: acceptance script only in root (absent in tester worktree) fails smoke with harness:" "$smkwt_ok"

# ==============================================================================
# 26. Tester launch valid for every launcher route can pick (opencode & claude included)
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && qc_roles_ok=1 || qc_roles_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

expected = {
    "opencode": ("review", "agent-opencode T1-test --role coding --model opencode/deepseek-v4.1-flash-free --minutes 20"),
    "claude": ("review", "agent-claude T1-test --model sonnet --role coding --minutes 20"),
    "codex": ("qc", "agent-codex T1-test --model gpt-6.1-terra --minutes 20"),
    "deepseek": ("qc", "agent-deepseek T1-test --effort high --minutes 60"),
    "agy": ("qc", "agent-agy T1-test --model gemini-4-hydrogen-high --minutes 20"),
    "glm": ("qc", "agent-glm T1-test --minutes 60"),
    "qwen": ("qc", "agent-qwen T1-test --minutes 20"),
}
for tool, (want_role, launch) in expected.items():
    cands = pipeline.parse_pick_output(
        '[{"name":"m-' + tool + '","tool":"' + tool + '","id":"m","family":"f","launch":"' + launch + '","ask":"no"}]',
        role="qc",
        run_id="T1-test",
    )
    assert len(cands) == 1, (tool, cands)
    argv = cands[0]["argv"]
    assert "--role" in argv, (tool, argv)
    got_role = argv[argv.index("--role") + 1]
    assert got_role == want_role, (tool, got_role, want_role, argv)
PY
ok "Tester launch normalizes --role validly for every route launcher (opencode/claude -> review, others -> qc)" "$qc_roles_ok"

# End-to-end: auto-route picking opencode for qc + explicit --tester opencode & --tester claude:sonnet
cat > "$T/stub-route-qc-opencode.sh" <<'SH'
#!/usr/bin/env bash
role="" id="<ID>"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --role) role=$2; shift 2 ;;
        --id) id=$2; shift 2 ;;
        --size|--risk|--not-family) shift 2 ;;
        *) shift ;;
    esac
done
python3 - "$role" "$id" <<'PY'
import json, sys
role, ident = sys.argv[1], sys.argv[2]
if role == "coding":
    cands = [{
        "rank": 1, "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra",
        "family": "gpt", "cost_class": "subscription", "quota_pool": "codex",
        "quota": "85%", "effort": "medium", "minutes": 30, "ask": "no",
        "account": "acc-terra",
        "launch": f"agent-codex {ident} --model gpt-6.1-terra --minutes 30",
        "note": "",
    }]
elif role == "qc":
    cands = [{
        "rank": 1, "name": "opencode-free", "tool": "opencode", "id": "opencode/deepseek-v4.1-flash-free",
        "family": "deepseek", "cost_class": "free-temp", "quota_pool": "opencode-free",
        "quota": "n/a", "effort": "", "minutes": 45, "ask": "no",
        "account": "",
        "launch": f"agent-opencode {ident} --role coding --model opencode/deepseek-v4.1-flash-free --minutes 45",
        "note": "",
    }]
else:
    cands = [{
        "rank": 1, "name": "deepseek-flash", "tool": "deepseek", "id": "deepseek-v4.1-flash",
        "family": "deepseek", "cost_class": "pay-per-use", "quota_pool": "deepseek",
        "quota": "n/a", "effort": "high", "minutes": 60, "ask": "no",
        "account": "",
        "launch": f"agent-deepseek {ident} --effort high --minutes 60",
        "note": "",
    }]
print(json.dumps({"role": role, "candidates": cands, "skipped": []}))
PY
SH
chmod +x "$T/stub-route-qc-opencode.sh"

reset_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/stub-route-qc-opencode.sh"
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
"$SOURCE/bin/agent-chain" QCOC1 --brief "$T/brief-m.md" >"$T/qcoc1.out" 2>"$T/qcoc1.err"
qcoc1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/QCOC1.pipeline.json" "$T/calls" <<'PY' && qcoc1_ok=1 || qcoc1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
calls = open(sys.argv[2]).read()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['status'] == 'pass' and s['test']['agent'] == 'opencode', s['test']
assert 'agent-opencode\tQCOC1-test\t--role\treview\t' in calls, calls
PY

# Explicit --tester opencode and --tester claude:sonnet (both reject --role qc)
reset_repo
cat > "$T/models-oc.toml" <<'TOML'
[routing]
coding_high = ["codex-sol", "codex-terra", "deepseek-flash", "luna-relay"]
[model.opencode-deploy]
status = "active"
TOML
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
AGENT_KIT_MODELS="$T/models-oc.toml" "$SOURCE/bin/agent-chain" QCOC2 --brief "$T/brief-m.md" --reviewer deepseek --tester opencode -- agent-agy QCOC2 prompt >"$T/qcoc2.out" 2>"$T/qcoc2.err"
qcoc2_rc=$?
qcoc2_ok=$(grep -c $'^agent-opencode\tQCOC2-test\t--role\treview\t' "$T/calls" || true)

reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
"$SOURCE/bin/agent-chain" QCCL1 --brief "$T/brief-m.md" --reviewer deepseek --tester claude:sonnet -- agent-agy QCCL1 prompt >"$T/qccl1.out" 2>"$T/qccl1.err"
qccl1_rc=$?
qccl1_ok=$(grep -c $'^agent-claude\tQCCL1-test\t--model\tsonnet\t--role\treview\t' "$T/calls" || true)
ok "End-to-end tester launch succeeds for opencode (auto + explicit) and claude with valid --role review" "$([[ $qcoc1_rc -eq 0 && $qcoc1_ok -eq 1 && $qcoc2_rc -eq 0 && $qcoc2_ok -eq 1 && $qccl1_rc -eq 0 && $qccl1_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 26b. AK-chain-opencode-reviewer: opencode-go first auto route for review/qc and explicit tester
# ==============================================================================
cat > "$T/models-opencode-go.toml" <<'TOML'
[routing]
coding = ["opencode-go"]
review = ["opencode-go"]
review_high = ["opencode-go"]
qc = ["opencode-go"]
[model.opencode-go]
like = "opencode-free"
id = "opencode-go/deepseek-v4.1-flash"
roles = ["coding", "research", "review", "qc"]
launch = "agent-opencode {ID} --role coding --minutes {minutes}"
status = "active"
TOML
reset_repo
cat > .agent-kit.toml <<'EOF'
[agents]
allowed = ["opencode", "codex", "deepseek", "qwen", "claude", "agy"]
EOF
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
AGENT_KIT_MODELS="$T/models-opencode-go.toml" "$SOURCE/bin/agent-chain" OCGO1 --detach --brief "$T/brief-m.md" >"$T/ocgo1.out" 2>"$T/ocgo1.err"
ocgo1_det_rc=$?
AGENT_KIT_MODELS="$T/models-opencode-go.toml" "$SOURCE/bin/agent-chain" --wait OCGO1 --minutes 1 >"$T/ocgo1.wait" 2>&1
ocgo1_wait_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/OCGO1.pipeline.json" "$T/calls" <<'PY' && ocgo1_ok=1 || ocgo1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
calls = open(sys.argv[2]).read()
assert p['state'] == 'READY', p
s = {x['name']: x for x in p['stages']}
for name in ('code', 'test', 'review'):
    assert s[name]['agent'] == 'opencode' and s[name]['model'] == 'opencode-go/deepseek-v4.1-flash', s[name]
lines = calls.splitlines()
for ident, role in (('OCGO1-test', 'review'), ('OCGO1-review', 'review')):
    assert any(line.startswith(f'agent-opencode\t{ident}\t') and f'\t--role\t{role}\t' in line
               and '\t--model\topencode-go/deepseek-v4.1-flash\t' in line for line in lines), (ident, lines)
assert 'deepseek-ai/deepseek-v4.1-flash-1017' not in calls, calls
PY
ok "Auto route with opencode-go first launches that model for code/review/qc and records it per stage" "$([[ $ocgo1_det_rc -eq 0 && $ocgo1_wait_rc -eq 0 && $ocgo1_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
export FAKE_CODER_REPORT='- Implement JSON endpoint in app.txt — added endpoint handler in app.txt:1\n'
AGENT_KIT_MODELS="$T/models-opencode-go.toml" "$SOURCE/bin/agent-chain" OCE2 --brief "$T/brief-m.md" --reviewer deepseek --tester opencode:opencode-go -- agent-agy OCE2 prompt >"$T/oce2.out" 2>"$T/oce2.err"
oce2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/OCE2.pipeline.json" "$T/calls" <<'PY' && oce2_ok=1 || oce2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
calls = open(sys.argv[2]).read()
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['agent'] == 'opencode' and s['test']['model'] == 'opencode-go/deepseek-v4.1-flash', s['test']
assert 'agent-opencode\tOCE2-test\t--model\topencode-go/deepseek-v4.1-flash\t--role\treview\t' in calls, calls
PY
ok "Explicit --tester opencode:opencode-go launches the resolved model in the review role" "$([[ $oce2_rc -eq 0 && $oce2_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 27. Tester smoke: agent-task required only when needed; full-script command/stub inspection (>30 lines)
# ==============================================================================
reset_repo
mkdir -p test "$T/no-agent-task-bin"
# Minimal PATH without agent-task (only standard system bins)
NO_AT_PATH="/usr/bin:/bin"
cat > test/plain-accept.sh <<'SH'
#!/usr/bin/env bash
my_helper() { true; }
my_helper
cat > "$T/fake-self-stub" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
exit 0
SH
chmod +x test/plain-accept.sh
cat > "$T/brief-no-at.md" <<'MD'
# SMKNAT — Smoke without agent-task
Size: M · Owns: `app.txt`

## Acceptance
- Run `bash test/plain-accept.sh` and assert exit 0

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
PATH="$NO_AT_PATH" python3 - "$SOURCE/lib" "$T/brief-no-at.md" "$T/repo" <<'PY' && smk_noat_ok=1 || smk_noat_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
ok_smoke, reason = pipeline.tester_smoke(sys.argv[2], sys.argv[3], 'main', root=sys.argv[3])
assert ok_smoke, (ok_smoke, reason)
PY
ok "Tester smoke passes without agent-task on PATH when harness does not require it" "$smk_noat_ok"

# Script requiring a stub/command AFTER line 30 (e.g. line 45) must fail smoke with harness:
python3 - "$T/repo/test/late-req.sh" <<'PY'
import sys
lines = ["#!/usr/bin/env bash"] + [f"# padding line {i}" for i in range(1, 42)]
lines.append("agent-task check ID")
lines.append("test/stubs/late-stub arg")
with open(sys.argv[1], "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
PY
chmod +x "$T/repo/test/late-req.sh"
cat > "$T/brief-late-req.md" <<'MD'
# SMKLATE — Late script requirement
Size: M · Owns: `app.txt`

## Acceptance
- Run `bash test/late-req.sh` and assert exit 0

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
PATH="$NO_AT_PATH" python3 - "$SOURCE/lib" "$T/brief-late-req.md" "$T/repo" <<'PY' && smk_late_ok=1 || smk_late_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
ok_smoke, reason = pipeline.tester_smoke(sys.argv[2], sys.argv[3], 'main', root=sys.argv[3])
assert not ok_smoke, (ok_smoke, reason)
assert reason.startswith('harness:') and ('late-stub' in reason or 'agent-task' in reason), reason
PY
ok "Tester smoke catches required stub/command appearing after line 30 in acceptance script" "$smk_late_ok"

# Commands in conditional branches are optional; only unconditional commands are mandatory
cat > test/conditional-accept.sh <<'SH'
#!/usr/bin/env bash
if command -v optional-harness-tool-does-not-exist >/dev/null 2>&1; then
    optional-harness-tool-does-not-exist --version
fi
case "${OPTIONAL_MODE:-none}" in
    opt) optional-case-tool-does-not-exist --run ;;
esac
exit 0
SH
chmod +x test/conditional-accept.sh
cat > "$T/brief-conditional.md" <<'MD'
# SMKCOND — Conditional harness dependency
Size: M · Owns: `app.txt`

## Acceptance
- Run `bash test/conditional-accept.sh` and assert exit 0

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
PATH="$NO_AT_PATH" python3 - "$SOURCE/lib" "$T/brief-conditional.md" "$T/repo" <<'PY' && smk_cond_ok=1 || smk_cond_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
ok_smoke, reason = pipeline.tester_smoke(sys.argv[2], sys.argv[3], 'main', root=sys.argv[3])
assert ok_smoke, (ok_smoke, reason)
cmds, _ = pipeline._extract_shell_commands(
    "if command -v optional_tool; then optional_tool --version; fi\nunconditional-tool\n"
)
assert "optional_tool" not in cmds and "unconditional-tool" in cmds, cmds
PY
ok "Tester smoke ignores conditional-branch commands but still requires unconditional dependencies" "$smk_cond_ok"

# ==============================================================================
# 28. Tester smoke: --smoke flag on full chain launch + Tester: header script discovery
# ==============================================================================
reset_repo
cat > "$T/brief-tester-hdr.md" <<'MD'
# SMKTST — Tester header smoke
Size: M · Owns: `app.txt` · Tester: TST-SMKTST

## Acceptance
- Implement feature

## Output
- Implement feature

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Implement feature — updated app.txt:1\n'
"$SOURCE/bin/agent-chain" SMKTST --brief "$T/brief-tester-hdr.md" --smoke --reviewer deepseek -- agent-agy SMKTST prompt >"$T/smktst1.out" 2>"$T/smktst1.err"
smktst1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMKTST.pipeline.json" <<'PY' && smktst1_ok=1 || smktst1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['fix_rounds'] == 0, p
assert s['test']['status'] == 'held', s['test']
assert (s['test'].get('question') or '').startswith('harness:'), s['test']
assert s['review']['status'] == 'pass', s['review']
PY
mkdir -p test
printf '#!/usr/bin/env bash\nexit 0\n' > test/SMKTST-acceptance.sh
chmod +x test/SMKTST-acceptance.sh
"$SOURCE/bin/agent-chain" SMKTST --brief "$T/brief-tester-hdr.md" --smoke --reviewer deepseek -- agent-agy SMKTST prompt >"$T/smktst2.out" 2>"$T/smktst2.err"
smktst2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMKTST.pipeline.json" <<'PY' && smktst2_ok=1 || smktst2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['status'] == 'pass' and s['review']['status'] == 'pass', (s['test'], s['review'])
PY
ok "Full chain launch accepts --smoke and checks Tester: acceptance script (missing -> held, present -> READY)" "$([[ $smktst1_rc -eq 6 && $smktst1_ok -eq 1 && $smktst2_rc -eq 0 && $smktst2_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 29. Escalation selects higher tier even when route candidates are ordered cheaper-first
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && esc_order_ok=1 || esc_order_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

cands_cheaper_first = [
    {
        "name": "codex-terra", "tool": "codex", "id": "gpt-6.1-terra", "family": "gpt",
        "cost_class": "medium", "account": "a1", "provider": "", "quota_pool": "codex",
        "effort": "medium", "minutes": 20, "ask": False, "spec": "codex:gpt-6.1-terra",
        "launch": "agent-codex X --model gpt-6.1-terra", "argv": ["agent-codex", "X", "--model", "gpt-6.1-terra"], "note": "",
    },
    {
        "name": "codex-sol", "tool": "codex", "id": "gpt-6.1-sol", "family": "gpt",
        "cost_class": "scarce", "account": "a2", "provider": "", "quota_pool": "codex",
        "effort": "high", "minutes": 20, "ask": False, "spec": "codex:gpt-6.1-sol",
        "launch": "agent-codex X --model gpt-6.1-sol", "argv": ["agent-codex", "X", "--model", "gpt-6.1-sol"], "note": "",
    },
]
picked = pipeline._select_escalation_candidate(cands_cheaper_first, "coding", "codex", "gpt-6.1-terra", "codex-terra")
assert picked is not None and picked["name"] == "codex-sol", picked
PY
ok "Escalation picks one tier higher (codex-terra -> codex-sol) even when stub returns cheaper-first order" "$esc_order_ok"

# ==============================================================================
# 30. Acceptance gate: reworded report matched by order and by ID/number -> READY
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='## Output\n- Printed hello banner — app.txt:1\n- Verified suite succeeds — true exit 0\n\n## Files Changed\n- app.txt\n'
"$SOURCE/bin/agent-chain" REWORD1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy REWORD1 prompt >"$T/reword1.out" 2>"$T/reword1.err"
rw1_rc=$?
rw1_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/REWORD1.pipeline.json")

reset_repo
export FAKE_CODER_REPORT='2. Verified suite succeeds — true exit 0\n1. Printed hello banner — app.txt:1\n'
"$SOURCE/bin/agent-chain" REWORD2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy REWORD2 prompt >"$T/reword2.out" 2>"$T/reword2.err"
rw2_rc=$?
rw2_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/REWORD2.pipeline.json")
ok "acceptance gate accepts reworded report matched by order and by ID/number -> READY" "$([[ $rw1_rc -eq 0 && $rw1_state == READY && $rw2_rc -eq 0 && $rw2_state == READY ]] && echo 1 || echo 0)"

# ==============================================================================
# 31. Acceptance gate: missing Output item refused, naming missing item and one-line rule
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='## Output\n- Printed hello banner — app.txt:1\n\n## Files Changed\n- app.txt\n- extra.txt\n'
"$SOURCE/bin/agent-chain" MISS1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy MISS1 prompt >"$T/miss1.out" 2>"$T/miss1.err"
miss1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/MISS1.pipeline.json" "build/logs/MISS1.chain.log" <<'PY' && miss1_ok=1 || miss1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
log_text = open(sys.argv[2]).read()
state = p["state"]
stages = {s["name"]: s for s in p["stages"]}
assert state.startswith("NEEDS-PM: acceptance gate:"), state
assert stages["code"]["status"] == "fail" and stages["code"]["edge"] == "acceptance-gate", stages["code"]
assert "bullet 2" in state and "Pass verification check" in state, state
assert "bullet 1" not in state, state
assert "Rule:" in state and "by ID/number or in order" in state and "not done" in state, state
assert "\n" not in state, state
assert "bullet 2" in log_text and "by ID/number or in order" in log_text, log_text
PY
ok "acceptance gate refuses missing Output item, naming missing item and one-line mapping rule" "$([[ $miss1_rc -eq 6 && $miss1_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 32. Acceptance gate: item marked not done (text or unchecked box) refused naming item & rule
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Printed hello banner — app.txt:1\n- Verified suite succeeds — not done\n'
"$SOURCE/bin/agent-chain" ND1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy ND1 prompt >"$T/nd1.out" 2>"$T/nd1.err"
nd1_rc=$?
nd1_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/ND1.pipeline.json")

reset_repo
export FAKE_CODER_REPORT='- [x] Printed hello banner — app.txt:1\n- [ ] Verified suite succeeds — true exit 0\n'
"$SOURCE/bin/agent-chain" ND2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy ND2 prompt >"$T/nd2.out" 2>"$T/nd2.err"
nd2_rc=$?
nd2_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/ND2.pipeline.json")

python3 - "$nd1_state" "$nd2_state" <<'PY' && nd_ok=1 || nd_ok=0
import sys
for st in sys.argv[1:]:
    assert st.startswith("NEEDS-PM: acceptance gate:"), st
    assert "bullet 2" in st and "Pass verification check" in st, st
    assert "not done" in st and "by ID/number or in order" in st, st
PY
ok "acceptance gate refuses item marked not done or unchecked checkbox, naming item and rule" "$([[ $nd1_rc -eq 6 && $nd2_rc -eq 6 && $nd_ok -eq 1 ]] && echo 1 || echo 0)"

# ==============================================================================
# 33. Acceptance gate contract: IDs, skipped numbers, subsections, tables, and docs/chain.md rule
# ==============================================================================
python3 - "$SOURCE/lib" "$SOURCE/docs/chain.md" <<'PY' && acc_contract_ok=1 || acc_contract_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

# Real merged-task Output shape (AK-opencode-go-auth) with reworded bullets
brief_real = """# AK-opencode-go-auth
## Output
- Any role with `opencode-go/<id>`: scratch `data/opencode/auth.json` (mode 600) contains only the `opencode-go` entry.
- Missing `~/.local/share/opencode/auth.json` or no `opencode-go` entry: exits 2 with login hint.
- Free `opencode/*` and `deploy` runs: no auth file is created in scratch.
- The scratch dir is deleted on exit; the key never appears in logs, argv, prompt or report.
- `docs/config.md` states that `opencode-go` runs receive the plan key in scratch, for every role.
"""
report_reworded = """## Output
- Paid plan models copy just the single provider secret into temp auth with 0600 perms — bin/agent-opencode:42
- Absent credential file aborts with status 2 and login hint — bin/agent-opencode:55
- Unpaid and deploy invocations skip writing any credential file — test/opencode.sh:70
- Temp folder cleanup wipes secrets on exit and keeps them out of logs — test/opencode.sh:85
- Config guide documents scratch credential forwarding across roles — docs/config.md:19

## Verify
- bash test/opencode.sh: PASS
"""
passed, missing = pipeline.check_acceptance_gate(brief_real, report_reworded)
assert passed and not missing, (passed, missing)

# Missing 5th item refused even with auxiliary Files Changed bullets
report_missing_5 = "\n".join(report_reworded.splitlines()[:5]) + "\n\n## Files Changed\n- bin/agent-opencode\n- docs/config.md\n"
passed, missing = pipeline.check_acceptance_gate(brief_real, report_missing_5)
assert not passed and len(missing) == 1 and "bullet 5" in missing[0] and "docs/config.md" in missing[0], (passed, missing)
refusal = pipeline.format_acceptance_refusal(missing)
assert "\n" not in refusal and "Rule:" in refusal and "by ID/number or in order" in refusal, refusal

# Explicit brief IDs matched out of order; missing explicit ID refused
brief_ids = "# T\n## Output\n- [AC-1] First deliverable\n- [AC-2] Second deliverable\n"
passed, missing = pipeline.check_acceptance_gate(brief_ids, "- [AC-2] Reworded two — b.py:2\n- [AC-1] Reworded one — a.py:1\n")
assert passed and not missing, (passed, missing)
passed, missing = pipeline.check_acceptance_gate(brief_ids, "- [AC-1] Reworded one — a.py:1\n- [AC-99] Wrong ID — b.py:2\n")
assert not passed and any("bullet 2" in m and "AC-2" in m for m in missing), (passed, missing)

# Skipped number (1., 3.) refused naming bullet 2
brief_3 = "# T\n## Output\n- First item\n- Second item\n- Third item\n"
passed, missing = pipeline.check_acceptance_gate(brief_3, "1. Alpha — a.py:1\n3. Gamma — c.py:3\n")
assert not passed and len(missing) == 1 and "bullet 2" in missing[0], (passed, missing)

# Restarted subsection numbering matches by order; missing last item refused
brief_sub = "# T\n## Output\n### Part A\n- A1\n- A2\n### Part B\n- B1\n- B2\n"
report_sub = "## Output\n### Part A\n1. Reworded a1 — a.py:1\n2. Reworded a2 — a.py:2\n### Part B\n1. Reworded b1 — b.py:1\n2. Reworded b2 — b.py:2\n"
passed, missing = pipeline.check_acceptance_gate(brief_sub, report_sub)
assert passed and not missing, (passed, missing)
passed, missing = pipeline.check_acceptance_gate(brief_sub, report_sub.replace("2. Reworded b2 — b.py:2\n", ""))
assert not passed and len(missing) == 1 and "bullet 4" in missing[0], (passed, missing)

# Markdown table with Status column: Done passes, Not done refused
tbl_ok = "| # | Summary | Status | Evidence |\n|---|---|---|---|\n| 1 | Alpha | Done | a.py:1 |\n| 2 | Beta | Done | b.py:2 |\n"
tbl_nd = tbl_ok.replace("| 2 | Beta | Done |", "| 2 | Beta | Not done |")
brief_2 = "# T\n## Output\n- First\n- Second\n"
assert pipeline.check_acceptance_gate(brief_2, tbl_ok) == (True, [])
passed, missing = pipeline.check_acceptance_gate(brief_2, tbl_nd)
assert not passed and any("bullet 2" in m and "not done" in m for m in missing), (passed, missing)

# Description mentioning "not done" or backtick-quoted examples with concrete evidence passes (no false positive)
brief_desc = "# T\n## Output\n- Refuse item marked not done\n"
assert pipeline.check_acceptance_gate(brief_desc, "- Missing or marked not done item is refused (`Status: not done`, `bullet N (not done)`) — lib/pipeline.py:10\n") == (True, [])
# Backtick-wrapped not-done evidence alone is still refused
passed, missing = pipeline.check_acceptance_gate(brief_desc, "- Refuse item marked not done — `not done`\n")
assert not passed and any("bullet 1" in m and "not done" in m for m in missing), (passed, missing)

# Explicit status markers (status:, leading/trailing tag, standalone status) are refused
for bad_line in (
    "- Second — not implemented yet\n",
    "- Second — partially implemented\n",
    "- Second — b.py:2 (not done)\n",
    "- [WIP] Second — b.py:2\n",
    "- TODO: add test in test/pipeline.sh\n",
):
    passed, missing = pipeline.check_acceptance_gate(brief_2, "- First — a.py:1\n" + bad_line)
    assert not passed and any("bullet 2" in m and "not done" in m for m in missing), (bad_line, passed, missing)

# Bare words like verified/tested/passed do not count as evidence; file path, line ref, or code span required
for bare_line in (
    "- Second — verified\n",
    "- Second — tested\n",
    "- Second — passed\n",
    "- Second verified\n",
    "- Second tested\n",
    "- Second passed\n",
    "- Second (verified)\n",
    "- Second — `verified`\n",
):
    passed, missing = pipeline.check_acceptance_gate(brief_2, "- First — a.py:1\n" + bare_line)
    assert not passed and any("bullet 2" in m and "missing evidence" in m for m in missing), (bare_line, passed, missing)

for good_line in (
    "- Second — docs/chain.md\n",
    "- Second — line 42\n",
    "- Second — `check_acceptance_gate`\n",
):
    assert pipeline.check_acceptance_gate(brief_2, "- First — a.py:1\n" + good_line) == (True, []), good_line

# Output -> Evidence heading, plural line range, and trailing period after parenthetical pass
rep_variants = "## Output -> Evidence (2/2)\n- Alpha documented in docs/a.md lines 10-14\n- Beta covered (`b.py:2`).\n\n## Summary\n- Extra note\n"
assert pipeline.check_acceptance_gate(brief_2, rep_variants) == (True, [])

# docs/chain.md states the one-line mapping rule (including concrete evidence requirement)
doc_lines = open(sys.argv[2], encoding="utf-8").read().splitlines()
rule_lines = [ln for ln in doc_lines if "by ID/number or in order" in ln and "not done" in ln]
assert len(rule_lines) == 1, rule_lines
assert "file path" in rule_lines[0] and "line reference" in rule_lines[0] and "code span" in rule_lines[0], rule_lines[0]
PY
ok "acceptance gate contract: merged brief rewording, IDs, skipped numbers, subsections, tables, docs/chain.md rule" "$acc_contract_ok"

# ==============================================================================
# 34. Acceptance gate: ordinary prose with todo/wip/tbd passes; unchecked box or explicit status: not done refused
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && prose_not_done_ok=1 || prose_not_done_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n- First\n- Second\n"
for good_line in (
    "- Removed the todo list in lib/x.py:3\n",
    "- Todo list removed in lib/x.py:3\n",
    "- Cleaned up wip branch helper in lib/x.py:3\n",
    "- Second — todo list removed in lib/x.py:3\n",
    "- Second — wip branch merged in lib/x.py:3\n",
    "- Handled tbd and wip markers in lib/x.py:3, todo.\n",
    "- Documented [wip] and (todo) tags in lib/x.py:3\n",
):
    assert pipeline.check_acceptance_gate(brief, "- First — a.py:1\n" + good_line) == (True, []), good_line

tbl_prose = "| # | Summary | Evidence |\n|---|---|---|\n| 1 | Alpha | a.py:1 |\n| 2 | Todo list removed | lib/x.py:3 |\n"
assert pipeline.check_acceptance_gate(brief, tbl_prose) == (True, [])

for bad_line in (
    "- [ ] Removed the todo list in lib/x.py:3\n",
    "- Second — lib/x.py:3 (status: not done)\n",
    "- Second — lib/x.py:3; status: not done\n",
    "- Second — lib/x.py:3\n  Status: not done\n",
    "- Second — lib/x.py:3 (**Status:** not done)\n",
    "- Second — lib/x.py:3\n  - [ ] follow-up\n",
):
    passed, missing = pipeline.check_acceptance_gate(brief, "- First — a.py:1\n" + bad_line)
    assert not passed and any("bullet 2" in m and "not done" in m for m in missing), (bad_line, passed, missing)
PY
ok "acceptance gate allows todo/wip in ordinary prose while refusing unchecked box or explicit status: not done" "$prose_not_done_ok"

# ==============================================================================
# 35. Acceptance gate reads .out plus the report file; --from gate and --from verify recover
# ==============================================================================
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n'
mkdir -p docs/reports
printf -- '- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n' > docs/reports/GATE1.md
"$SOURCE/bin/agent-chain" GATE1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy GATE1 prompt >"$T/gate1.out" 2>"$T/gate1.err"
gate1_rc=$?
gate1_ok=0
python3 - "$AGENT_RUNS_DIR/chains/GATE1.pipeline.json" "$T/coder-count.GATE1" "$T/review-count.GATE1" <<'PY' && gate1_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['verify']['status'] == 'pass' and s['review']['status'] == 'pass', s
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 1
PY
ok "acceptance gate reads the report file when .out has no mapping" "$([[ $gate1_rc -eq 0 && $gate1_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n'
"$SOURCE/bin/agent-chain" GATE2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy GATE2 prompt >"$T/gate2.out" 2>"$T/gate2.err"
gate2_rc=$?
gate2_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/GATE2.pipeline.json")
mkdir -p docs/reports
printf -- '- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n' > docs/reports/GATE2.md
"$SOURCE/bin/agent-chain" --rerun GATE2 --from gate >"$T/gate2b.out" 2>&1
gate2_rerun_rc=$?
gate2_ok=0
python3 - "$AGENT_RUNS_DIR/chains/GATE2.pipeline.json" "$T/coder-count.GATE2" "$T/review-count.GATE2" "$gate2_state" <<'PY' && gate2_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert sys.argv[4].startswith('NEEDS-PM: acceptance gate:'), sys.argv[4]
assert 'build/logs/GATE2.out' in sys.argv[4] and 'docs/reports/GATE2.md' in sys.argv[4], sys.argv[4]
assert s['code']['status'] == 'pass' and s['code']['edge'] == 'gate-rerun', s['code']
assert s['verify']['status'] == 'pass' and s['review']['status'] == 'pass', s
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 1
PY
ok "acceptance gate failure names files read; --from gate reruns gate, Verify and review without coder" "$([[ $gate2_rc -eq 6 && $gate2_rerun_rc -eq 0 && $gate2_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n'
"$SOURCE/bin/agent-chain" GATE3 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy GATE3 prompt >"$T/gate3.out" 2>"$T/gate3.err"
gate3_rc=$?
"$SOURCE/bin/agent-chain" --rerun GATE3 --from verify >"$T/gate3b.out" 2>&1
gate3_bad_rc=$?
gate3_bad_verify=$(python3 -c 'import json,sys; s={x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}; print(s["verify"]["status"], s["verify"]["attempt"])' "$AGENT_RUNS_DIR/chains/GATE3.pipeline.json")
mkdir -p docs/reports
printf -- '- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n' > docs/reports/GATE3.md
"$SOURCE/bin/agent-chain" --rerun GATE3 --from verify >"$T/gate3c.out" 2>&1
gate3_rc2=$?
gate3_ok=0
python3 - "$AGENT_RUNS_DIR/chains/GATE3.pipeline.json" "$T/coder-count.GATE3" "$T/review-count.GATE3" "$gate3_bad_verify" <<'PY' && gate3_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert sys.argv[4] == 'pending 0', sys.argv[4]
assert s['verify']['status'] == 'pass' and s['review']['status'] == 'pass', s
assert int(open(sys.argv[2]).read()) == 1
assert int(open(sys.argv[3]).read()) == 1
PY
ok "--from verify after gate failure reruns the gate first" "$([[ $gate3_rc -eq 6 && $gate3_bad_rc -eq 6 && $gate3_rc2 -eq 0 && $gate3_ok -eq 1 ]] && echo 1 || echo 0)"

reset_repo
python3 - "$SOURCE/lib" <<'PY' && gate_path_ok=1 || gate_path_ok=0
import os, sys
sys.path.insert(0, sys.argv[1])
import pipeline
root = os.getcwd()
brief = "## Output\n- Deliverable one\n\nReport: `docs/custom/REP.md`\n"
os.makedirs('docs/custom', exist_ok=True)
open('docs/custom/REP.md', 'w').write('- Deliverable one — app.txt:1\n')
files = pipeline.acceptance_report_files(brief, root, 'REP')
labels = [x[0] for x in files]
assert 'build/logs/REP.out' in labels and 'docs/custom/REP.md' in labels, labels
PY
ok "acceptance gate report path named by the brief is read" "$gate_path_ok"

# ==============================================================================
# 35b. Acceptance gate: Output mapping markdown table, Output-section scoping, arrow prose, formats
# ==============================================================================
python3 - "$SOURCE/lib" <<'PY' && gate_table_ok=1 || gate_table_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n" + "".join(f"- Deliverable {i}\n" for i in range(1, 9))
table = "## Output mapping\n| Output | Evidence |\n|---|---|\n" + "".join(
    f"| Reworded item {i} | test/gate.sh:{i} |\n" for i in range(1, 9)
)
assert pipeline.check_acceptance_gate(brief, table) == (True, []), pipeline.check_acceptance_gate(brief, table)
# A stray bullet after the table is not a mapping row.
assert pipeline.check_acceptance_gate(brief, table + "\n- Note outside rows\n") == (True, [])

bad_table = table.replace("test/gate.sh:5", "named test without path")
passed, missing = pipeline.check_acceptance_gate(brief, bad_table)
assert not passed and len(missing) == 1 and "bullet 5" in missing[0] and "row 5" in missing[0], missing
assert "missing evidence" in missing[0], missing
refusal = pipeline.format_acceptance_refusal(missing)
assert "numbered list" in refusal and "N. <item>" in refusal and "2-column table" in refusal, refusal
assert "| Output | Evidence |" in refusal and "\n" not in refusal, refusal
PY
ok "acceptance gate table: 8-row Output table passes; missing-path row fails naming item and formats" "$gate_table_ok"

python3 - "$SOURCE/lib" <<'PY' && gate_scope_ok=1 || gate_scope_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n" + "".join(f"- Output {i}\n" for i in range(1, 9))
mapping = "".join(f"{i}. Reworded {i} — test/a.sh:{i}\n" for i in range(1, 9))
later = "".join(f"{i}. Acceptance {i} — test/b.sh:{i}\n" for i in range(1, 4))
report = "## Output mapping\n" + mapping + "\n## Acceptance mapping\n" + later
assert pipeline.check_acceptance_gate(brief, report) == (True, []), pipeline.check_acceptance_gate(brief, report)
# A different-headed later section still stops the Output mapping scope.
report_nested = "# Output mapping\n" + mapping + "\n### Acceptance mapping\n" + later
assert pipeline.check_acceptance_gate(brief, report_nested) == (True, []), pipeline.check_acceptance_gate(brief, report_nested)
# Real gap still fails and names accepted formats.
passed, missing = pipeline.check_acceptance_gate(brief, report.replace("8. Reworded 8 — test/a.sh:8\n", ""))
assert not passed and any("bullet 8" in m for m in missing), missing
refusal = pipeline.format_acceptance_refusal(missing)
assert "N. <item>" in refusal and "| Output | Evidence |" in refusal, refusal
PY
ok "acceptance gate sections: later numbered Acceptance mapping ignored; gaps name formats" "$gate_scope_ok"

python3 - "$SOURCE/lib" <<'PY' && gate_arrow_ok=1 || gate_arrow_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n- First\n- Second\n"
for line in (
    "- First — test/a.sh:1\n- Second — test/b.sh:1 -> checked\n",
    "- First — test/a.sh:1\n- Second: test/b.sh:1 -> checked\n",
    "- First — test/a.sh:1\n- Second -> test/b.sh:1 -> checked\n",
    "- First — test/a.sh:1\n- Second — test/b.sh:1 — checked\n",
    "1. First — test/a.sh:1\n2. Second — `check_acceptance_gate`\n",
):
    assert pipeline.check_acceptance_gate(brief, line) == (True, []), line
PY
ok "acceptance gate separators: arrow or dash inside evidence prose does not change parsing" "$gate_arrow_ok"

python3 - "$SOURCE/lib" <<'PY' && gate_formats_ok=1 || gate_formats_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline

brief = "# T\n## Output\n- First\n- Second\n"
cases = (
    ("- First — test/a.sh:1\n", "Second"),
    ("- First — test/a.sh:1\n- Second — not done\n", "not done"),
    ("- First — test/a.sh:1\n- Second — named test only\n", "missing evidence"),
)
for report, needle in cases:
    passed, missing = pipeline.check_acceptance_gate(brief, report)
    assert not passed and missing and needle in " ".join(missing), (report, missing)
    refusal = pipeline.format_acceptance_refusal(missing)
    assert "Rule:" in refusal and "N. <item>" in refusal and "| Output | Evidence |" in refusal, refusal
PY
ok "acceptance gate failures name numbered-list and 2-column table formats" "$gate_formats_ok"

python3 - "$SOURCE/skill/pm-core/templates/report.md" <<'PY' && gate_template_ok=1 || gate_template_ok=0
import sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
matches = [ln for ln in lines if "N. <item>" in ln and "| Output | Evidence |" in ln]
assert len(matches) == 1, matches
assert "numbered list" in matches[0] and "2-column table" in matches[0], matches[0]
PY
ok "report template shows accepted Output mapping formats on one line" "$gate_template_ok"


# ==============================================================================
# Quality gate: tier 1, tier 2 threshold and stage, levels, opt-in, second repo
# ==============================================================================
quality_cfg() { # $1 = extra quality lines
    {
        printf '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nexclude_paths = [".agent-kit.toml", "build/*", "excluded/*"]\n'
        printf '%s\n' "$1"
    } > .agent-kit.toml
}

# Q1. Tier 1 BLOCK: changed file over max_file_lines -> path:line finding, check fails
reset_repo
quality_cfg 'diff_lines = 100
max_file_lines = 5
max_function_lines = 100
duplicate_lines = 100
literal_count = 100'
mkdir -p src
printf 'one\ntwo\nthree\nfour\nfive\nsix\n' > src/long.ts
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" Q1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q1 prompt >"$T/q1.out" 2>"$T/q1.err"
q1_rc=$?
q1_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q1.pipeline.json" <<'PYQ1' && q1_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert [x['name'] for x in p['stages']] == ['code', 'verify', 'test', 'review', 'quality', 'join', 'check'], p['stages']
assert p['state'] == 'NEEDS-PM: FIX after one fix round', p
assert p['fix_rounds'] == 1 and s['code']['edge'] == 'fix-round-1', p
assert s['join']['status'] == 'fail' and s['join']['edge'] == 'quality-block', s['join']
assert s['check']['status'] == 'pending', s['check']
assert s['quality']['status'] == 'skipped' and s['quality']['edge'] == 'diff-below-threshold', s['quality']
assert isinstance(p.get('diff_lines'), int) and s['quality'].get('diff_lines') == p['diff_lines'], p
PYQ1
q1_sum=$(cat build/logs/Q1.chain.md 2>/dev/null || true)
ok "tier 1 BLOCK finding has path:line and level and takes the same fix round as tier 2" "$([[ $q1_rc -eq 6 && $q1_ok -eq 1 && "$q1_sum" == *"src/long.ts:6 — BLOCK:"* ]] && echo 1 || echo 0)"

# Q2. Tier 1 SHOULD: repeated new literal reported without failing check
reset_repo
quality_cfg 'diff_lines = 100
max_file_lines = 100
max_function_lines = 100
duplicate_lines = 100
literal_count = 2'
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
printf 'v1\nx = "repeat-me"\ny = "repeat-me"\nz = "repeat-me"\n' > app.txt
"$SOURCE/bin/agent-chain" Q2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q2 prompt >"$T/q2.out" 2>"$T/q2.err"
q2_rc=$?
q2_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q2.pipeline.json" <<'PYQ2' && q2_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['check']['status'] == 'pass', s['check']
PYQ2
q2_sum=$(cat build/logs/Q2.chain.md 2>/dev/null || true)
ok "tier 1 SHOULD literal finding reported by level without failing check" "$([[ $q2_rc -eq 0 && $q2_ok -eq 1 && "$q2_sum" == *"app.txt:"*" — SHOULD: literal"* && "$q2_sum" != *" — BLOCK: literal"* ]] && echo 1 || echo 0)"

# Q3. Diff below threshold: quality stage skipped with edge and changed-line count recorded
reset_repo
quality_cfg 'diff_lines = 1000
max_file_lines = 1000
max_function_lines = 1000
duplicate_lines = 1000
literal_count = 1000'
printf 'v1\nline2\nline3\n' > app.txt
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
exp_lines=$(python3 "$SOURCE/lib/quality.py" diff-lines "$T/repo" "$T/repo")
"$SOURCE/bin/agent-chain" Q3 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q3 prompt >"$T/q3.out" 2>"$T/q3.err"
q3_rc=$?
q3_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q3.pipeline.json" "$exp_lines" "$T" <<'PYQ3' && q3_ok=1 || true
import json, os, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['quality']['status'] == 'skipped' and s['quality']['edge'] == 'diff-below-threshold', s['quality']
assert s['quality'].get('diff_lines') == int(sys.argv[2]) and p.get('diff_lines') == int(sys.argv[2]), (s['quality'], p)
assert not os.path.exists(os.path.join(sys.argv[3], 'quality-count.Q3')), 'quality reviewer must not run'
PYQ3
q3_sum=$(cat build/logs/Q3.chain.md 2>/dev/null || true)
ok "diff below threshold skips quality with edge diff-below-threshold and records changed lines" "$([[ $q3_rc -eq 0 && $q3_ok -eq 1 && "$q3_sum" == *"quality: skipped (diff-below-threshold, $exp_lines changed lines)"* ]] && echo 1 || echo 0)"

# Q4. Diff above threshold runs quality: fresh review route, different family, checklist and Impact prompt
q_low_threshold_repo() { # fresh repo, quality gate on at 1 changed line, coder report and a 3-line app.txt
reset_repo
quality_cfg 'diff_lines = 1
max_file_lines = 1000
max_function_lines = 1000
duplicate_lines = 1000
literal_count = 1000'
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
printf 'v1\nline2\nline3\n' > app.txt
}
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=PASS
"$SOURCE/bin/agent-chain" Q4 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q4 prompt >"$T/q4.out" 2>"$T/q4.err"
q4_rc=$?
q4_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q4.pipeline.json" "$T" <<'PYQ4' && q4_ok=1 || true
import json, os, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['quality']['status'] == 'pass' and s['quality']['edge'] == 'verdict-pass', s['quality']
assert s['quality'].get('diff_lines') == p.get('diff_lines') and p['diff_lines'] > 1, p
assert int(open(os.path.join(sys.argv[2], 'quality-count.Q4')).read()) == 1
assert s['quality']['agent'] == 'deepseek' and s['quality']['agent'] != s['code']['agent'], (s['quality'], s['code'])
calls = open(os.path.join(sys.argv[2], 'calls')).read().splitlines()
pick_lines = [line for line in calls if line.startswith('agent-route\tpick') and '--role\treview' in line]
assert any('--not-family\tgemini' in line for line in pick_lines), pick_lines
prompt = open('build/logs/Q4.quality.prompt', encoding='utf-8').read()
assert 'Duplicated code or logic' in prompt and 'Impact:' in prompt, prompt[:400]
assert 'AGENTS.md' in prompt
PYQ4
q4_sum=$(cat build/logs/Q4.chain.md 2>/dev/null || true)
ok "diff above threshold runs quality after review with different-family route and checklist/Impact prompt" "$([[ $q4_rc -eq 0 && $q4_ok -eq 1 ]] && echo 1 || echo 0)"

# Q5. Stages: quality forces the stage on even below threshold
reset_repo
quality_cfg 'diff_lines = 1000
max_file_lines = 1000
max_function_lines = 1000
duplicate_lines = 1000
literal_count = 1000'
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
printf 'v1\nline2\n' > app.txt
cat > "$T/brief-qstage.md" <<'MD'
# QSTAGE — forced quality stage
Size: S · Stages: code, review, quality · Owns: `app.txt`
## Output
- Add greeting output
## Verify
```sh
true
```
MD
export FAKE_QUALITY_VERDICT=PASS
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n'
"$SOURCE/bin/agent-chain" Q5 --brief "$T/brief-qstage.md" --reviewer deepseek -- agent-agy Q5 prompt >"$T/q5.out" 2>"$T/q5.err"
q5_rc=$?
q5_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q5.pipeline.json" <<'PYQ5' && q5_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['quality']['status'] == 'pass', s['quality']
PYQ5
ok "Stages: quality forces quality on below threshold" "$([[ $q5_rc -eq 0 && $q5_ok -eq 1 && -f "$T/quality-count.Q5" ]] && echo 1 || echo 0)"

# Q6. Levels: BLOCK triggers a fix round; SHOULD/NOTE alone never count as FIX and land per level
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=BLOCK
export FAKE_QUALITY_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" Q6 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q6 prompt >"$T/q6.out" 2>"$T/q6.err"
q6_rc=$?
q6_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q6.pipeline.json" "$T" <<'PYQ6' && q6_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
assert p['state'] == 'READY (1 fix round)', p
assert p['fix_rounds'] == 1, p
assert int(open(sys.argv[2] + '/route-count.Q6').read()) == 1
assert int(open(sys.argv[2] + '/quality-count.Q6').read()) == 2
PYQ6
ok "quality BLOCK triggers a fix round (coder and quality rerun)" "$([[ $q6_rc -eq 0 && $q6_ok -eq 1 ]] && echo 1 || echo 0)"

# Q6b. Findings from round 1 are not shown after a clean fix round
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=BLOCK
export FAKE_QUALITY_VERDICT_2=PASS
"$SOURCE/bin/agent-chain" Q6B --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q6B prompt >"$T/q6b.out" 2>"$T/q6b.err"
q6b_rc=$?
q6b_sum=$(cat build/logs/Q6B.chain.md 2>/dev/null || true)
ok "QUALITY_FINDINGS is emptied each review cycle (no stale findings after a fix round)" "$([[ $q6b_rc -eq 0 && "$q6b_sum" == *"READY"* && "$q6b_sum" != *"Quality findings:"* ]] && echo 1 || echo 0)"
unset FAKE_QUALITY_VERDICT FAKE_QUALITY_VERDICT_2

q_low_threshold_repo
export FAKE_QUALITY_VERDICT=SHOULD
"$SOURCE/bin/agent-chain" Q7 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q7 prompt >"$T/q7.out" 2>"$T/q7.err"
q7_rc=$?
q7_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q7.pipeline.json" "$T" <<'PYQ7' && q7_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert p['fix_rounds'] == 0, p
assert int(open(sys.argv[2] + '/coder-count.Q7').read()) == 1
assert s['quality']['status'] == 'pass', s['quality']
PYQ7
q7_sum=$(cat build/logs/Q7.chain.md 2>/dev/null || true)
pr_body=$(bash -c 'lib=$1; shift; source "$lib/task-common.sh"; pr_short_body "$@"' _ "$SOURCE/lib" "$T/brief-s.md" docs/tasks/Q7.md Q7 "$T/repo" main repo "$T/repo/build/logs/Q7.out" "$T/repo/build/logs/Q7.chain.md" none)
ok "SHOULD/NOTE alone pass (no FIX), SHOULD lands in PR body, NOTE only in report" "$([[ $q7_rc -eq 0 && $q7_ok -eq 1 && "$q7_sum" == *"app.txt:1 — SHOULD: dedupe helper"* && "$q7_sum" == *"app.txt:2 — NOTE: report note only"* && "$pr_body" == *"**Quality (SHOULD):**"* && "$pr_body" == *"app.txt:1 — SHOULD: dedupe helper"* && "$pr_body" != *"report note only"* ]] && echo 1 || echo 0)"
unset FAKE_QUALITY_VERDICT FAKE_QUALITY_VERDICT_2

# Q8. Opt-in disabled repo runs neither tier and keeps the original stage list/output
reset_repo
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
printf 'v1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\n' > app.txt
cat > huge.txt <<'TXT'
same
same
same
same
same
same
same
same
same
TXT
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" Q8 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q8 prompt >"$T/q8.out" 2>"$T/q8.err"
q8_rc=$?
q8_ok=0
python3 - "$AGENT_RUNS_DIR/chains/Q8.pipeline.json" <<'PYQ8' && q8_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
assert p['state'] == 'READY', p
assert [x['name'] for x in p['stages']] == ['code', 'verify', 'test', 'review', 'join', 'check'], p['stages']
assert 'quality_enabled' not in p and 'diff_lines' not in p, p
PYQ8
q8_sum=$(cat build/logs/Q8.chain.md 2>/dev/null || true)
ok "repo without quality.enabled runs neither tier and keeps unchanged chain output" "$([[ $q8_rc -eq 0 && $q8_ok -eq 1 && "$q8_sum" != *"Quality findings"* && "$q8_sum" != *"quality:"* && ! -f "$T/quality-count.Q8" ]] && echo 1 || echo 0)"

# Q9. Second repo (different language) uses its own thresholds, excluded paths and checklist
OTHER="$T/other-repo"
mkdir -p "$OTHER/src" "$OTHER/excluded" "$OTHER/docs"
(
    cd "$OTHER" || exit 1
    git init -q
    git config user.email test@example.com
    git config user.name test
    cat > .agent-kit.toml <<'TOML'
[repo]
base_branch = "main"

[quality]
enabled = true
diff_lines = 1
max_file_lines = 4
max_function_lines = 100
duplicate_lines = 10
literal_count = 1
exclude_paths = ["excluded/*", "build/*", ".agent-kit.toml"]
checklist = "docs/custom-checklist.md"
TOML
    cat > docs/custom-checklist.md <<'MD'
# Custom python checklist
PYTHON-REPO-CHECKLIST-MARKER: no eval.
MD
    printf 'base = 1\n' > app.py
    git add -A && git commit -qm base
    git branch -M main
    git remote add origin "$OTHER"
    git update-ref refs/remotes/origin/main HEAD
    mkdir -p build/logs
)
cat > "$T/qother-brief.md" <<'MD'
# QOTHER — python repo
Size: S · Owns: `app.py`
## Output
- Add greeting output
## Verify
```sh
true
```
MD
(
    cd "$OTHER" || exit 1
    printf 'base = "py-literal-repeat"\nother = "py-literal-repeat"\nvalue = 1\n' > app.py
    printf 'a = 1\na = 1\na = 1\na = 1\na = 1\na = 1\na = 1\na = 1\na = 1\na = 1\n' > excluded/huge.py
    export FAKE_CODER_REPORT='- Add greeting output — app.py:1\n'
    export FAKE_QUALITY_VERDICT=PASS
    "$SOURCE/bin/agent-chain" QOTHER --brief "$T/qother-brief.md" --reviewer deepseek -- agent-agy QOTHER prompt >"$T/qother.out" 2>"$T/qother.err"
)
q9_rc=$?
q9_ok=0
python3 - "$AGENT_RUNS_DIR/chains/QOTHER.pipeline.json" "$OTHER" "$T" <<'PYQ9' && q9_ok=1 || true
import json, os, sys
p = json.load(open(sys.argv[1]))
other = sys.argv[2]
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['quality']['status'] == 'pass' and s['quality']['diff_lines'] == 4, (s['quality'], p)
assert int(open(os.path.join(sys.argv[3], 'quality-count.QOTHER')).read()) == 1
prompt = open(os.path.join(other, 'build/logs/QOTHER.quality.prompt'), encoding='utf-8').read()
assert 'PYTHON-REPO-CHECKLIST-MARKER' in prompt and 'Code quality checklist' not in prompt, prompt[:300]
report = open(os.path.join(other, 'build/logs/QOTHER.chain.md'), encoding='utf-8').read()
assert 'app.py:1 — SHOULD: literal' in report, report
assert 'excluded/huge.py' not in report, report
PYQ9
ok "second repo of another language uses its own thresholds, excluded paths and checklist" "$([[ $q9_rc -eq 0 && $q9_ok -eq 1 ]] && echo 1 || echo 0)"

# Q10. Tester prompt asks for a regression test for a consumer outside Owns on M/L/risky
reset_repo
export FAKE_TEST_VERDICT=PASS
export FAKE_CODER_REPORT='- Add greeting output — app.txt:1\n- Pass verification check — true exit 0\n'
"$SOURCE/bin/agent-chain" Q10 --brief "$T/brief-nt-m.md" --reviewer deepseek -- agent-agy Q10 prompt >"$T/q10.out" 2>"$T/q10.err"
q10_rc=$?
q10_prompt=$(cat "$T/test-prompt.Q10.1" 2>/dev/null || true)
ok "tester prompt asks for a consumer regression test outside Owns on M/L/risky tasks" "$([[ $q10_rc -eq 0 && "$q10_prompt" == *"regression test"* && "$q10_prompt" == *"outside the brief's Owns"* ]] && echo 1 || echo 0)"
unset FAKE_TEST_VERDICT

# Q11. Tier 1 judges growth: pre-existing long files/functions/duplicates do not BLOCK; added ones do
qg_dir="$T/qg"; rm -rf "$qg_dir"; mkdir -p "$qg_dir"
python3 - "$SOURCE/lib" "$qg_dir" <<'PYQ11' && q11_ok=1 || q11_ok=0
import os, subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
wt = sys.argv[2]
def git(*a): subprocess.run(["git", "-C", wt, *a], check=True, capture_output=True)
def put(path, text):
    with open(os.path.join(wt, path), "w") as f: f.write(text)
git("init", "-q", "-b", "main"); git("config", "user.email", "t@t"); git("config", "user.name", "t")
put(".agent-kit.toml", '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nmax_file_lines = 20\nmax_function_lines = 10\nduplicate_lines = 4\nliteral_count = 100\n')
put("big.py", "".join(f"x{i} = {i}\n" for i in range(30)))
put("fn.py", "def long_one():\n" + "".join(f"    a{i} = {i}\n" for i in range(14)))
dup = "".join(f"dup line {i}\n" for i in range(4))
put("d.py", dup + "pad = 1\n" + dup)
git("add", "-A"); git("commit", "-qm", "base")
# touch pre-existing offenders without crossing a limit newly
put("big.py", "".join(f"x{i} = {i}\n" for i in range(30)) + "extra = 1\n")
put("fn.py", "def long_one():\n" + "".join(f"    a{i} = {i}\n" for i in range(14)) + "    tail = 1\n")
put("d.py", dup + "pad = 1\n" + dup + "more = 1\n")
res = quality.tier1_findings(wt, wt)["findings"]
blocks = [f for f in res if f["level"] == "BLOCK"]
assert not blocks, blocks
shoulds = {(f["path"]) for f in res if f["level"] == "SHOULD"}
assert {"big.py", "fn.py"} <= shoulds, res
# new offenders still BLOCK: new long file, new long function, newly added duplicate block
put("new.py", "".join(f"y{i} = {i}\n" for i in range(25)))
put("d2.py", "pad = 1\n" + dup + "other = 2\n" + dup)
res = quality.tier1_findings(wt, wt)["findings"]
blocks = {(f["path"]) for f in res if f["level"] == "BLOCK"}
assert {"new.py", "d2.py"} <= blocks and "d.py" not in blocks and "big.py" not in blocks, res
PYQ11
ok "tier 1 judges growth: pre-existing long file/function/duplicate not BLOCK, new ones BLOCK" "$q11_ok"

# Q12. One shared finding-line parser: bullets/backticks stripped, level filter, CLI used by the PR body
python3 - "$SOURCE/lib" <<'PYQ12' && q12_ok=1 || q12_ok=0
import subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
text = "- `a/b.py:3` — SHOULD: x\n1. c.py:4 — BLOCK: y\nnoise\nd.py:5 — NOTE: z\n"
assert quality.finding_lines(text, "SHOULD") == ["a/b.py:3 — SHOULD: x"], quality.finding_lines(text, "SHOULD")
assert len(quality.finding_lines(text)) == 3
out = subprocess.run([sys.executable, sys.argv[1] + "/quality.py", "findings", "BLOCK"], input=text, capture_output=True, text=True).stdout
assert out == "c.py:4 — BLOCK: y\n", out
PYQ12
ok "shared quality finding-line parser (finding_lines + findings subcommand)" "$q12_ok"
unset q11_ok q12_ok

# Q13. Growth allowance for already-over-limit files/functions: within = SHOULD, beyond = BLOCK, same-named functions kept apart
qa_dir="$T/qa"; rm -rf "$qa_dir"; mkdir -p "$qa_dir"
python3 - "$SOURCE/lib" "$qa_dir" <<'PYQ13' && q13_ok=1 || q13_ok=0
import os, subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
wt = sys.argv[2]
def git(*a): subprocess.run(["git", "-C", wt, *a], check=True, capture_output=True)
def put(path, text):
    with open(os.path.join(wt, path), "w") as f: f.write(text)
def fn(name, n): return f"def {name}():\n" + "".join(f"    a{i} = {i}\n" for i in range(n - 1))
git("init", "-q", "-b", "main"); git("config", "user.email", "t@t"); git("config", "user.name", "t")
put(".agent-kit.toml", '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nmax_file_lines = 20\nmax_function_lines = 10\nmax_growth_lines = 5\nmax_growth_percent = 10\nduplicate_lines = 50\nliteral_count = 100\n')
put("big.py", "".join(f"x{i} = {i}\n" for i in range(100)))
put("fn.py", fn("long_one", 50))
put("same.py", fn("dup", 50) + fn("dup", 5))
git("add", "-A"); git("commit", "-qm", "base")
def levels():
    out = {}
    for f in quality.tier1_findings(wt, wt)["findings"]: out.setdefault(f["path"], set()).add(f["level"])
    return out
# allowance = max(5, 10%) = 10 for 100-line file, 5 for 50-line function
put("big.py", "".join(f"x{i} = {i}\n" for i in range(110)))
put("fn.py", fn("long_one", 55))
assert levels() == {"big.py": {"SHOULD"}, "fn.py": {"SHOULD"}}, levels()
put("big.py", "".join(f"x{i} = {i}\n" for i in range(111)))
put("fn.py", fn("long_one", 56))
assert levels() == {"big.py": {"BLOCK"}, "fn.py": {"BLOCK"}}, levels()
# no growth is ignored
put("big.py", "".join(f"x{i} = {i}\n" for i in range(100)))
put("fn.py", fn("long_one", 50))
assert levels() == {}, levels()
# same-named functions: growing the short one past the limit is a BLOCK (new offender), not judged against the long one
put("same.py", fn("dup", 50) + fn("dup", 30))
assert levels() == {"same.py": {"BLOCK"}}, levels()
PYQ13
ok "tier 1 growth allowance: within max(lines, percent) SHOULD, beyond BLOCK (file and function), same-named functions kept apart" "$q13_ok"
unset q13_ok

qb_dir="$T/qb"; rm -rf "$qb_dir"; mkdir -p "$qb_dir"
python3 - "$SOURCE/lib" "$qb_dir" <<'PYQ14' && q14_ok=1 || q14_ok=0
import os, subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
wt = sys.argv[2]
def git(*a): subprocess.run(["git", "-C", wt, *a], check=True, capture_output=True)
def put(path, text):
    with open(os.path.join(wt, path), "w") as f: f.write(text)
def lines(n): return "".join(f"x{i} = {i}\n" for i in range(n))
def fn(name, n): return f"def {name}():\n" + "".join(f"    a{i} = {i}\n" for i in range(n - 1))
def levels():
    out = {}
    for f in quality.tier1_findings(wt, wt)["findings"]: out.setdefault(f["path"], set()).add(f["level"])
    return out
git("init", "-q", "-b", "main"); git("config", "user.email", "t@t"); git("config", "user.name", "t")
cfg = '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nmax_file_lines = 20\nmax_function_lines = 10\nmax_growth_lines = 0\nmax_growth_percent = 5\nduplicate_lines = 50\nliteral_count = 100\n'
put(".agent-kit.toml", cfg)
put("big.py", lines(100))
git("add", "-A"); git("commit", "-qm", "base")
# new file over the limit with no base copy is BLOCK
put("new.py", lines(30))
assert levels() == {"new.py": {"BLOCK"}}, levels()
os.remove(os.path.join(wt, "new.py"))
# percent branch wins and is non-integer: 5% of 101 = 5.05 -> 106 grows by 5 (SHOULD), 107 by 6 (BLOCK)
git("rm", "-q", "big.py"); put("big.py", lines(101)); git("add", "-A"); git("commit", "-qm", "b101")
put("big.py", lines(106))
assert levels() == {"big.py": {"SHOULD"}}, levels()
put("big.py", lines(107))
assert levels() == {"big.py": {"BLOCK"}}, levels()
# 0/0 means no growth allowed: any growth is BLOCK
put(".agent-kit.toml", cfg.replace("max_growth_percent = 5", "max_growth_percent = 0"))
put("big.py", lines(102))
assert levels() == {"big.py": {"BLOCK"}}, levels()
# missing base commit is an error, never size 0 (the gate must not fail open)
orig = quality.base_commit
quality.base_commit = lambda wt, b: None
try:
    put("untracked.py", lines(30))
    try:
        quality.tier1_findings(wt, wt)
        raise AssertionError("missing base must raise")
    except ValueError:
        pass
finally:
    quality.base_commit = orig
PYQ14
ok "tier 1: new file over limit BLOCK, percent branch non-integer (5% of 101), 0/0 growth, missing base errors" "$q14_ok"
unset q14_ok
cfgd="$T/cfgzero"; rm -rf "$cfgd"; mkdir -p "$cfgd/ok" "$cfgd/bad" "$cfgd/neg"
printf '[quality]\nmax_growth_lines = 0\nmax_growth_percent = 0\n' > "$cfgd/ok/.agent-kit.toml"
printf '[quality]\nmax_file_lines = 0\n' > "$cfgd/bad/.agent-kit.toml"
printf '[quality]\nmax_growth_lines = -1\n' > "$cfgd/neg/.agent-kit.toml"
python3 - "$SOURCE/lib" "$cfgd" <<'PYQ15' && q15_ok=1 || q15_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import config
d = sys.argv[2]
v = config.load(d + "/ok", "repo")
assert v["quality.max_growth_lines"] == 0 and v["quality.max_growth_percent"] == 0, v
for name in ("bad", "neg"):
    try: config.load(d + "/" + name, "repo")
    except config.ConfigError: pass
    else: raise AssertionError(name)
PYQ15
ok "quality.max_growth_lines/percent accept 0; other quality ints and negatives rejected" "$q15_ok"
unset q15_ok

# Q16-Q19. Quality gate must not fail open: base, errors, strict verdict, duplicates from unchanged files
qg_repo() { # builds $T/qg: main (base.txt) and dev (+30 lines) with HEAD on dev plus an uncommitted change
    rm -rf "$T/qg"; mkdir -p "$T/qg"
    git -C "$T/qg" init -q -b main
    git -C "$T/qg" config user.email t@t; git -C "$T/qg" config user.name t
    printf 'a\nb\n' > "$T/qg/base.txt"
    printf 'l1 = 1\nl2 = 2\nl3 = 3\nl4 = 4\nl5 = 5\n' > "$T/qg/old.py"
    printf '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nduplicate_lines = 4\n' > "$T/qg/.agent-kit.toml"
    git -C "$T/qg" add -A; git -C "$T/qg" commit -qm base
    git -C "$T/qg" checkout -qb dev
    seq 1 30 > "$T/qg/dev.txt"
    git -C "$T/qg" add -A; git -C "$T/qg" commit -qm dev
    printf 'x\ny\nz\n' > "$T/qg/new.txt"
}
reset_repo
qg_repo
q16_main=$(python3 "$SOURCE/lib/quality.py" diff-lines "$T/qg" "$T/qg" main 2>/dev/null)
q16_dev=$(python3 "$SOURCE/lib/quality.py" diff-lines "$T/qg" "$T/qg" dev 2>/dev/null)
q16_t1=$(python3 "$SOURCE/lib/quality.py" tier1 "$T/qg" "$T/qg" dev 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["changed_lines"])')
ok "quality gate: diff-lines and tier1 measure against the passed chain base, not repo.base_branch" "$([[ $q16_main == 33 && $q16_dev == 3 && $q16_t1 == 3 ]] && echo 1 || echo 0)"

q17_ok=1
for sub in diff-lines tier1; do
    out=$(python3 "$SOURCE/lib/quality.py" "$sub" "$T/qg" "$T/qg" no-such-base 2>"$T/q17.err"); rc=$?
    [[ $rc -ne 0 && -z $out ]] && grep -q 'no-such-base' "$T/q17.err" || q17_ok=0
done
ok "quality gate: unresolvable base errors out naming the cause instead of reporting 0 changed lines" "$q17_ok"
python3 - "$SOURCE/lib" "$T/qg" <<'PYQ17B' && q17b_ok=1 || q17b_ok=0
import subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
real = quality.git
def failing(wt, *args):
    if args and args[0] == "diff":
        return subprocess.CompletedProcess(args, 128, "", "fatal: bad diff")
    return real(wt, *args)
quality.git = failing
for call in (lambda: quality.changed_line_count(sys.argv[2], "main", []), lambda: quality.tier1_findings(sys.argv[2], sys.argv[2], "main")):
    try:
        call()
        raise AssertionError("failed git diff must raise")
    except ValueError as exc:
        assert "git diff failed" in str(exc), exc
PYQ17B
ok "quality gate: failed git diff raises with the cause instead of counting 0" "$q17b_ok"

# Chain behaviour: a bad base on rerun and an incomplete reviewer answer both end in NEEDS-PM, never PASS
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=NOIMPACT
"$SOURCE/bin/agent-chain" Q20 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q20 prompt >"$T/q20.out" 2>"$T/q20.err"
q20_sum=$(cat build/logs/Q20.chain.md 2>/dev/null || true)
q20_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q20.pipeline.json")
unset FAKE_QUALITY_VERDICT
"$SOURCE/bin/agent-chain" --rerun Q20 --from join >"$T/q20b.out" 2>&1
q20b_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q20.pipeline.json")
ok "quality review without Impact ends NEEDS-PM, and --rerun --from join keeps it NEEDS-PM" "$([[ $q20_state == NEEDS-PM* && $q20b_state == NEEDS-PM* ]] && echo 1 || echo 0)"

q_low_threshold_repo
"$SOURCE/bin/agent-chain" Q21 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q21 prompt >"$T/q21.out" 2>&1
python3 - "$AGENT_RUNS_DIR/chains/Q21.entry" <<'PYQ21E' 2>/dev/null || true
import json, sys
d = json.load(open(sys.argv[1])); d["base_branch"] = "no-such-base"; json.dump(d, open(sys.argv[1], "w"))
PYQ21E
"$SOURCE/bin/agent-chain" --rerun Q21 --from quality >"$T/q21b.out" 2>&1
q21_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q21.pipeline.json")
q21_edge=$(python3 -c 'import json,sys; print({x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}["quality"].get("edge"))' "$AGENT_RUNS_DIR/chains/Q21.pipeline.json")
[[ -n ${DEBUG_Q21:-} ]] && { echo "STATE=$q21_state EDGE=$q21_edge"; tail -5 "$T/q21b.out"; ls "$AGENT_RUNS_DIR/chains" | grep Q21; }
ok "rerun with an unresolvable base ends NEEDS-PM at quality (edge quality-error), not skipped" "$([[ $q21_state == NEEDS-PM* && $q21_edge == quality-error ]] && echo 1 || echo 0)"

# A valid VERDICT: FIX without BLOCK findings is FIX, never PASS (ends NEEDS-PM: FIX without precise findings)
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=FIXONLY
"$SOURCE/bin/agent-chain" Q22 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q22 prompt >"$T/q22.out" 2>&1
unset FAKE_QUALITY_VERDICT
q22_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q22.pipeline.json")
q22_quality=$(python3 -c 'import json,sys; print({x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}["quality"]["status"])' "$AGENT_RUNS_DIR/chains/Q22.pipeline.json")
ok "quality VERDICT: FIX with zero BLOCK findings is FIX (not PASS, chain not READY)" "$([[ $q22_state == NEEDS-PM* && $q22_quality == fail ]] && echo 1 || echo 0)"

# Rerun from join with a required quality review whose output is gone is an error, never skipped
q_low_threshold_repo
"$SOURCE/bin/agent-chain" Q23 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q23 prompt >"$T/q23.out" 2>&1
q23_first=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q23.pipeline.json")
rm -f build/logs/Q23-quality.out
"$SOURCE/bin/agent-chain" --rerun Q23 --from join >"$T/q23b.out" 2>&1
q23_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q23.pipeline.json")
ok "rerun from join with missing quality output after a passed quality stage ends NEEDS-PM, not skipped" "$([[ $q23_first == READY && $q23_state == NEEDS-PM* ]] && echo 1 || echo 0)"

python3 - "$SOURCE/lib" <<'PYQ18' && q18_ok=1 || q18_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import quality
full = "src/a.py:1 — NOTE: fine\nImpact: none\nVERDICT: PASS\n"
assert quality.parse_quality_output(full)['verdict'] == 'PASS'
assert quality.parse_quality_output("Impact: none\nVERDICT: FIX\n")['verdict'] == 'FIX'
for bad in ("Impact: none\n", "VERDICT: PASS\n", "Impact: none\nVERDICT: PASS\ntrailing words\n",
            "src/a.py:1 — NOTE: only a finding\n", ""):
    assert quality.parse_quality_output(bad)['verdict'] == 'MISSING', bad
assert quality.parse_quality_output("a.py:1 — BLOCK: bad\n")['verdict'] == 'MISSING'
assert quality.parse_quality_output("a.py:1 — BLOCK: bad\nImpact: none\nVERDICT: FIX\n")['verdict'] == 'FIX'
PYQ18
ok "quality review: PASS needs last-line VERDICT and Impact section; otherwise MISSING" "$q18_ok"

qg_repo
printf 'pre = 0\nl1 = 1\nl2 = 2\nl3 = 3\nl4 = 4\n' > "$T/qg/copy.py"
q19=$(python3 "$SOURCE/lib/quality.py" tier1 "$T/qg" "$T/qg" main 2>/dev/null | python3 -c 'import json,sys; print(" ".join(f["text"] for f in json.load(sys.stdin)["findings"]))')
ok "quality tier 1: block copied from an unchanged repo file is flagged" "$([[ $q19 == *"copy.py:2 — BLOCK: duplicated block"*"old.py:1"* ]] && echo 1 || echo 0)"

qg_repo
python3 -c "print('pre = 0'); print('\n'.join(f'l{i} = {i}' for i in range(1, 5))); print('#' * 1100000)" > "$T/qg/big.py"
git -C "$T/qg" add -A; git -C "$T/qg" commit -qm big
printf 'pre = 0\nl1 = 1\nl2 = 2\nl3 = 3\nl4 = 4\n' > "$T/qg/copy2.py"
q19b=$(python3 "$SOURCE/lib/quality.py" tier1 "$T/qg" "$T/qg" main 2>/dev/null | python3 -c 'import json,sys; print(" ".join(f["text"] for f in json.load(sys.stdin)["findings"]))')
ok "quality tier 1: block copied from an unchanged file over 1 MB is flagged" "$([[ $q19b == *"copy2.py"*"BLOCK: duplicated block"* ]] && echo 1 || echo 0)"


exit "$FAIL"
