#!/usr/bin/env bash
set -euo pipefail
export AGENT_KIT_JAIL=off
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_PROVIDERS="$T/providers" AGENT_NOTIFY=0 AGENT_NOTIFY_CHILD_TIMEOUT=0.2
export AGENT_RUN_WATCHDOG_INTERVAL=0.05 AGENT_RUN_NETWATCH_INTERVAL=0.02 ORIG_PATH="$PATH" PATH="$T/bin:$HERE/bin:$PATH" FAKE_ROOT="$T"
mkdir -p "$HOME" "$T/bin" "$T/repo" "$AGENT_KIT_PROVIDERS"; chmod 700 "$AGENT_KIT_PROVIDERS"
git -C "$T/repo" init -q; cd "$T/repo"
printf '{"base_url":"https://api.deploy.com/api/v1","api_key":"SECRET_TEST_KEY","model":"fake-model"}' > "$AGENT_KIT_PROVIDERS/deploycom.json"; chmod 600 "$AGENT_KIT_PROVIDERS/deploycom.json"
cat > "$T/bin/opencode" <<'SH'
#!/usr/bin/env bash
touch "$FAKE_ROOT/started"
printf '%s\n' "$@" > "$FAKE_ROOT/argv"
printf '%s\n' "$#" > "$FAKE_ROOT/argc"
printf '%s' "${!#}" > "$FAKE_ROOT/prompt"
[[ "$DEPLOY_API_KEY" == SECRET_TEST_KEY && "$OPENCODE_DISABLE_MODELS_FETCH" == 1 ]] || exit 9
python3 - "$XDG_CONFIG_HOME/opencode/opencode.json" <<'PY'
import json, os, sys
p=sys.argv[1]; c=json.load(open(p))
assert os.stat(p).st_mode & 0o777 == 0o600
assert c['permission'] == {'edit':'deny','bash':'deny','webfetch':'deny','external_directory':'deny'}
assert c['experimental']['continue_loop_on_deny'] is True
assert c['snapshot'] is False
assert c['provider']['deploy']['options']['apiKey'] == '{env:DEPLOY_API_KEY}'
assert c['provider']['deploy']['options']['baseURL'] == 'https://api.deploy.com/api/v1'
PY
[[ "${FAKE_SLOW:-}" != 1 ]] || sleep 30
case "${FAKE_CASE:-}" in
    deny)
        printf '%s\n' '{"type":"text","sessionID":"ses_test","part":{"text":"checking external path"}}'
        printf '\033[93m\033[1m! \033[0mpermission requested: external_directory (/usr/bin/*); auto-rejecting\n'
        ;;
    empty)
        ;;
    *)
        printf '%s\n' '{"type":"text","sessionID":"ses_test","part":{"text":"a:1 — fix one\nVERDICT: FIX"}}'
        ;;
esac
printf '%s\n' '{"type":"step_finish","sessionID":"ses_test","part":{"tokens":{"input":10,"output":5,"reasoning":2,"cache":{"read":3,"write":0}}}}'
SH
chmod +x "$T/bin/opencode"
agent-opencode TEST --role review hello >/dev/null
grep -qx "a:1 — fix one" build/logs/TEST.out
grep -qx "VERDICT: FIX" build/logs/TEST.out
! grep -q '^NO VERDICT:' build/logs/TEST.out
FAKE_CASE=deny agent-opencode DENY --role review hello >/dev/null
grep -qx "checking external path" build/logs/DENY.out
grep -qxF "NO VERDICT: session stopped after denied external_directory (/usr/bin/*)" build/logs/DENY.out
FAKE_CASE=empty agent-opencode EMPTY --role review hello >/dev/null
grep -qxF "NO VERDICT: session ended without a verdict" build/logs/EMPTY.out
FAKE_CASE=empty agent-opencode RESEMPTY hello >/dev/null
! grep -q '^NO VERDICT:' build/logs/RESEMPTY.out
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

mkdir -p "$T/repo-base"
git -C "$T/repo-base" init -q
git -C "$T/repo-base" config user.name test
git -C "$T/repo-base" config user.email test@example.com
cd "$T/repo-base"
git checkout -q -b main
printf 'build/\n' > .gitignore
printf 'line1\n' > a.txt
printf 'orig\n' > b.txt
git add .gitignore a.txt b.txt
git commit -q -m base
MB_SHA=$(git rev-parse HEAD)
git checkout -q -b feat
printf 'line1\ncommitted_change\n' > a.txt
git add a.txt
git commit -q -m feat
printf 'orig\nunstaged_change\n' > b.txt
printf 'hello\n' > untracked.txt

agent-opencode BASEDIFF --base main --role review "review this change" >/dev/null
[[ -f "$T/repo-base/build/logs/BASEDIFF.diff" ]]
grep -q '+committed_change' build/logs/BASEDIFF.diff
grep -q '+unstaged_change' build/logs/BASEDIFF.diff
grep -qx 'Untracked files:' build/logs/BASEDIFF.diff
grep -qx 'untracked.txt' build/logs/BASEDIFF.diff
[[ "$(cat "$T/argc")" == 6 ]]
grep -qF 'review this change' "$T/prompt"
grep -qF "$T/repo-base/build/logs/BASEDIFF.diff" "$T/prompt"
grep -qF "$MB_SHA" "$T/prompt"
grep -qi 'untracked' "$T/prompt"
grep -qi 'do not run git' "$T/prompt"
printf 'ok base-diff\n'

git checkout -q main
printf 'main_only_change\n' > on_main.txt
git add on_main.txt
git commit -q -m main-advance
git checkout -q feat
agent-opencode BASEMB --base main --role review "check merge base" >/dev/null
! grep -q 'main_only_change' build/logs/BASEMB.diff
! grep -q 'on_main\.txt' build/logs/BASEMB.diff
grep -q '+committed_change' build/logs/BASEMB.diff
grep -qF "$MB_SHA" "$T/prompt"
printf 'ok base-merge-base\n'

rm -f "$T/started"
set +e
agent-opencode BADREF1 --base nonexistent-ref hello >"$T/err1" 2>&1
rc1=$?
set -e
[[ $rc1 == 2 ]]
grep -q '^agent-opencode:' "$T/err1"
[[ ! -e "$T/started" ]]
rm -f "$T/started"
set +e
agent-opencode BADREF2 --base --output=x hello >"$T/err2" 2>&1
rc2=$?
set -e
[[ $rc2 == 2 ]]
grep -q '^agent-opencode:' "$T/err2"
[[ ! -e "$T/started" ]]
[[ ! -e x ]]
printf 'ok base-bad-ref\n'

printf 'orig\nunstaged_change\nnewer_change\n' > b.txt
agent-opencode BASEDIFF --resume last --base main "resume review" >/dev/null
grep -qx -- '--session' "$T/argv"
grep -qx 'ses_test' "$T/argv"
grep -q '+newer_change' build/logs/BASEDIFF.diff
grep -qF 'resume review' "$T/prompt"
grep -qF "$T/repo-base/build/logs/BASEDIFF.diff" "$T/prompt"
grep -qF "$MB_SHA" "$T/prompt"
printf 'ok base-resume\n'

mkdir -p "$T/repo-empty"
git -C "$T/repo-empty" init -q
git -C "$T/repo-empty" config user.name test
git -C "$T/repo-empty" config user.email test@example.com
cd "$T/repo-empty"
printf 'build/\n' > .gitignore
printf 'clean\n' > f.txt
git add .gitignore f.txt
git commit -q -m init
rm -f "$T/started"
set +e
agent-opencode BASEEMPTY --base HEAD hello >"$T/err_empty" 2>&1
rc_empty=$?
set -e
[[ $rc_empty == 2 ]]
grep -q '^agent-opencode:' "$T/err_empty"
[[ ! -e "$T/started" ]]
printf 'ok base-empty\n'

cd "$T/repo-base"
agent-opencode BASEABSENT --role review "exact prompt text" >/dev/null
[[ "$(cat "$T/prompt")" == "exact prompt text" ]]
printf 'ok base-absent\n'

mkdir -p "$T/installed/bin"
cp "$HERE/bin/"* "$T/installed/bin/"
chmod +x "$T/installed/bin/"*
PATH="$T/bin:$T/installed/bin:$ORIG_PATH" AGENT_KIT_LIB="$HERE/lib" "$T/installed/bin/agent-opencode" BASEINST --base main --role review "installed check" >/dev/null
[[ -f "$T/repo-base/build/logs/BASEINST.diff" ]]
grep -q '+committed_change' "$T/repo-base/build/logs/BASEINST.diff"
grep -qF "$T/repo-base/build/logs/BASEINST.diff" "$T/prompt"
grep -qF "$MB_SHA" "$T/prompt"
printf 'ok base-installed\n'

if command -v opencode >/dev/null 2>&1 && [[ -f "$HOME/.config/agent-kit/providers/deploycom.json" ]]; then :; else echo 'real smoke skipped: opencode or deploycom profile missing'; fi
