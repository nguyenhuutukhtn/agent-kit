#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain rebase stage: a branch behind the base catches up before Verify; a coder run resolves conflicts.
. "$(dirname "$0")/chain-lib.sh"
printf 'one\ntwo\n' > a.txt; git add a.txt; git commit -qm a; BASE0=$(git rev-parse HEAD)
cat > "$T/resolve-hook" <<'SH'
if grep -q '^<<<<<<<' a.txt 2>/dev/null; then printf 'resolved\ntwo\n' > a.txt; fi
SH
# setup_branch clean|conflict|none: task branch with uncommitted work; main moved on (or not)
setup_branch() {
    rm -f build/logs/task.chain.md; git checkout -qf main; git reset -q --hard "$BASE0"; git branch -qD task 2>/dev/null
    git checkout -qb task; git checkout -q main
    case $1 in
        clean) printf 'x\n' > b.txt; git add b.txt; git commit -qm 'main adds b' ;;
        conflict) printf 'main\ntwo\n' > a.txt; git commit -qam 'main edits a' ;;
    esac
    git update-ref refs/remotes/origin/main main; git checkout -q task
    if [[ $1 == clean ]]; then printf 'one\ntask\n' > a.txt; else printf 'task\ntwo\n' > a.txt; fi
    unset CODER_HOOK
}
if case_wanted 'rebase clean reruns verify and review'; then
reset_case; setup_branch clean; makebrief 'test -f b.txt'; run_chain; name='rebase clean: READY, Verify ran on the rebased tree, review ran, Rebase: clean'
check test "$code" -eq 0; check count_is agent-deepseek 1; check contains build/logs/task.chain.md 'Rebase: clean'; check git merge-base --is-ancestor main HEAD; check test "$(cat a.txt)" = $'one\ntask'; check test "$(git log -1 --format=%s)" = 'main adds b'
fi
if case_wanted 'rebase conflict resolved by coder'; then
reset_case; setup_branch conflict; makebrief 'grep -q resolved a.txt'; export CODER_HOOK="$T/resolve-hook"; run_chain; name='rebase conflict resolved by the coder: READY with Rebase line'
check test "$code" -eq 0; check count_is agent-agy 2; check contains build/logs/task.chain.md 'Rebase: resolved a.txt'; check count_is agent-deepseek 1; check test "$(cat a.txt)" = $'resolved\ntwo'; check git merge-base --is-ancestor main HEAD
fi
if case_wanted 'rebase unresolvable needs pm'; then
reset_case; setup_branch conflict; makebrief 'true'; before=$(git rev-parse HEAD); run_chain; name='rebase unresolvable: NEEDS-PM, branch and work unchanged'
check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: rebase conflict: a.txt'; check test "$(git rev-parse HEAD)" = "$before"; check test "$(cat a.txt)" = $'task\ntwo'; check test ! -d .git/rebase-merge; check count_is agent-deepseek 0
fi
if case_wanted 'rebase red verify after resolution needs pm'; then
reset_case; setup_branch conflict; makebrief 'false'; before=$(git rev-parse HEAD); export CODER_HOOK="$T/resolve-hook"; run_chain; name='rebase resolved but Verify red: NEEDS-PM rebase conflict, branch restored'
check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: rebase conflict: a.txt'; check test "$(git rev-parse HEAD)" = "$before"; check test "$(cat a.txt)" = $'task\ntwo'
fi
if case_wanted 'rebase up-to-date branch is untouched'; then
reset_case; setup_branch none; makebrief 'true'; before=$(git rev-parse HEAD); run_chain; name='rebase: up-to-date branch needs no rebase'
check test "$code" -eq 0; check not_contains build/logs/task.chain.md 'Rebase:'; check test "$(git rev-parse HEAD)" = "$before"; check count_is agent-agy 1
fi
if case_wanted 'rebase rerun from rebase brings READY chain current'; then
reset_case; setup_branch none; makebrief 'test -f b.txt || true'; run_chain
git add -A; git commit -qm work; git checkout -q main; printf 'x\n' > b.txt; git add b.txt; git commit -qm 'main adds b'; git update-ref refs/remotes/origin/main main; git checkout -q task
"$SOURCE/bin/agent-chain" --rerun task --from rebase >/dev/null 2>&1; code=$?; name='rebase: --rerun --from rebase catches a READY chain up'
check test "$code" -eq 0; check git merge-base --is-ancestor main HEAD; check contains build/logs/task.chain.md 'Rebase: clean'
fi
if case_wanted 'rebase staged index restored on failure'; then
reset_case; setup_branch conflict; git add a.txt; makebrief 'true'; run_chain; name='rebase failure restores the staged index'
check test "$code" -eq 6; check test "$(git diff --cached --name-only)" = a.txt; check test "$(cat a.txt)" = $'task\ntwo'
fi
if case_wanted 'rebase conflicted filename with space'; then
reset_case; git checkout -qf main; git reset -q --hard "$BASE0"; printf 'one\n' > 'sp ace*.txt'; git add -A; git commit -qm sp; BASE0=$(git rev-parse HEAD)
setup_branch none; git checkout -q main; printf 'main\n' > 'sp ace*.txt'; git commit -qam m; git update-ref refs/remotes/origin/main main; git checkout -q task; printf 'task\n' > 'sp ace*.txt'
cat > "$T/resolve-sp" <<'SH'
if grep -q '^<<<<<<<' 'sp ace*.txt' 2>/dev/null; then printf 'resolved\n' > 'sp ace*.txt'; fi
SH
makebrief 'grep -q resolved "sp ace*.txt"'; export CODER_HOOK="$T/resolve-sp"; run_chain; name='rebase resolves a conflicted file whose name has a space and a glob character'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Rebase: resolved'
git rm -qf 'sp ace*.txt' 2>/dev/null; git checkout -qf main 2>/dev/null; git reset -q --hard "$BASE0"
fi
if case_wanted 'rebase base moves during the chain'; then
reset_case; setup_branch none; makebrief 'true'; rm -f "$T/moved"
cat > "$T/move-hook" <<'SH'
[[ -e $T/moved ]] && exit 0; : > "$T/moved"
new=$(git commit-tree "$(git rev-parse 'main^{tree}')" -p main -m moved); git update-ref refs/heads/main "$new"; git update-ref refs/remotes/origin/main "$new"
SH
export CODER_HOOK="$T/move-hook" T; run_chain; name='rebase: base moving during the chain is rebased before READY'
check test "$code" -eq 0; check git merge-base --is-ancestor main HEAD; check contains build/logs/task.chain.md 'Rebase: clean'
fi
if case_wanted 'rebase base keeps moving'; then
reset_case; setup_branch none; cat > "$T/move-always" <<'SH'
new=$(git commit-tree "$(git rev-parse 'main^{tree}')" -p main -m moved); git update-ref refs/heads/main "$new"; git update-ref refs/remotes/origin/main "$new"
SH
makebrief "bash $T/move-always"; run_chain; name='rebase: base still moving after the retry limit is NEEDS-PM, never READY'
check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: rebase blocked'
fi
if case_wanted 'rebase stale tracking ref'; then
reset_case; setup_branch none; makebrief 'true'
git config --unset-all remote.origin.fetch 2>/dev/null; git checkout -q main; printf 'x\n' > b.txt; git add b.txt; git commit -qm 'main adds b'; git checkout -q task
run_chain; name='rebase: a stale origin/<base> ref is ignored, the fetched commit is the base'
check test "$code" -eq 0; check contains build/logs/task.chain.md 'Rebase: clean'; check git merge-base --is-ancestor main HEAD; check test "$(git rev-parse refs/remotes/origin/main)" = "$BASE0"
git config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
fi
if case_wanted 'rebase resolver prompt has base brief text'; then
reset_case; setup_branch none; git checkout -q main; printf 'main\ntwo\n' > a.txt; mkdir -p docs/tasks; printf '# OTHER-BRIEF-MARKER-4242\n' > docs/tasks/other.md; git add a.txt docs/tasks; git commit -qm 'main edits a with brief'; git update-ref refs/remotes/origin/main main; git checkout -q task; printf 'task\ntwo\n' > a.txt
makebrief 'grep -q resolved a.txt'; export CODER_HOOK="$T/resolve-hook"; run_chain; name='rebase: the resolver prompt carries the base-side brief contents, not only paths'
check test "$code" -eq 0; check contains "$T/calls" 'OTHER-BRIEF-MARKER-4242'
rm -rf docs/tasks
fi
if case_wanted 'rebase task-pr refuses when behind'; then
reset_case; setup_branch clean; makebrief 'true'; git commit -qam work; git branch -m task task/task
out=$("$SOURCE/bin/agent-task" pr task 2>&1); code=$?; name='rebase: agent-task pr refuses a branch behind the base and names the catch-up command'
check test "$code" -ne 0; check test "$(grep -c -- 'agent-chain --rerun task --from rebase' <<<"$out")" -ge 1; check test "$(git rev-parse HEAD)" = "$(git rev-parse task/task)"; check test -z "$(git log --format=%s -1 | grep 'main adds b')"; git branch -m task/task task
fi
if case_wanted 'rebase no tracking ref fetches remote base'; then
reset_case; setup_branch none; makebrief 'true'
rm -rf "$T/origin.git"; git clone -q --bare . "$T/origin.git"; git remote remove origin 2>/dev/null; git remote add origin "$T/origin.git"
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
