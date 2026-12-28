#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
set -uo pipefail
SOURCE=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$SOURCE/build"
T=$(mktemp -d "$SOURCE/build/jail-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_NO_ADDENDUM=1
export XDG_CACHE_HOME="$HOME/.cache" XDG_RUNTIME_DIR="$T/runtime"
mkdir -p "$HOME/.ssh/exposed" "$HOME/.config/gh" "$HOME/.config/agent-kit/providers" "$HOME/.config/agent-kit/agy-accounts" "$HOME/.npm" "$HOME/.gradle/caches" "$HOME/.cache/pip" "$T/runtime" "$T/repo" "$T/bin" "$AGENT_RUNS_DIR"
printf secret > "$HOME/.ssh/exposed/key"
printf secret > "$HOME/.config/agent-kit/providers/example.json"
printf secret > "$HOME/.config/agent-kit/agy-accounts/example.json"
printf host > "$HOME/.npm/host-cache"
printf host > "$HOME/.gradle/caches/host-cache"
printf other > "$AGENT_RUNS_DIR/other.run.json"
printf secret > "$HOME/.ssh/id_x"
printf secret > "$HOME/.config/gh/hosts.yml"
cd "$T/repo" || exit 1
git init -q
git config user.email test@example.com
git config user.name test
printf initial > tracked
git add tracked
git commit -qm initial
export SOURCE T
failures=0
check() { if "$@"; then echo "ok $name"; else echo "not ok $name"; failures=$((failures + 1)); fi; }
cat > "$T/bin/bwrap" <<'EOF'
#!/bin/sh
echo fake-bwrap-failure >&2
exit 1
EOF
chmod +x "$T/bin/bwrap"
mkdir -p "$T/success"
printf '#!/bin/sh\nexit 0\n' > "$T/success/bwrap"
chmod +x "$T/success/bwrap"
mode_test() {
    PATH="$T/bin:$PATH" AGENT_KIT_JAIL=off "$SOURCE/bin/agent-run" modeoff --jail -- /bin/sh -c 'echo off > modeoff' >"$T/out" 2>&1 || return 1
    [[ -f modeoff ]] || return 1
    PATH="$T/bin:$PATH" AGENT_KIT_JAIL=require "$SOURCE/bin/agent-run" modereq --jail -- /bin/true >"$T/out" 2>&1; [[ $? == 2 ]] || return 1
    PATH="$T/bin:$PATH" AGENT_KIT_JAIL=auto "$SOURCE/bin/agent-run" modeauto --jail -- /bin/sh -c 'echo auto > modeauto' >"$T/out" 2>&1 || return 1
    grep -q 'agent-run: jail unavailable: fake-bwrap-failure' "$T/out" && [[ -f modeauto ]] || return 1
    PATH="$T/bin:$PATH" AGENT_KIT_JAIL=require "$SOURCE/bin/agent-run" modenone -- /bin/true >"$T/out" 2>&1 || return 1
    PATH="$T/success:$PATH" AGENT_KIT_JAIL=require "$SOURCE/bin/agent-run" modeon --jail -- /bin/true >"$T/out" 2>&1 || return 1
    python3 - "$AGENT_RUNS_DIR" <<'PY'
import json,os,sys
runs=sys.argv[1]
def read(name): return json.load(open(os.path.join(runs,name+'.run.json')))
assert 'jail' not in read('modenone') and 'jailReason' not in read('modenone')
assert (read('modeoff')['jail'],read('modeoff')['jailReason']) == (False,'off')
assert (read('modeauto')['jail'],read('modeauto')['jailReason']) == (False,'unavailable: fake-bwrap-failure')
assert (read('modeon')['jail'],read('modeon')['jailReason']) == (True,'on')
PY
}
name=jail-mode; check mode_test
refuse_test() {
    for flag in danger-full-access --yolo --dangerously-bypass-approvals-and-sandbox 'sandbox_mode="danger-full-access"' --sandbox=full; do
        PATH="$T/bin:$PATH" AGENT_KIT_JAIL=off "$SOURCE/bin/agent-run" refuse --launcher agent-codex -- /bin/true "$flag" >"$T/out" 2>&1
        [[ $? == 2 ]] && grep -q 'refusing full-access worker without jail' "$T/out" || return 1
    done
    PATH="$T/bin:$PATH" AGENT_KIT_JAIL=off "$SOURCE/bin/agent-run" refuse -- /bin/true --sandbox full >"$T/out" 2>&1
    [[ $? == 2 ]] || return 1
    PATH="$T/bin:$PATH" AGENT_KIT_JAIL=off "$SOURCE/bin/agent-run" qwenyolo --launcher agent-qwen -- /bin/true --yolo --sandbox sandbox-exec >"$T/out" 2>&1
}
name=jail-refuse-full-unjailed; check refuse_test
config_test() {
    printf '[sandbox]\njail = "bad"\n' > .agent-kit.toml
    python3 "$SOURCE/lib/config.py" sandbox.jail >"$T/out" 2>&1; [[ $? == 2 ]] || return 1
    printf '[sandbox]\njail_rw = ["relative"]\n' > .agent-kit.toml
    python3 "$SOURCE/lib/config.py" sandbox.jail >"$T/out" 2>&1; local result=$?
    [[ $result == 2 ]] || return 1
    printf '[sandbox]\njail_hide = ["~/../../etc"]\n' > .agent-kit.toml
    python3 "$SOURCE/lib/config.py" sandbox.jail >"$T/out" 2>&1; [[ $? == 2 ]] || return 1
    printf '[sandbox]\njail_hide = ["~/missing"]\n' > .agent-kit.toml
    python3 "$SOURCE/lib/config.py" sandbox.jail >"$T/out" 2>&1; [[ $? == 2 ]] || return 1
    "$SOURCE/bin/agent-run" --jail-probe >"$T/out" 2>&1; [[ $? == 2 ]] || return 1
    printf '[sandbox]\njail = "require"\n' > .agent-kit.toml
    [[ $(cd "$HOME" && env -u AGENT_KIT_JAIL python3 "$SOURCE/lib/jail.py" mode --root "$T/repo") == require ]] || return 1
    rm -f .agent-kit.toml
    python3 - "$SOURCE" "$T/repo" "$AGENT_RUNS_DIR" "$HOME" <<'PYARGV'
import json,os,subprocess,sys
source,root,runs,home=sys.argv[1:]
args=json.loads(subprocess.check_output([sys.executable,source+'/lib/jail.py','argv','--root',root,'--runs',runs,'--launcher','agent-codex','--extra-rw',home]))
def index(*parts):
    return next(i for i in range(len(args)) if args[i:i+len(parts)] == list(parts))
assert index('--bind',home,home) < index('--tmpfs',home+'/.ssh')
assert index('--bind',root,root) < index('--ro-bind',root+'/.git',root+'/.git')
assert not any(args[i:i+3] == ['--bind',runs,runs] for i in range(len(args)))
assert index('--tmpfs',home+'/.config/agent-kit/providers') > index('--bind',home,home)
assert index('--ro-bind',runs,runs) < index('--bind',runs+'/tmp/jail-probe',runs+'/tmp/jail-probe')
assert index('--ro-bind',home+'/.npm',home+'/.npm') < index('--bind',home+'/.cache/agent-kit-jail/npm',home+'/.npm')
assert '--unshare-net' not in args
PYARGV
}
name=jail-config-validate; check config_test
claude_mount_test() {
    mkdir -p "$HOME/.claude/projects/example/memory" "$HOME/.claude/session-env" "$HOME/.config/claude-accounts"
    mkdir -p "$HOME/.claude/projects/linked" "$HOME/memory-target"
    ln -s "$HOME/memory-target" "$HOME/.claude/projects/linked/memory"
    printf secret > "$HOME/.claude.json"
    printf secret > "$HOME/.claude/.credentials.json"
    python3 - "$SOURCE" "$T/repo" "$AGENT_RUNS_DIR" "$HOME" <<'PYCLAUDE'
import json,os,subprocess,sys
source,root,runs,home=sys.argv[1:]
def argv(launcher): return json.loads(subprocess.check_output([sys.executable,source+'/lib/jail.py','argv','--root',root,'--runs',runs,'--launcher',launcher,'--extra-rw',home]))
def idx(a,*p): return next(i for i in range(len(a)) if a[i:i+len(p)]==list(p))
a=argv('agent-claude'); c=home+'/.claude'; projects=c+'/projects'
import re
slug=re.sub(r'[^A-Za-z0-9]', '-', os.path.realpath(root)); project=projects+'/'+slug; memory=project+'/memory'
assert idx(a,'--ro-bind',c,c) < idx(a,'--bind',project,project) < idx(a,'--ro-bind',memory,memory)
assert not any(a[i:i+3] == ['--bind',projects,projects] for i in range(len(a)))
config_copy=runs+'/tmp/jail-probe/claude.json'
assert idx(a,'--bind',config_copy,home+'/.claude.json')
assert os.stat(config_copy).st_mode & 0o777 == 0o600
assert not any(a[i:i+3] == ['--bind',home+'/.claude.json',home+'/.claude.json'] for i in range(len(a)))
for p in (c+'/.credentials.json',c+'/session-env'): assert idx(a,'--bind',p,p)
assert idx(a,'--tmpfs',home+'/.config/claude-accounts')
# A symlinked memory or project directory is refused: a skipped bind would leave it replaceable in the jail.
def refused(message):
    r=subprocess.run([sys.executable,source+'/lib/jail.py','argv','--root',root,'--runs',runs,'--launcher','agent-claude','--extra-rw',home],capture_output=True,text=True)
    assert r.returncode==2 and message in r.stderr, (r.returncode, r.stderr)
os.rmdir(memory); os.symlink(home+'/memory-target', memory)
refused('Claude memory directory is a symlink')
os.unlink(memory); os.rmdir(project); os.symlink(projects+'/linked', project)
refused('Claude project directory is a symlink')
b=argv('agent-codex')
for p in (home+'/.claude.json',c+'/.credentials.json'): assert idx(b,'--ro-bind','/dev/null',p)
assert '--tmpfs' in a and '/tmp' in a
PYCLAUDE
}
name=jail-claude-mounts; check claude_mount_test
agy_mount_config_test() {
    local accounts="$HOME/.config/agent-kit/agy-accounts"
    mkdir -p "$accounts/one" "$accounts/two" "$HOME/.gemini/antigravity-cli"
    AGENT_KIT_JAIL_AGY_HOME="$T" python3 "$SOURCE/lib/jail.py" argv --root "$T/repo" --runs "$AGENT_RUNS_DIR" --launcher agent-agy >"$T/out" 2>&1
    [[ $? == 2 ]] || return 1
    AGENT_KIT_JAIL_AGY_HOME="$T" python3 "$SOURCE/lib/jail.py" argv --root "$T/repo" --runs "$AGENT_RUNS_DIR" --launcher agent-codex >"$T/out" 2>&1 || return 1
    AGENT_KIT_JAIL_AGY_HOME="$accounts/one" python3 - "$SOURCE" "$T/repo" "$AGENT_RUNS_DIR" "$accounts" "$HOME" <<'PYAGYMOUNT'
import json, subprocess, sys
source, root, runs, accounts, home = sys.argv[1:]
a = json.loads(subprocess.check_output([sys.executable, source+'/lib/jail.py', 'argv', '--root', root, '--runs', runs, '--launcher', 'agent-agy']))
def idx(*p): return next(i for i in range(len(a)) if a[i:i+len(p)] == list(p))
assert idx('--tmpfs', accounts) < idx('--bind', accounts+'/one', accounts+'/one')
assert idx('--tmpfs', home+'/.gemini/antigravity-cli')
PYAGYMOUNT
}
name=jail-agy-mount-config; check agy_mount_config_test
reason=$(python3 "$SOURCE/lib/jail.py" probe 2>&1); probe_status=$?
if [[ $probe_status != 0 ]]; then
    for name in jail-write-root jail-write-outside jail-secrets-hidden jail-git-hooks-ro jail-tmp-and-socket jail-kill jail-reexposure jail-provider-socket jail-private-caches jail-runs-readonly jail-agy-account; do echo "skip $name: $reason"; done
else
    python3 -c 'import os,socket; s=socket.socket(socket.AF_UNIX); s.bind(os.environ["XDG_RUNTIME_DIR"]+"/docker.sock")' || exit 1
    jailed() {
        python3 - "$SOURCE" "$T/repo" "$AGENT_RUNS_DIR" "$@" <<'PY'
import json,os,subprocess,sys
source,root,runs,*command=sys.argv[1:]
prefix=json.loads(subprocess.check_output([sys.executable,source+'/lib/jail.py','argv','--root',root,'--runs',runs,'--launcher','agent-codex']))
os.execvp(prefix[0],prefix+['--']+command)
PY
    }
    agy_mount_test() {
        local accounts="$HOME/.config/agent-kit/agy-accounts"
        printf secret > "$accounts/two/secret"
        printf secret > "$HOME/.gemini/antigravity-cli/secret"
        AGENT_KIT_JAIL_AGY_HOME="$accounts/one" python3 - "$SOURCE" "$T/repo" "$AGENT_RUNS_DIR" "$accounts" "$HOME" <<'PYAGYRUN'
import json, os, subprocess, sys
source, root, runs, accounts, home = sys.argv[1:]
a = json.loads(subprocess.check_output([sys.executable, source+'/lib/jail.py', 'argv', '--root', root, '--runs', runs, '--launcher', 'agent-agy']))
os.execvp(a[0], a+['--', '/bin/sh', '-c', 'echo ok > "$1/one/written" && test ! -e "$1/two/secret" && test ! -e "$2/.gemini/antigravity-cli/secret"', 'sh', accounts, home])
PYAGYRUN
        [[ $? == 0 && -f "$accounts/one/written" ]]
    }
    name=jail-agy-account; check agy_mount_test
    root_test() { jailed /bin/sh -c 'echo yes > root-write' && [[ -f root-write ]]; }
    name=jail-write-root; check root_test
    # Check the host view too, so a private mount cannot hide an outside write.
    outside_test() { jailed /bin/sh -c 'echo bad > "$HOME/x"; echo bad > /home/.ak-jail-probe' 2>/dev/null; [[ ! -e "$HOME/x" && ! -e /home/.ak-jail-probe ]]; }
    name=jail-write-outside; check outside_test
    secrets_test() { [[ -s "$HOME/.ssh/id_x" && -s "$HOME/.config/gh/hosts.yml" ]] && jailed /bin/sh -c 'test ! -s "$HOME/.ssh/id_x" && test ! -s "$HOME/.config/gh/hosts.yml"'; }
    name=jail-secrets-hidden; check secrets_test
    git_test() {
        printf modified >> tracked
        jailed /bin/sh -c '! (echo bad > .git/hooks/pre-commit) && ! (echo bad > .git/config) && ! (echo bad > .git/HEAD) && ! (echo bad > .git/refs/heads/injected) && ! (echo bad > .git/objects/injected) && git status --porcelain | grep -q " M tracked" && git diff -- tracked >/dev/null && git log -1 >/dev/null'
    }
    name=jail-git-hooks-ro; check git_test
    reexposure_test() {
        printf '[sandbox]\njail_rw = ["%s/.ssh/exposed"]\n' "$HOME" > .agent-kit.toml
        jailed /bin/sh -c 'test ! -s "$HOME/.ssh/exposed/key"'; local result=$?
        rm -f .agent-kit.toml
        return "$result"
    }
    name=jail-reexposure; check reexposure_test
    provider_test() {
        [[ -s "$HOME/.config/agent-kit/providers/example.json" && -S "$XDG_RUNTIME_DIR/docker.sock" ]] || return 1
        jailed /bin/sh -c 'test ! -s "$HOME/.config/agent-kit/providers/example.json" && test ! -s "$HOME/.config/agent-kit/agy-accounts/example.json" && test ! -S "$XDG_RUNTIME_DIR/docker.sock" && test ! -S /run/docker.sock && test ! -S /var/run/docker.sock'
    }
    name=jail-provider-socket; check provider_test
    cache_test() {
        jailed /bin/sh -c 'test ! -e "$HOME/.npm/host-cache" && test ! -e "$HOME/.gradle/caches/host-cache" && echo jail > "$npm_config_cache/host-cache" && echo jail > "$GRADLE_USER_HOME/host-cache" && echo jail > "$PIP_CACHE_DIR/test"' || return 1
        [[ $(cat "$HOME/.npm/host-cache") == host && $(cat "$HOME/.gradle/caches/host-cache") == host ]]
    }
    name=jail-private-caches; check cache_test
    runs_test() {
        python3 -c 'import json,os; json.dump({"cwd":os.getcwd()}, open(os.environ["AGENT_RUNS_DIR"]+"/jail-callback.run.json","w"))'
        jailed /bin/sh -c '! (echo bad > "$AGENT_RUNS_DIR/other.run.json") && ! (echo bad > "$AGENT_RUNS_DIR/new.run.json") && ! (echo bad > "$AGENT_RUNS_DIR/jail-callback.run.json")' || return 1
        jailed "$SOURCE/bin/agent-ask" jail-callback --no-wait 'test question' >/dev/null || return 1
        [[ $(cat "$AGENT_RUNS_DIR/other.run.json") == other && $(cat build/logs/jail-callback.ask) == 'test question' ]]
    }
    name=jail-runs-readonly; check runs_test
    name=jail-tmp-and-socket; check jailed python3 -c 'import os,socket; open(os.path.join(os.environ["TMPDIR"],"test"),"w").close(); s=socket.socket(); s.bind(("127.0.0.1",0))'
    kill_test() {
        AGENT_RUN_TEST_CAP_SECONDS=3 "$SOURCE/bin/agent-run" killtest --jail -- /bin/sh -c '(sleep 5; echo survived > survivor) & echo $! > child.pid; wait' >"$T/out" 2>&1 || :
        [[ -f child.pid ]] || return 1
        sleep 4
        [[ ! -e survivor ]] || return 1
        python3 - "$AGENT_RUNS_DIR/killtest.run.json" <<'PYREG'
import json,sys
record=json.load(open(sys.argv[1])); assert record['jail'] is True and record['jailReason']=='on'
PYREG
        [[ $? == 0 ]] || return 1
        "$SOURCE/bin/agent-run" stoptest --jail -- /bin/sh -c '(sleep 5; echo survived > stop-survivor) & echo $! > stop-child.pid; wait' >"$T/stop.out" 2>&1 &
        local runner=$! attempts=0
        while [[ ! -f stop-child.pid || ! -f "$AGENT_RUNS_DIR/stoptest.run.json" ]]; do
            sleep 0.1; attempts=$((attempts + 1))
            if [[ $attempts -ge 50 ]]; then kill "$runner" 2>/dev/null; wait "$runner" 2>/dev/null; return 1; fi
        done
        "$SOURCE/bin/agent-stop" stoptest >"$T/stop-command.out" 2>&1 || return 1
        wait "$runner" 2>/dev/null || :
        sleep 5
        [[ ! -e stop-survivor ]]
    }
    name=jail-kill; check kill_test
fi
[[ $failures == 0 ]]
