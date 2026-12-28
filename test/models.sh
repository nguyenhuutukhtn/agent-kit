#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
mkdir -p "$HOME" "$T/empty"
export AGENT_KIT_MODELS="$T/empty/no-override.toml"
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
run() { python3 "$HERE/lib/models.py" "$@"; }
expect_bad() {
    name=$1; expected=$2; shift 2
    output=$("$@" 2>&1); status=$?
    if [[ $status -eq 2 && "$output" == *"$expected"* ]]; then echo "ok $name"; else echo "FAIL $name: got '$status $output' want 'exit 2 containing $expected'"; FAIL=1; fi
}
count=$(run --all | wc -l | tr -d ' '); ok "shipped registry validates" "$count" "20"
addendum=$(run addendum --tool codex --model gpt-6-luna --provider luna-relay 2>"$T/addendum.err"); status=$?
ok "addendum helper match" "$addendum|$status|$(cat "$T/addendum.err")" "$(grep -A0 '^prompt_addendum =' "$HERE/share/models.toml" | head -1 | sed 's/^[^=]*= "//; s/"$//')|0|addendum: luna-relay"
addendum=$(run addendum --tool codex --model minimax/minimax-m3.1-flash --provider vercel --role review 2>/dev/null)
ok "addendum helper minimax review" "$addendum" "Patch in small steps; never write a whole file. Stop exploring by minute 10 and write the verdict."
addendum=$(run addendum --tool codex --model unknown --provider luna-relay 2>"$T/no-match.err"); status=$?
ok "addendum helper no match" "$addendum|$status|$(cat "$T/no-match.err")" "|0|"
addendum=$(run addendum --tool codex 2>"$T/ambiguous.err"); status=$?
ok "addendum helper ambiguous empty model" "$addendum|$status|$(cat "$T/ambiguous.err")" "|0|"
pool=$(run pool --tool codex --model gpt-6-luna --provider luna-relay); ok "pool codex luna-relay" "$pool" "luna-relay"
pool=$(run pool --tool deepseek); ok "pool deepseek" "$pool" "deepseek"
pool=$(run pool --tool agy); ok "pool agy uses tool_default" "$pool" "agy-gemini"
pool=$(run pool --tool codex --model unknown); status=$?; ok "pool unknown model" "$pool|$status" "|1"
pool=$(run pool --tool claude --model sonnet); ok "pool claude shared by review and coding rows" "$pool" "claude"
pool=$(run pool --tool opencode --model opencode/deepseek-v4.1-flash-free --provider opencode); ok "pool opencode-free explicit provider" "$pool" "opencode-free"
pool=$(run pool --tool opencode --model opencode/deepseek-v4.1-flash-free); ok "pool opencode-free model only" "$pool" "opencode-free"
pool=$(run pool --tool opencode); ok "pool opencode default uses tool_default" "$pool" "deploy"
pool=$(run pool --tool opencode --model opencode/deepseek-v4.1-flash-free --provider deploycom); status=$?; ok "pool opencode-free rejects deploycom provider" "$pool|$status" "|1"
resolve_a=$(run resolve --tool codex --name gpt-6.1-terra); ok "resolve rule a id match" "$resolve_a" "gpt-6.1-terra"
resolve_b=$(run resolve --tool codex --name codex-terra); ok "resolve rule b key match" "$resolve_b" "gpt-6.1-terra"
resolve_c=$(run resolve --tool codex --name terra); ok "resolve rule c T-N match" "$resolve_c" "gpt-6.1-terra"
resolve_c_agy=$(AGENT_KIT_NOW=2026-11-17T00:00:00+00:00 run resolve --tool agy --name sonnet-55); ok "resolve rule c agy sonnet-55" "$resolve_c_agy" "claude-sonnet-5-5-medium"
resolve_d=$(run resolve --tool codex --name gpt-x); ok "resolve rule d unregistered" "$resolve_d" "gpt-x"
expect_bad "resolve wrong-tool exit 2" "models: deepseek-flash is a deepseek model, not codex" run resolve --tool codex --name deepseek-flash
expect_bad "resolve other-tool model id exit 2" "models: deepseek-v4.1-flash is a deepseek model, not codex" run resolve --tool codex --name deepseek-v4.1-flash
expect_bad "resolve non-active status exit 2" "models: argon is removed" run resolve --tool agy --name argon
expect_bad "resolve codex:minimax provider failure" "models: minimax needs its provider; use --reviewer minimax or a plain model id" run resolve --tool codex --name minimax
cat >"$T/resolve-malformed.toml" <<'EOF'
[model.codex-terra]
bad_key = 1
EOF
resolve_warn=$(AGENT_KIT_MODELS="$T/resolve-malformed.toml" python3 "$HERE/lib/models.py" resolve --tool codex --name terra 2>"$T/resolve-malformed.err"); resolve_warn_status=$?
ok "resolve malformed override warns and ignores" "$resolve_warn|$resolve_warn_status|$(cat "$T/resolve-malformed.err")" "gpt-6.1-terra|0|models: $T/resolve-malformed.toml:2: unknown key bad_key (ignored; newer agent-kit?)"
cat >"$T/resolve-override.toml" <<'EOF'
[model.codex-custom]
tool="codex"
id="gpt-custom-id"
family="gpt"
roles=["coding"]
cost_class="subscription"
quota_pool="codex"
effort=""
minutes_S=1
minutes_M=2
minutes_L=3
launch="agent-codex {ID}"
prompt_addendum=""
prompt_addendum_review=""
constraints=[]
ask_first=false
status="active"
until=""
note="test"
EOF
resolve_over=$(AGENT_KIT_MODELS="$T/resolve-override.toml" run resolve --tool codex --name custom); ok "resolve override adds key" "$resolve_over" "gpt-custom-id"
AGENT_KIT_NOW=2026-11-12T00:00:00+07:00 run --role coding >"$T/coding"
first=$(head -1 "$T/coding"); ok "routing order for coding first" "${first%% *}" "luna-relay"
if ! grep -q '^agy-argon ' "$T/coding" && ! grep -q '^muse ' "$T/coding"; then echo 'ok routing order for coding excludes unavailable'; else echo "FAIL routing order for coding excludes unavailable: got $(cat "$T/coding")"; FAIL=1; fi
AGENT_KIT_NOW=2026-11-12T00:00:00+07:00 run --role review >"$T/review"
ok "role filter" "$(cut -d' ' -f1 "$T/review" | paste -sd' ')" "claude-sonnet claude-opus deepseek-flash agy-sonnet-55 codex-luna minimax codex-terra luna-relay codex-sol codex-astra glm-flash agy-hydrogen-high opencode-go"
ok "role filter excludes models without the role" "$(AGENT_KIT_NOW=2026-11-12T00:00:00+07:00 run --role coding | grep -cE '^(minimax|glm-flash|agy-sonnet-55|codex-luna) ')" "0"
printf '[model.luna-relay]\nuntil = "2026-11-13T11:50:00+07:00"\n' >"$T/until.toml"
AGENT_KIT_NOW=2026-11-13T04:49:00Z AGENT_KIT_MODELS="$T/until.toml" run --role coding >"$T/utc-active"
AGENT_KIT_NOW=2026-11-13T04:51:00Z AGENT_KIT_MODELS="$T/until.toml" run --role coding >"$T/utc-expired"
if grep -q '^luna-relay ' "$T/utc-active" && ! grep -q '^luna-relay ' "$T/utc-expired"; then echo 'ok UTC expiry boundary'; else echo "FAIL UTC expiry boundary: active=$(grep '^luna-relay ' "$T/utc-active") expired=$(grep '^luna-relay ' "$T/utc-expired")"; FAIL=1; fi
AGENT_KIT_NOW=2026-11-14T00:00:00+07:00 AGENT_KIT_MODELS="$T/until.toml" run --role coding >"$T/default"
AGENT_KIT_NOW=2026-11-14T00:00:00+07:00 AGENT_KIT_MODELS="$T/until.toml" run --role coding --all >"$T/all"
if ! grep -q '^luna-relay ' "$T/default" && grep -q '^luna-relay .*status=expired$' "$T/all"; then echo 'ok until expiry'; else echo "FAIL until expiry: got default=$(cat "$T/default") all=$(grep '^luna-relay ' "$T/all")"; FAIL=1; fi
cat >"$T/override.toml" <<'EOF'
[model.codex-terra]
effort = "high"
EOF
AGENT_KIT_MODELS="$T/override.toml" run --json >"$T/json"
python3 - "$T/json" <<'PY'
import json,sys
m=json.load(open(sys.argv[1]))['models']['codex-terra']
assert m['effort']=='high' and m['id']=='gpt-6.1-terra'
PY
if [[ $? -eq 0 ]]; then echo 'ok override replaces key'; else echo 'FAIL override replaces key: JSON mismatch'; FAIL=1; fi
cat >"$T/complete.toml" <<'EOF'
[model.added]
tool="codex"
id="added"
family="gpt"
roles=["coding"]
cost_class="subscription"
quota_pool="codex"
effort=""
minutes_S=1
minutes_M=2
minutes_L=3
launch="agent-codex {ID}"
prompt_addendum=""
prompt_addendum_review=""
constraints=[]
ask_first=false
status="active"
until=""
note="test"
EOF
AGENT_KIT_MODELS="$T/complete.toml" run --json >"$T/added"
python3 - "$T/added" <<'PY'
import json,sys
assert 'added' in json.load(open(sys.argv[1]))['models']
PY
if [[ $? -eq 0 ]]; then echo 'ok override adds complete model'; else echo 'FAIL override adds complete model: JSON mismatch'; FAIL=1; fi
cat >"$T/incomplete.toml" <<'EOF'
[model.added]
id="added"
EOF
expect_bad "override incomplete model refused" "$T/incomplete.toml:1:" env AGENT_KIT_MODELS="$T/incomplete.toml" python3 "$HERE/lib/models.py" --json
cat >"$T/bad-enum.toml" <<'EOF'
[model.codex-terra]
cost_class="cheap"
EOF
expect_bad "bad enum refused" "invalid cost_class" env AGENT_KIT_MODELS="$T/bad-enum.toml" python3 "$HERE/lib/models.py"
cat >"$T/bad-routing-unknown.toml" <<'EOF'
[routing]
coding=["unknown"]
EOF
expect_bad "bad routing unknown model refused" "unknown model" env AGENT_KIT_MODELS="$T/bad-routing-unknown.toml" python3 "$HERE/lib/models.py"
cat >"$T/bad-routing-role.toml" <<'EOF'
[routing]
research=["codex-terra"]
EOF
expect_bad "bad routing role refused" "lacks role research" env AGENT_KIT_MODELS="$T/bad-routing-role.toml" python3 "$HERE/lib/models.py"
cat >"$T/bad-int-zero.toml" <<'EOF'
[model.codex-terra]
minutes_S=0
EOF
expect_bad "bad integer zero refused" "minutes_S must be an integer" env AGENT_KIT_MODELS="$T/bad-int-zero.toml" python3 "$HERE/lib/models.py"
cat >"$T/bad-int-string.toml" <<'EOF'
[model.codex-terra]
minutes_M="45"
EOF
expect_bad "bad integer string refused" "minutes_M must be an integer" env AGENT_KIT_MODELS="$T/bad-int-string.toml" python3 "$HERE/lib/models.py"
cat >"$T/malformed-line.toml" <<'EOF'
[model.codex-terra]
minutes_S 30
EOF
expect_bad "malformed assignment refused" "expected key = value" env AGENT_KIT_MODELS="$T/malformed-line.toml" python3 "$HERE/lib/models.py"
cat >"$T/bad-name.toml" <<'EOF'
[model.Bad]
id="bad"
EOF
bad_name_out=$(AGENT_KIT_MODELS="$T/bad-name.toml" python3 "$HERE/lib/models.py" --all 2>"$T/bad-name.err"); bad_name_status=$?
ok "invalid model section in override warns and is ignored" "$bad_name_status|$(cat "$T/bad-name.err")" "0|models: $T/bad-name.toml:1: unknown section model.Bad (ignored; newer agent-kit?)"
cat >"$T/bare-string.toml" <<'EOF'
[model.codex-terra]
tool = codex
EOF
expect_bad "unquoted string refused" "expected a quoted string" env AGENT_KIT_MODELS="$T/bare-string.toml" python3 "$HERE/lib/models.py"
cat >"$T/unknown-key.toml" <<'EOF'
[model.codex-terra]
unknown="value"
EOF
unknown_key_out=$(AGENT_KIT_MODELS="$T/unknown-key.toml" python3 "$HERE/lib/models.py" --all 2>"$T/unknown-key.err"); unknown_key_status=$?
ok "unknown key in override warns and is ignored" "$unknown_key_status|$(cat "$T/unknown-key.err")" "0|models: $T/unknown-key.toml:2: unknown key unknown (ignored; newer agent-kit?)"
cat >"$T/bad-bool.toml" <<'EOF'
[model.codex-terra]
ask_first="true"
EOF
expect_bad "quoted boolean refused" "ask_first must be true or false" env AGENT_KIT_MODELS="$T/bad-bool.toml" python3 "$HERE/lib/models.py"
cat >"$T/claude-no-ask.toml" <<'EOF'
[model.claude-sonnet]
ask_first = false
EOF
expect_bad "claude family requires ask_first" "family claude requires ask_first = true" env AGENT_KIT_MODELS="$T/claude-no-ask.toml" python3 "$HERE/lib/models.py"
cat >"$T/claude-agy-no-ask.toml" <<'EOF'
[model.agy-sonnet-55]
ask_first = false
EOF
if env AGENT_KIT_MODELS="$T/claude-agy-no-ask.toml" python3 "$HERE/lib/models.py" >/dev/null 2>&1; then
    echo 'ok agy claude without ask_first loads'
else
    echo 'FAIL agy claude without ask_first loads'; FAIL=1
fi
cat >"$T/bad-launch.toml" <<'EOF'
[model.codex-terra]
launch="agent-codex"
EOF
expect_bad "launch without ID refused" "launch must be empty or contain {ID}" env AGENT_KIT_MODELS="$T/bad-launch.toml" python3 "$HERE/lib/models.py"
cat >"$T/bad-until.toml" <<'EOF'
[model.codex-terra]
until="11:50:00+07:00"
EOF
expect_bad "time-only until refused" "until must be empty or ISO 8601 with offset" env AGENT_KIT_MODELS="$T/bad-until.toml" python3 "$HERE/lib/models.py"
cat >"$T/duplicate-section.toml" <<'EOF'
[routing]
coding=[]
[routing]
review=[]
EOF
expect_bad "duplicate table refused" "duplicate section [routing]" env AGENT_KIT_MODELS="$T/duplicate-section.toml" python3 "$HERE/lib/models.py"
. "$HERE/test/lib-installed.sh"
installed_layout_use
if HOME="$T/installed-home" AGENT_KIT_MODELS="$T/no-file" python3 "$INST_KIT/lib/models.py" --all >/dev/null 2>&1; then echo 'ok installed layout'; else echo 'FAIL installed layout: installed registry did not load'; FAIL=1; fi
mkdir -p "$T/fallback-lib/lib" "$T/fallback-lib/share" "$T/fallback-run/lib"
cp "$HERE/lib/config.py" "$T/fallback-lib/lib/config.py"
cp "$HERE/share/models.toml" "$T/fallback-lib/share/models.toml"
cp "$HERE/lib/models.py" "$T/fallback-run/lib/models.py"
cp "$HERE/lib/config.py" "$T/fallback-run/lib/config.py"
if HOME="$T/no-home" AGENT_KIT_LIB="$T/fallback-lib/lib" AGENT_KIT_MODELS="$T/no-file" python3 "$T/fallback-run/lib/models.py" --all >/dev/null 2>&1; then echo 'ok AGENT_KIT_LIB fallback'; else echo 'FAIL AGENT_KIT_LIB fallback: registry did not load'; FAIL=1; fi
sed 's/cost_class = "subscription"/cost_class = "invalid-shipped-value"/' "$HERE/share/models.toml" >"$T/fallback-lib/share/models.toml"
cat >"$T/origin-override.toml" <<'EOF'
[model.codex-terra]
effort="high"
EOF
expect_bad "merged validation blames shipped value" "$T/fallback-lib/share/models.toml:" env HOME="$T/no-home" AGENT_KIT_LIB="$T/fallback-lib/lib" AGENT_KIT_MODELS="$T/origin-override.toml" python3 "$T/fallback-run/lib/models.py"
mkdir -p "$T/share-root/share"
cp "$HERE/share/models.toml" "$T/share-root/share/models.toml"
if AGENT_KIT_SHARE="$T/share-root" AGENT_KIT_MODELS="$T/no-file" run --all >/dev/null 2>&1; then echo 'ok AGENT_KIT_SHARE fallback'; else echo 'FAIL AGENT_KIT_SHARE fallback: registry did not load'; FAIL=1; fi
if run --all >/dev/null 2>&1; then echo 'ok registry loader with config'; else echo 'FAIL registry loader with config'; FAIL=1; fi

# ---- AK-route-pick: agent-route pick (registry only; fake agy and Codex sessions) ----
export AGENT_KIT_NOW=2026-11-12T00:00:00Z
export AGENT_QUOTA_CODEX_DIR="$T/sessions" AGENT_QUOTA_AGY="$T/bin/agy"
mkdir -p "$AGENT_QUOTA_CODEX_DIR" "$T/bin"
pick() { AGENT_KIT_NOW="${AGENT_KIT_NOW:-2026-11-12T00:00:00Z}" "$HERE/bin/agent-route" pick "$@"; }
names_of() { sed -n 's/^[0-9][0-9]* \([^ ]*\) .*/\1/p'; }
pick_names() { names_of <"$1" | paste -sd' '; }
cat >"$T/peak.toml" <<'EOF'
[model.deepseek-flash]
peak_utc = ["mon-fri 01:00-04:00", "mon-fri 06:00-10:00"]
EOF
AGENT_KIT_NOW=2026-11-25T02:00:00Z AGENT_KIT_MODELS="$T/peak.toml" pick --role review --size S --no-quota >"$T/peak-inside"
AGENT_KIT_NOW=2026-11-25T02:00:00Z AGENT_KIT_MODELS="$T/peak.toml" pick --role review --size S --no-quota --include-ask >"$T/peak-include"
AGENT_KIT_NOW=2026-11-25T04:00:00Z AGENT_KIT_MODELS="$T/peak.toml" pick --role review --size S --no-quota >"$T/peak-end"
AGENT_KIT_NOW=2026-11-28T02:00:00Z AGENT_KIT_MODELS="$T/peak.toml" pick --role review --size S --no-quota >"$T/peak-saturday"
if grep -q '^skip deepseek-flash ask-first(peak)$' "$T/peak-inside" &&
   ! grep -q '^[0-9][0-9]* deepseek-flash ' "$T/peak-inside" &&
   grep -qE '^[0-9]+ deepseek-flash .* ask=yes$' "$T/peak-include" &&
   grep -qE '^[0-9]+ deepseek-flash .* ask=no$' "$T/peak-end" &&
   grep -qE '^[0-9]+ deepseek-flash .* ask=no$' "$T/peak-saturday"; then
    echo 'ok peak UTC routing and boundaries'
else
    echo 'FAIL peak UTC routing and boundaries'; FAIL=1
fi
for bad_peak in 'mon 10:00-09:00' 'xyz 01:00-02:00'; do
    printf '[model.deepseek-flash]\npeak_utc = ["%s"]\n' "$bad_peak" >"$T/bad-peak.toml"
    expect_bad "invalid peak entry $bad_peak" "$T/bad-peak.toml:2: invalid peak_utc entry '$bad_peak'" env AGENT_KIT_MODELS="$T/bad-peak.toml" python3 "$HERE/lib/models.py"
done
cat >"$T/bin/agy" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
== default
Gemini Models	Weekly Limit Remaining	40%	2026-11-18T14:28:42Z
Claude and GPT models	Weekly Limit Remaining	40%	2026-11-18T14:29:53Z
== acc2
Gemini Models	Weekly Limit Remaining	100%	2026-11-18T16:54:05Z
Gemini Models	Five Hour Limit Remaining	100%	2026-11-11T21:54:05Z
Claude and GPT models	Weekly Limit Remaining	100%	2026-11-18T16:54:05Z
Claude and GPT models	Five Hour Limit Remaining	100%	2026-11-11T21:54:05Z
== acc4: not logged in
OUT
exit 1
EOF
cat >"$T/bin/agy-fail" <<'EOF'
#!/usr/bin/env bash
echo 'agy exploded' >&2
exit 1
EOF
chmod +x "$T/bin/agy" "$T/bin/agy-fail"
write_session() { file=$1; used1=$2; reset1=$3; used2=$4; reset2=$5; mkdir -p "$(dirname "$file")"; cat >"$file" <<EOF
{"timestamp":"2026-11-12T00:00:00Z","ordinal":0,"type":"session_meta","payload":{"model_provider":"openai"}}
{"rate_limits":{"primary":{"used_percent":$used1,"window_minutes":300,"resets_at":$reset1},"secondary":{"used_percent":$used2,"window_minutes":10080,"resets_at":$reset2}}}
EOF
}

pick --role coding --size S --no-quota >"$T/pick-size-s"
pick --role coding --size S --risk high --no-quota >"$T/pick-size-high"
pick --role coding --size L --no-quota >"$T/pick-size-l"
pick --role coding --size S --no-quota --json >"$T/pick-size.json"
pick --role review --size S --no-quota >"$T/pick-size-review"
if grep -q '^pick role=coding size=S risk=low order=coding_S ' "$T/pick-size-s" &&
   grep -q '^1 agy-hydrogen-high ' "$T/pick-size-s" &&
   grep -q '^skip luna-relay not-in-order$' "$T/pick-size-s" &&
   grep -q '^skip agy-hydrogen-high not-in-order$' "$T/pick-size-high" &&
   grep -q '^pick role=coding size=L risk=low order=coding ' "$T/pick-size-l" &&
   [[ "$(pick_names "$T/pick-size-l")" == "luna-relay codex-terra deepseek-flash agy-hydrogen-high codex-sol" ]] &&
   ! grep -q ' not-in-order$' "$T/pick-size-l" &&
   grep -q '^pick role=coding size=S risk=high order=coding_high ' "$T/pick-size-high" &&
   grep -q '^pick role=review size=S risk=low order=review ' "$T/pick-size-review"; then
    echo 'ok pick size orders'
else
    echo 'FAIL pick size orders'; FAIL=1
fi
python3 - "$T/pick-size.json" <<'PYJSON'
import json, sys
data = json.load(open(sys.argv[1]))
assert {"name": "luna-relay", "reason": "not-in-order"} in data["skipped"]
PYJSON
printf '[routing]\ncoding_S = ["codex-terra", "agy-hydrogen-high"]\n' >"$T/size-override.toml"
AGENT_KIT_MODELS="$T/size-override.toml" pick --role coding --size S --no-quota >"$T/pick-size-override"
if grep -q '^pick role=coding size=S risk=low order=coding_S ' "$T/pick-size-override" &&
   [[ "$(pick_names "$T/pick-size-override")" == "codex-terra agy-hydrogen-high" ]]; then
    echo 'ok pick size override replaces order'
else
    echo 'FAIL pick size override replaces order'; FAIL=1
fi
printf '[routing]\ncoding_S = ["claude-sonnet"]\n' >"$T/size-bad-role.toml"
expect_bad 'size routing role validated' "$T/size-bad-role.toml:2:" env AGENT_KIT_MODELS="$T/size-bad-role.toml" python3 "$HERE/lib/models.py"
ok "resolve Claude sonnet unchanged" "$(run resolve --tool claude --name sonnet)" "sonnet"
pick --role coding --size M --no-quota --include-ask >"$T/pick-coding-ask"
ok "Claude coding ask order" "$(pick_names "$T/pick-coding-ask")" "luna-relay codex-terra claude-sonnet-code claude-opus-code deepseek-flash agy-hydrogen-high codex-sol"
pick --role coding --size M --no-quota >"$T/pick-coding"
if grep -q '^skip claude-sonnet-code ask' "$T/pick-coding" && grep -q '^skip claude-opus-code ask' "$T/pick-coding"; then echo 'ok Claude coding skipped without ask'; else echo 'FAIL Claude coding skipped without ask'; FAIL=1; fi
ok "pick coding order" "$(pick_names "$T/pick-coding")" "luna-relay codex-terra deepseek-flash agy-hydrogen-high codex-sol"
if grep -q '^pick role=coding size=M risk=low order=coding (shipped) min-quota=off$' "$T/pick-coding"; then echo 'ok pick quota off header'; else echo 'FAIL pick quota off header'; FAIL=1; fi
pick --role coding --size M --risk high --no-quota >"$T/pick-high"
pick --role review --size M --risk high --no-quota >"$T/pick-review-high"
if [[ "$(pick_names "$T/pick-high")" == "codex-sol codex-terra deepseek-flash luna-relay" ]] &&
   grep -q '^1 deepseek-flash .* effort=high .* ask=no$' "$T/pick-review-high" &&
   grep -q '^2 agy-sonnet-55 claude scarce ' "$T/pick-review-high" &&
   grep -q '^3 codex-terra .* effort=high .* ask=yes$' "$T/pick-review-high"; then
    echo 'ok pick risk high order'
else
    echo "FAIL pick risk high order: high=$(cat "$T/pick-high") review=$(cat "$T/pick-review-high")"; FAIL=1
fi
pick --role review --size M --no-quota >"$T/pick-review-low"
if grep -q '^1 deepseek-flash .* effort=low .* ask=no$' "$T/pick-review-low" &&
   grep -q '^  agent-deepseek <ID> --effort low --minutes 75$' "$T/pick-review-low" &&
   grep -q '^  agent-agy <ID> --allow-claude --model claude-sonnet-5-5-medium --role review --minutes 20$' "$T/pick-review-low"; then
    echo 'ok pick review low effort'
else
    echo "FAIL pick review low effort: $(cat "$T/pick-review-low")"; FAIL=1
fi
pick --role review --size M --no-quota --not-family gpt >"$T/pick-nofamily"
if ! grep -qE '^[0-9]+ [^ ]+ gpt ' "$T/pick-nofamily" &&
   grep -q '^skip codex-luna family=gpt$' "$T/pick-nofamily" &&
   grep -q '^skip codex-terra family=gpt$' "$T/pick-nofamily"; then
    echo 'ok pick not-family'
else
    echo "FAIL pick not-family: $(cat "$T/pick-nofamily")"; FAIL=1
fi
cat >"$T/pick-ask.toml" <<'EOF'
[model.codex-terra]
ask_first = true
EOF
AGENT_KIT_MODELS="$T/pick-ask.toml" pick --role coding --size M --no-quota >"$T/pick-ask"
AGENT_KIT_MODELS="$T/pick-ask.toml" pick --role coding --size M --no-quota --include-ask >"$T/pick-ask-yes"
if ! grep -qE '^[0-9]+ codex-terra ' "$T/pick-ask" && grep -q '^skip codex-terra ask-first$' "$T/pick-ask" &&
   grep -q '^2 codex-terra .* ask=yes$' "$T/pick-ask-yes"; then
    echo 'ok pick ask-first'
else
    echo "FAIL pick ask-first: skip=$(cat "$T/pick-ask") ask=$(cat "$T/pick-ask-yes")"; FAIL=1
fi
cat >"$T/pick-expired.toml" <<'EOF'
[model.luna-relay]
until = "2026-11-01T00:00:00+00:00"
EOF
AGENT_KIT_MODELS="$T/pick-expired.toml" pick --role coding --size M --no-quota >"$T/pick-expired"
if ! grep -qE '^[0-9]+ luna-relay ' "$T/pick-expired" &&
   grep -q '^skip luna-relay status=expired$' "$T/pick-expired" &&
   grep -q '^skip agy-argon status=removed$' "$T/pick-expired"; then
    echo 'ok pick expired and removed'
else
    echo "FAIL pick expired and removed: $(cat "$T/pick-expired")"; FAIL=1
fi
cat >"$T/bin/agy-low" <<'EOF'
#!/usr/bin/env bash
printf '== default\nGemini Models\tWeekly Limit Remaining\t8%%\t2026-11-18T14:28:42Z\n'
EOF
chmod +x "$T/bin/agy-low"
write_session "$AGENT_QUOTA_CODEX_DIR/2026/11/12/rollout-low.jsonl" 92 1794607200 92 1795194000
AGENT_QUOTA_AGY="$T/bin/agy-low" pick --role coding --size M >"$T/pick-gate"
if grep -qE '^[0-9]+ codex-terra .* quota=8% ' "$T/pick-gate" &&
   grep -q '^skip agy-hydrogen-high quota agy-gemini 8% < 10%$' "$T/pick-gate" &&
   grep -q '^pick role=coding size=M risk=low order=coding (shipped) min-quota=floor(default=10%,codex=0%)$' "$T/pick-gate"; then
    echo 'ok pick pool floors'
else
    echo "FAIL pick pool floors: $(cat "$T/pick-gate")"; FAIL=1
fi
AGENT_QUOTA_AGY="$T/bin/agy-low" pick --role coding --size M --min-quota 0 >"$T/pick-zero"
if grep -qE '^[0-9]+ agy-hydrogen-high .* quota=8% ' "$T/pick-zero"; then
    echo 'ok pick explicit zero floor'
else
    echo "FAIL pick explicit zero floor: $(cat "$T/pick-zero")"; FAIL=1
fi
cp "$HERE/lib/quota.py" "$T/fallback-run/lib/quota.py"
mkdir -p "$T/fallback-run/agentkit/adapters"
cp "$HERE/agentkit/__init__.py" "$T/fallback-run/agentkit/"
cp "$HERE/agentkit/adapters/__init__.py" "$T/fallback-run/agentkit/adapters/"
cp -R "$HERE/agentkit/adapters/quota" "$T/fallback-run/agentkit/adapters/"
awk '/^\[quota_floor\]$/ { skip=1; next } /^\[/ { skip=0 } !skip { print }' "$HERE/share/models.toml" >"$T/share-root/share/models.toml"
AGENT_KIT_SHARE="$T/share-root" AGENT_QUOTA_AGY="$T/bin/agy-low" python3 "$T/fallback-run/lib/models.py" pick --role coding --size M >"$T/pick-default-floor"
if grep -q '^skip agy-hydrogen-high quota agy-gemini 8% < 10%$' "$T/pick-default-floor"; then
    echo 'ok pick missing default floor'
else
    echo "FAIL pick missing default floor: $(cat "$T/pick-default-floor")"; FAIL=1
fi
pick --role coding --size M --min-quota 20 >"$T/pick-explicit"
if grep -q '^skip codex-terra quota codex 8% < 20%$' "$T/pick-explicit" &&
   grep -q '^pick role=coding size=M risk=low order=coding (shipped) min-quota=20%$' "$T/pick-explicit"; then
    echo 'ok pick explicit floor'
else
    echo "FAIL pick explicit floor: $(cat "$T/pick-explicit")"; FAIL=1
fi
printf '[quota_floor]\ncodex = 30\n' >"$T/floor-override.toml"
AGENT_KIT_MODELS="$T/floor-override.toml" pick --role coding --size M >"$T/pick-floor-override"
if grep -q '^skip codex-terra quota codex 8% < 30%$' "$T/pick-floor-override"; then
    echo 'ok pick override floor'
else
    echo "FAIL pick override floor: $(cat "$T/pick-floor-override")"; FAIL=1
fi
write_session "$AGENT_QUOTA_CODEX_DIR/2026/11/12/rollout-low.jsonl" 100 1794607200 100 1795194000
pick --role coding --size M >"$T/pick-exhausted"
if grep -q '^skip codex-terra quota codex 0% exhausted$' "$T/pick-exhausted"; then
    echo 'ok pick exhausted pool'
else
    echo "FAIL pick exhausted pool: $(cat "$T/pick-exhausted")"; FAIL=1
fi
printf '[quota_floor]\nunknown-pool = 5\n' >"$T/floor-bad-key.toml"
printf '[quota_floor]\ncodex = 101\n' >"$T/floor-bad-value.toml"
printf '[quota_floor]\ncodex = true\n' >"$T/floor-bad-type.toml"
floor_bad_out=$(AGENT_KIT_MODELS="$T/floor-bad-key.toml" python3 "$HERE/lib/models.py" --all 2>"$T/floor-bad-key.err"); floor_bad_status=$?
ok "floor-bad-key warns and is ignored" "$floor_bad_status|$(cat "$T/floor-bad-key.err")" "0|models: $T/floor-bad-key.toml:2: unknown key unknown-pool (ignored; newer agent-kit?)"
for file in floor-bad-value floor-bad-type; do
    expect_bad "$file refused" "$T/$file.toml:2:" env AGENT_KIT_MODELS="$T/$file.toml" python3 "$HERE/lib/models.py"
done
"$HERE/bin/agent-kit" models --all >"$T/agent-kit-models-all"
ok 'agent-kit models --all' "$?" '0'
write_session "$AGENT_QUOTA_CODEX_DIR/2026/11/12/rollout-pass.jsonl" 5 1794607200 1 1795194000
AGENT_QUOTA_AGY="$T/bin/agy-fail" pick --role coding --size M >"$T/pick-qerr"
if [[ "$(pick_names "$T/pick-qerr" | awk '{print $NF}')" == "agy-hydrogen-high" ]] &&
   grep -qE '^[0-9]+ agy-hydrogen-high .* quota=error ' "$T/pick-qerr" &&
   grep -qE '^[0-9]+ codex-terra .* quota=95% ' "$T/pick-qerr"; then
    echo 'ok pick quota error ranks last'
else
    echo "FAIL pick quota error ranks last: $(cat "$T/pick-qerr")"; FAIL=1
fi
pick --role coding --size M >"$T/pick-account"
if grep -q '^  agent-agy <ID> --model gemini-4-hydrogen-high --minutes 45 --account acc2$' "$T/pick-account"; then
    echo 'ok pick agy account'
else
    echo "FAIL pick agy account: $(cat "$T/pick-account")"; FAIL=1
fi
pick --role coding --size S --id AK-x --no-quota >"$T/pick-id"
if grep -q '^1 agy-hydrogen-high ' "$T/pick-id" &&
   grep -q '^  agent-agy AK-x --model gemini-4-hydrogen-high --minutes 20' "$T/pick-id"; then
    echo 'ok pick fills id and minutes'
else
    echo "FAIL pick fills id and minutes: $(cat "$T/pick-id")"; FAIL=1
fi
pick --role coding --size M --json >"$T/pick.json"
python3 - "$T/pick.json" "$T/pick-account" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
text = open(sys.argv[2]).read().splitlines()
assert set(data) == {"role", "size", "risk", "order", "order_source", "min_quota", "quota_floor", "candidates", "skipped"}, sorted(data)
keys = {"rank", "name", "tool", "id", "family", "cost_class", "quota_pool", "quota", "effort", "minutes",
        "ask", "launch", "note", "reviewer"}
assert data["role"] == "coding" and data["size"] == "M" and data["risk"] == "low" and data["order"] == "coding" and data["order_source"] == "shipped" and data["min_quota"] is None and data["quota_floor"] == {"default": 10, "codex": 0}
assert all(set(c) == keys for c in data["candidates"]), data["candidates"][0]
numbered = [l.split()[1] for l in text if l[:1].isdigit()]
skips = [l.split()[1] for l in text if l.startswith("skip ")]
assert [c["name"] for c in data["candidates"]] == numbered, (numbered, data["candidates"])
assert [s["name"] for s in data["skipped"]] == skips
assert all("  " + s["launch"] in text for s in data["candidates"])
assert [c["rank"] for c in data["candidates"]] == list(range(1, len(data["candidates"]) + 1))
assert all(isinstance(c["minutes"], int) and c["ask"] in ("yes", "no") for c in data["candidates"])
assert all(s["reason"] for s in data["skipped"])
PY
if [[ $? -eq 0 ]]; then echo 'ok pick json'; else echo 'FAIL pick json: text and JSON disagree'; FAIL=1; fi
pick --role research --size M --no-quota --not-family gpt --not-family deepseek --not-family gemini >"$T/pick-none"
pick_none=$?
if [[ $pick_none -eq 4 ]] && ! grep -qE '^[0-9]+ ' "$T/pick-none" && grep -q '^skip ' "$T/pick-none"; then
    echo 'ok pick no candidates exits 4'
else
    echo "FAIL pick no candidates exits 4: status=$pick_none $(cat "$T/pick-none")"; FAIL=1
fi
pick_bad=0
for args in '--role coding --size XL' '--size M' '--role coding --size M --min-quota 101'; do
    output=$(pick $args 2>&1); status=$?
    if [[ $status -ne 2 || "$output" != usage:* ]]; then pick_bad=1; echo "bad input case '$args': got '$status $output'"; fi
done
if [[ $pick_bad -eq 0 ]]; then echo 'ok pick bad input exits 2'; else echo 'FAIL pick bad input exits 2'; FAIL=1; fi
installed_layout_use
inst=$(AGENT_KIT_LIB="$INST_LIB" HOME="$T/inst-home" "$INST_BIN/agent-route" pick --role coding --size M --no-quota 2>&1)
if [[ "$(printf '%s\n' "$inst" | names_of | head -1)" == "luna-relay" ]]; then echo 'ok pick installed layout'; else echo "FAIL pick installed layout: $inst"; FAIL=1; fi
route_plain=$("$HERE/bin/agent-route" 2>&1); route_status=$?
route_pick=$("$HERE/bin/agent-route" pick 2>&1); route_pick_status=$?
if [[ $route_status -eq 2 && "$route_plain" == "usage: agent-route <ID> <findings-file> [--minutes N]" &&
      $route_pick_status -eq 2 && "$route_pick" == "usage: agent-route pick"* &&
      "$route_pick" != *"<findings-file>"* ]]; then
    echo 'ok route findings form unchanged'
else
    echo "FAIL route findings form unchanged: plain='$route_plain' pick='$route_pick'"; FAIL=1
fi
printf '[model.claude-sonnet]\nask_first = false\n' >"$T/claude-bad.toml"
expect_bad "claude requires approval" "family claude requires ask_first" env AGENT_KIT_MODELS="$T/claude-bad.toml" python3 "$HERE/lib/models.py"
cat >"$T/bad-duplicate-tool-default.toml" <<'EOF'
[model.agy-sonnet-55]
tool_default = true
EOF
expect_bad "duplicate tool_default refused" "multiple tool_default rows for tool 'agy'" env AGENT_KIT_MODELS="$T/bad-duplicate-tool-default.toml" python3 "$HERE/lib/models.py"
cat >"$T/bad-tool-default-type.toml" <<'EOF'
[model.agy-hydrogen-high]
tool_default = "yes"
EOF
expect_bad "bad tool_default type refused" "tool_default must be true or false" env AGENT_KIT_MODELS="$T/bad-tool-default-type.toml" python3 "$HERE/lib/models.py"
agy_bin_default=$(sed -n 's/^DEFAULT_MODEL = "\([^"]*\)".*/\1/p' "$HERE/agentkit/adapters/workers/agy_args.py")
agy_reg_default=$(python3 -c "import sys; sys.path.insert(0, '$HERE/lib'); import models; data=models.load_registry(); rows=[v for k,v in data.items() if k.startswith('model.') and v.get('tool')=='agy' and v.get('tool_default')]; print(rows[0]['id'] if rows else '')")
ok "tool_default agy matches agent-agy default" "$agy_reg_default" "$agy_bin_default"
# Provider lists render onto the selected row and reject an existing provider flag.
for spec in '"default", "deepseek"|--providers default,deepseek' '"deepseek"|--provider deepseek' '"default"|NONE'; do
    list=${spec%%|*}; expected=${spec#*|}
    printf '[model.codex-terra]\nproviders = [%s]\n' "$list" > "$T/providers.toml"
    launch=$(AGENT_KIT_MODELS="$T/providers.toml" python3 "$HERE/lib/models.py" pick --role coding --size M --no-quota --json | python3 -c 'import json,sys; print(next(x["launch"] for x in json.load(sys.stdin)["candidates"] if x["name"] == "codex-terra"))')
    if [[ $expected == NONE ]]; then [[ $launch != *--provider* ]]; result=$?; else [[ $launch == *"$expected"* ]]; result=$?; fi
    ok "providers rendering $list" "$result" 0
done
printf '[model.luna-relay]\nproviders = ["default", "deepseek"]\n' > "$T/providers.toml"
expect_bad 'providers conflict with launch' 'providers conflicts' env AGENT_KIT_MODELS="$T/providers.toml" python3 "$HERE/lib/models.py" --all
printf '[model.codex-terra]\nproviders = ["Bad"]\n' > "$T/providers.toml"
expect_bad 'providers invalid name' 'invalid providers list' env AGENT_KIT_MODELS="$T/providers.toml" python3 "$HERE/lib/models.py" --all
# Reviewer flags use the review route and the unpinned Codex row.
for spec in '"default", "deepseek"|--providers default,deepseek' '"deepseek"|--provider deepseek' '|'; do
    list=${spec%%|*}; expected=${spec#*|}
    printf '[model.deepseek-flash]\nproviders = [%s]\n' "$list" > "$T/providers.toml"
    flags=$(AGENT_KIT_MODELS="$T/providers.toml" run provider-flags --tool deepseek)
    ok "chain-providers deepseek $list" "$flags" "$expected"
done
printf '[model.codex-luna]\nproviders = ["gateway"]\n' > "$T/providers.toml"
flags=$(AGENT_KIT_MODELS="$T/providers.toml" run provider-flags --tool codex --model gpt-6-luna)
ok 'chain-providers codex unpinned row' "$flags" '--provider gateway'

# ---- AK-agy-neon: accounts key, quota filter, and like rows ----
cat >"$T/bad-accounts-type.toml" <<'EOF'
[model.agy-hydrogen-high]
accounts = "acc3"
EOF
expect_bad "bad accounts type refused" "invalid accounts list" env AGENT_KIT_MODELS="$T/bad-accounts-type.toml" python3 "$HERE/lib/models.py"

cat >"$T/bad-accounts-tool.toml" <<'EOF'
[model.codex-terra]
accounts = ["acc1"]
EOF
expect_bad "accounts on non-agy refused" "accounts allowed only on agy models" env AGENT_KIT_MODELS="$T/bad-accounts-tool.toml" python3 "$HERE/lib/models.py"

cat >"$T/agy-acc3.toml" <<'EOF'
[model.agy-hydrogen-high]
accounts = ["acc3"]
EOF
AGENT_KIT_MODELS="$T/agy-acc3.toml" pick --role coding --size M >"$T/pick-acc3-norow"
if grep -q '^skip agy-hydrogen-high quota agy-gemini: no row for accounts acc3$' "$T/pick-acc3-norow"; then
    echo 'ok pick agy account missing row skipped'
else
    echo "FAIL pick agy account missing row skipped: $(cat "$T/pick-acc3-norow")"; FAIL=1
fi

AGENT_KIT_MODELS="$T/agy-acc3.toml" AGENT_QUOTA_AGY="$T/bin/agy-fail" pick --role coding --size M >"$T/pick-acc3-qerr"
if grep -q '^skip agy-hydrogen-high quota agy-gemini: no row for accounts acc3$' "$T/pick-acc3-qerr" &&
   ! grep -q 'agy-hydrogen-high .* quota=error' "$T/pick-acc3-qerr"; then
    echo 'ok pick agy account on pool error skipped as no row'
else
    echo "FAIL pick agy account on pool error skipped as no row: $(cat "$T/pick-acc3-qerr")"; FAIL=1
fi

cat >"$T/bin/agy-acc3" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
== default
Gemini Models	Weekly Limit Remaining	40%	2026-11-18T14:28:42Z
== acc2
Gemini Models	Weekly Limit Remaining	100%	2026-11-18T16:54:05Z
== acc3
Gemini Models	Weekly Limit Remaining	80%	2026-11-18T16:54:05Z
OUT
exit 0
EOF
chmod +x "$T/bin/agy-acc3"
AGENT_KIT_MODELS="$T/agy-acc3.toml" AGENT_QUOTA_AGY="$T/bin/agy-acc3" pick --role coding --size M >"$T/pick-acc3"
if grep -q '^  agent-agy <ID> --model gemini-4-hydrogen-high --minutes 45 --account acc3$' "$T/pick-acc3" &&
   grep -qE '^[0-9]+ agy-hydrogen-high .* quota=80% ' "$T/pick-acc3"; then
    echo 'ok pick agy account respects accounts list'
else
    echo "FAIL pick agy account respects accounts list: $(cat "$T/pick-acc3")"; FAIL=1
fi

cat >"$T/bad-like-unknown.toml" <<'EOF'
[model.bad-unknown]
like = "ghost-model"
EOF
expect_bad "like unknown target refused" "$T/bad-like-unknown.toml:2: unknown target 'ghost-model'" env AGENT_KIT_MODELS="$T/bad-like-unknown.toml" python3 "$HERE/lib/models.py"

cat >"$T/bad-like-chained.toml" <<'EOF'
[model.bad-chained]
like = "agy-neon-high"
EOF
expect_bad "chained like refused" "$T/bad-like-chained.toml:2: chained like not allowed: target 'agy-neon-high' itself has like" env AGENT_KIT_MODELS="$T/bad-like-chained.toml" python3 "$HERE/lib/models.py"

cat >"$T/bad-like-self.toml" <<'EOF'
[model.bad-self]
like = "bad-self"
EOF
expect_bad "self like refused" "$T/bad-like-self.toml:2: like on itself: 'bad-self'" env AGENT_KIT_MODELS="$T/bad-like-self.toml" python3 "$HERE/lib/models.py"

cat >"$T/user-like.toml" <<'EOF'
[routing]
review = ["user-reviewer", "user-reviewer-ask"]

[model.agy-hydrogen-high]
accounts = ["acc3"]

[model.user-reviewer]
like = "agy-hydrogen-high"
id = "gemini-4-custom-review"
roles = ["review"]

[model.user-reviewer-ask]
like = "agy-hydrogen-high"
id = "gemini-4-custom-ask"
roles = ["review"]
ask_first = true
EOF
AGENT_KIT_MODELS="$T/user-like.toml" pick --role review --size M --no-quota --include-ask >"$T/pick-user-like-review"
if grep -q '^  agent-agy <ID> --model gemini-4-custom-review --minutes 45$' "$T/pick-user-like-review" &&
   grep -q '^  agent-agy <ID> --model gemini-4-custom-ask --minutes 45$' "$T/pick-user-like-review" &&
   grep -qE '^[0-9]+ user-reviewer .* ask=no$' "$T/pick-user-like-review" &&
   grep -qE '^[0-9]+ user-reviewer-ask .* ask=yes$' "$T/pick-user-like-review"; then
    echo 'ok user like row picks for review with inherited and overridden ask_first'
else
    echo "FAIL user like row picks for review: $(cat "$T/pick-user-like-review")"; FAIL=1
fi

if ! AGENT_KIT_MODELS="$T/user-like.toml" run --role coding | grep -q '^user-reviewer '; then
    echo 'ok user like row absent from coding'
else
    echo "FAIL user like row present in coding"; FAIL=1
fi

cat >"$T/user-like-no-acc.toml" <<'EOF'
[routing]
coding = ["agy-hydrogen-high", "user-coder"]

[model.agy-hydrogen-high]
accounts = ["acc3"]

[model.user-coder]
like = "agy-hydrogen-high"
id = "gemini-4-custom-coder"
roles = ["coding"]
EOF
AGENT_KIT_MODELS="$T/user-like-no-acc.toml" pick --role coding --size M >"$T/pick-user-no-acc"
if grep -q '^skip agy-hydrogen-high quota agy-gemini: no row for accounts acc3$' "$T/pick-user-no-acc" &&
   grep -q '^  agent-agy <ID> --model gemini-4-custom-coder --minutes 45 --account acc2$' "$T/pick-user-no-acc"; then
    echo 'ok like does not inherit accounts'
else
    echo "FAIL like does not inherit accounts: $(cat "$T/pick-user-no-acc")"; FAIL=1
fi

# ---- AK-peak-review: peak --tool deepseek ----
peak_in=$(AGENT_KIT_NOW=2026-11-26T07:00:00Z run peak --tool deepseek); peak_in_rc=$?
ok "peak deepseek inside window" "$peak_in|$peak_in_rc" "peak deepseek-flash|0"
peak_out=$(AGENT_KIT_NOW=2026-11-26T11:00:00Z run peak --tool deepseek); peak_out_rc=$?
ok "peak deepseek outside window" "$peak_out|$peak_out_rc" "|1"
peak_sat=$(AGENT_KIT_NOW=2026-11-28T07:00:00Z run peak --tool deepseek); peak_sat_rc=$?
ok "peak deepseek Saturday outside window" "$peak_sat|$peak_sat_rc" "|1"
peak_warn_out=$(AGENT_KIT_MODELS="$T/resolve-malformed.toml" python3 "$HERE/lib/models.py" peak --tool deepseek 2>"$T/peak-malformed.err"); peak_warn_status=$?
ok "peak malformed override warns and ignores" "$peak_warn_out|$peak_warn_status|$(cat "$T/peak-malformed.err")" "|1|models: $T/resolve-malformed.toml:2: unknown key bad_key (ignored; newer agent-kit?)"

# ---- AK-repo-routing: per-repo [routing] override and agents.allowed filter ----
mkdir -p "$T/repo" "$T/outside"
git init -q "$T/repo"
repo_real=$(cd "$T/repo" && pwd -P)
cat >"$T/user-routing.toml" <<'EOF'
[routing]
coding_S = ["deepseek-flash", "codex-terra"]
coding = ["codex-terra", "deepseek-flash"]
EOF
cat >"$T/repo/.agent-kit.toml" <<'EOF'
[agents]
allowed = ["codex", "deepseek", "glm", "qwen", "agy", "claude"]

[routing]
coding_S = ["codex-sol", "codex-terra"]
EOF
(cd "$T/repo" && AGENT_KIT_MODELS="$T/user-routing.toml" pick --role coding --size S --no-quota) >"$T/repo-coding-s"
(cd "$T/repo" && AGENT_KIT_MODELS="$T/user-routing.toml" pick --role coding --size S --no-quota --json) >"$T/repo-coding-s.json"
if grep -q '^pick role=coding size=S risk=low order=coding_S (repo) min-quota=off$' "$T/repo-coding-s" &&
   [[ "$(pick_names "$T/repo-coding-s")" == "codex-sol codex-terra" ]]; then
    echo 'ok repo routing coding_S wins over user'
else
    echo "FAIL repo routing coding_S wins over user: $(cat "$T/repo-coding-s")"; FAIL=1
fi
python3 - "$T/repo-coding-s.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["order"] == "coding_S" and data["order_source"] == "repo", data
assert [c["name"] for c in data["candidates"]] == ["codex-sol", "codex-terra"]
PY
if [[ $? -eq 0 ]]; then echo 'ok repo routing json order_source'; else echo 'FAIL repo routing json order_source'; FAIL=1; fi

(cd "$T/repo" && AGENT_KIT_MODELS="$T/user-routing.toml" pick --role coding --size M --no-quota) >"$T/repo-coding-m"
(cd "$T/repo" && AGENT_KIT_MODELS="$T/user-routing.toml" pick --role review --size M --no-quota) >"$T/repo-review"
if grep -q '^pick role=coding size=M risk=low order=coding (user) min-quota=off$' "$T/repo-coding-m" &&
   [[ "$(pick_names "$T/repo-coding-m")" == "codex-terra deepseek-flash" ]] &&
   grep -q '^pick role=review size=M risk=low order=review (shipped) min-quota=off$' "$T/repo-review"; then
    echo 'ok repo omitted keys fall through to user and shipped'
else
    echo "FAIL repo omitted keys fall through: m=$(cat "$T/repo-coding-m") r=$(cat "$T/repo-review")"; FAIL=1
fi

cfg_s=$(cd "$T/repo" && AGENT_KIT_MODELS="$T/user-routing.toml" "$HERE/bin/agent-kit" config routing.coding_S | paste -sd' ')
cfg_m=$(cd "$T/repo" && AGENT_KIT_MODELS="$T/user-routing.toml" "$HERE/bin/agent-kit" config routing.coding | paste -sd' ')
ok 'config routing.coding_S prints repo order' "$cfg_s" 'codex-sol codex-terra'
ok 'config routing.coding prints user order' "$cfg_m" 'codex-terra deepseek-flash'
cfg_nope=$(cd "$T/repo" && "$HERE/bin/agent-kit" config routing.nope 2>&1); cfg_nope_rc=$?
if [[ $cfg_nope_rc -eq 2 && "$cfg_nope" == *"unknown key routing.nope"* ]]; then
    echo 'ok config routing.nope exits 2'
else
    echo "FAIL config routing.nope exits 2: got '$cfg_nope_rc $cfg_nope'"; FAIL=1
fi

cat >"$T/repo/.agent-kit.toml" <<'EOF'
[routing]
coding_S = ["ghost-model"]
EOF
bad_repo_out=$(cd "$T/repo" && pick --role coding --size S --no-quota 2>&1); bad_repo_rc=$?
if [[ $bad_repo_rc -eq 2 && "$bad_repo_out" == *"$repo_real/.agent-kit.toml:2:"* && "$bad_repo_out" == *"unknown model 'ghost-model'"* ]]; then
    echo 'ok repo routing unknown model fails with repo path'
else
    echo "FAIL repo routing unknown model: got '$bad_repo_rc $bad_repo_out'"; FAIL=1
fi

cat >"$T/repo/.agent-kit.toml" <<'EOF'
[routing]
coding_S = ["claude-sonnet"]
EOF
bad_role_out=$(cd "$T/repo" && pick --role coding --size S --no-quota 2>&1); bad_role_rc=$?
if [[ $bad_role_rc -eq 2 && "$bad_role_out" == *"$repo_real/.agent-kit.toml:2:"* && "$bad_role_out" == *"lacks role coding"* ]]; then
    echo 'ok repo routing bad role fails with repo path'
else
    echo "FAIL repo routing bad role: got '$bad_role_rc $bad_role_out'"; FAIL=1
fi

cat >"$T/repo/.agent-kit.toml" <<'EOF'
[routing]
bad_key = ["codex-terra"]
EOF
bad_key_out=$(cd "$T/repo" && pick --role coding --size S --no-quota 2>"$T/bad-key.err"); bad_key_rc=$?
if [[ $bad_key_rc -eq 0 && "$(cat "$T/bad-key.err")" == "config: $repo_real/.agent-kit.toml:2: unknown key routing.bad_key (ignored; newer agent-kit?)" ]]; then
    echo 'ok repo routing unknown key ignored with warning'
else
    echo "FAIL repo routing unknown key ignored: got '$bad_key_rc $(cat "$T/bad-key.err")'"; FAIL=1
fi
(cd "$T/repo" && python3 "$HERE/lib/config.py" --check >"$T/bad-key-chk.out" 2>"$T/bad-key-chk.err"); bad_key_chk_rc=$?
if [[ $bad_key_chk_rc -eq 2 && "$(cat "$T/bad-key-chk.err")" == *"$repo_real/.agent-kit.toml:2: unknown key routing.bad_key"* ]]; then
    echo 'ok repo routing unknown key refused by --check'
else
    echo "FAIL repo routing unknown key --check: got '$bad_key_chk_rc $(cat "$T/bad-key-chk.err")'"; FAIL=1
fi

cat >"$T/repo/.agent-kit.toml" <<'EOF'
[routing]
coding_S = "codex-terra"
EOF
bad_arr_out=$(cd "$T/repo" && pick --role coding --size S --no-quota 2>&1); bad_arr_rc=$?
if [[ $bad_arr_rc -eq 2 && "$bad_arr_out" == *"$repo_real/.agent-kit.toml:2: routing.coding_S: expected an array of strings"* ]]; then
    echo 'ok repo routing non-array refused'
else
    echo "FAIL repo routing non-array refused: got '$bad_arr_rc $bad_arr_out'"; FAIL=1
fi

cat >"$T/repo/.agent-kit.toml" <<'EOF'
[routing]
coding_S = ["codex-terra"]
coding_S = ["codex-sol"]
EOF
dup_key_out=$(cd "$T/repo" && pick --role coding --size S --no-quota 2>&1); dup_key_rc=$?
if [[ $dup_key_rc -eq 2 && "$dup_key_out" == *"$repo_real/.agent-kit.toml:3: duplicate key routing.coding_S"* ]]; then
    echo 'ok repo routing duplicate key refused'
else
    echo "FAIL repo routing duplicate key refused: got '$dup_key_rc $dup_key_out'"; FAIL=1
fi

cat >"$T/repo/.agent-kit.toml" <<'EOF'
[agents]
allowed = ["codex", "deepseek", "qwen", "claude"]
EOF
(cd "$T/repo" && pick --role coding --size S --no-quota) >"$T/repo-no-agy"
if grep -q '^skip agy-hydrogen-high not-allowed$' "$T/repo-no-agy" &&
   ! grep -qE '^[0-9]+ agy-' "$T/repo-no-agy"; then
    echo 'ok repo agents.allowed excludes disallowed tool'
else
    echo "FAIL repo agents.allowed excludes disallowed tool: $(cat "$T/repo-no-agy")"; FAIL=1
fi

(cd "$T/outside" && pick --role coding --size S --no-quota) >"$T/outside-coding-s"
if grep -q '^1 agy-hydrogen-high ' "$T/outside-coding-s" &&
   ! grep -q ' not-allowed$' "$T/outside-coding-s"; then
    echo 'ok outside repo applies no allowed filter'
else
    echo "FAIL outside repo applies no allowed filter: $(cat "$T/outside-coding-s")"; FAIL=1
fi

# ---- AK-opencode-provider: opencode-free quota n/a and pick ----
quota_free=$(python3 "$HERE/lib/quota.py" --pool opencode-free); quota_free_rc=$?
ok "quota opencode-free is n/a" "$quota_free|$quota_free_rc" "opencode-free - - n/a -|0"
gate_free=$(python3 "$HERE/lib/quota.py" --gate opencode-free 90); gate_free_rc=$?
ok "quota gate opencode-free never filtered" "$gate_free|$gate_free_rc" "opencode-free - - n/a -|0"
cat >"$T/opencode-free-pick.toml" <<'EOF'
[routing]
coding_S = ["opencode-free", "agy-hydrogen-high"]
EOF
(cd "$T/outside" && AGENT_KIT_MODELS="$T/opencode-free-pick.toml" pick --role coding --size S) >"$T/pick-opencode-free"
(cd "$T/outside" && AGENT_KIT_MODELS="$T/opencode-free-pick.toml" pick --role coding --size S --min-quota 100) >"$T/pick-opencode-free-100"
if grep -q '^1 opencode-free deepseek free-temp quota=n/a effort=- minutes=45 ask=no$' "$T/pick-opencode-free" &&
   grep -q '^  agent-opencode <ID> --role coding --model opencode/deepseek-v4.1-flash-free --minutes 45$' "$T/pick-opencode-free" &&
   grep -q '^1 opencode-free deepseek free-temp quota=n/a effort=- minutes=45 ask=no$' "$T/pick-opencode-free-100"; then
    echo 'ok pick opencode-free first in coding_S'
else
    echo "FAIL pick opencode-free first in coding_S: $(cat "$T/pick-opencode-free")"; FAIL=1
fi
python3 - "$HERE/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from models import load_registry
data = load_registry()
for key, names in data["routing"].items():
    assert "opencode-free" not in names, (key, names)
row = data["model.opencode-free"]
assert row["status"] == "active" and row["minutes_S"] == 45 and row["minutes_M"] == 60 and row["minutes_L"] == 90, row
assert row["roles"] == ["coding", "research", "qc"], row
PY
if [[ $? -eq 0 ]]; then echo 'ok opencode-free not in shipped routing'; else echo 'FAIL opencode-free not in shipped routing'; FAIL=1; fi

# ---- AK-quota-opencode-go: opencode-go quota and the most constrained window ----
printf '%s\n' '{"opencode-go":{"type":"api","key":"SECRET_GO_KEY"}}' > "$T/go-auth.json"
mkdir -p "$T/go-cache"
cat > "$T/go-cache/opencode-go-usage.json" <<'EOF'
{"updated":1794441600,"windows":{"5h":{"remaining":90,"resets_at":1794710400},"weekly":{"remaining":40,"resets_at":1795194000},"monthly":{"remaining":70,"resets_at":1796000000}}}
EOF
cat > "$T/opencode-go-pick.toml" <<'EOF'
[routing]
coding_S = ["opencode-go", "agy-hydrogen-high"]
[model.opencode-go]
quota_pool = "opencode-go"
EOF
go_pick() { AGENT_KIT_MODELS="$T/opencode-go-pick.toml" AGENT_KIT_CACHE="$T/go-cache" AGENT_KIT_OPENCODE_AUTH="$T/go-auth.json" pick "$@"; }
go_pick --role coding --size S >"$T/pick-go"
go_pick --role coding --size S --min-quota 41 >"$T/pick-go-41"
go_pick --role coding --size S --min-quota 40 >"$T/pick-go-40"
if grep -qE '^1 opencode-go .* quota=40% ' "$T/pick-go" &&
   grep -q '^skip opencode-go quota opencode-go 40% < 41%$' "$T/pick-go-41" &&
   grep -qE '^1 opencode-go .* quota=40% ' "$T/pick-go-40"; then
    echo 'ok pick opencode-go uses the most constrained window'
else
    echo "FAIL pick opencode-go uses the most constrained window: $(cat "$T/pick-go")"; FAIL=1
fi
AGENT_KIT_MODELS="$T/opencode-go-pick.toml" AGENT_KIT_CACHE="$T/go-empty-cache" AGENT_KIT_OPENCODE_AUTH="$T/go-no-auth.json" pick --role coding --size S >"$T/pick-go-na"
if grep -q '^1 opencode-go .* quota=n/a ' "$T/pick-go-na"; then
    echo 'ok pick opencode-go missing credentials is n/a'
else
    echo "FAIL pick opencode-go missing credentials is n/a: $(cat "$T/pick-go-na")"; FAIL=1
fi

# ---- AK-chain-opencode-reviewer: resolve and pick opencode-* rows ----
cat >"$T/opencode-reviewer-pick.toml" <<'EOF'
[routing]
review = ["opencode-go", "opencode-alt"]
qc = ["opencode-go"]
[model.opencode-go]
like = "opencode-free"
id = "opencode-go/deepseek-v4.1-flash"
roles = ["coding", "research", "review", "qc"]
launch = "agent-opencode {ID} --role coding --model opencode-go/deepseek-v4.1-flash --minutes {minutes}"
status = "active"
[model.opencode-alt]
like = "opencode-free"
id = "opencode/alt-model"
roles = ["coding", "research", "review", "qc"]
launch = "agent-opencode {ID} --role coding --minutes {minutes}"
status = "active"
EOF
resolve_oc=$(AGENT_KIT_MODELS="$T/opencode-reviewer-pick.toml" run resolve --tool opencode --name opencode-go)
ok "resolve opencode key opencode-go" "$resolve_oc" "opencode-go/deepseek-v4.1-flash"
unknown_oc=$(AGENT_KIT_MODELS="$T/opencode-reviewer-pick.toml" run resolve --tool opencode --name no-such-key 2>&1); unknown_oc_rc=$?
if [[ $unknown_oc_rc -eq 2 && "$unknown_oc" == *"no-such-key"* && "$unknown_oc" == *"valid keys:"* &&
      "$unknown_oc" == *"opencode-go"* && "$unknown_oc" == *"opencode-free"* ]]; then
    echo 'ok resolve unknown opencode key names the key and valid keys'
else
    echo "FAIL resolve unknown opencode key names the key and valid keys: $unknown_oc_rc $unknown_oc"; FAIL=1
fi
(cd "$T/outside" && AGENT_KIT_MODELS="$T/opencode-reviewer-pick.toml" pick --role review --size M --no-quota) >"$T/pick-review-opencode"
(cd "$T/outside" && AGENT_KIT_MODELS="$T/opencode-reviewer-pick.toml" pick --role qc --size M --no-quota) >"$T/pick-qc-opencode"
if grep -q '^  agent-opencode <ID> --role review --model opencode-go/deepseek-v4.1-flash --minutes 60$' "$T/pick-review-opencode" &&
   grep -q '^  agent-opencode <ID> --role review --minutes 60 --model opencode/alt-model$' "$T/pick-review-opencode" &&
   ! grep -q '^  agent-opencode .*--role coding' "$T/pick-review-opencode" &&
   grep -qxF '  --reviewer opencode:opencode-go' "$T/pick-review-opencode" &&
   grep -qxF '  --reviewer opencode:opencode-alt' "$T/pick-review-opencode" &&
   grep -q '^  agent-opencode <ID> --role qc --model opencode-go/deepseek-v4.1-flash --minutes 60$' "$T/pick-qc-opencode"; then
    echo 'ok pick review/qc prints matching role for every opencode-* row'
else
    echo "FAIL pick review/qc prints matching role for every opencode-* row: review=$(cat "$T/pick-review-opencode") qc=$(cat "$T/pick-qc-opencode")"; FAIL=1
fi

# ---- AK-parallel-chains: [pool_limits] and account pool defaults ----
python3 - "$HERE/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from models import load_registry, pool_limit
data = load_registry()
assert data["pool_limits"] == {"opencode-free": 3}, data["pool_limits"]
assert pool_limit(data, "opencode-free") == 3
assert pool_limit(data, "codex") == 1
assert pool_limit(data, "agy-gemini") == 1
PY
if [[ $? -eq 0 ]]; then echo 'ok shipped pool_limits defaults'; else echo 'FAIL shipped pool_limits defaults'; FAIL=1; fi

cat >"$T/pool-limits-override.toml" <<'EOF'
[pool_limits]
codex = 2

[model.agy-hydrogen-high]
accounts = ["acc1", "acc2", "acc3"]

[model.agy-gemini-extra]
like = "agy-hydrogen-high"
id = "gemini-4-extra"
accounts = ["acc3", "acc4", "acc5"]
status = "active"

[model.agy-neon-high]
accounts = ["acc9"]
EOF
AGENT_KIT_MODELS="$T/pool-limits-override.toml" python3 - "$HERE/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from models import load_registry, pool_limit
data = load_registry()
assert pool_limit(data, "opencode-free") == 3
assert pool_limit(data, "codex") == 2
assert pool_limit(data, "deepseek") == 1
assert pool_limit(data, "agy-gemini") == 5, pool_limit(data, "agy-gemini")
PY
if [[ $? -eq 0 ]]; then echo 'ok user pool_limits merge and active account pool count'; else echo 'FAIL user pool_limits merge and active account pool count'; FAIL=1; fi

cat >"$T/pool-limits-account-override.toml" <<'EOF'
[pool_limits]
agy-gemini = 2

[model.agy-hydrogen-high]
accounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]
EOF
AGENT_KIT_MODELS="$T/pool-limits-account-override.toml" python3 - "$HERE/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from models import load_registry, pool_limit
data = load_registry()
assert pool_limit(data, "agy-gemini") == 2
PY
if [[ $? -eq 0 ]]; then echo 'ok explicit pool_limits overrides account pool count'; else echo 'FAIL explicit pool_limits overrides account pool count'; FAIL=1; fi

printf '[pool_limits]\nunknown-pool = 2\n' >"$T/pool-bad-name.toml"
printf '[pool_limits]\ncodex = 0\n' >"$T/pool-bad-zero.toml"
printf '[pool_limits]\ncodex = -1\n' >"$T/pool-bad-neg.toml"
printf '[pool_limits]\ncodex = "two"\n' >"$T/pool-bad-str.toml"
printf '[pool_limits]\ncodex = true\n' >"$T/pool-bad-bool.toml"
pool_bad_out=$(AGENT_KIT_MODELS="$T/pool-bad-name.toml" python3 "$HERE/lib/models.py" --all 2>"$T/pool-bad-name.err"); pool_bad_status=$?
ok "pool-bad-name warns and is ignored" "$pool_bad_status|$(cat "$T/pool-bad-name.err")" "0|models: $T/pool-bad-name.toml:2: unknown pool unknown-pool (ignored; newer agent-kit?)"
for file in pool-bad-zero pool-bad-neg pool-bad-str pool-bad-bool; do
    expect_bad "$file refused" "$T/$file.toml:2:" env AGENT_KIT_MODELS="$T/$file.toml" python3 "$HERE/lib/models.py"
done

# ---- AK-pm-tool-gaps: reviewer values and role hints ----
pick --role review --size S --no-quota --include-ask >"$T/rv.out"
if grep -qxF '  --reviewer claude:claude-sonnet' "$T/rv.out" && grep -qxF '  --reviewer agy:agy-sonnet-55' "$T/rv.out" &&
   grep -qxF '  --reviewer codex:codex-terra' "$T/rv.out" && grep -qxF '  --reviewer minimax' "$T/rv.out" &&
   grep -qxF '  --reviewer deepseek' "$T/rv.out"; then
    echo 'ok pick review prints agent-chain --reviewer values'
else echo "FAIL pick review prints --reviewer values: $(grep -- --reviewer "$T/rv.out" | paste -sd' ')"; FAIL=1; fi
# every printed --reviewer value must be accepted by agent-chain's resolver; unsupported rows print none
pick --role review --size S --no-quota --include-ask >"$T/rv.out"
rv_bad=0; rv_n=0
while read -r _ spec; do
    rv_n=$((rv_n + 1))
    case $spec in deepseek|minimax|opencode) continue ;; esac
    python3 "$HERE/lib/models.py" resolve --tool "${spec%%:*}" --name "${spec#*:}" >/dev/null 2>&1 || { rv_bad=1; echo "bad reviewer $spec"; }
done < <(grep -- '^  --reviewer ' "$T/rv.out")
[[ $rv_n -gt 0 ]] || { rv_bad=1; echo "no --reviewer lines checked"; }
ok "every printed --reviewer value resolves" "$rv_bad" "0"
cat >"$T/rv-luna.toml" <<'EOF2'
[routing]
review = ["luna-relay", "opencode-deploy"]
[model.luna-relay]
roles = ["coding", "research", "review", "qc"]
status = "active"
[model.opencode-deploy]
status = "active"
EOF2
(cd "$T/outside" && AGENT_KIT_MODELS="$T/rv-luna.toml" pick --role review --size S --no-quota) >"$T/rv-luna.out"
ok "pick review lists luna-relay but prints no --reviewer for it" "$(grep -c '^[0-9]* luna-relay ' "$T/rv-luna.out")/$(grep -c -- '--reviewer .*luna' "$T/rv-luna.out")" "1/0"
ok "pick review prints bare opencode for deploy row" "$(grep -cxF '  --reviewer opencode' "$T/rv-luna.out")" "1"
cat >"$T/rv-custom.toml" <<'EOF2'
[routing]
review = ["opencode-custom", "opencode-deploy"]
[model.opencode-custom]
like = "opencode-deploy"
id = "acme/custom-model"
roles = ["coding", "research", "review", "qc"]
status = "active"
[model.opencode-deploy]
status = "paused"
EOF2
(cd "$T/outside" && AGENT_KIT_MODELS="$T/rv-custom.toml" pick --role review --size S --no-quota) >"$T/rv-custom.out"
ok "pick review lists custom opencode row but prints no --reviewer for it" "$(grep -c '^[0-9]* opencode-custom ' "$T/rv-custom.out")/$(grep -c -- '--reviewer' "$T/rv-custom.out")" "1/0"
ok "pick review prints --reviewer after the launch line" "$(awk '/^[0-9]/{c=1;next} c==1&&/^  agent-/{c=2;next} c==2&&/^  --reviewer/{n++} END{print n+0}' "$T/rv.out" | awk '$1>0{print "yes"}')" "yes"
pick --role coding --size S --no-quota >"$T/rv-coding.out"
ok "pick coding prints no --reviewer line" "$(grep -c -- '--reviewer' "$T/rv-coding.out")" "0"
expect_bad "routing role hint names the roles entry to add" 'add "research" to roles of [model.codex-terra]' env AGENT_KIT_MODELS="$T/bad-routing-role.toml" python3 "$HERE/lib/models.py"

exit "$FAIL"
