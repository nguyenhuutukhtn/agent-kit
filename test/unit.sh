#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Run the agentkit test suite through pytest (stdlib unittest classes stay collected). Exit non-zero on any failure.
set -u
cd "$(dirname "$0")/.." || exit 1
export PYTHONDONTWRITEBYTECODE=1
unset AGENT_KIT_HOME AGENT_KIT_SOURCE
if [ -x .venv/bin/python ]; then
    py=.venv/bin/python
else
    py=python3
fi
status=0
extra=""
"$py" -c 'import xdist' >/dev/null 2>&1 && extra="-n 4"
"$py" -m pytest agentkit/tests -q -p no:cacheprovider $extra || status=$?
if [ "$status" -eq 0 ]; then
    echo OK
else
    echo FAILED
fi
exit "$status"
