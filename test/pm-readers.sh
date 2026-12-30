#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# PM readers follow an external pm.pm_dir (hub outside the repo): orient, snapshot detail, brief lint, rebase.
export AGENT_KIT_JAIL=off
# chain-lib gives the temp dir, a git repo at $T/repo (cwd) and fake agents.
. "$(dirname "$0")/chain-lib.sh"
failed=0
T_REAL=$(cd "$T" && pwd -P)
HUB="$T_REAL/hub"
mkdir -p "$HUB/tasks" "$HUB/reports" "$HUB/archive/tasks" "$HUB/archive/reports" build/reports build/logs
printf '[pm]\npm_dir = "%s"\n' "$HUB" >.agent-kit.toml
printf '## Now\n- hub-now-item\n## Backlog\n' >"$HUB/STATUS.md"
printf '| date | id | a | cost |\n| d | H-1 | x | hub-cost |\n' >"$HUB/token_log.md"
cat >"$HUB/tasks/H-1.md" <<'MD'
# H-1 — hub brief title
Suggested agent: claude · Session: new · Size: S · Lane: chain · Device check: none
Wave: none · Owns: `tracked` · Depends on: none
Risk: low · Stages: code
Consumers: none

## Input
The tracked file.

## Output
1. The tracked file changes.

## Verify
```sh
test -f tracked
```

## Out of scope
Nothing else.
MD

name='orient reads STATUS and briefs from the hub'
out=$("$SOURCE/bin/agent-kit" orient 2>&1)
check grep -q hub-now-item <<<"$out"
check grep -qx H-1.md <<<"$out"

# Print the snapshot detail JSON of chain H-1.
detail() {
    PATH="$SOURCE/bin:$PATH" "$SOURCE/bin/agent-kit" snapshot --detail H-1
}
# Print one field of the detail JSON on stdin. Arguments: $1 = key
field() { python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1]) or "")' "$1"; }
mkdir -p "$AGENT_RUNS_DIR/chains"
python3 - "$AGENT_RUNS_DIR/chains/H-1.json" "$T_REAL/repo" "$HUB/tasks/H-1.md" <<'PY'
import json, sys
json.dump({"id": "H-1", "root": sys.argv[2], "logs_root": sys.argv[2], "brief": sys.argv[3],
           "state": "READY", "started": "2026-12-30T00:00:00+00:00"}, open(sys.argv[1], "w"))
PY
printf 'worker-report\n' >build/reports/H-1.md
json=$(detail)
name='snapshot detail reads the hub brief, token_log and the worker report in build/reports'
check grep -q 'hub brief title' <<<"$(field brief <<<"$json")"
check test "$(field cost <<<"$json")" = hub-cost
check test "$(field report <<<"$json")" = worker-report
rm build/reports/H-1.md
printf 'closed-report\n' >"$HUB/reports/H-1.md"
name='snapshot detail reads the report closed into the hub'
check test "$(field report <<<"$(detail)")" = closed-report
mv "$HUB/reports/H-1.md" "$HUB/archive/reports/H-1.md"
cp "$HUB/tasks/H-1.md" "$HUB/archive/tasks/H-1.md"
mv "$HUB/tasks/H-1.md" "$T/H-1.md"
json=$(detail)
name='snapshot detail reads the archived hub brief and report'
check grep -q 'hub brief title' <<<"$(field brief <<<"$json")"
check test "$(field report <<<"$json")" = closed-report
mv "$T/H-1.md" "$HUB/tasks/H-1.md"

name='brief lint passes on a hub brief'
out=$(PATH="$SOURCE/bin:$PATH" "$SOURCE/bin/agent-brief" lint H-1 2>&1)
code=$?
[[ $code == 0 ]] || printf '%s\n' "$out"
check test "$code" -eq 0
sed 's/^1\. The tracked.*/1. Write build\/reports\/H-1.md./' "$HUB/tasks/H-1.md" >"$HUB/tasks/H-2.md"
sed -i.bak 's/H-1/H-2/g' "$HUB/tasks/H-2.md" && rm "$HUB/tasks/H-2.md.bak"
name='brief lint flags an Output item about build/reports'
check grep -q 'is about writing the report' <<<"$(PATH="$SOURCE/bin:$PATH" "$SOURCE/bin/agent-brief" lint H-2 2>&1)"
rm "$HUB/tasks/H-2.md"

# Rebase: a landed task's brief exists only in the hub; the resolver prompt must carry its text.
rm -rf build
printf 'build/\n.agent-kit.toml\nbrief.md\n' >.git/info/exclude
printf 'one\ntwo\n' >a.txt
git add a.txt
git commit -qm a
printf '# HUB-BRIEF-MARKER-9191\n' >"$HUB/archive/tasks/OTHER-7.md"
git init -q --bare "$T/bare.git"
git remote set-url origin "$T/bare.git"
git checkout -qb task
git checkout -q main
printf 'main\ntwo\n' >a.txt
git commit -qam 'OTHER-7: main edits a'
git update-ref refs/remotes/origin/main main
git push -q --force "$T/bare.git" main:main
git checkout -q task
printf 'task\ntwo\n' >a.txt
cat >"$T/resolve" <<'SH'
if grep -q '^<<<<<<<' a.txt 2>/dev/null; then printf 'resolved\ntwo\n' > a.txt; fi
SH
reset_case
makebrief 'grep -q resolved a.txt'
export CODER_HOOK="$T/resolve"
run_chain
# shellcheck disable=SC2034  # check reads name
name='rebase stage finds the landed brief in the hub'
check test "$code" -eq 0
check contains "$T/calls" 'HUB-BRIEF-MARKER-9191'
check contains "$T/calls" "$HUB/archive/tasks/OTHER-7.md"

exit $((failed > 0))
