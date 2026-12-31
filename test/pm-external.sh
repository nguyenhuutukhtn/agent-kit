#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# PM state in an external hub named by ~/.config/agent-kit/repos.toml: prompts, chain gate, start, close and done.
export AGENT_KIT_JAIL=off
unset AGENT_CHAIN_DETACHED AGENT_CHAIN_OWNER
set -uo pipefail
SOURCE=$(cd "$(dirname "$0")/.." && pwd)
T=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/pm-external.XXXXXX")" && pwd -P)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_CACHE="$T/cache" AGENT_KIT_MODELS="$T/no-models.toml"
unset AGENT_KIT_REPOS
export AGENT_KIT_NO_ADDENDUM=1 AGENT_CLAUDE_PROJECTS="$T/none" AGENT_CODEX_SESSIONS="$T/none"
export AGENT_AGY_ACCOUNTS_DIR="$T/none" AGENT_CHAIN_POLL_SECONDS=0.1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
HUB="$HOME/hub/proj" R="$T/repo" ORIGIN="$T/origin.git"
mkdir -p "$HOME/.config/agent-kit" "$HUB/tasks" "$T/bin" "$T/runs"
failed=0
# Print one result line. Arguments: $1 = label, rest = command that must succeed.
ok() { if "${@:2}"; then printf 'ok   %s\n' "$1"; else
    printf 'FAIL %s\n' "$1"
    failed=$((failed + 1))
fi; }

# Stub worker: changes the tracked file, records a ledger line and (unless NO_REPORT) writes the report.
cat >"$T/bin/agent-agy" <<'SH'
#!/usr/bin/env bash
mkdir -p build/logs build/reports
echo "$1" >>app.txt
printf '{"id":"%s","time":"2026-11-12T00:00:00+0000","usage":{"requests":1,"prompt":2,"cached":0,"output":1}}\n' "$1" >"build/logs/$1.usage.jsonl"
[[ -n ${NO_REPORT:-} ]] || printf '| Output | Evidence |\n| --- | --- |\n| 1 | The tracked file changes: `app.txt:2` |\n\nOutside Owns: none\n' >"build/reports/$1.md"
SH
for name in agent-notify agent-status agent-task-fake; do printf '#!/bin/sh\nexit 0\n' >"$T/bin/$name"; done
mv "$T/bin/agent-task-fake" "$T/bin/agent-task"
chmod +x "$T/bin"/*
export PATH="$SOURCE/bin:$PATH"
TASK="$SOURCE/bin/agent-task"

git init -q --bare -b main "$ORIGIN"
git init -q -b main "$R"
cd "$R" || exit 1
printf 'build/logs/\n' >.gitignore
printf 'v1\n' >app.txt
printf '[repo]\nbase_branch = "main"\nforge = "github"\n[pm]\nattribution = "none"\n' >.agent-kit.toml
git add -A && git commit -qm init && git remote add origin "$ORIGIN" && git push -qu origin main
printf '["%s"]\npm.pm_dir = "~/hub/proj"\n' "$ORIGIN" >"$HOME/.config/agent-kit/repos.toml"
printf '# Token log\n\n| Date | Task | Agent/model (effort) | Quota delta | Notes |\n| --- | --- | --- | --- | --- |\n' >"$HUB/token_log.md"
# Write the hub brief. Arguments: $1 = ID
brief() {
    cat >"$HUB/tasks/$1.md" <<MD
# $1 — change the tracked file
Suggested agent: claude · Session: new · Size: S · Lane: quick · Device check: none
Wave: none · Owns: \`app.txt\` · Depends on: none
Risk: low · Stages: code
Consumers: none

## Input
The tracked file.

## Output
1. The tracked file changes.

## Verify
\`\`\`sh
test -f app.txt
\`\`\`

## Out of scope
Nothing else.
MD
}
ok 'config prints the hub pm_dir' test "$(agent-kit config pm.pm_dir)" = "$HUB"

# Render one worker prompt. Arguments: $1 = root, $2 = stage, $3 = ID; prints the prompt.
render() {
    printf '{"id":"%s","brief":"b","base":"main"}' "$3" >"$T/ctx.json"
    (cd "$1" && python3 "$SOURCE/lib/pipeline.py" render-prompt "$2" "$1" "$T/prompt" "$T/ctx.json") && cat "$T/prompt"
}
# True when the rendered prompt names exactly this report path. Arguments: $1 = root, $2 = stage, $3 = path
names() {
    local out
    out=$(render "$1" "$2" H-1) && grep -qF -- "$3" <<<"$out" && ! grep -q 'docs/STATUS\|docs/token_log' <<<"$out"
}
ok 'code prompt names build/reports for an external hub' names "$R" code ' build/reports/H-1.md'
ok 'fix prompt names build/reports for an external hub' names "$R" fix '(build/reports/H-1.md,'
mkdir -p "$T/plain" && git init -q "$T/plain"
ok 'code prompt keeps docs/reports by default' names "$T/plain" code ' docs/reports/H-1.md'
ok 'fix prompt keeps docs/reports by default' names "$T/plain" fix '(docs/reports/H-1.md,'

# Start a hub-brief task and run its chain (code, gate, Verify) in the task worktree. Arguments: $1 = ID
start_and_chain() {
    brief "$1"
    (cd "$R" && "$TASK" start "$1" --worktree) >"$T/$1.start" 2>&1 || {
        cat "$T/$1.start"; return 1
    }
    WT="$T/repo-$1"
    ok "$1 start creates the worktree without a brief commit" test "$(git -C "$WT" rev-parse HEAD)" = "$(git -C "$R" rev-parse main)"
    (cd "$WT" && PATH="$T/bin:$PATH" "$SOURCE/bin/agent-chain" "$1" --brief "$HUB/tasks/$1.md" --no-review -- agent-agy "$1" prompt) >"$T/$1.chain" 2>&1
}
# True when the worktree shows only the task diff and the main checkout is clean.
only_task_diff() { [[ $(git -C "$WT" status --porcelain) == ' M app.txt' && -z $(git -C "$R" status --porcelain) ]]; }
# Commit the task diff and merge it into origin/main, as a merged PR would.
merge_task() { git -C "$WT" commit -qam "$1" && git -C "$WT" push -q origin "HEAD:main" && git -C "$R" pull -q --ff-only; }
# True when the hub holds the task's report, token_log row and scorecard record. Arguments: $1 = ID
hub_has() { [[ -s $HUB/reports/$1.md ]] && grep -q "| $1 " "$HUB/token_log.md" && grep -q "\"task\": \"$1\"" "$HUB/scorecard.jsonl"; }

start_and_chain H-1
rc=$?
ok 'gate passes on build/reports in the chain worktree' test "$rc" = 0
[[ $rc == 0 ]] || {
    echo "rc=$rc"
    cat "$T/H-1.chain" "$WT"/build/logs/*.chain.log
}
ok 'chain leaves only the task diff' only_task_diff
NO_REPORT=1 start_and_chain H-0
rc=$?
ok 'gate fails when the report is missing' test "$rc" != 0
ok 'gate names the missing report' grep -rq 'Report file missing: build/reports/H-0.md' "$WT/build/logs"
# A report left in the hub by an earlier close must not satisfy the gate.
mkdir -p "$HUB/reports"
cp "$T/repo-H-1/build/reports/H-1.md" "$HUB/reports/H-0.md"
ok 'gate ignores a stale hub report' bash -c '! python3 "$0/lib/pipeline.py" acceptance-gate "$1/tasks/H-0.md" "$2" H-0 "$2" "$2" >/dev/null 2>&1' "$SOURCE" "$HUB" "$WT"

# close (from the main checkout) then done
WT="$T/repo-H-1"
merge_task H-1
(cd "$R" && "$TASK" close H-1) >"$T/close1" 2>&1 || cat "$T/close1"
ok 'close before done puts report, token_log and scorecard in the hub' hub_has H-1
(cd "$R" && "$TASK" "done" H-1) >"$T/done1" 2>&1 || cat "$T/done1"
ok 'done after close removes the worktree' test ! -e "$WT"
ok 'close then done leaves the repo clean' test -z "$(git -C "$R" status --porcelain)"

# done then close
start_and_chain H-2 || cat "$T/H-2.chain"
ok 'H-2 chain leaves only the task diff' only_task_diff
merge_task H-2
(cd "$R" && "$TASK" "done" H-2) >"$T/done2" 2>&1 || cat "$T/done2"
ok 'done keeps the report in the main build/reports' test -s "$R/build/reports/H-2.md"
(cd "$R" && "$TASK" close H-2) >"$T/close2" 2>&1 || cat "$T/close2"
ok 'close after done puts report, token_log and scorecard in the hub' hub_has H-2
ok 'done then close leaves the repo clean' test -z "$(git -C "$R" status --porcelain)"
ok 'nothing PM-owned in the repo' test ! -e "$R/docs"

exit "$failed"
