#!/usr/bin/env bash
set -euo pipefail
export AGENT_KIT_JAIL=off
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_PROVIDERS="$T/providers" AGENT_NOTIFY=0 AGENT_NOTIFY_CHILD_TIMEOUT=0.2
export AGENT_RUN_WATCHDOG_INTERVAL=0.05 AGENT_RUN_NETWATCH_INTERVAL=0.02 PATH="$T/bin:$HERE/bin:$PATH" FAKE_ROOT="$T"
mkdir -p "$HOME" "$T/bin" "$T/repo" "$AGENT_KIT_PROVIDERS"; chmod 700 "$AGENT_KIT_PROVIDERS"
git -C "$T/repo" init -q; cd "$T/repo"
printf '{"base_url":"https://api.deploy.com/api/v1","api_key":"SECRET_TEST_KEY","model":"fake-model"}' > "$AGENT_KIT_PROVIDERS/deploycom.json"; chmod 600 "$AGENT_KIT_PROVIDERS/deploycom.json"
cat > "$T/bin/opencode" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_ROOT/argv"
[[ "$DEPLOY_API_KEY" == SECRET_TEST_KEY && "$OPENCODE_DISABLE_MODELS_FETCH" == 1 ]] || exit 9
python3 - "$XDG_CONFIG_HOME/opencode/opencode.json" <<'PY'
import json, os, sys
p=sys.argv[1]; c=json.load(open(p))
assert os.stat(p).st_mode & 0o777 == 0o600
assert c['permission'] == {'edit':'deny','bash':'deny','webfetch':'deny'}
assert c['provider']['deploy']['options']['apiKey'] == '{env:DEPLOY_API_KEY}'
assert c['provider']['deploy']['options']['baseURL'] == 'https://api.deploy.com/api/v1'
PY
[[ "${FAKE_SLOW:-}" != 1 ]] || sleep 30
printf '%s\n' '{"type":"text","sessionID":"ses_test","part":{"text":"a:1 — fix one\nVERDICT: FIX"}}'
printf '%s\n' '{"type":"step_finish","sessionID":"ses_test","part":{"tokens":{"input":10,"output":5,"reasoning":2,"cache":{"read":3,"write":0}}}}'
SH
chmod +x "$T/bin/opencode"
agent-opencode TEST --role review hello >/dev/null
grep -qx "a:1 — fix one" build/logs/TEST.out
grep -qx "VERDICT: FIX" build/logs/TEST.out
python3 - "$AGENT_RUNS_DIR/TEST.run.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); assert r['provider']=='deploycom'; assert r['capMinutes']==75; assert r['usage']['requests']==1; assert r['usage']['prompt']==13; assert r['usage']['cached']==3; assert r['usage']['output']==5
PY
! grep -R 'SECRET_TEST_KEY' "$T/argv" "$T/repo/build" "$AGENT_RUNS_DIR"
agent-opencode TEST --resume last hello >/dev/null
grep -qx -- '--session' "$T/argv"; grep -qx ses_test "$T/argv"
grep -qx "VERDICT: FIX" build/logs/TEST.out
python3 - "$AGENT_RUNS_DIR/TEST.run.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); assert r['capMinutes']==75
PY
agent-opencode MIN5 --minutes 5 hello >/dev/null
python3 - "$AGENT_RUNS_DIR/MIN5.run.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); assert r['capMinutes']==5
PY
agent-opencode MIN5 --resume last hello >/dev/null
python3 - "$AGENT_RUNS_DIR/MIN5.run.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); assert r['capMinutes']==5
PY
env -u AGENT_KIT_MODELS python3 - "$HERE/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from models import load_registry
row = load_registry()['model.opencode-deploy']
assert row['minutes_S'] == 75 and row['minutes_M'] == 75 and row['minutes_L'] == 90, row
PY
chmod 644 "$AGENT_KIT_PROVIDERS/deploycom.json"
if agent-opencode BAD hello >"$T/error" 2>&1; then exit 1; fi
grep -q 'provider deploycom' "$T/error"
rm "$AGENT_KIT_PROVIDERS/deploycom.json"
if agent-opencode MISSING hello >"$T/error" 2>&1; then exit 1; fi
grep -q 'provider deploycom' "$T/error"
printf '{"base_url":"https://api.deploy.com/api/v1","api_key":"SECRET_TEST_KEY","model":"fake-model"}' > "$AGENT_KIT_PROVIDERS/deploycom.json"; chmod 600 "$AGENT_KIT_PROVIDERS/deploycom.json"
set +e
FAKE_SLOW=1 AGENT_RUN_TEST_CAP_SECONDS=1 agent-opencode CAP --minutes 1 hello >"$T/cap" 2>&1
rc=$?
set -e
[[ $rc != 0 ]]
python3 - "$AGENT_RUNS_DIR/CAP.run.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); assert 'cap' in str(r).lower() or 'kill' in str(r).lower()
PY
printf 'ok opencode\n'
if command -v opencode >/dev/null 2>&1 && [[ -f "$HOME/.config/agent-kit/providers/deploycom.json" ]]; then :; else echo 'real smoke skipped: opencode or deploycom profile missing'; fi
