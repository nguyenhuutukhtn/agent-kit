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
write_config() { printf '[agents]\nallowed = ["opencode"]\n' > "$1/.agent-kit.toml"; }
git -C "$T/repo" init -q; cd "$T/repo"; write_config "$T/repo"
printf '{"base_url":"https://api.deploy.com/api/v1","api_key":"SECRET_TEST_KEY","model":"fake-model"}' > "$AGENT_KIT_PROVIDERS/deploycom.json"; chmod 600 "$AGENT_KIT_PROVIDERS/deploycom.json"
cat > "$T/bin/agent-run" <<'SH'
#!/usr/bin/env bash
printf '%s\0' "$@" > "$FAKE_ROOT/agent-run.argv"
printf '%s' "${AGENT_KIT_JAIL:-}" > "$FAKE_ROOT/agent-run.jailmode"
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
    empty) ;;
    write75)
        printf 'x\n' > "$PWD/reviewer-wrote.txt"
        exit 75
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
# End-to-end review: shell default, verdict out, usage line, run.json, resume by last session.
EXPECT_BASH=allow agent-opencode SHELLON --role review hello >/dev/null
python3 - "$T/opencode.json" "$T/agent-run.argv" <<'PY'
import sys
raw = open(sys.argv[1], encoding='utf-8').read()
assert '"permission": {"edit": "deny", "bash": "allow", "webfetch": "deny", "external_directory": "deny"}' in raw, raw
args = open(sys.argv[2], 'rb').read().decode().split('\0')[:-1]
assert '--jail' in args[:args.index('--')], args
assert open(sys.argv[2][:-4] + 'jailmode').read() == 'require'
PY
printf '[review]\nshell = false\n' >> .agent-kit.toml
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
grep -qx "a:1 — fix one" build/logs/TEST.out
grep -qx "VERDICT: FIX" build/logs/TEST.out
! grep -q '^NO VERDICT:' build/logs/TEST.out
grep -q '^usage: model=fake-model provider=deploycom ' build/logs/TEST.out
python3 - "$AGENT_RUNS_DIR/TEST.run.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); assert r['provider']=='deploycom'; assert r['capMinutes']==75; assert r['usage']['requests']==1; assert r['usage']['prompt']==13; assert r['usage']['cached']==3; assert r['usage']['output']==5
PY
! grep -R 'SECRET_TEST_KEY' "$T/argv" "$T/repo/build" "$AGENT_RUNS_DIR"
agent-opencode TEST --resume last hello >/dev/null
grep -qx -- '--session' "$T/argv"; grep -qx ses_test "$T/argv"
grep -qx "VERDICT: FIX" build/logs/TEST.out
printf 'ok review-shell-resume\n'
write_config "$T/repo"
# Coding role: edit/bash allow, jail, addendum/footer, run.json role/cap, resume without addendum.
printf '[model.opencode-deploy]\nprompt_addendum = "TEST_OPENCODE_ADDENDUM"\n' > "$T/coding-models.toml"
EXPECT_CODING=1 FAKE_CASE=empty AGENT_KIT_MODELS="$T/coding-models.toml" agent-opencode CODE1 --role coding --minutes 1 "coding prompt" >/dev/null 2>"$T/coding.err"
python3 - "$T/opencode.json" "$T/agent-run.argv" "$T/prompt" "$AGENT_RUNS_DIR/CODE1.run.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert c['permission'] == {'edit': 'allow', 'bash': 'allow', 'webfetch': 'deny', 'external_directory': 'deny'}, c['permission']
args = open(sys.argv[2], 'rb').read().decode().split('\0')[:-1]
head = args[:args.index('--')]
assert '--jail' in head, head
assert head[head.index('--role') + 1] == 'coding', head
assert head[head.index('--minutes') + 1] == '1', head
prompt = open(sys.argv[3], encoding='utf-8').read()
assert prompt.startswith('coding prompt\n\nTEST_OPENCODE_ADDENDUM\n\nCheck the PM inbox'), repr(prompt)
run = json.load(open(sys.argv[4])); assert run['role'] == 'coding' and run['capMinutes'] == 1, run
PY
grep -q 'agent-opencode: addendum opencode-deploy' "$T/coding.err"
EXPECT_CODING=1 AGENT_KIT_MODELS="$T/coding-models.toml" agent-opencode CODE1 --resume last "resume coding" >/dev/null
python3 - "$T/agent-run.argv" "$T/prompt" "$AGENT_RUNS_DIR/CODE1.run.json" <<'PY'
import json, sys
args = open(sys.argv[1], 'rb').read().decode().split('\0')[:-1]
head = args[:args.index('--')]
assert '--jail' in head and '--append' in head, head
prompt = open(sys.argv[2], encoding='utf-8').read()
assert prompt.startswith('resume coding\n\nCheck the PM inbox'), repr(prompt)
assert 'TEST_OPENCODE_ADDENDUM' not in prompt, prompt
assert json.load(open(sys.argv[3]))['role'] == 'coding'
PY
printf 'ok coding-role\n'
# Provider failures and wall-clock cap pass through.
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
# Base diff and merge-base end to end against a real repository.
mkdir -p "$T/repo-base"
git -C "$T/repo-base" init -q
git -C "$T/repo-base" config user.name test
git -C "$T/repo-base" config user.email test@example.com
cd "$T/repo-base"; write_config "$T/repo-base"
git checkout -q -b main
printf 'build/\n' > .gitignore
printf 'line1\n' > a.txt
printf 'orig\n' > b.txt
git add .agent-kit.toml .gitignore a.txt b.txt
git commit -q -m base
MB_SHA=$(git rev-parse HEAD)
git checkout -q -b feat
printf 'line1\ncommitted_change\n' > a.txt
git add a.txt
git commit -q -m feat
printf 'orig\nunstaged_change\n' > b.txt
printf 'hello\n' > untracked.txt
agent-opencode BASEDIFF --base main --role review "review this change" >/dev/null
python3 - "$T/repo-base/build/logs/BASEDIFF.diff" "$T/prompt" "$T/repo-base" "$MB_SHA" <<'PY'
import sys
diff = open(sys.argv[1], encoding='utf-8').read()
prompt = open(sys.argv[2], encoding='utf-8').read()
assert '+committed_change' in diff, diff
assert '+unstaged_change' in diff, diff
assert '\nUntracked files:\nuntracked.txt\n' in diff, diff
assert sys.argv[3] + '/build/logs/BASEDIFF.diff' in prompt, prompt
assert sys.argv[4] in prompt, prompt
assert 'may run git read commands' in prompt, prompt
PY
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
printf 'ok base-diff\n'
mkdir -p "$T/installed/bin"
cp "$HERE/bin/"* "$T/installed/bin/"
chmod +x "$T/installed/bin/"*
PATH="$T/bin:$T/installed/bin:$ORIG_PATH" AGENT_KIT_LIB="$HERE/lib" "$T/installed/bin/agent-opencode" BASEINST --base main --role review "installed check" >/dev/null
grep -q '+committed_change' "$T/repo-base/build/logs/BASEINST.diff"
printf 'ok base-installed\n'
# Review shell guard: own edit ends as NO VERDICT; status 75 with an edit still writes NO VERDICT.
rm -f reviewer-wrote.txt
set +e
FAKE_CASE=write agent-opencode MODIFIED --role review hello >/dev/null 2>&1
rc_mod=$?
set -e
[[ $rc_mod != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (reviewer-wrote.txt)' build/logs/MODIFIED.out
! grep -q '^VERDICT:' build/logs/MODIFIED.out
rm -f reviewer-wrote.txt
set +e
FAKE_CASE=write75 agent-opencode S75 --role review hello >/dev/null 2>&1
rc75=$?
set -e
[[ $rc75 != 0 ]]
grep -qxF 'NO VERDICT: reviewer modified the worktree (reviewer-wrote.txt)' build/logs/S75.out
rm -f reviewer-wrote.txt
printf 'ok review-shell-guard\n'
# Workspace --base writes one section per task repo and fails when all repos are unchanged.
W="$T/ws"; mkdir -p "$W/build/tasks"
write_config "$W"; printf '[workspace]\nrepos = ["a", "b"]\n' >> "$W/.agent-kit.toml"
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
git -C "$W/b" clean -fdq
agent-opencode WS1-review --base main --role review "ws review" >/dev/null
grep -A1 -x '### repo: b' build/logs/WS1-review.diff | grep -qx 'no changes'
! grep -q 'new.txt' build/logs/WS1-review.diff
git -C "$W/a" checkout -q f.txt
set +e; agent-opencode WS1-review --base main --role review "ws review" >/dev/null 2>&1; rc_ws=$?; set -e
[[ $rc_ws == 2 ]]
printf 'ok workspace-base\n'
cd "$T/repo-base"
# Built-in model (opencode/<id>) never calls provider.py, including on resume.
mkdir -p "$T/empty-providers"
. "$HERE/test/installed-layout.sh"
fake_installed_layout "$HOME"
T_SPY_BIN=$INST_BIN T_SPY_LIB=$INST_LIB
cat > "$INST_LIB/provider.py" <<'PY'
import os, sys
open(os.path.join(os.environ['FAKE_ROOT'], 'provider-called'), 'w').write(' '.join(sys.argv[1:]))
sys.exit(99)
PY
rm -f "$T/provider-called"
EXPECT_BUILTIN=1 EXPECT_CODING=1 FAKE_CASE=empty AGENT_KIT_PROVIDERS="$T/empty-providers" \
    "$INST_BIN/agent-opencode" FREE1 --role coding --model opencode/deepseek-v4.1-flash-free --minutes 45 "free coding prompt" >/dev/null
[[ ! -e "$T/provider-called" ]]
python3 - "$T/opencode.json" "$T/argv" "$T/agent-run.argv" "$AGENT_RUNS_DIR/FREE1.run.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); assert 'provider' not in c, c
oc_argv = open(sys.argv[2], encoding='utf-8').read().splitlines()
assert oc_argv[oc_argv.index('--model') + 1] == 'opencode/deepseek-v4.1-flash-free', oc_argv
args = open(sys.argv[3], 'rb').read().decode().split('\0')[:-1]
head = args[:args.index('--')]
assert '--jail' in head and head[head.index('--provider') + 1] == 'opencode', head
run = json.load(open(sys.argv[4]))
assert run['model'] == 'opencode/deepseek-v4.1-flash-free' and run['provider'] == 'opencode', run
PY
EXPECT_BUILTIN=1 EXPECT_CODING=1 FAKE_CASE=empty AGENT_KIT_PROVIDERS="$T/empty-providers" \
    "$INST_BIN/agent-opencode" FREE1 --resume last --minutes 60 "resume free coding" >/dev/null
[[ ! -e "$T/provider-called" ]]
python3 - "$T/argv" "$AGENT_RUNS_DIR/FREE1.run.json" <<'PY'
import json, sys
oc_argv = open(sys.argv[1], encoding='utf-8').read().splitlines()
assert oc_argv[oc_argv.index('--model') + 1] == 'opencode/deepseek-v4.1-flash-free', oc_argv
assert oc_argv[oc_argv.index('--session') + 1] == 'ses_test', oc_argv
run = json.load(open(sys.argv[2]))
assert run['model'] == 'opencode/deepseek-v4.1-flash-free' and run['provider'] == 'opencode', run
assert run['capMinutes'] == 60, run
PY
printf 'ok opencode-builtin-model\n'
# opencode-go/<id> copies only that credential into scratch and removes it afterwards.
mkdir -p "$HOME/.local/share/opencode"
printf '%s\n' '{"opencode-go":{"type":"api","key":"SECRET_GO_KEY"},"other":{"key":"SECRET_OTHER_KEY"}}' > "$HOME/.local/share/opencode/auth.json"
chmod 600 "$HOME/.local/share/opencode/auth.json"
EXPECT_BUILTIN=1 EXPECT_OPENCODE_GO=1 FAKE_CASE=empty agent-opencode GOKEY --role coding --model opencode-go/deepseek-v4.1-flash "go prompt" >/dev/null
! grep -R 'SECRET_GO_KEY\|SECRET_OTHER_KEY' "$T/argv" "$T/prompt" "$T/agent-run.argv" "$AGENT_RUNS_DIR"
[[ ! -e "$T/repo/build/scratch/GOKEY/opencode/data/opencode/auth.json" ]]
rm -f "$HOME/.local/share/opencode/auth.json"
printf 'ok opencode-go-model-gate\n'
