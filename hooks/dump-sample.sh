#!/usr/bin/env bash
# Temporary hook: saves the raw hook payload so field names can be read, not guessed. Usage: dump-sample.sh <Event>
# Never prints, never blocks, always exits 0.
d="${AGENT_RUNS_DIR:-$HOME/.agent-runs}"
mkdir -p "$d" 2>/dev/null
cat >"$d/hook-sample-${1:-unknown}.json" 2>/dev/null
exit 0
