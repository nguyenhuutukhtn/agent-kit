#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain rebase stage: a branch behind the base catches up before Verify; a coder run resolves conflicts.
. "$(dirname "$0")/chain-lib.sh"
printf 'one\ntwo\n' > a.txt; git add a.txt; git commit -qm a; BASE0=$(git rev-parse HEAD)
cat > "$T/resolve-hook" <<'SH'
if grep -q '^<<<<<<<' a.txt 2>/dev/null; then printf 'resolved\ntwo\n' > a.txt; fi
SH
git init -q --bare "$T/bare.git"; git remote set-url origin "$T/bare.git"  # a remote that has main but not the task branch
sync_remote() { git push -q --force "$T/bare.git" main:main; }
# Write a brief that skips review/join/check stages; Verify still runs.
makebrief_fast() {
    printf '# t\nStages: code\n\n## Decisions\nSigned choice\n\n## Verify\n\n```sh\n%s\n```\n' "$1" > brief.md
}
# setup_branch clean|conflict|none: task branch with uncommitted work; main moved on (or not)
setup_branch() {
    rm -f build/logs/task.chain.md; git checkout -qf main; git reset -q --hard "$BASE0"; git branch -qD task 2>/dev/null
    git checkout -qb task; git checkout -q main
    case $1 in
        clean) printf 'x\n' > b.txt; git add b.txt; git commit -qm 'main adds b' ;;
        conflict) printf 'main\ntwo\n' > a.txt; git commit -qam 'main edits a' ;;
    esac
    git update-ref refs/remotes/origin/main main; sync_remote; git branch -q -D -r origin/task 2>/dev/null; git push -q --delete origin task 2>/dev/null; git checkout -q task
    if [[ $1 == clean ]]; then printf 'one\ntask\n' > a.txt; else printf 'task\ntwo\n' > a.txt; fi
    unset CODER_HOOK
}
# Each case runs in its own child with a fresh temp repo, so the suite runs them in parallel waves.
# Longest cases first so the parallel waves do not end with a long tail.
REBASE_CASES=(
    'rebase base keeps moving'
    'rebase base moves during the chain'
    'rebase no tracking ref fetches remote base'
    'rebase conflict resolved by coder | rebase conflicted filename with space | rebase resolver prompt has base brief text'
    'catch-up merge conflict resolved by coder | catch-up marker conflict goes to coder prompt'
    'rerun after pm commits records pm-fixed'
    'rerun from review after pm commits'
    'rebase up-to-date branch is untouched | rebase rerun from rebase brings READY chain current'
    'rebase unresolvable needs pm | rebase staged index restored on failure | rebase conflict with conflictMarkerSize 10 unresolved'
    'rebase red verify after resolution needs pm'
    'catch-up auto merges a pushed branch | catch-up merge keeps uncommitted work'
    'catch-up auto rebases an unpushed branch | catch-up auto ignores tail-matching remote branch'
    'catch-up merge forced on an unpushed branch'
    'catch-up rebase forced on a pushed branch | catch-up marker ignored when config forces rebase'
    'catch-up merge conflict unresolved needs pm'
    'catch-up brief marker merges before the coder'
    'catch-up at-check leaves branch behind until check'
    'merge in progress stops before rebase'
    'rebase stale tracking ref'
    'rebase task-pr refuses when behind'
    'rebase clean reruns verify and review'
    'config rejects unknown catch_up value'
    'rebase no bash4 builtins'
)
if [[ -z ${CHAIN_CASE:-} && -z ${REBASE_CASE_CHILD:-} ]]; then
    jobs=${REBASE_CASE_JOBS:-8}
    run_cases_parallel "$SOURCE/test/chain-rebase.sh" REBASE_CASE_CHILD "$jobs" "${REBASE_CASES[@]}"
    suite_done
fi
if case_wanted 'rebase clean reruns verify and review'; then
reset_case; setup_branch clean; makebrief 'test -f b.txt'; run_chain; name='rebase clean: READY, Verify ran on the rebased tree, review ran, Rebase: clean'
check test "$code" -eq 0; check count_is agent-deepseek 1; check contains build/logs/task.chain.md 'Rebase: clean'; check git merge-base --is-ancestor main HEAD; check test "$(cat a.txt)" = $'one\ntask'; check test "$(git log -1 --format=%s)" = 'main adds b'
fi
if case_wanted 'rebase conflict resolved by coder | rebase conflicted filename with space | rebase resolver prompt has base brief text'; then
reset_case; setup_branch conflict
git checkout -qf main; printf 'main\n' > 'sp ace*.txt'; mkdir -p docs/tasks; printf '# OTHER-BRIEF-MARKER-4242\n' > docs/tasks/other.md
git add 'sp ace*.txt' docs/tasks/other.md; git commit -qm 'main adds sp and brief'; git update-ref refs/remotes/origin/main main; sync_remote; git checkout -qf task
printf 'task\ntwo\n' > a.txt; printf 'task\n' > 'sp ace*.txt'
cat > "$T/resolve-combo" <<'SH'
if grep -q '^<<<<<<<' a.txt 2>/dev/null; then printf 'resolved\ntwo\n' > a.txt; fi
if grep -q '^<<<<<<<' 'sp ace*.txt' 2>/dev/null; then printf 'resolved\n' > 'sp ace*.txt'; fi
SH
makebrief 'grep -q resolved a.txt && grep -q resolved "sp ace*.txt"'; export CODER_HOOK="$T/resolve-combo"; run_chain
name='rebase conflict resolved by the coder: READY with Rebase line'
check test "$code" -eq 0; check count_is agent-agy 2; check contains build/logs/task.chain.md 'Rebase: resolved'; check count_is agent-deepseek 1; check test "$(cat a.txt)" = $'resolved\ntwo'; check git merge-base --is-ancestor main HEAD
name='rebase resolves a conflicted file whose name has a space and a glob character'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Rebase: resolved'; check test "$(cat 'sp ace*.txt')" = resolved
name='rebase: the resolver prompt carries the base-side brief contents, not only paths'
check contains "$T/calls" 'OTHER-BRIEF-MARKER-4242'
rm -rf docs/tasks
fi
if case_wanted 'rebase unresolvable needs pm | rebase staged index restored on failure | rebase conflict with conflictMarkerSize 10 unresolved'; then
reset_case; setup_branch conflict; git add a.txt; git config merge.conflictMarkerSize 10; before=$(git rev-parse HEAD); makebrief 'true'; run_chain
name='rebase unresolvable: NEEDS-PM, branch and work unchanged'
check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: rebase conflict: a.txt'; check test "$(git rev-parse HEAD)" = "$before"; check test "$(cat a.txt)" = $'task\ntwo'; check test ! -d .git/rebase-merge; check count_is agent-deepseek 0
name='rebase failure restores the staged index'
check test "$code" -eq 6; check test "$(git diff --cached --name-only)" = a.txt; check test "$(cat a.txt)" = $'task\ntwo'
name='rebase conflict with merge.conflictMarkerSize=10 left unresolved: NEEDS-PM, branch unchanged'
check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: rebase conflict: a.txt'; check test "$(git rev-parse HEAD)" = "$before"; check test "$(cat a.txt)" = $'task\ntwo'
git config --unset merge.conflictMarkerSize
fi
if case_wanted 'rebase red verify after resolution needs pm'; then
reset_case; setup_branch conflict; makebrief 'false'; before=$(git rev-parse HEAD); export CODER_HOOK="$T/resolve-hook"; run_chain; name='rebase resolved but Verify red: NEEDS-PM rebase conflict, branch restored'
check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: rebase conflict: a.txt'; check test "$(git rev-parse HEAD)" = "$before"; check test "$(cat a.txt)" = $'task\ntwo'
fi
if case_wanted 'rebase up-to-date branch is untouched | rebase rerun from rebase brings READY chain current'; then
reset_case; setup_branch none; makebrief 'test -f b.txt || true'; before=$(git rev-parse HEAD); run_chain
name='rebase: up-to-date branch needs no rebase'
check test "$code" -eq 0; check not_contains build/logs/task.chain.md 'Rebase:'; check test "$(git rev-parse HEAD)" = "$before"; check count_is agent-agy 1
git add -A; git commit -qm work; git checkout -q main; printf 'x\n' > b.txt; git add b.txt; git commit -qm 'main adds b'; git update-ref refs/remotes/origin/main main; sync_remote; git checkout -q task
"$SOURCE/bin/agent-chain" --rerun task --from rebase >/dev/null 2>&1; code=$?; name='rebase: --rerun --from rebase catches a READY chain up'
check test "$code" -eq 0; check git merge-base --is-ancestor main HEAD; check contains build/logs/task.chain.md 'Rebase: clean'
fi
# push_task: the task branch exists on the remote (pushed), with its current HEAD committed
push_task() { git add -A; git commit -qm 'task work'; git push -q origin task; }
if case_wanted 'catch-up auto merges a pushed branch | catch-up merge keeps uncommitted work'; then
reset_case; setup_branch clean; push_task; old=$(git rev-parse HEAD); printf 'more\n' > c.txt; makebrief_fast 'test -f b.txt'; run_chain
name='catch-up auto: pushed branch gets one merge commit, old HEAD stays an ancestor'
check test "$code" -eq 0; check git merge-base --is-ancestor "$old" HEAD; check test "$(git rev-list --merges --count "$old"..HEAD)" = 1; check git merge-base --is-ancestor main HEAD; check contains build/logs/task.chain.md 'Rebase: merged: clean'; check test -f b.txt
git push -q origin task; rc=$?; name='catch-up auto: plain git push of the merged branch (no force) succeeds'; check test $rc -eq 0
name='catch-up merge: uncommitted work carried across the merge'
check test "$code" -eq 0; check test "$(cat c.txt)" = more; check test -n "$(git status --porcelain c.txt)"; check test "$(git rev-list --merges --count main..HEAD)" = 1
fi
if case_wanted 'catch-up auto rebases an unpushed branch | catch-up auto ignores tail-matching remote branch'; then
reset_case; setup_branch clean; git push -q origin task:refs/heads/x/task; makebrief_fast 'test -f b.txt'; run_chain
name='catch-up auto: remote has x/task only, local task is unpushed and rebased'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Rebase: clean'; check test "$(git rev-list --merges --count main..HEAD)" = 0; check test "$(git log -1 --format=%s)" = 'main adds b'; git push -q --delete origin x/task
name='catch-up auto: unpushed branch is rebased (no merge commit)'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Rebase: clean'; check test "$(git rev-list --merges --count main..HEAD)" = 0; check test "$(git log -1 --format=%s)" = 'main adds b'
fi
if case_wanted 'catch-up merge forced on an unpushed branch'; then
reset_case; setup_branch clean; export CATCH_UP=merge; makebrief_fast 'test -f b.txt'; git add -A; git commit -qm work; run_chain; name='catch-up merge: forced on an unpushed branch'
check test "$code" -eq 0; check test "$(git rev-list --merges --count main..HEAD)" = 1; unset CATCH_UP
fi
if case_wanted 'catch-up rebase forced on a pushed branch | catch-up marker ignored when config forces rebase'; then
reset_case; setup_branch clean; push_task; export CATCH_UP=rebase; makebrief_fast 'test -f b.txt'; printf '\nCatch-up: merge\n' >> brief.md; run_chain
name='catch-up rebase: forced on a pushed branch'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Rebase: clean'; check test "$(git rev-list --merges --count main..HEAD)" = 0
name='catch-up marker: chain.catch_up = rebase wins, no pre-coder merge'
check test "$code" -eq 0; check not_contains build/logs/task.chain.md 'Catch-up: merging'; check test "$(git rev-list --merges --count main..HEAD)" = 0; unset CATCH_UP
fi
if case_wanted 'catch-up merge conflict resolved by coder | catch-up marker conflict goes to coder prompt'; then
reset_case; setup_branch conflict; push_task; makebrief_fast 'grep -q resolved a.txt'; printf '\nCatch-up: merge\n' >> brief.md; export CODER_HOOK="$T/resolve-hook"; run_chain
name='catch-up merge conflict: coder resolves, one merge commit, no markers'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Rebase: merged: resolved a.txt'; check test "$(git rev-list --merges --count main..HEAD)" = 1; check not_contains a.txt '<<<<<<<'
name='catch-up marker conflict: conflict list in the explicit coder prompt and log, merge committed after Verify'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Catch-up conflicts: a.txt'; check contains "$T/calls" 'Catch-up merge of'; check test "$(git rev-list --merges --count main..HEAD)" = 1; check test ! -e .git/MERGE_HEAD; check not_contains a.txt '<<<<<<<'
fi
if case_wanted 'catch-up merge conflict unresolved needs pm'; then
reset_case; setup_branch conflict; push_task; export CATCH_UP=merge; makebrief_fast 'true'; run_chain; name='catch-up merge conflict unresolved: NEEDS-PM naming the files, merge left open for the PM'
check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: rebase conflict: a.txt'; check contains build/logs/task.chain.md 'merge left in progress'; check test -e .git/MERGE_HEAD; git merge --abort 2>/dev/null; git reset -q --hard; unset CATCH_UP
fi
if case_wanted 'catch-up brief marker merges before the coder'; then
reset_case; setup_branch clean; push_task; old=$(git rev-parse HEAD); makebrief_fast 'test -f b.txt'; printf '\nCatch-up: merge\n' >> brief.md; run_chain; name='catch-up marker: merge happens before the coder, one merge commit, READY'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Catch-up: merging'; check test "$(git rev-list --merges --count "$old"..HEAD)" = 1; check test -f b.txt
fi
if case_wanted 'catch-up at-check leaves branch behind until check'; then
reset_case; setup_branch clean; export CATCH_UP=at-check; makebrief_fast 'true'; printf '\nCatch-up: merge\n' >> brief.md; before=$(git rev-parse HEAD); run_chain
name='catch-up at-check: chain logs at-check, merges nothing before Verify'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'catch-up at-check (chain.catch_up)'; check not_contains build/logs/task.chain.md 'Catch-up: merging'; check test "$(git rev-parse HEAD)" = "$before"; check test "$(git rev-list --merges --count main..HEAD)" = 0; unset CATCH_UP
fi
if case_wanted 'merge in progress stops before rebase'; then
reset_case; setup_branch conflict; git add -A; git commit -qm work; git merge -q main >/dev/null 2>&1; makebrief 'true'; run_chain; name='merge in progress: NEEDS-PM naming the path, before any rebase attempt'
check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: merge in progress in'; check contains build/logs/task.chain.md 'commit or abort it'; check test -e .git/MERGE_HEAD; check count_is agent-deepseek 0; git merge --abort 2>/dev/null; git reset -q --hard
fi
if case_wanted 'rerun after pm commits records pm-fixed'; then
reset_case; setup_branch conflict; makebrief 'true'; run_chain
git add -A; git commit -qm work; git merge -q main >/dev/null 2>&1; printf 'pm\ntwo\n' > a.txt; git add -A; git commit -qm 'pm catch-up merge'
"$SOURCE/bin/agent-chain" --rerun task --from verify >/dev/null 2>&1; code=$?; name='rerun after PM commits: --from verify accepted, code stage pm-fixed'
check test "$code" -eq 0; check test "$(python3 -c 'import json,os,sys; r=json.load(open(os.path.join(os.environ["AGENT_RUNS_DIR"],"chains","task.pipeline.json"))); print([s["status"] for s in r["stages"] if s["name"]=="code"][0])')" = pm-fixed
fi
if case_wanted 'rerun from review after pm commits'; then
reset_case; setup_branch conflict; makebrief 'true'; run_chain
git add -A; git commit -qm work; git merge -q main >/dev/null 2>&1; printf 'pm\ntwo\n' > a.txt; git add -A; git commit -qm 'pm catch-up merge'
"$SOURCE/bin/agent-chain" --rerun task --from review >/dev/null 2>&1; code=$?; name='rerun after PM commits: --from review accepted (Verify pending runs first), code stage pm-fixed'
check test "$code" -eq 0; check test "$(python3 -c 'import json,os,sys; r=json.load(open(os.path.join(os.environ["AGENT_RUNS_DIR"],"chains","task.pipeline.json"))); print([s["status"] for s in r["stages"] if s["name"]=="code"][0])')" = pm-fixed
fi
if case_wanted 'config rejects unknown catch_up value'; then
reset_case; mkdir -p "$T/cfg"; printf '[chain]\ncatch_up = "sideways"\n' > "$T/cfg/.agent-kit.toml"; out=$(cd "$T/cfg" && git init -q . && python3 "$SOURCE/lib/config.py" chain.catch_up 2>&1); name='config: unknown chain.catch_up is an error naming key and values'
check test -n "$(printf '%s' "$out" | grep 'chain.catch_up: expected one of at-check, auto, merge, off, rebase')"
printf '[chain]\ncatch_up = "off"\n' > "$T/cfg/.agent-kit.toml"; name='config: chain.catch_up = off accepted'; check test "$(cd "$T/cfg" && python3 "$SOURCE/lib/config.py" chain.catch_up 2>&1)" = off
printf '[chain]\ncatch_up = "at-check"\n' > "$T/cfg/.agent-kit.toml"; name='config: chain.catch_up = at-check accepted'; check test "$(cd "$T/cfg" && python3 "$SOURCE/lib/config.py" chain.catch_up 2>&1)" = at-check
fi
if case_wanted 'rebase base moves during the chain'; then
reset_case; setup_branch none; makebrief_fast 'true'; rm -f "$T/moved"
cat > "$T/move-hook" <<'SH'
[[ -e $T/moved ]] && exit 0; : > "$T/moved"
new=$(git commit-tree "$(git rev-parse 'main^{tree}')" -p main -m moved); git update-ref refs/heads/main "$new"; git update-ref refs/remotes/origin/main "$new"; git push -q --force "$T/bare.git" main:main
SH
export CODER_HOOK="$T/move-hook" T; run_chain; name='rebase: base moving during the chain is rebased before READY'
check test "$code" -eq 0; check git merge-base --is-ancestor main HEAD; check contains build/logs/task.chain.md 'Rebase: clean'
fi
if case_wanted 'rebase base keeps moving'; then
reset_case; setup_branch none; cat > "$T/move-always" <<'SH'
new=$(git commit-tree "$(git rev-parse 'main^{tree}')" -p main -m moved); git update-ref refs/heads/main "$new"; git update-ref refs/remotes/origin/main "$new"; git push -q --force "$T/bare.git" main:main
SH
makebrief_fast "bash $T/move-always"; run_chain; name='rebase: base still moving after the retry limit is NEEDS-PM, never READY'
check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: rebase blocked'
fi
if case_wanted 'rebase stale tracking ref'; then
reset_case; setup_branch none; makebrief_fast 'true'
git config --unset-all remote.origin.fetch 2>/dev/null; git checkout -q main; printf 'x\n' > b.txt; git add b.txt; git commit -qm 'main adds b'; sync_remote; git checkout -q task
run_chain; name='rebase: a stale origin/<base> ref is ignored, the fetched commit is the base'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Rebase: clean'; check git merge-base --is-ancestor main HEAD; check test "$(git rev-parse refs/remotes/origin/main)" = "$BASE0"
git config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
fi
if case_wanted 'rebase task-pr refuses when behind'; then
reset_case; setup_branch clean; makebrief 'true'; mkdir -p build/logs; : > build/logs/task.chain.md; git add brief.md; git commit -qam work; git branch -m task task/task
out=$("$SOURCE/bin/agent-task" pr task 2>&1); code=$?; name='rebase: agent-task pr refuses a branch behind the base and names the catch-up command'
check test "$code" -ne 0; check test "$(grep -c -- 'agent-chain --rerun task --from rebase' <<<"$out")" -ge 1; check test "$(grep -c -- 'merge origin/main into the branch by hand' <<<"$out")" -ge 1; check test "$(git rev-parse HEAD)" = "$(git rev-parse task/task)"; check test -z "$(git log --format=%s -1 | grep 'main adds b')"; git branch -m task/task task
fi
if case_wanted 'rebase no tracking ref fetches remote base'; then
reset_case; setup_branch none; makebrief_fast 'true'
rm -rf "$T/origin.git"; git clone -q --bare . "$T/origin.git"; git -C "$T/origin.git" symbolic-ref HEAD refs/heads/main; git -C "$T/origin.git" branch -q -D task; git remote remove origin 2>/dev/null; git remote add origin "$T/origin.git"
git update-ref -d refs/remotes/origin/main
w=$(mktemp -d); git clone -q "$T/origin.git" "$w/c"; (cd "$w/c" && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m remote-ahead && git push -q origin HEAD:main)
rm -rf "$w"; run_chain; name='rebase: absent tracking ref still fetches the remote base and rebases onto it'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Rebase: clean'; check test "$(git log -1 --format=%s)" = remote-ahead
git remote remove origin
fi
if case_wanted 'rebase no bash4 builtins'; then
name='agent-chain avoids mapfile (Bash 3.2)'; check not_contains "$SOURCE/bin/agent-chain" 'mapfile'
fi
suite_done
