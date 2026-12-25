#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Run all stdlib unittest tests of the agentkit package (agentkit/tests). Exit non-zero on any failure.
set -u
cd "$(dirname "$0")/.." || exit 1
export PYTHONDONTWRITEBYTECODE=1
exec python3 -m unittest discover -s agentkit/tests -t . -q
