#!/usr/bin/env bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/repo/build/logs"
export PATH="$T/bin:$HERE/bin:$PATH" CI_CALLS="$T/calls" CI_FIXTURES="$HERE/test/fixtures/ci"
cat >"$T/bin/gh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CI_CALLS"
if [[ $1 == pr && $2 == view ]]; then
    echo '{"url":"https://github.com/o/r/pull/42"}'; exit
fi
if [[ $1 == api ]]; then
    if [[ ${SCENARIO:-} == unavailable ]]; then echo 'log not found: 123' >&2; exit 1; fi
    cat "$CI_FIXTURES/github.log"; exit
fi
if [[ ${SCENARIO:-} == workspace && $PWD == *apps.b@task-X ]]; then
    echo '[{"name":"green","bucket":"pass","link":"https://github.com/o/r/actions/runs/1/job/2"}]'; exit
fi
case ${SCENARIO:-} in
    none) echo "no checks reported on the 'task/X' branch" >&2; exit 1 ;;
    error) echo 'authentication failed' >&2; exit 1 ;;
    success) echo '[{"name":"green","bucket":"pass","link":"https://github.com/o/r/actions/runs/1/job/2"}]' ;;
    cancel) echo '[{"name":"green","bucket":"pass"},{"name":"cancel","bucket":"cancel"}]' ;;
    enterprise) echo '[{"name":"red job","bucket":"fail","link":"https://ghe.example.test/o/r/actions/runs/1/job/2"}]' ;;
    pending) echo '[{"name":"pending","bucket":"pending","link":"https://github.com/o/r/actions/runs/1/job/2"}]' ;;
    *) echo '[{"name":"red job","bucket":"fail","link":"https://github.com/o/r/actions/runs/1/job/2"}]' ;;
esac
FAKE
cat >"$T/bin/glab" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CI_CALLS"
if [[ $1 == mr ]]; then
    case ${SCENARIO:-} in
        none) printf '%s\n' '{"error":{"message":"no open merge request available for \"task/X\""}}'; printf '          \n   ERROR  \n          \n  no open merge request available for "task/X".\n' >&2; exit 1 ;;
        null) echo '{"head_pipeline":null}' ;;
        manual|scheduled|skipped) printf '{"head_pipeline":{"id":1,"status":"%s","web_url":"https://example.test/pipeline/1"}}\n' "$SCENARIO" ;;
        canceled) echo '{"head_pipeline":{"id":1,"status":"canceled","sha":"aaaaaaaaaaaaaaaa","web_url":"https://example.test/pipeline/1"}}' ;;
        *) echo '{"head_pipeline":{"id":1,"status":"failed","sha":"aaaaaaaaaaaaaaaa","web_url":"https://example.test/pipeline/1"}}' ;;
    esac
elif [[ $1 == api && $2 == */pipelines/*/jobs* ]]; then
    echo '[{"id":2,"name":"red","status":"failed","allow_failure":false,"web_url":"https://example.test/job/2"},{"id":3,"name":"optional","status":"failed","allow_failure":true,"web_url":"https://example.test/job/3"}]'
elif [[ $1 == api && $2 == */jobs/*/trace ]]; then
    cat "$CI_FIXTURES/gitlab.log"
else echo 'unknown glab path' >&2; exit 1; fi
FAKE
export REAL_PYTHON=$(command -v python3)
cat >"$T/bin/python3" <<'FAKE'
#!/usr/bin/env bash
if [[ ${SCENARIO:-} == unsupported && $1 == */config.py && ${2:-} == repo.forge ]]; then
    echo 'config repo.forge' >>"$CI_CALLS"; echo unsupported; exit 0
fi
if [[ ${SCENARIO:-} == unknown && $1 == */ci.py && $PWD == *apps.a@task-X ]]; then
    echo 'simulated ci exit 2' >>"$CI_CALLS"; exit 2
fi
exec "$REAL_PYTHON" "$@"
FAKE
chmod +x "$T/bin/gh" "$T/bin/glab" "$T/bin/python3"
fail=0
run() { : >"$CI_CALLS"; status=0; python3 "$HERE/lib/ci.py" summary --forge "$1" --branch task/X --id X --logs-dir "$T/repo/build/logs" --head bbbbbbbbbbbbbbbb "${@:2}" >"$T/out" 2>"$T/err" || status=$?; }
check() { local label=$1; shift; if "$@"; then echo "ok   $label"; else echo "FAIL $label"; fail=1; fi; }
export SCENARIO=success; run github; check 'github success' bash -c 'test "$1" = 0 && test "$(wc -l <"$2" | tr -d " ")" = 1 && grep -Fxq "CI success X https://github.com/o/r/pull/42" "$2" && grep -Fxq "pr view task/X --json url" "$3" && grep -Fxq "pr checks task/X --json name,state,bucket,link,workflow" "$3"' _ "$status" "$T/out" "$CI_CALLS"
export SCENARIO=red; run github
check 'github failure and tail' bash -c 'test "$1" = 1 && grep -q "^FAIL red job " "$2" && grep -q "    ##\[error\]" "$2" && test "$(sed -n "/^  tail:/,/^  log: /p" "$2" | grep -c "^    ")" = 40' _ "$status" "$T/out"
check 'github cleaning' python3 - "$T/out" "$T/repo/build/logs/X.ci.red_job.txt" "$CI_CALLS" <<'PY'
import sys
out=open(sys.argv[1],'rb').read(); raw=open(sys.argv[2],'rb').read(); assert open(sys.argv[3]).read()
assert b'\x1b' not in out and b'\xef\xbb\xbf' not in out and b'2026-' not in out and b'\x1b' in raw
PY
check 'github call arguments and raw log' bash -c 'grep -Fxq "pr checks task/X --json name,state,bucket,link,workflow" "$1" && grep -Fxq "api repos/o/r/actions/jobs/2/logs" "$1" && cmp -s "$2" "$3"' _ "$CI_CALLS" "$CI_FIXTURES/github.log" "$T/repo/build/logs/X.ci.red_job.txt"
export SCENARIO=enterprise; run github
check 'github enterprise host' bash -c 'test "$1" = 1 && grep -Fxq "api --hostname ghe.example.test repos/o/r/actions/jobs/2/logs" "$2"' _ "$status" "$CI_CALLS"
export SCENARIO=cancel; run github
check 'github pass and cancel' bash -c 'test "$1" = 5 && grep -q "^CI canceled X " "$2"' _ "$status" "$T/out"
export SCENARIO=none; run github; check 'github no checks' test "$status" = 4
export SCENARIO=pending; run github; check 'github pending' test "$status" = 3
export SCENARIO=unavailable; run github; check 'github unavailable' bash -c 'test "$1" = 1 && grep -q "log unavailable: log not found" "$2"' _ "$status" "$T/out"
export SCENARIO=red; run gitlab
check 'gitlab allowed failure' bash -c 'test "$1" = 1 && grep -q "^ALLOWED-FAIL optional " "$2" && grep -q "jobs/2/trace" "$3" && test -s "$3" && ! grep -q "jobs/3/trace" "$3"' _ "$status" "$T/out" "$CI_CALLS"
check 'gitlab cleaning and stale' bash -c 'grep -q "STALE (head bbbbbbbbbbbb)" "$1" && grep -q "    Error: neutral failure" "$1" && sed -n "/^  errors:/,/^  tail:/p" "$1" | grep -q "✘ .*neutral red case" && test -s "$2" && ! grep -Eq "section_start|01E |2026-|$(printf "\033")" "$1"' _ "$T/out" "$CI_CALLS"
export SCENARIO=none; run gitlab; check 'gitlab no open merge requests' bash -c 'test "$1" = 4 && grep -q "^CI none X " "$2" && test -s "$3"' _ "$status" "$T/out" "$CI_CALLS"
export SCENARIO=null; run gitlab; check 'gitlab null' test "$status" = 4
for scenario in manual scheduled skipped; do
    export SCENARIO=$scenario; run gitlab
    check "gitlab $scenario" bash -c 'test "$1" = 4 && grep -q "^CI $2 X " "$3"' _ "$status" "$scenario" "$T/out"
done
export SCENARIO=canceled; run gitlab; check 'gitlab canceled' test "$status" = 5
export SCENARIO=error; run github; check 'forge error' test "$status" = 6
export SCENARIO=red; run github --verbose; check 'verbose includes early line' grep -q 'first line' "$T/out"
run github --tail 2; check 'tail option' bash -c 'test "$(sed -n "/^  tail:/,/^  log: /p" "$1" | grep -c "^    ")" = 2' _ "$T/out"
mv "$T/repo/build/logs" "$T/saved-logs"
ln -s "$T/saved-logs" "$T/repo/build/logs"
export SCENARIO=red; run github
check 'unsafe logs refused' bash -c 'test "$1" = 6 && grep -q "refusing build/logs/logs: symlink" "$2" && test -s "$3"' _ "$status" "$T/err" "$CI_CALLS"
rm "$T/repo/build/logs"; mv "$T/saved-logs" "$T/repo/build/logs"
status=0; agent-task ci X --base main >"$T/out" 2>&1 || status=$?; check 'reject base' test "$status" = 2
WS="$T/ws"; mkdir -p "$WS/docs/tasks" "$WS/apps"
cat >"$WS/.agent-kit.toml" <<'CONF'
[workspace]
repos = ["apps/*"]
worktrees_dir = "wt"
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"
[pm]
briefs_dir = "docs/tasks"
CONF
for repo in a b; do
    git init -q --bare "$T/$repo.git"
    git init -q -b main "$T/seed-$repo"
    git -C "$T/seed-$repo" config user.email test@example.com
    git -C "$T/seed-$repo" config user.name Test
    printf 'init\n' >"$T/seed-$repo/file"
    git -C "$T/seed-$repo" add file
    git -C "$T/seed-$repo" commit -qm init
    git -C "$T/seed-$repo" remote add origin "$T/$repo.git"
    git -C "$T/seed-$repo" push -q origin main
    git clone -q -b main "$T/$repo.git" "$WS/apps/$repo"
    git -C "$WS/apps/$repo" config user.email test@example.com
    git -C "$WS/apps/$repo" config user.name Test
done
printf '%s\n' '# X' 'Repo: apps/a, apps/b · Base: main' '## Goal' >"$WS/docs/tasks/X.md"
(cd "$WS" && agent-task start X >"$T/start.out" 2>"$T/start.err") || { cat "$T/start.err"; exit 1; }
for repo in a b; do
    printf 'change\n' >>"$WS/wt/apps.$repo@task-X/file"
    git -C "$WS/wt/apps.$repo@task-X" commit -qam change
done
export SCENARIO=workspace
: >"$CI_CALLS"; status=0
(cd "$WS" && agent-task ci X >"$T/out" 2>"$T/err") || status=$?
check 'workspace continues after failure' bash -c 'test "$1" = 1 && grep -q "^CI failed X apps__a " "$2" && grep -q "^CI success X apps__b " "$2" && test -s "$3" && test -f "$4" && test ! -e "$5"' _ "$status" "$T/out" "$CI_CALLS" "$WS/build/logs/X.apps__a.ci.red_job.txt" "$WS/build/logs/X.apps__b.ci.red_job.txt"
export SCENARIO=unknown
: >"$CI_CALLS"; status=0
(cd "$WS" && agent-task ci X >"$T/out" 2>"$T/err") || status=$?
check 'workspace continues after unknown exit and ranks failure higher' bash -c 'test "$1" = 1 && grep -q "simulated ci exit 2" "$2" && grep -q "^CI failed X apps__b " "$3"' _ "$status" "$CI_CALLS" "$T/out"
export SCENARIO=unsupported
: >"$CI_CALLS"; status=0
(cd "$WS" && agent-task ci X >"$T/out" 2>"$T/err") || status=$?
check 'unsupported forge' bash -c 'test "$1" = 2 && grep -q "agent-task: unsupported forge: unsupported" "$2" && grep -q "config repo.forge" "$3"' _ "$status" "$T/err" "$CI_CALLS"
export SCENARIO=red
: >"$CI_CALLS"; status=0
(cd "$WS" && agent-task ci X >"$T/out" 2>"$T/err") || status=$?
check 'workspace saves both repo logs' bash -c 'test "$1" = 1 && test -s "$2" && test -f "$3" && test -f "$4"' _ "$status" "$CI_CALLS" "$WS/build/logs/X.apps__a.ci.red_job.txt" "$WS/build/logs/X.apps__b.ci.red_job.txt"
exit "$fail"
