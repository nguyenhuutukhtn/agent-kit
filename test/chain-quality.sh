#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain quality stage no-verdict retry cases (see test/pipeline-lib.sh for the shared fixture)
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

cat >"$T/quality-route-pick.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/quality-pick-calls.log"
python3 - "$@" <<'PY'
import json, sys
args = sys.argv[1:]
def value(flag):
    return args[args.index(flag) + 1] if flag in args and args.index(flag) + 1 < len(args) else ""
role = value("--role")
ident = value("--id") or "<ID>"
not_family = value("--not-family")
candidates = []
if role == "review":
    candidates = [
        {"name": "deepseek-flash", "tool": "deepseek", "id": "deepseek-v4.1-flash", "family": "deepseek",
         "cost_class": "pay-per-use", "quota_pool": "deepseek", "quota": "n/a", "effort": "high",
         "minutes": 60, "ask": "no", "account": "",
         "launch": f"agent-deepseek {ident} --effort high --minutes 60", "note": ""},
        {"name": "claude-sonnet", "tool": "claude", "id": "sonnet-5", "family": "claude",
         "cost_class": "subscription", "quota_pool": "claude", "quota": "n/a", "effort": "",
         "minutes": 15, "ask": "no", "account": "",
         "launch": f"agent-claude {ident} --model sonnet-5 --minutes 15", "note": ""},
    ]
    if not_family:
        candidates = [c for c in candidates if c["family"] != not_family]
print(json.dumps({"role": role, "size": value("--size"), "risk": value("--risk"),
                  "candidates": candidates, "skipped": []}))
PY
SH
chmod +x "$T/quality-route-pick.sh"

# Retry succeeds: first quality route yields no verdict, the next route passes.
q_low_threshold_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/quality-route-pick.sh"
export FAKE_QUALITY_VERDICT=EMPTY
export FAKE_QUALITY_VERDICT_2=PASS
rm -f "$T/quality-pick-calls.log"
"$SOURCE/bin/agent-chain" QoS1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy QoS1 prompt >"$T/qos1.out" 2>"$T/qos1.err"
qos1_rc=$?
qos1_ok=0
python3 - "$AGENT_RUNS_DIR/chains/QoS1.pipeline.json" "$T" <<'PY' && qos1_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
t = sys.argv[2]
assert p["state"] == "READY", p
stages = {x["name"]: x for x in p["stages"]}
assert stages["quality"]["status"] == "pass", stages["quality"]
assert int(open(t + "/quality-count.QoS1").read()) == 2
first = open(t + "/quality-runner.QoS1.1").read().split("\t")[0]
second = open(t + "/quality-runner.QoS1.2").read().split("\t")[0]
assert first == "agent-deepseek" and second == "agent-claude", (first, second)
picks = open(t + "/quality-pick-calls.log").read().splitlines()
assert len(picks) == 2 and all("--role review" in line and "--not-family gemini" in line for line in picks), picks
PY
ok "quality no verdict retries the next review route (different family from coder) and passes" "$([[ $qos1_rc -eq 0 && $qos1_ok -eq 1 ]] && echo 1 || echo 0)"

# Retry also empty: never a silent pass, ends NEEDS-PM with the log path.
q_low_threshold_repo
export FAKE_ROUTE_PICK_SCRIPT="$T/quality-route-pick.sh"
export FAKE_QUALITY_VERDICT=EMPTY
rm -f "$T/quality-pick-calls.log"
"$SOURCE/bin/agent-chain" QoS2 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy QoS2 prompt >"$T/qos2.out" 2>"$T/qos2.err"
qos2_rc=$?
qos2_ok=0
python3 - "$AGENT_RUNS_DIR/chains/QoS2.pipeline.json" "$T" <<'PY' && qos2_ok=1 || true
import json, sys
p = json.load(open(sys.argv[1]))
t = sys.argv[2]
assert p["state"] == "NEEDS-PM: quality produced no verdict (build/logs/QoS2-quality.log)", p
stages = {x["name"]: x for x in p["stages"]}
assert stages["quality"]["status"] == "fail" and stages["quality"].get("edge") == "no-verdict", stages["quality"]
assert int(open(t + "/quality-count.QoS2").read()) == 2
first = open(t + "/quality-runner.QoS2.1").read().split("\t")[0]
second = open(t + "/quality-runner.QoS2.2").read().split("\t")[0]
assert first == "agent-deepseek" and second == "agent-claude", (first, second)
picks = open(t + "/quality-pick-calls.log").read().splitlines()
assert len(picks) == 2 and all("--role review" in line and "--not-family gemini" in line for line in picks), picks
PY
ok "quality retry also empty ends NEEDS-PM naming the log path, never a silent pass" "$([[ $qos2_rc -eq 6 && $qos2_ok -eq 1 ]] && echo 1 || echo 0)"

# Focused pick-route --exclude check through the real lib/pipeline.py option.
export FAKE_ROUTE_PICK_SCRIPT="$T/quality-route-pick.sh"
rm -f "$T/quality-pick-calls.log"
pick_all=$(python3 "$SOURCE/lib/pipeline.py" pick-route review S low EX1 --not-family gemini 2>/dev/null) || pick_all=""
pick_skip=$(python3 "$SOURCE/lib/pipeline.py" pick-route review S low EX1 --not-family gemini --exclude deepseek-flash 2>>"$T/quality-pick.err") || pick_skip=""
pick_picks=$(cat "$T/quality-pick-calls.log")
pick_none_rc=0
python3 "$SOURCE/lib/pipeline.py" pick-route review S low EX1 --not-family gemini --exclude deepseek-flash --exclude claude-sonnet >/dev/null 2>&1 || pick_none_rc=$?
pick_ok=0
python3 - "$pick_all" "$pick_skip" "$pick_picks" "$pick_none_rc" <<'PY' && pick_ok=1 || true
import json, sys
assert json.loads(sys.argv[1])["name"] == "deepseek-flash", sys.argv[1]
assert json.loads(sys.argv[2])["name"] == "claude-sonnet", sys.argv[2]
picks = sys.argv[3].splitlines()
assert len(picks) == 2 and all("--not-family gemini" in line for line in picks), picks
assert sys.argv[4] == "1", sys.argv[4]
PY
ok "pick-route --exclude skips excluded route names, keeps --not-family, fails when none remain" "$pick_ok"

unset FAKE_ROUTE_PICK_SCRIPT FAKE_QUALITY_VERDICT FAKE_QUALITY_VERDICT_2
printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
