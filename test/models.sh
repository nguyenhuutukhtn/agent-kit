#!/usr/bin/env bash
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
count=$(run --all | wc -l | tr -d ' '); ok "shipped registry validates" "$count" "12"
AGENT_KIT_NOW=2026-11-12T00:00:00+07:00 run --role coding >"$T/coding"
first=$(head -1 "$T/coding"); ok "routing order for coding first" "${first%% *}" "luna-relay"
if ! grep -q '^agy-argon ' "$T/coding" && ! grep -q '^muse ' "$T/coding"; then echo 'ok routing order for coding excludes unavailable'; else echo "FAIL routing order for coding excludes unavailable: got $(cat "$T/coding")"; FAIL=1; fi
AGENT_KIT_NOW=2026-11-12T00:00:00+07:00 run --role review >"$T/review"
ok "role filter" "$(cut -d' ' -f1 "$T/review" | paste -sd' ')" "deepseek-flash agy-sonnet codex-luna minimax codex-terra luna-relay codex-sol codex-astra glm-flash agy-flash-high"
ok "role filter excludes models without the role" "$(AGENT_KIT_NOW=2026-11-12T00:00:00+07:00 run --role coding | grep -cE '^(minimax|glm-flash|agy-sonnet|codex-luna) ')" "0"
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
expect_bad "invalid model name refused" "unknown section" env AGENT_KIT_MODELS="$T/bad-name.toml" python3 "$HERE/lib/models.py"
cat >"$T/bare-string.toml" <<'EOF'
[model.codex-terra]
tool = codex
EOF
expect_bad "unquoted string refused" "expected a quoted string" env AGENT_KIT_MODELS="$T/bare-string.toml" python3 "$HERE/lib/models.py"
cat >"$T/unknown-key.toml" <<'EOF'
[model.codex-terra]
unknown="value"
EOF
expect_bad "unknown key refused" "unknown key" env AGENT_KIT_MODELS="$T/unknown-key.toml" python3 "$HERE/lib/models.py"
cat >"$T/bad-bool.toml" <<'EOF'
[model.codex-terra]
ask_first="true"
EOF
expect_bad "quoted boolean refused" "ask_first must be true or false" env AGENT_KIT_MODELS="$T/bad-bool.toml" python3 "$HERE/lib/models.py"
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
mkdir -p "$T/installed-home/.local/share/agent-kit/lib" "$T/installed-home/.local/share/agent-kit/share"
cp "$HERE"/lib/*.py "$T/installed-home/.local/share/agent-kit/lib/"
cp "$HERE/share/models.toml" "$T/installed-home/.local/share/agent-kit/share/"
if HOME="$T/installed-home" AGENT_KIT_MODELS="$T/no-file" python3 "$T/installed-home/.local/share/agent-kit/lib/models.py" --all >/dev/null 2>&1; then echo 'ok installed layout'; else echo 'FAIL installed layout: installed registry did not load'; FAIL=1; fi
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
if git -C "$HERE" diff --quiet -- lib/config.py; then echo 'ok config.py untouched'; else echo 'FAIL config.py untouched: config.py has changes'; FAIL=1; fi
exit "$FAIL"
