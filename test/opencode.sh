#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
set -euo pipefail
export AGENT_KIT_JAIL=off
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_PROVIDERS="$T/providers" AGENT_NOTIFY=0 AGENT_NOTIFY_CHILD_TIMEOUT=0.2
export AGENT_RUN_WATCHDOG_INTERVAL=0.05 AGENT_RUN_NETWATCH_INTERVAL=0.02 ORIG_PATH="$PATH" PATH="$T/bin:$HERE/bin:$PATH" FAKE_ROOT="$T" HERE
mkdir -p "$HOME" "$T/bin" "$T/repo" "$AGENT_KIT_PROVIDERS"; chmod 700 "$AGENT_KIT_PROVIDERS"
git -C "$T/repo" init -q; cd "$T/repo"
printf '{"base_url":"https://api.deploy.com/api/v1","api_key":"SECRET_TEST_KEY","model":"fake-model"}' > "$AGENT_KIT_PROVIDERS/deploycom.json"; chmod 600 "$AGENT_KIT_PROVIDERS/deploycom.json"
cat > "$T/bin/agent-run" <<'SH'
#!/usr/bin/env bash
printf '%s\0' "$@" > "$FAKE_ROOT/agent-run.argv"
printf '%s' "${AGENT_KIT_JAIL:-}" > "$FAKE_ROOT/agent-run.jailmode"
# Stand-in for the real jail probe: require + failing probe stops the run like agent-run does.
if [[ "${AGENT_KIT_JAIL:-}" == require ]]; then
    [[ "${PROBE_STATUS:-0}" == 0 ]] || { echo "agent-run: jail unavailable: ${PROBE_REASON:-probe failed}" >&2; exit 2; }
    export AGENT_KIT_JAIL=off
fi
exec "$HERE/bin/agent-run" "$@"
SH
chmod +x "$T/bin/agent-run"
cat > "$T/bin/opencode" <<'SH'
#!/usr/bin/env bash
touch "$FAKE_ROOT/started"
printf '%s\n' "$@" > "$FAKE_ROOT/argv"
printf '%s\n' "$#" > "$FAKE_ROOT/argc"
printf '%s' "${!#}" > "$FAKE_ROOT/prompt"
cp "$XDG_CONFIG_HOME/opencode/opencode.json" "$FAKE_ROOT/opencode.json"
if [[ "${EXPECT_BUILTIN:-0}" == 1 ]]; then
    [[ -z "${DEPLOY_API_KEY:-}" && "$OPENCODE_DISABLE_MODELS_FETCH" == 1 ]] || exit 9
else
    [[ "$DEPLOY_API_KEY" == SECRET_TEST_KEY && "$OPENCODE_DISABLE_MODELS_FETCH" == 1 ]] || exit 9
fi
if [[ "${EXPECT_OPENCODE_GO:-0}" == 1 ]]; then
    python3 - "$XDG_DATA_HOME/opencode/auth.json" <<'PY'
import json, os, sys
p = sys.argv[1]
a = json.load(open(p, encoding='utf-8'))
assert list(a) == ['opencode-go'], a
assert a['opencode-go'] == {'type': 'api', 'key': 'SECRET_GO_KEY'}, a
assert os.stat(p).st_mode & 0o777 == 0o600
PY
else
    [[ ! -e "$XDG_DATA_HOME/opencode/auth.json" ]] || exit 10
fi
python3 - "$XDG_CONFIG_HOME/opencode/opencode.json" "${EXPECT_CODING:-0}" "${EXPECT_BUILTIN:-0}" "${EXPECT_BASH:-}" <<'PY'
import json, os, sys
p, coding, builtin = sys.argv[1], sys.argv[2] == '1', sys.argv[3] == '1'
c=json.load(open(p))
assert os.stat(p).st_mode & 0o777 == 0o600
expected_perm = {'edit':'allow','bash':'allow','webfetch':'deny','external_directory':'deny'} if coding else {'edit':'deny','bash':'deny','webfetch':'deny','external_directory':'deny'}
if sys.argv[4]: expected_perm['bash'] = sys.argv[4]
assert c['permission'] == expected_perm, c['permission']
assert c['experimental']['continue_loop_on_deny'] is True
assert c['snapshot'] is False
if builtin:
    assert 'provider' not in c, c
else:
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
    commit-tracked)
        printf 'committed\n' >> "$PWD/build/tracked.txt"
        git -C "$PWD" -c user.name=t -c user.email=t@e.com commit -q -am 'reviewer commit'
        ;;
    write75)
        printf 'x\n' > "$PWD/reviewer-wrote.txt"
        exit 75
        ;;
    metadata-ws)
        printf 'changed\n' >> "$FAKE_ROOT/ws/a/.git/config"
        ;;
    nonzero-verdict)
        printf '%s\n' '{"type":"text","part":{"text":"VERDICT: FIX"}}'
        exit 4
        ;;
    edit-ws)
        printf 'edited\n' >> "$FAKE_ROOT/ws/a/f.txt"
        ;;
    edit-untracked)
        printf 'changed\n' > "$PWD/pre-existing.txt"
        ;;
    edit-build)
        printf 'changed\n' >> "$PWD/build/tracked.txt"
        ;;
    edit-build-untracked)
        printf 'changed\n' >> "$PWD/build/extra/note.txt"
        ;;
    write-silent)
        printf 'x\n' > "$PWD/reviewer-wrote.txt"
        exit 1
        ;;
    write)
        printf 'x\n' > "$PWD/reviewer-wrote.txt"
        printf '%s\n' '{"type":"text","sessionID":"ses_test","part":{"text":"VERDICT: PASS"}}'
        ;;
    *)
        printf '%s\n' '{"type":"text","sessionID":"ses_test","part":{"text":"a:1 — fix one\nVERDICT: FIX"}}'
        ;;
esac
printf '%s\n' '{"type":"step_finish","sessionID":"ses_test","part":{"tokens":{"input":10,"output":5,"reasoning":2,"cache":{"read":3,"write":0}}}}'
SH
chmod +x "$T/bin/opencode"
# review-shell-default: review.shell defaults to true, bash allowed and --jail requested.
EXPECT_BASH=allow agent-opencode SHELLON --role review hello >/dev/null
python3 - "$T/opencode.json" "$T/agent-run.argv" <<'PY'
import sys
raw = open(sys.argv[1], encoding='utf-8').read()
assert '"permission": {"edit": "deny", "bash": "allow", "webfetch": "deny", "external_directory": "deny"}' in raw, raw
args = open(sys.argv[2], 'rb').read().decode().split('\0')[:-1]
assert '--jail' in args[:args.index('--')], args
assert open(sys.argv[2][:-4] + 'jailmode').read() == 'require'
PY
printf 'ok review-shell-default\n'
# review-shell-off: review.shell=false is the old read-only reviewer.
printf '[review]\nshell = false\n' > .agent-kit.toml
EXPECT_BASH=deny agent-opencode TEST --role review hello >/dev/null
python3 - "$T/opencode.json" "$T/agent-run.argv" "$T/argv" <<'PY'
import sys
raw = open(sys.argv[1], encoding='utf-8').read()
assert '"permission": {"edit": "deny", "bash": "deny", "webfetch": "deny", "external_directory": "deny"}' in raw, raw
args = open(sys.argv[2], 'rb').read().decode().split('\0')[:-1]
assert '--jail' not in args, args
assert args[args.index('--role') + 1] == 'review', args
oc_argv = open(sys.argv[3], encoding='utf-8').read().splitlines()
assert oc_argv[oc_argv.index('--model') + 1] == 'deploy/fake-model', oc_argv
PY
rm -f .agent-kit.toml
printf 'ok review-shell-off\n'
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
assert 'coding' in row['roles'], row['roles']
PY
# Coding role: edit/bash allow, --jail, --role coding, registry addendum, footer, resume carries coding, no NO VERDICT.
printf '[model.opencode-deploy]\nprompt_addendum = "TEST_OPENCODE_ADDENDUM"\n' > "$T/coding-models.toml"
EXPECT_CODING=1 FAKE_CASE=empty AGENT_KIT_MODELS="$T/coding-models.toml" agent-opencode CODE1 --role coding --minutes 1 "coding prompt" >/dev/null 2>"$T/coding.err"
python3 - "$T/opencode.json" "$T/agent-run.argv" "$T/prompt" "$AGENT_RUNS_DIR/CODE1.run.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert c['permission'] == {'edit': 'allow', 'bash': 'allow', 'webfetch': 'deny', 'external_directory': 'deny'}, c['permission']
assert c['experimental']['continue_loop_on_deny'] is True
assert c['snapshot'] is False
args = open(sys.argv[2], 'rb').read().decode().split('\0')[:-1]
sep = args.index('--')
head = args[:sep]
assert '--jail' in head, head
assert head[head.index('--role') + 1] == 'coding', head
assert head[head.index('--minutes') + 1] == '1', head
prompt = open(sys.argv[3], encoding='utf-8').read()
assert prompt.startswith('coding prompt\n\nTEST_OPENCODE_ADDENDUM\n\nCheck the PM inbox'), repr(prompt)
assert 'agent-ask CODE1 --inbox' in prompt, prompt
assert 'Before writing new code, reuse what the repo' in prompt, prompt
run = json.load(open(sys.argv[4]))
assert run['role'] == 'coding', run
assert run['capMinutes'] == 1, run
PY
! grep -q '^NO VERDICT:' build/logs/CODE1.out
grep -q 'agent-opencode: addendum opencode-deploy' "$T/coding.err"
EXPECT_CODING=1 AGENT_KIT_MODELS="$T/coding-models.toml" agent-opencode CODE1 --resume last "resume coding" >/dev/null
python3 - "$T/agent-run.argv" "$T/prompt" "$AGENT_RUNS_DIR/CODE1.run.json" <<'PY'
import json, sys
args = open(sys.argv[1], 'rb').read().decode().split('\0')[:-1]
head = args[:args.index('--')]
assert '--jail' in head, head
assert '--append' in head, head
assert head[head.index('--role') + 1] == 'coding', head
prompt = open(sys.argv[2], encoding='utf-8').read()
assert prompt.startswith('resume coding\n\nCheck the PM inbox'), repr(prompt)
assert 'TEST_OPENCODE_ADDENDUM' not in prompt, prompt
assert 'agent-ask CODE1 --inbox' in prompt, prompt
assert json.load(open(sys.argv[3]))['role'] == 'coding'
PY
EXPECT_CODING=1 FAKE_CASE=empty AGENT_KIT_MODELS="$T/coding-models.toml" agent-opencode QC1 --role qc --minutes 1 "qc prompt" >/dev/null 2>"$T/qc.err"
python3 - "$T/opencode.json" "$T/agent-run.argv" "$T/prompt" "$AGENT_RUNS_DIR/QC1.run.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert c['permission'] == {'edit': 'allow', 'bash': 'allow', 'webfetch': 'deny', 'external_directory': 'deny'}, c['permission']
assert c['experimental']['continue_loop_on_deny'] is True
assert c['snapshot'] is False
args = open(sys.argv[2], 'rb').read().decode().split('\0')[:-1]
head = args[:args.index('--')]
assert '--jail' in head, head
assert head[head.index('--role') + 1] == 'qc', head
assert head[head.index('--minutes') + 1] == '1', head
prompt = open(sys.argv[3], encoding='utf-8').read()
assert prompt.startswith('qc prompt\n\nTEST_OPENCODE_ADDENDUM\n\nCheck the PM inbox'), repr(prompt)
assert 'agent-ask QC1 --inbox' in prompt, prompt
run = json.load(open(sys.argv[4]))
assert run['role'] == 'qc', run
assert run['capMinutes'] == 1, run
PY
! grep -q '^NO VERDICT:' build/logs/QC1.out
grep -q 'agent-opencode: addendum opencode-deploy' "$T/qc.err"
EXPECT_CODING=1 AGENT_KIT_MODELS="$T/coding-models.toml" agent-opencode QC1 --resume last "resume qc" >/dev/null
python3 - "$T/agent-run.argv" "$T/prompt" "$AGENT_RUNS_DIR/QC1.run.json" <<'PY'
import json, sys
args = open(sys.argv[1], 'rb').read().decode().split('\0')[:-1]
head = args[:args.index('--')]
assert '--jail' in head, head
assert '--append' in head, head
assert head[head.index('--role') + 1] == 'qc', head
prompt = open(sys.argv[2], encoding='utf-8').read()
assert prompt.startswith('resume qc\n\nCheck the PM inbox'), repr(prompt)
assert 'TEST_OPENCODE_ADDENDUM' not in prompt, prompt
assert 'agent-ask QC1 --inbox' in prompt, prompt
assert json.load(open(sys.argv[3]))['role'] == 'qc'
PY
printf 'ok qc-role\n'
rm -f "$T/started"
set +e
agent-opencode BADROLE --role bogus hello >"$T/badrole.err" 2>&1
rc_badrole=$?
set -e
[[ $rc_badrole == 2 ]]
grep -q 'invalid role' "$T/badrole.err"
[[ ! -e "$T/started" ]]
printf 'ok coding-role\n'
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
grep -qi 'may run git read commands' "$T/prompt"
! grep -qi 'do not run git' "$T/prompt"
printf '[review]\nshell = false\n' > .agent-kit.toml
agent-opencode BASEOFF --base main --role review "review this change" >/dev/null
grep -qi 'do not run git' "$T/prompt"
rm -f .agent-kit.toml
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

# review-shell-jail-fail: probe failure -> review fails closed, opencode never starts.
cd "$T/repo-base"
rm -f "$T/started" "$T/agent-run.argv"
set +e
PROBE_STATUS=1 PROBE_REASON='no bwrap' agent-opencode JAILFAIL --role review hello >"$T/jf.out" 2>"$T/jf.err"
rc_jf=$?
set -e
[[ $rc_jf != 0 ]]
grep -q 'jail unavailable: no bwrap' "$T/jf.err"
[[ "$(cat "$T/agent-run.jailmode")" == require ]]
[[ ! -e "$T/started" ]]
printf 'ok review-shell-jail-fail\n'

# review-stale-log: stale PASS log + jail failure -> non-zero, no verdict in .out.
mkdir -p build/logs
printf 'VERDICT: PASS\n' > build/logs/STALE.log
printf 'VERDICT: PASS\n' > build/logs/STALE.out
set +e
PROBE_STATUS=1 PROBE_REASON='no bwrap' agent-opencode STALE --role review hello >/dev/null 2>&1
rc_st=$?
set -e
[[ $rc_st != 0 ]]
! grep -q '^VERDICT: ' build/logs/STALE.out
grep -q '^NO VERDICT' build/logs/STALE.out
printf 'ok review-stale-log\n'
# review-shell-modified: a reviewer that writes a file gets NO VERDICT and a non-zero exit.
set +e
FAKE_CASE=write agent-opencode MODIFIED --role review hello >/dev/null 2>&1
rc_mod=$?
set -e
[[ $rc_mod != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (reviewer-wrote.txt)' build/logs/MODIFIED.out
! grep -q '^VERDICT:' build/logs/MODIFIED.out
rm -f reviewer-wrote.txt
# review-shell-modified-silent: edits a file, no output, non-zero exit: "modified the worktree" wins over "did not start".
set +e
FAKE_CASE=write-silent agent-opencode MODSIL --role review hello >/dev/null 2>&1
rc_ms=$?
set -e
[[ $rc_ms != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (reviewer-wrote.txt)' build/logs/MODSIL.out
! grep -q 'did not start' build/logs/MODSIL.out
printf 'ok review-shell-modified-silent\n'
rm -f reviewer-wrote.txt
printf 'ok review-shell-modified\n'
# review-log-portable-hash: a failing sha256sum must not hide a newly written verdict.
printf '#!/bin/sh\nexit 127\n' > "$T/bin/sha256sum"; chmod +x "$T/bin/sha256sum"
set +e
FAKE_CASE=nonzero-verdict agent-opencode PORTABLE --role review hello >/dev/null 2>&1; rc_port=$?
set -e
[[ $rc_port != 0 ]]
grep -qx 'VERDICT: FIX' build/logs/PORTABLE.out
rm "$T/bin/sha256sum"
printf 'ok review-log-portable-hash\n'
# review-snapshot-read-error: inject EACCES independently of the test user privileges.
mkdir -p "$T/pyhook"
cat > "$T/pyhook/sitecustomize.py" <<'PYHOOK'
import builtins, os
original = builtins.open
def checked(path, *args, **kwargs):
    if isinstance(path, (str, bytes)) and os.fsdecode(path).endswith('/unreadable-snapshot'):
        raise PermissionError('injected read failure')
    return original(path, *args, **kwargs)
builtins.open = checked
PYHOOK
printf data > unreadable-snapshot
rm -f "$T/started"
set +e
PYTHONPATH="$T/pyhook" agent-opencode READFAIL --role review hello > /dev/null 2>"$T/readfail.err"; rc_read=$?
set -e
[[ $rc_read == 2 && ! -e "$T/started" ]]
grep -q 'cannot record worktree state' "$T/readfail.err"
rm unreadable-snapshot
printf 'ok review-snapshot-read-error\n'
# review-shell-snapshot: edits to an existing untracked file and to a tracked file under build/ are detected.
printf 'orig\n' > pre-existing.txt
set +e
FAKE_CASE=edit-untracked agent-opencode SNAP1 --role review hello >/dev/null 2>&1; rc1=$?
set -e
[[ $rc1 != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (pre-existing.txt)' build/logs/SNAP1.out
rm -f pre-existing.txt
printf 'tracked\n' > build/tracked.txt
git add -f build/tracked.txt; git commit -q -m 'track build file'
set +e
FAKE_CASE=edit-build agent-opencode SNAP2 --role review hello >/dev/null 2>&1; rc2=$?
set -e
[[ $rc2 != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (build/tracked.txt)' build/logs/SNAP2.out
git checkout -q build/tracked.txt
printf 'ok review-shell-snapshot\n'
# review-shell-large-snapshot: a snapshot over 256 KB still names the changed path (no argv limit).
mkdir -p bigsnap
python3 -c "
import os
for i in range(3000): open('bigsnap/' + 'f' * 80 + '%05d' % i, 'w').write('x')"
printf 'orig\n' > pre-existing.txt
[[ $(wc -c < <(python3 -c "
import subprocess; print(subprocess.run(['git','ls-files','--others','--exclude-standard'],capture_output=True,text=True).stdout)")) -gt 262144 ]]
set +e
FAKE_CASE=edit-untracked agent-opencode BIG1 --role review hello >/dev/null 2>"$T/big.err"; rcb=$?
set -e
[[ $rcb != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (pre-existing.txt)' build/logs/BIG1.out
! grep -q 'Argument list too long' "$T/big.err"
rm -rf bigsnap pre-existing.txt
printf 'ok review-shell-large-snapshot\n'
# review-shell-untracked-build: an untracked build/ file edited by the reviewer is detected.
mkdir -p build/extra; printf 'orig\n' > build/extra/note.txt
set +e
FAKE_CASE=edit-build-untracked agent-opencode SNAP3 --role review hello >/dev/null 2>&1; rc3=$?
set -e
[[ $rc3 != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (build/extra/note.txt)' build/logs/SNAP3.out
rm -rf build/extra
printf 'ok review-shell-untracked-build\n'
# review-shell-nested-build-repo: a nested repo directory and a symlink under build/scratch do not break the state snapshot.
mkdir -p build/scratch/qc-smoke/work/repo; git -C build/scratch/qc-smoke/work/repo init -q
ln -s /nonexistent build/scratch/qc-smoke/link
agent-opencode NEST1 --role review hello >/dev/null 2>"$T/nest.err"
! grep -q 'cannot record worktree state' "$T/nest.err"
grep -qx 'VERDICT: FIX' build/logs/NEST1.out
rm -rf build/scratch/qc-smoke
printf 'ok review-shell-nested-build-repo\n'
# review-shell-status75: a reviewer that modifies files and exits 75 still ends as NO VERDICT.
set +e
FAKE_CASE=write75 agent-opencode S75 --role review hello >/dev/null 2>&1; rc75=$?
set -e
[[ $rc75 != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (reviewer-wrote.txt)' build/logs/S75.out
rm -f reviewer-wrote.txt
printf 'ok review-shell-status75\n'
# review-shell-commit: a reviewer that commits a tracked change ends as NO VERDICT naming HEAD.
set +e
FAKE_CASE=commit-tracked agent-opencode SCOM --role review hello >/dev/null 2>&1; rcc=$?
set -e
[[ $rcc != 0 ]]
grep -q '^NO VERDICT: reviewer modified the worktree (HEAD' build/logs/SCOM.out
git reset -q HEAD~1; git checkout -q build/tracked.txt
printf 'ok review-shell-commit\n'
# workspace-base: --base in workspace mode diffs every repo of build/tasks/<ID>.json.
W="$T/ws"; mkdir -p "$W/build/tasks"
printf '[workspace]\nrepos = ["a", "b"]\n' > "$W/.agent-kit.toml"
for r in a b; do
    git init -q -b main "$W/$r"; git -C "$W/$r" config user.name t; git -C "$W/$r" config user.email t@e.com
    printf 'base\n' > "$W/$r/f.txt"; git -C "$W/$r" add f.txt; git -C "$W/$r" commit -q -m init
done
printf 'a_changed\n' >> "$W/a/f.txt"
printf 'b_new\n' > "$W/b/new.txt"
printf '{"repos":[{"repo":"a","worktree":"%s/a"},{"repo":"b","worktree":"%s/b"}],"base":"main"}' "$W" "$W" > "$W/build/tasks/WS1.json"
cd "$W"
agent-opencode WS1-review --base main --role review "ws review" >/dev/null
grep -qx '### repo: a' build/logs/WS1-review.diff
grep -qx '### repo: b' build/logs/WS1-review.diff
grep -q '+a_changed' build/logs/WS1-review.diff
grep -qx 'new.txt' build/logs/WS1-review.diff
printf 'ok workspace-base\n'
git -C "$W/b" clean -fdq
agent-opencode WS1-review --base main --role review "ws review" >/dev/null
grep -qx '### repo: b' build/logs/WS1-review.diff
grep -A1 -x '### repo: b' build/logs/WS1-review.diff | grep -qx 'no changes'
! grep -q 'new.txt' build/logs/WS1-review.diff
git -C "$W/a" checkout -q f.txt
set +e; agent-opencode WS1-review --base main --role review "ws review" >/dev/null 2>&1; rc_ws=$?; set -e
[[ $rc_ws == 2 ]]
printf 'ok workspace-base-no-changes\n'
# review-shell-workspace-snapshot: without --base the snapshot covers every task repo, not the workspace root.
printf 'a_changed\n' >> "$W/a/f.txt"
set +e
FAKE_CASE=edit-ws agent-opencode WS1-review --role review hello >/dev/null 2>&1; rc_w=$?
set -e
[[ $rc_w != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (f.txt)' build/logs/WS1-review.out
git -C "$W/a" checkout -q f.txt
# a workspace shell review without task state fails closed
set +e; agent-opencode NOSTATE --role review hello >/dev/null 2>"$T/ns.err"; rc_ns=$?; set -e
[[ $rc_ns == 2 ]]; grep -q 'needs the task repos' "$T/ns.err"
printf 'ok review-shell-workspace-snapshot\n'
# review-workspace-git-metadata: changes to a nested repository config are detected.
cp "$W/a/.git/config" "$T/config-backup"
set +e
FAKE_CASE=metadata-ws agent-opencode WS1-review --role review hello >/dev/null 2>&1; rc_meta=$?
set -e
[[ $rc_meta != 0 ]]
grep -q 'NO VERDICT: reviewer modified the worktree (Git metadata:' build/logs/WS1-review.out
mv "$T/config-backup" "$W/a/.git/config"
printf 'ok review-workspace-git-metadata\n'
# workspace-single-repo: task state with top-level repo and worktree fields.
printf '{"repo":"a","worktree":"%s/a","base":"main"}' "$W" > "$W/build/tasks/WS2.json"
printf 'a_changed\n' >> "$W/a/f.txt"
agent-opencode WS2-review --base main --role review "ws review" >/dev/null
grep -qx '### repo: a' build/logs/WS2-review.diff
grep -q '+a_changed' build/logs/WS2-review.diff
set +e
FAKE_CASE=edit-ws agent-opencode WS2-review --role review hello >/dev/null 2>&1; rc_w2=$?
set -e
[[ $rc_w2 != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (f.txt)' build/logs/WS2-review.out
git -C "$W/a" checkout -q f.txt
printf 'ok workspace-single-repo\n'
cd "$T/repo-base"

mkdir -p "$T/spy/bin" "$T/spy/lib" "$T/empty-providers"
cp "$HERE/bin/agent-opencode" "$T/spy/bin/agent-opencode"
chmod +x "$T/spy/bin/agent-opencode"
cp "$HERE/lib/"*.py "$T/spy/lib/"
cat > "$T/spy/lib/provider.py" <<'PY'
import os, sys
open(os.path.join(os.environ['FAKE_ROOT'], 'provider-called'), 'w').write(' '.join(sys.argv[1:]))
sys.exit(99)
PY
rm -f "$T/provider-called"
EXPECT_BUILTIN=1 EXPECT_CODING=1 FAKE_CASE=empty AGENT_KIT_PROVIDERS="$T/empty-providers" \
    "$T/spy/bin/agent-opencode" FREE1 --role coding --model opencode/deepseek-v4.1-flash-free --minutes 45 "free coding prompt" >/dev/null
[[ ! -e "$T/provider-called" ]]
python3 - "$T/opencode.json" "$T/argv" "$T/agent-run.argv" "$AGENT_RUNS_DIR/FREE1.run.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert 'provider' not in c, c
assert c['permission'] == {'edit': 'allow', 'bash': 'allow', 'webfetch': 'deny', 'external_directory': 'deny'}, c['permission']
assert c['experimental']['continue_loop_on_deny'] is True
assert c['snapshot'] is False
oc_argv = open(sys.argv[2], encoding='utf-8').read().splitlines()
assert oc_argv[oc_argv.index('--model') + 1] == 'opencode/deepseek-v4.1-flash-free', oc_argv
args = open(sys.argv[3], 'rb').read().decode().split('\0')[:-1]
head = args[:args.index('--')]
assert '--jail' in head, head
assert head[head.index('--role') + 1] == 'coding', head
assert head[head.index('--model') + 1] == 'opencode/deepseek-v4.1-flash-free', head
assert head[head.index('--provider') + 1] == 'opencode', head
assert head[head.index('--minutes') + 1] == '45', head
run = json.load(open(sys.argv[4]))
assert run['model'] == 'opencode/deepseek-v4.1-flash-free', run
assert run['provider'] == 'opencode', run
assert run['role'] == 'coding', run
assert run['capMinutes'] == 45, run
PY
# Resume / fix-round carries model, provider, role, and cap without calling provider.py.
EXPECT_BUILTIN=1 EXPECT_CODING=1 FAKE_CASE=empty AGENT_KIT_PROVIDERS="$T/empty-providers" \
    "$T/spy/bin/agent-opencode" FREE1 --resume last "resume free coding" >/dev/null
[[ ! -e "$T/provider-called" ]]
python3 - "$T/opencode.json" "$T/argv" "$T/agent-run.argv" "$AGENT_RUNS_DIR/FREE1.run.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert 'provider' not in c, c
oc_argv = open(sys.argv[2], encoding='utf-8').read().splitlines()
assert oc_argv[oc_argv.index('--model') + 1] == 'opencode/deepseek-v4.1-flash-free', oc_argv
assert oc_argv[oc_argv.index('--session') + 1] == 'ses_test', oc_argv
args = open(sys.argv[3], 'rb').read().decode().split('\0')[:-1]
head = args[:args.index('--')]
assert '--jail' in head and '--append' in head, head
assert head[head.index('--model') + 1] == 'opencode/deepseek-v4.1-flash-free', head
assert head[head.index('--provider') + 1] == 'opencode', head
run = json.load(open(sys.argv[4]))
assert run['model'] == 'opencode/deepseek-v4.1-flash-free', run
assert run['provider'] == 'opencode', run
assert run['role'] == 'coding', run
assert run['capMinutes'] == 45, run
PY
EXPECT_BUILTIN=1 EXPECT_CODING=1 FAKE_CASE=empty AGENT_KIT_PROVIDERS="$T/empty-providers" \
    "$T/spy/bin/agent-opencode" FREE1 --resume last --minutes 60 "fix round prompt" >/dev/null
[[ ! -e "$T/provider-called" ]]
python3 - "$T/argv" "$AGENT_RUNS_DIR/FREE1.run.json" <<'PY'
import json, sys
oc_argv = open(sys.argv[1], encoding='utf-8').read().splitlines()
assert oc_argv[oc_argv.index('--model') + 1] == 'opencode/deepseek-v4.1-flash-free', oc_argv
assert oc_argv[oc_argv.index('--session') + 1] == 'ses_test', oc_argv
run = json.load(open(sys.argv[2]))
assert run['model'] == 'opencode/deepseek-v4.1-flash-free', run
assert run['provider'] == 'opencode', run
assert run['capMinutes'] == 60, run
PY
EXPECT_BUILTIN=1 FAKE_CASE=empty AGENT_KIT_PROVIDERS="$T/empty-providers" \
    "$T/spy/bin/agent-opencode" FREERES --role research --model opencode/deepseek-v4.1-flash-free "free research" >/dev/null
[[ ! -e "$T/provider-called" ]]
python3 - "$T/opencode.json" "$T/agent-run.argv" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert 'provider' not in c, c
assert c['permission'] == {'edit': 'deny', 'bash': 'deny', 'webfetch': 'deny', 'external_directory': 'deny'}, c['permission']
args = open(sys.argv[2], 'rb').read().decode().split('\0')[:-1]
assert '--jail' not in args[:args.index('--')], args
PY
for bad_case in '--model deploy/x' '--model foo' '--model opencode/' '--model opencode/x --provider deploycom' '--provider deploycom --model opencode/x'; do
    rm -f "$T/started"
    set +e
    # shellcheck disable=SC2086
    agent-opencode BADMODEL $bad_case hello >"$T/badmodel.err" 2>&1
    rc_bad=$?
    set -e
    [[ $rc_bad == 2 ]]
    grep -q '^agent-opencode:' "$T/badmodel.err"
    [[ ! -e "$T/started" ]]
done
printf 'ok opencode-builtin-model\n'
# opencode-go/<id> is accepted by the model gate; a space or other prefix is not
GO_ERR=$("$HERE/bin/agent-opencode" GO1 --model opencode-go/deepseek-v4.1-flash --model "opencode-go/a b" x 2>&1 >/dev/null) || true
[[ "$GO_ERR" == *"or opencode-go/<id>"* ]]
GO_ERR=$("$HERE/bin/agent-opencode" GO1 --model other/x x 2>&1 >/dev/null) || true
[[ "$GO_ERR" == *"invalid --model other/x"* ]]
mkdir -p "$HOME/.local/share/opencode"
printf '%s\n' '{"opencode-go":{"type":"api","key":"SECRET_GO_KEY"},"other":{"key":"SECRET_OTHER_KEY"}}' > "$HOME/.local/share/opencode/auth.json"
chmod 600 "$HOME/.local/share/opencode/auth.json"
EXPECT_BUILTIN=1 EXPECT_OPENCODE_GO=1 FAKE_CASE=empty agent-opencode GOKEY --role coding --model opencode-go/deepseek-v4.1-flash "go prompt" >/dev/null
! grep -R 'SECRET_GO_KEY\|SECRET_OTHER_KEY' "$T/argv" "$T/prompt" "$T/agent-run.argv" "$AGENT_RUNS_DIR"
[[ ! -e "$T/repo/build/scratch/GOKEY/opencode/data/opencode/auth.json" ]]
rm -f "$HOME/.local/share/opencode/auth.json"
rm -f "$T/started"
GO_STATUS=0
GO_ERR=$(agent-opencode GOMISSING --model opencode-go/deepseek-v4.1-flash x 2>&1) || GO_STATUS=$?
[[ "$GO_STATUS" == 2 && "$GO_ERR" == *'no opencode-go credential in ~/.local/share/opencode/auth.json (run opencode auth login)'* ]]
[[ ! -e "$T/started" ]]
printf '%s\n' '{"other":{"key":"SECRET_OTHER_KEY"}}' > "$HOME/.local/share/opencode/auth.json"
GO_STATUS=0
GO_ERR=$(agent-opencode GONOENTRY --model opencode-go/deepseek-v4.1-flash x 2>&1) || GO_STATUS=$?
[[ "$GO_STATUS" == 2 && "$GO_ERR" == *'no opencode-go credential in ~/.local/share/opencode/auth.json (run opencode auth login)'* ]]
rm -f "$HOME/.local/share/opencode/auth.json"
printf 'ok opencode-go-model-gate\n'

if command -v opencode >/dev/null 2>&1 && [[ -f "$HOME/.config/agent-kit/providers/deploycom.json" ]]; then :; else echo 'real smoke skipped: opencode or deploycom profile missing'; fi
