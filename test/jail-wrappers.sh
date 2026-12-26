#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -uo pipefail
export AGENT_KIT_JAIL=auto  # the line above satisfies the suite-wide check; this suite stubs agent-run and tests the probe path
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_NO_ADDENDUM=1
export TEST_ROOT="$T/repo" TEST_CAPTURE="$T/args" TEST_PROBES="$T/probes"
mkdir -p "$HOME" "$AGENT_RUNS_DIR" "$TEST_ROOT/build/logs" "$T/bin"
cat > "$T/bin/agent-kit" <<'STUB'
#!/usr/bin/env bash
trap '' PIPE  # callers use grep -q: a closed pipe must not fail the stub
if [[ "$1" == root ]]; then printf '%s\n' "$TEST_ROOT"; [[ "${2:-}" == --both ]] && echo repo; exit 0; fi
printf 'codex\ndeepseek\nqwen\nagy\n' 2>/dev/null
exit 0
STUB
cat > "$T/bin/agent-run" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == --jail-probe ]]; then
    echo probe >> "$TEST_PROBES"
    [[ "${PROBE_STATUS:-0}" == 0 ]] || echo "${PROBE_REASON:-probe failed}" >&2
    exit "${PROBE_STATUS:-0}"
fi
touch "$TEST_ROOT/build/logs/$1.log"
if [[ " $* " == *" agent-agy "* ]]; then printf '%s\n' '{"event":"result","result":{"status":"SUCCESS","response":"ok"}}' > "$TEST_ROOT/build/logs/$1.log"; fi
python3 - "$TEST_CAPTURE" "$@" <<'PY'
import json, sys
with open(sys.argv[1], 'w') as f: json.dump(sys.argv[2:], f)
with open(sys.argv[1]+'.env', 'w') as f: f.write(__import__('os').environ.get('AGENT_KIT_JAIL_AGY_HOME', ''))
PY
exit "${RUN_STATUS:-0}"
STUB
chmod +x "$T/bin/agent-kit" "$T/bin/agent-run"
export PATH="$T/bin:$HERE/bin:$PATH"
cd "$TEST_ROOT" || exit 1
fail() { echo "FAIL: $*" >&2; exit 1; }
reset_case() { rm -f "$TEST_CAPTURE" "$TEST_PROBES" "$T/err"; }
check_args() {
    touch "$TEST_ROOT/build/logs/$1.log"
python3 - "$TEST_CAPTURE" "$@" <<'PY'
import json, sys
args = json.load(open(sys.argv[1])); checks = sys.argv[2:]
for check in checks:
    if check == 'jail': assert '--jail' in args and args.index('--jail') < args.index('--')
    elif check == 'no-jail': assert '--jail' not in args
    else:
        key, value = check.split('=', 1)
        i = args.index(key); assert args[i + 1] == value, (key, args[i + 1], value)
PY
}
reset_case
PROBE_STATUS=0 "$HERE/bin/agent-codex" A prompt > /dev/null 2> "$T/err" || fail 'codex probe success'
check_args jail --sandbox=danger-full-access -s=danger-full-access || fail 'codex jail arguments'
[[ -f "$TEST_PROBES" ]] || fail 'probe missing'
reset_case
PROBE_STATUS=1 PROBE_REASON='no bwrap' RUN_STATUS=7 "$HERE/bin/agent-codex" B prompt > /dev/null 2> "$T/err"; status=$?
[[ $status == 7 ]] || fail 'fallback status'
check_args jail --sandbox=workspace-write -s=workspace-write || fail 'fallback arguments'
[[ $(grep -c '^agent-codex: jail unavailable (no bwrap); using workspace-write$' "$T/err") == 1 ]] || fail 'fallback message'
reset_case
PROBE_STATUS=2 PROBE_REASON='bad jail config' "$HERE/bin/agent-codex" K prompt > /dev/null 2> "$T/err"; status=$?
[[ $status == 2 && ! -e "$TEST_CAPTURE" ]] || fail 'probe config error'
grep -q '^agent-codex: bad jail config$' "$T/err" || fail 'probe config error message'
reset_case
"$HERE/bin/agent-codex" ../evil prompt > /dev/null 2> "$T/err"; status=$?
[[ $status == 2 && ! -e "$AGENT_RUNS_DIR/evil" && ! -e "$TEST_CAPTURE" ]] || fail 'invalid ID'
reset_case
AGENT_KIT_JAIL=off "$HERE/bin/agent-codex" J prompt > /dev/null 2> "$T/err" || fail 'jail off'
[[ ! -e "$TEST_PROBES" ]] || fail 'jail off probed'
[[ ! -s "$T/err" ]] || fail 'jail off is silent'
check_args jail --sandbox=workspace-write -s=workspace-write || fail 'jail off arguments'
reset_case
"$HERE/bin/agent-codex" C --sandbox read-only prompt > /dev/null 2> "$T/err" || fail 'read-only'
[[ ! -e "$TEST_PROBES" ]] || fail 'read-only probed'
check_args no-jail -s=read-only || fail 'read-only arguments'
reset_case
"$HERE/bin/agent-codex" D --go prompt > /dev/null 2> "$T/err" || fail 'cache'
[[ ! -e "$TEST_PROBES" ]] || fail 'cache probed'
check_args no-jail -s=workspace-write || fail 'cache arguments'
reset_case
PROBE_STATUS=1 "$HERE/bin/agent-codex" E --sandbox danger-full-access prompt > /dev/null 2> "$T/err"; status=$?
[[ $status == 2 && ! -e "$TEST_CAPTURE" ]] || fail 'explicit full-access refusal'
grep -q '^agent-codex: danger-full-access needs the jail: probe failed$' "$T/err" || fail 'explicit refusal message'
reset_case
printf '{"sandbox":"danger-full-access"}\n' > "$AGENT_RUNS_DIR/F.run.json"
PROBE_STATUS=1 "$HERE/bin/agent-codex" F --resume session prompt > /dev/null 2> "$T/err"; status=$?
[[ $status == 0 ]] || fail 'resume fallback'
check_args jail --sandbox=workspace-write -s=workspace-write || fail 'resume arguments'
reset_case
"$HERE/bin/agent-deepseek" G prompt > /dev/null 2> "$T/err" || fail 'deepseek new'
check_args jail || fail 'deepseek new arguments'
reset_case
"$HERE/bin/agent-deepseek" H --resume session prompt > /dev/null 2> "$T/err" || fail 'deepseek resume'
check_args jail || fail 'deepseek resume arguments'
reset_case
"$HERE/bin/agent-qwen" I prompt > /dev/null 2> "$T/err" || fail 'qwen'
check_args jail || fail 'qwen arguments'
export AGENT_AGY_NO_MODEL_CHECK=1
account="$HOME/.config/agent-kit/agy-accounts/acc1"
mkdir -p "$account/.gemini/antigravity-cli"
printf token > "$account/.gemini/antigravity-cli/antigravity-oauth-token"
agy_check() {
    python3 - "$TEST_CAPTURE" "$1" <<'PYAGY'
import json, sys
a = json.load(open(sys.argv[1])); jailed = sys.argv[2] == 'yes'
assert ('--jail' in a) == jailed
assert ('--dangerously-skip-permissions' in a) == jailed
assert ('--settings' in a) != jailed
PYAGY
}
reset_case
"$HERE/bin/agent-agy" AJ --account acc1 --allow curl --auto-resume 0 prompt >/dev/null 2>"$T/err" || { cat "$T/err"; fail 'agy jail account'; }
agy_check yes || fail 'agy jail arguments'
[[ $(cat "$TEST_CAPTURE.env") == "$account" ]] || fail 'agy jail home'
grep -q -- '--allow ignored' "$T/err" || fail 'agy jail allow note'
echo 'ok agy jail file account'
reset_case
"$HERE/bin/agent-agy" AD --account default --auto-resume 0 prompt >/dev/null 2>"$T/err" || fail 'agy jail default'
agy_check no || fail 'agy jail default args'
grep -q 'account default uses the OS keyring' "$T/err" || fail 'agy jail keyring note'
echo 'ok agy jail default'
reset_case
PROBE_STATUS=1 PROBE_REASON='no bwrap' "$HERE/bin/agent-agy" AF --account acc1 --auto-resume 0 prompt >/dev/null 2>"$T/err" || fail 'agy jail fallback'
agy_check no || fail 'agy jail fallback args'
grep -q 'jail unavailable (no bwrap)' "$T/err" || fail 'agy jail fallback note'
echo 'ok agy jail fallback'
reset_case
PROBE_STATUS=2 "$HERE/bin/agent-agy" AE --account acc1 prompt >/dev/null 2>"$T/err"; status=$?
[[ $status == 2 && ! -e "$TEST_CAPTURE" ]] || fail 'agy jail config error'
echo 'ok agy jail config error'
reset_case
AGENT_KIT_JAIL=off "$HERE/bin/agent-agy" AO --account acc1 --auto-resume 0 prompt >/dev/null 2>"$T/err" || fail 'agy jail off'
[[ ! -e "$TEST_PROBES" && ! -s "$T/err" ]] || fail 'agy jail off silent'
agy_check no || fail 'agy jail off args'
echo 'ok agy jail off'
cat > "$T/bin/agy" <<'STUBAGY'
#!/usr/bin/env bash
printf 'Gemini Models\tWeekly Limit Remaining\t95%%\t2026-12-01T00:00:00Z\nGemini Models\tFive Hour Limit Remaining\t90%%\t2026-12-01T00:00:00Z\n'
STUBAGY
chmod +x "$T/bin/agy"
reset_case
"$HERE/bin/agent-agy" AA --account auto --auto-resume 0 prompt >/dev/null 2>"$T/err" || fail 'agy jail auto'
agy_check yes || fail 'agy jail auto args'
[[ $(cat "$TEST_CAPTURE.env") == "$account" ]] || fail 'agy jail auto selection'
echo 'ok agy jail auto skips default'
for option in review edit; do
    reset_case
    if [[ "$option" == review ]]; then args=(--role review); else args=(--edit-only); fi
    "$HERE/bin/agent-agy" "A$option" --account acc1 "${args[@]}" --auto-resume 0 prompt >/dev/null 2>"$T/err" || fail "agy jail $option"
    [[ ! -e "$TEST_PROBES" ]] || fail "agy jail $option probed"
    agy_check no || fail "agy jail $option args"
    echo "ok agy jail $option"
done
# Every test/*.sh must source quiet.sh within its first two lines (fake_agent.sh is a worker and installed-layout.sh a sourced fixture, not tests).
quiet_missing() {
    local file
    for file in "$1"/*.sh; do
        case "${file##*/}" in quiet.sh|fake_agent.sh|installed-layout.sh) continue ;; esac
        head -n 2 "$file" | grep -q 'quiet\.sh' || echo "${file##*/}"
    done
}
missing=$(quiet_missing "$HERE/test")
[[ -z "$missing" ]] || fail "missing quiet.sh source in first two lines: $missing"
mkdir -p "$T/quietcase"
printf '#!/usr/bin/env bash\n. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"\n' >"$T/quietcase/good.sh"
printf '#!/usr/bin/env bash\nset -e\necho no-source\n' >"$T/quietcase/nosource-test.sh"
[[ $(quiet_missing "$T/quietcase") == nosource-test.sh ]] || fail 'quiet.sh check does not name a test missing the source'
echo 'ok quiet.sh source check'
echo 'jail wrapper tests passed'
