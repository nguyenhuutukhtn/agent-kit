#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Backward-compat: every installed command matches its checkout bin/ counterpart for a safe invocation.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/install-compat.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
REAL_HOME=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || true)
HOST_UV="${AGENT_KIT_UV:-$(command -v uv || true)}"
if [[ -z $HOST_UV && -x "$HOME/.local/bin/uv" ]]; then HOST_UV="$HOME/.local/bin/uv"; fi
if [[ -z $HOST_UV && -n $REAL_HOME && -x "$REAL_HOME/.local/bin/uv" ]]; then HOST_UV="$REAL_HOME/.local/bin/uv"; fi
if [[ -z $HOST_UV ]]; then
    echo 'FAIL install-compat: uv unavailable'; exit 1
fi
HOST_UV_CACHE="${UV_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/uv}"
if [[ -d $HOST_UV_CACHE ]] && ! python3 -c 'import os, sys; p = sys.argv[1]; sys.exit(0 if os.access(p, os.W_OK) and not (os.statvfs(p).f_flag & os.ST_RDONLY) else 1)' "$HOST_UV_CACHE"; then
    cp -R "$HOST_UV_CACHE" "$T/uv-cache"
    HOST_UV_CACHE="$T/uv-cache"
    chmod -R u+w "$HOST_UV_CACHE"
fi
if [[ -d $HOST_UV_CACHE ]]; then export UV_CACHE_DIR="$HOST_UV_CACHE"; fi
export HOME="$T/home" CODEX_HOME="$T/home/.codex"
export AGENT_KIT_HOME="$HOME/.local/share/agent-kit" AGENT_KIT_BIN_DIR="$HOME/.local/bin" AGENT_KIT_UV="$HOST_UV"
export AGENT_RUNS_DIR="$T/runs" AGENT_NOTIFY=0 AGENT_AGY_NO_MODEL_CHECK=1
export PATH="$AGENT_KIT_BIN_DIR:$HERE/bin:$PATH"
mkdir -p "$HOME" "$AGENT_RUNS_DIR" "$T/project"
git -C "$T/project" init -q || exit 1
bash "$HERE/install.sh" --venv-from "$HERE/.venv" >"$T/install.log" 2>&1 || {
    cat "$T/install.log"
    echo 'FAIL install-compat: install.sh'; exit 1
}

invoke_safe() { # <name> <command-path>; side-effect-free fixed invocation per command
    local name=$1 path=$2
    case $name in
        agent-agy) "$path" --help ;;
        agent-answer) "$path" ;;
        agent-ask) "$path" --help ;;
        agent-asking) "$path" ;;
        agent-brief) "$path" lint --help ;;
        agent-chain) "$path" ;;
        agent-claude) "$path" ;;
        agent-codex) "$path" ;;
        agent-deepseek) "$path" ;;
        agent-fake) "$path" --help ;;
        agent-glm) "$path" ;;
        agent-kit) "$path" config ;;
        agent-netcheck) "$path" ;;
        agent-opencode) "$path" ;;
        agent-port-stop) "$path" ;;
        agent-quota) "$path" --no-such-flag ;;
        agent-qwen) "$path" ;;
        agent-review) "$path" ;;
        agent-route) "$path" ;;
        agent-run) "$path" --jail-probe x y ;;
        agent-status) "$path" ;;
        agent-stop) "$path" 'bad/id' ;;
        agent-task) "$path" --help ;;
        agent-tell) "$path" ;;
        agent-wait) "$path" ;;
        agent-watch) "$path" ;;
        *) return 99 ;;
    esac
}

normalize_first() { # <output> <name>
    printf '%s\n' "$1" | sed -n '1p' | sed -E \
        -e 's#(^|[[:space:]])/([^[:space:]:]+/)*(agent-[A-Za-z0-9._-]+|quota\.py)(: line [0-9]+:)?#\1\3#g' \
        -e 's#: line [0-9]+:#:#g'
}

FAIL=0
fail() {
    echo "FAIL install-compat: $*"
    FAIL=1
}
cd "$T/project" || exit 1
seen=0
for checkout_cmd in "$HERE"/bin/agent-*; do
    name=${checkout_cmd##*/}
    installed_cmd="$AGENT_KIT_BIN_DIR/$name"
    seen=$((seen + 1))
    if [[ ! -f $installed_cmd || ! -x $installed_cmd ]]; then
        fail "$name missing or not executable in $AGENT_KIT_BIN_DIR"
        continue
    fi
    if [[ $name == agent-notify ]]; then
        bash -n "$installed_cmd" || fail "$name bash -n"
        bash -n "$checkout_cmd" || fail "$name checkout bash -n"
        continue
    fi
    out_installed=$(invoke_safe "$name" "$installed_cmd" 2>&1)
    rc_installed=$?
    out_checkout=$(invoke_safe "$name" "$checkout_cmd" 2>&1)
    rc_checkout=$?
    first_installed=$(normalize_first "$out_installed" "$name")
    first_checkout=$(normalize_first "$out_checkout" "$name")
    if [[ $rc_installed != "$rc_checkout" || $first_installed != "$first_checkout" ]]; then
        fail "$name exit/line: installed=($rc_installed) '$first_installed' checkout=($rc_checkout) '$first_checkout'"
    fi
done
[[ $seen -gt 0 ]] || fail 'no bin/agent-* commands found'
if [[ $FAIL -eq 0 ]]; then echo "ok install-compat: $seen commands"; fi
exit "$FAIL"
