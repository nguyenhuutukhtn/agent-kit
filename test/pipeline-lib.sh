#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Offline acceptance tests for the AK-pipeline-core state machine, HELD, acceptance gate,
# check reuse, --rerun, fork/join (test || review), fix budget, and round-2 escalation.
export AGENT_KIT_JAIL=off
unset AGENT_CHAIN_DETACHED AGENT_CHAIN_OWNER  # tests launch their own chains; an outer detached chain must not leak in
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
SUITE_START=$SECONDS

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
                gate_deadline=$((SECONDS + 180))
                while [[ ! -e "$FAKE_REVIEW_GATE" ]]; do
                    (( SECONDS < gate_deadline )) || { echo "fake reviewer: review gate wait timed out" >&2; exit 1; }
                    sleep 0.05
                done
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
            # the acceptance gate wants an Outside Owns line; fixtures that do not set one get "none"
            grep -qi 'Outside Owns:' "build/logs/$id.out" || printf 'Outside Owns: none\n' >> "build/logs/$id.out"
            # the gate also requires the coder report file; FAKE_CODER_NO_REPORT_FILE=1 leaves it absent
            if [[ -z ${FAKE_CODER_NO_REPORT_FILE:-} && ! -e "docs/reports/$id.md" ]]; then mkdir -p docs/reports; cp "build/logs/$id.out" "docs/reports/$id.md"; fi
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
    unset FAKE_CODER_SLEEP FAKE_CODER_ASK_NOWAIT FAKE_CODER_TOUCH_ON_RESUME FAKE_CODER_REPORT FAKE_CODER_NO_REPORT_FILE FAKE_CODER_EXIT
    unset FAKE_ROUTE_PICK_SCRIPT FAKE_PICK_ASK_CODE
}


wait_for() { # <seconds> <command...>
    local end=$((SECONDS + $1)); shift
    until "$@"; do
        (( SECONDS < end )) || return 1
        sleep 0.05
    done
}

wait_pid() { # <pid> <seconds>: wait for a background process with an upper bound
    local pid=$1 end=$((SECONDS + $2))
    while kill -0 "$pid" 2>/dev/null; do
        if (( SECONDS >= end )); then
            kill -TERM "$pid" 2>/dev/null || true
            sleep 0.2
            kill -KILL "$pid" 2>/dev/null || true
            break
        fi
        sleep 0.05
    done
    wait "$pid"
}

pipeline_stage_is() { # <id> <stage> <status> [question-substring]
    python3 - "$AGENT_RUNS_DIR/chains/$1.pipeline.json" "$2" "$3" "${4:-}" <<'PY'
import json, sys
path, stage, status, needle = sys.argv[1:5]
try:
    p = json.load(open(path))
except Exception:
    sys.exit(1)
s = {x['name']: x for x in p['stages']}
st = s.get(stage) or {}
ok = st.get('status') == status and (not needle or needle in (st.get('question') or ''))
sys.exit(0 if ok else 1)
PY
}

quality_cfg() { # $1 = extra quality lines
    {
        printf '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nexclude_paths = [".agent-kit.toml", "build/*", "excluded/*"]\n'
        printf '%s\n' "$1"
    } > .agent-kit.toml
}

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

cat > "$T/brief-other.md" <<'MD'
# OTHER1 — Concurrent chain
Size: S · Owns: `other.txt`

## Verify
```sh
true
```
MD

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

cat > "$T/brief-nt-m.md" <<'MD'
# NTM — M task with --no-tester
Size: M · Owns: `app.txt`

## Verify
```sh
true
```
MD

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
