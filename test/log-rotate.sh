#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Shell tests for log rotation in agent-run. Usage: bash test/log-rotate.sh
export AGENT_NOTIFY=0  # tests never fire real desktop notifications or sounds
export AGENT_KIT_NO_ADDENDUM=1  # launchers skip the registry prompt addendum (tested in test/addendum.sh)
export AGENT_AGY_NO_MODEL_CHECK=1
export AGENT_NOTIFY_CHILD_TIMEOUT=0.2
export AGENT_RUN_WATCHDOG_INTERVAL=0.05
export AGENT_RUN_NETWATCH_INTERVAL=0.02
# Python's locale coercion injects LC_CTYPE when LANG is unset, which would make the netcheck env test depend on
# the caller's shell; pin a locale so the scrubbed environment is the same everywhere.
export LANG="${LANG:-C.UTF-8}"
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export AGENT_AGY_ACCOUNTS_DIR="$T/no-agy-accounts"  # never see the host's real extra agy accounts
export AGENT_RUNS_DIR="$T/runs"
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }

REPO="$(cd "$T" && mkdir repo && cd repo && git init -q && pwd -P)"
mkdir -p "$REPO/build/logs"
cd "$REPO" || exit 1

# Case 1: fresh run with no previous log: only <ID>.log exists afterwards
agent-run C1 -- sh -c 'echo run-1' >/dev/null
ok "fresh run: C1.log exists" "$(<"$REPO/build/logs/C1.log")" "run-1"
shopt -s nullglob
c1_rotated=("$REPO/build/logs/C1."*.log)
shopt -u nullglob
ok "fresh run: only C1.log exists" "${#c1_rotated[@]}" "0"

# Case 2: second fresh run: <ID>.1.log holds first run text, <ID>.log holds second text
agent-run C1 -- sh -c 'echo run-2' >/dev/null
ok "second fresh run: C1.1.log holds first text" "$(<"$REPO/build/logs/C1.1.log")" "run-1"
ok "second fresh run: C1.log holds second text" "$(<"$REPO/build/logs/C1.log")" "run-2"
ok "second fresh run: no C1.2.log" "$([[ -e "$REPO/build/logs/C1.2.log" ]] && echo yes || echo no)" "no"

# Case 3: third fresh run: <ID>.2.log holds second run text, <ID>.1.log unchanged
agent-run C1 -- sh -c 'echo run-3' >/dev/null
ok "third fresh run: C1.1.log unchanged" "$(<"$REPO/build/logs/C1.1.log")" "run-1"
ok "third fresh run: C1.2.log holds second text" "$(<"$REPO/build/logs/C1.2.log")" "run-2"
ok "third fresh run: C1.log holds third text" "$(<"$REPO/build/logs/C1.log")" "run-3"
ok "third fresh run: no C1.3.log" "$([[ -e "$REPO/build/logs/C1.3.log" ]] && echo yes || echo no)" "no"

# Case 4: <ID>.1.log pre-existing as unrelated file while <ID>.2.log is free:
# old log goes to <ID>.2.log, unrelated file is byte-identical
agent-run C2 -- sh -c 'echo c2-first' >/dev/null
printf 'unrelated pre-existing file\n' > "$REPO/build/logs/C2.1.log"
c2_unrelated_before=$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$REPO/build/logs/C2.1.log")
agent-run C2 -- sh -c 'echo c2-second' >/dev/null
c2_unrelated_after=$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$REPO/build/logs/C2.1.log")
ok "unrelated C2.1.log is byte-identical" "$c2_unrelated_after" "$c2_unrelated_before"
ok "old log moved to C2.2.log" "$(<"$REPO/build/logs/C2.2.log")" "c2-first"
ok "new log is in C2.log" "$(<"$REPO/build/logs/C2.log")" "c2-second"
ok "no C2.3.log" "$([[ -e "$REPO/build/logs/C2.3.log" ]] && echo yes || echo no)" "no"

# Case 5: empty previous log: no <ID>.<n>.log created
: > "$REPO/build/logs/C3.log"
agent-run C3 -- sh -c 'echo c3-fresh' >/dev/null
ok "empty previous: C3.log created" "$(<"$REPO/build/logs/C3.log")" "c3-fresh"
shopt -s nullglob
c3_rotated=("$REPO/build/logs/C3."*.log)
shopt -u nullglob
ok "empty previous: no C3.<n>.log created" "${#c3_rotated[@]}" "0"

# Case 6: previous <ID>.log is a symlink to file outside build/logs:
# target is unchanged and no <ID>.<n>.log is created
printf 'outside-target-data\n' > "$T/outside-target.txt"
outside_before=$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/outside-target.txt")
ln -s "$T/outside-target.txt" "$REPO/build/logs/C4.log"
agent-run C4 -- sh -c 'echo c4-fresh' >/dev/null
outside_after=$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/outside-target.txt")
ok "symlink target is unchanged" "$outside_after" "$outside_before"
ok "symlink: C4.log has fresh text" "$(<"$REPO/build/logs/C4.log")" "c4-fresh"
ok "symlink: C4.log is not a symlink" "$(python3 -c 'import os,sys;print(os.path.islink(sys.argv[1]))' "$REPO/build/logs/C4.log")" "False"
shopt -s nullglob
c4_rotated=("$REPO/build/logs/C4."*.log)
shopt -u nullglob
ok "symlink previous: no C4.<n>.log created" "${#c4_rotated[@]}" "0"

# Case 7: --append run after a fresh run: no rotation, <ID>.log contains both texts and resume marker
agent-run C5 -- sh -c 'echo c5-initial' >/dev/null
agent-run C5 --append -- sh -c 'echo c5-appended' >/dev/null
shopt -s nullglob
c5_rotated=("$REPO/build/logs/C5."*.log)
shopt -u nullglob
ok "append run: no C5.<n>.log created" "${#c5_rotated[@]}" "0"
ok "append run: C5.log contains initial text" "$(grep -c 'c5-initial' "$REPO/build/logs/C5.log")" "1"
ok "append run: C5.log contains resume marker" "$(grep -c -- '--- agent-run resume ' "$REPO/build/logs/C5.log")" "1"
ok "append run: C5.log contains appended text" "$(grep -c 'c5-appended' "$REPO/build/logs/C5.log")" "1"

[[ "$FAIL" -eq 0 ]] || exit 1
