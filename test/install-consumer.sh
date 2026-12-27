#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/install-consumer.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
REAL_HOME=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || true)
UV=${AGENT_KIT_UV:-$(command -v uv || true)}
if [[ -z $UV && -n $REAL_HOME && -x $REAL_HOME/.local/bin/uv ]]; then UV=$REAL_HOME/.local/bin/uv; fi
[[ -n $UV ]] || {
    echo 'FAIL install consumer: uv unavailable'; exit 1
}
export HOME="$T/home" CODEX_HOME="$T/home/.codex"
export AGENT_KIT_HOME="$T/kit" AGENT_KIT_BIN_DIR="$T/bin" AGENT_KIT_UV="$UV"
mkdir -p "$HOME" "$T/project"
git -C "$T/project" init -q || exit 1
bash "$HERE/install.sh" --venv-from "$HERE/.venv" >"$T/install.log" 2>&1 || {
    cat "$T/install.log"; exit 1
}
(cd "$T/project" && AGENT_KIT_DOCTOR_FETCH=0 "$T/bin/agent-kit" doctor >"$T/doctor.log" 2>&1) || true
if grep -q '^ok installed bin matches checkout' "$T/doctor.log" && ! grep -q 'WARN installed bin copies' "$T/doctor.log"; then
    echo 'ok install consumer: doctor accepts installed wrappers'
    exit 0
fi
cat "$T/doctor.log"
echo 'FAIL install consumer: doctor reports wrapper drift'
exit 1
