#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Acceptance tests for check reuse in the chain, main checkout and detached check modes.
export AGENT_NOTIFY=0
set -uo pipefail
CHECK_REUSE_LIB_ONLY=1
. "$(dirname "${BASH_SOURCE[0]}")/check-reuse.sh"
unset CHECK_REUSE_LIB_ONLY

# Counts normal check-reuse lines in a file.
reused() { grep -c '^check reused (' "$1"; }
# Counts lines in a file, or zero when it is missing.
line_count() { [[ -e $1 ]] && wc -l <"$1" | tr -d ' ' || echo 0; }

setup_chain_fake
setup_chain_repo chainreuse
export FAKE_REVIEW_VERDICTS=PASS
(cd "$REPO" && agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/chain1.out" 2>&1); c1=$?
git -C "$REPO" add -A && git -C "$REPO" commit -qm coded
chain_head=$(git -C "$REPO" rev-parse --short HEAD)
(cd "$REPO" && agent-task check C1 >"$T/chain1.check" 2>&1); c2=$?
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/chain1b.out" 2>&1); c4=$?
(cd "$REPO" && agent-task pr C1 >/dev/null 2>"$T/chain1.pr"); c3=$?
result "chain check pass is reused by manual check and pr after commit" test "$c1|$c2|$c3|$(line_count "$T/chainreuse.count")|$(reused "$T/chain1.check")|$(reused "$T/chain1.pr")" = "0|0|0|1|1|1"
result "chain check stage reuses the HEAD record" test "$c4|$(grep -c "^check reused ($(git -C "$REPO" rev-parse --short HEAD~1), " "$REPO/build/logs/C1.chain.md")" = "0|1"

setup_chain_repo chainfix
rm -f "$T/review.C1-review"
export FAKE_REVIEW_VERDICTS='FIX PASS' FAKE_FIX_TOUCH="$REPO/file.txt"
(cd "$REPO" && agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/chain2.out" 2>&1); f1=$?
fx="$(grep -c "^v-file$" "$T/chainfix.verify")|$(grep -c "^v-other$" "$T/chainfix.verify")"
result "fix round reruns the Verify line covering the changed file, reuses the other; full check once" test "$f1|$fx|$(line_count "$T/chainfix.count")" = "0|2|1|1"
unset FAKE_REVIEW_VERDICTS FAKE_FIX_TOUCH

# Outside-Owns edit after a passing check changes the tree hash: rerun --from check reruns the check, --from join re-Verifies.
setup_chain_repo chainout
rm -f "$T/review.C1-review"; export FAKE_REVIEW_VERDICTS=PASS
(cd "$REPO" && agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/out.chain" 2>&1)
# Prints the tree hash from a chain entry file.
th() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["tree_hash"])' "$AGENT_RUNS_DIR/chains/C1.entry"; }
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/out0.out" 2>&1); o0=$?
h_before=$(th); n0=$(line_count "$T/chainout.count")
result "unchanged tree: rerun --from check reuses the check" test "$o0|$(grep -c 'check reused' "$REPO/build/logs/C1.chain.md")|$n0" = "0|1|1"
printf 'outside\n' >"$REPO/outside.txt"
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/out1.out" 2>&1); o1=$?
result "outside-Owns edit changes the tree hash" test "$h_before" != "$(th)"
result "outside-Owns edit: rerun --from check runs check again" test "$o1|$(line_count "$T/chainout.count")" = "0|$((n0 + 1))"
rm -f "$T/chainout.verify"
printf 'outside2\n' >>"$REPO/outside.txt"
(cd "$REPO" && agent-chain --rerun C1 --from join >"$T/out2.out" 2>&1)
result "outside-Owns edit: rerun --from join re-runs Verify" test -s "$T/chainout.verify"
# Deleting a clean tracked outside-Owns file also changes the hash and reruns the check.
git -C "$REPO" add outside.txt && git -C "$REPO" commit -qm tracked-outside
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/out3.out" 2>&1)
h_tracked=$(th); n1=$(line_count "$T/chainout.count")
rm -f "$REPO/outside.txt"
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/out4.out" 2>&1); o4=$?
result "outside-Owns tracked deletion changes the tree hash" test "$h_tracked" != "$(th)"
result "outside-Owns tracked deletion: rerun --from check runs check again" test "$o4|$(line_count "$T/chainout.count")" = "0|$((n1 + 1))"
unset FAKE_REVIEW_VERDICTS

# build/ is excluded from the hash even when it is not gitignored.
setup_chain_repo chainbuild
: >"$REPO/.gitignore"; git -C "$REPO" add .gitignore; git -C "$REPO" commit -qm unignore-build
rm -f "$T/review.C1-review"; export FAKE_REVIEW_VERDICTS=PASS
(cd "$REPO" && agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/outb.chain" 2>&1)
hb=$(th); mkdir -p "$REPO/build/other"; printf 'x\n' >"$REPO/build/other/x.txt"; printf 'y\n' >"$REPO/build/logs/unrelated.txt"
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/outb1.out" 2>&1); ob=$?
result "change under build/ (not ignored) keeps the tree hash and reuses the check" test "$ob|$hb|$(grep -c 'check reused' "$REPO/build/logs/C1.chain.md")" = "0|$(th)|1"
unset FAKE_REVIEW_VERDICTS

# Chain Verify PASS of the repo.typecheck command (bin/agent-chain path) records typecheck reuse.
setup_chain_repo chaintc
sed -i 's|^base_branch = "main"$|base_branch = "main"\ntypecheck = "echo CVTC"|' "$REPO/.agent-kit.toml"
printf '# C1 — Chain typecheck\nSize: S · Owns: `file.txt`\n\n## Output\n- Change file\n\n## Verify\n```sh\necho CVTC\n```\n' >"$REPO/docs/tasks/C1.md"
git -C "$REPO" add .agent-kit.toml && git -C "$REPO" commit -qm typecheck
export FAKE_REVIEW_VERDICTS=PASS
(cd "$REPO" && agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/chain3.out" 2>&1); t1=$?
(cd "$REPO" && agent-task check C1 --force >"$T/chain3.check" 2>&1)
result "chain Verify PASS of repo.typecheck is reused by agent-task check (no --verbose)" test "$t1|$(grep -c 'typecheck ok (reused)' "$T/chain3.check")" = "0|1"
unset FAKE_REVIEW_VERDICTS

# 5. check/pr from the main checkout use the task's worktree; no worktree keeps the refusal.
setup_check_repo wtmain "echo run >> $T/wtmain.count; echo CHECK-OK"
git -C "$REPO" checkout -q main
git -C "$REPO" worktree add -q "$T/wtmain-R1" task/R1
(cd "$REPO" && agent-task check R1 >"$T/wtmain.o1" 2>&1); w1=$?
result "check from the main checkout runs in the task worktree" test "$w1|$(line_count "$T/wtmain.count")|$(git -C "$REPO" branch --show-current)" = "0|1|main"
git -C "$REPO" worktree remove --force "$T/wtmain-R1"
(cd "$REPO" && agent-task check R1 >"$T/wtmain.o2" 2>&1); w2=$?
result "check from the main checkout without a worktree still refuses" test "$w2|$(grep -c 'refusing: must be on' "$T/wtmain.o2")" = "1|1"

# 6. check --detach through the CLI: from the main checkout, --base, --pr, and refusal without a worktree.
# Prints the detached check state when its record exists.
detach_state() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/checks/R1.json" 2>/dev/null; }
# Waits for a detached check to leave running.
detach_wait() { local i; for i in $(seq 1 150); do [[ $(detach_state) == running || -z $(detach_state) ]] || return 0; sleep 0.2; done; return 1; }
setup_check_repo detach "echo run >> $T/detach.count; echo CHECK-OK"
git -C "$REPO" checkout -q main
(cd "$REPO" && agent-task check R1 --detach --base main >"$T/detach.o0" 2>&1); d0=$?
result "check --detach without a worktree refuses at once" test "$d0|$(grep -c 'refusing: must be on' "$T/detach.o0")|$(detach_state)" = "1|1|"
git -C "$REPO" worktree add -q "$T/detach-R1" task/R1
: >"$GH_LOG"
(cd "$REPO" && agent-task check R1 --detach --pr --base main >"$T/detach.o1" 2>&1); d1=$?
detach_wait
result "check --detach --pr --base from the main checkout passes in the worktree" test "$d1|$(detach_state)|$(line_count "$T/detach.count")|$(grep -c '^pr ' "$GH_LOG")" = "0|pass|1|$(grep -c '^pr ' "$GH_LOG")" -a "$(grep -c '^pr ' "$GH_LOG")" -ge 1
result "check --detach log lives in the task worktree" test -s "$T/detach-R1/build/logs/R1.detach.txt"
git -C "$REPO" worktree remove --force "$T/detach-R1"

# 7. Detached check --pr catches up a moved origin/<base>: clean-merge reuse opens the PR;
# a clean merge whose rerun fails keeps the merge commit and prints the reason + next command.
cat >"$T/catchup-check.sh" <<'SH'
#!/usr/bin/env bash
echo run >> "$3"
n=$(wc -l <"$3")
if [ "$n" -eq 1 ]; then
    touch "$1"
    while [ ! -e "$2" ]; do sleep 0.05; done
fi
if [ "${4:-}" = fail2 ] && [ "$n" -ge 2 ]; then exit 1; fi
echo CHECK-OK
SH
chmod +x "$T/catchup-check.sh"

# Creates a catch-up fixture repo with a dry-run suite selector and counting check.
setup_catchup_repo() {
    local name=$1 check_body=$2
    REPO=$(new_repo "$name")
    mkdir -p "$REPO/test"
    cat >"$REPO/test/all.sh" <<'SH'
#!/usr/bin/env bash
if [ "${AGENT_TEST_DRY:-}" != 1 ]; then echo FIXTURE-CHECK; exit 0; fi
base=${AGENT_TASK_BASE:-}
changed=$(git diff --name-only --no-renames "$base" 2>/dev/null)
selected=
for path in $changed; do
    case $path in
        *.py|*.sh) selected="${selected:+$selected }static-full" ;;
        file.txt) selected="${selected:+$selected }suite-file" ;;
        other.txt) selected="${selected:+$selected }suite-other" ;;
    esac
done
names=$(printf '%s\n' "$selected" | tr ' ' '\n' | grep -v '^$' | sort -u | tr '\n' ' ')
names=${names% }
[ -n "$names" ] || names=none
count=$(printf '%s\n' "$names" | tr ' ' '\n' | grep -v '^none$' | grep -c . || true)
echo "SELECT $count/2 suites (base ${base:0:7}): $names"
SH
    chmod +x "$REPO/test/all.sh"
    printf 'line1\nline2\nline3\nline4\nline5\n' >"$REPO/file.txt"
    printf 'main\n' >"$REPO/other.txt"
    cat >"$REPO/.agent-kit.toml" <<TOML
[repo]
forge = "github"
base_branch = "main"
check = "$check_body"
check_ignore_paths = ["docs/STATUS.md", "docs/tasks/*", "docs/reports/*"]
TOML
    finish_fixture_config
    printf '# R1 — Catch-up\n\n## Goal\nG\n\n## Acceptance\nA\n' >"$REPO/docs/tasks/R1.md"
    (cd "$REPO" && agent-task start R1 >/dev/null 2>&1)
}

# Advances origin/main from a separate clone and prints the new main commit.
advance_origin_main() {
    local repo=$1 snippet=$2 adv
    adv=$(mktemp -d "$T/advance.XXXXXX")
    git clone -q -b main "$repo.git" "$adv"
    git -C "$adv" config user.email test@example.com
    git -C "$adv" config user.name Test
    (cd "$adv" && eval "$snippet")
    git -C "$adv" add -A
    git -C "$adv" commit -qm main-work
    git -C "$adv" push -q origin main
    git -C "$adv" rev-parse HEAD
}
# Waits for a file to appear (bounded) so tests wait on a condition, not a fixed sleep.
wait_file() { local i; for i in $(seq 1 300); do [[ -e $1 ]] && return 0; sleep 0.05; done; return 1; }
# Reads one field from the detached check record.
detach_value() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]) or "")' "$AGENT_RUNS_DIR/checks/R1.json" "$1" 2>/dev/null; }

setup_catchup_repo detachreuse "bash $T/catchup-check.sh $T/detachreuse.ready $T/detachreuse.release $T/detachreuse.count"
printf 'task\n' >>"$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
: >"$GH_LOG"
rm -f "$AGENT_RUNS_DIR/checks/R1.json"
(cd "$REPO" && agent-task check R1 --detach --pr --force >"$T/detachreuse.start" 2>&1); dr=$?
wait_file "$T/detachreuse.ready"; dr_ready=$?
main_sha=$(advance_origin_main "$REPO" 'printf "main\n" >> other.txt')
: >"$T/detachreuse.release"
detach_wait
result "detached check --pr catches up a moved main, reuses the check, and opens the PR" test "$dr|$dr_ready|$(detach_state)|$(detach_value pr_url)|$(line_count "$T/detachreuse.count")|$(git -C "$REPO" rev-list --merges --count HEAD)|$(git -C "$REPO" merge-base --is-ancestor "$main_sha" HEAD && echo merged || echo missing)" = "0|0|pass|https://example.test/pr/1|1|1|merged"
result "detached check --pr logs the clean-merge reuse and creates the PR" bash -c 'grep -q "check reused after clean merge" "$1" && grep -q "^pr create " "$2"' _ "$REPO/build/logs/R1.detach.txt" "$GH_LOG"

setup_catchup_repo detachfail "bash $T/catchup-check.sh $T/detachfail.ready $T/detachfail.release $T/detachfail.count fail2"
printf 'task\n' >>"$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
: >"$GH_LOG"
rm -f "$AGENT_RUNS_DIR/checks/R1.json"
(cd "$REPO" && agent-task check R1 --detach --pr --force >"$T/detachfail.start" 2>&1); df=$?
wait_file "$T/detachfail.ready"; df_ready=$?
main_sha=$(advance_origin_main "$REPO" "sed -i '1s/^/main-/' file.txt")
: >"$T/detachfail.release"
detach_wait
result "detached check --pr keeps the clean merge when the rerun fails and opens no PR" test "$df|$df_ready|$(detach_state)|$(detach_value pr_url)|$(line_count "$T/detachfail.count")|$(git -C "$REPO" rev-parse HEAD^2)|$(grep -c '^pr create ' "$GH_LOG")" = "0|0|fail||2|$main_sha|0"
result "detached check --pr prints the failure reason and next command" bash -c 'grep -q "refusing: check failed after merging origin/main into task/R1; run: agent-task check R1 --verbose" "$1"' _ "$REPO/build/logs/R1.detach.txt"

setup_catchup_repo detachconflict "echo CHECK-OK"
sed -i '2s/.*/task-line/' "$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
advance_origin_main "$REPO" "sed -i '2s/.*/main-line/' file.txt" >/dev/null
before=$(git -C "$REPO" rev-parse HEAD)
: >"$GH_LOG"
(cd "$REPO" && agent-task pr R1 --catch-up >"$T/detachconflict.out" 2>"$T/detachconflict.err"); dc=$?
result "pr --catch-up aborts a conflicting merge and prints the next command" test "$dc|$(git -C "$REPO" rev-parse HEAD)|$(git -C "$REPO" rev-parse -q --verify MERGE_HEAD || true)|$(grep -c 'refusing: merge conflict with origin/main on task/R1; run: agent-chain --rerun R1 --from rebase' "$T/detachconflict.err")|$(grep -c '^pr create ' "$GH_LOG")" = "1|$before||1|0"

setup_catchup_repo plainrefuse "echo run >> $T/plainrefuse.count; echo CHECK-OK"
printf 'task\n' >>"$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
mkdir -p "$REPO/build/logs"; : >"$REPO/build/logs/R1.chain.md"
advance_origin_main "$REPO" 'printf "main\n" >> other.txt' >/dev/null
before=$(git -C "$REPO" rev-parse HEAD)
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/plainrefuse.err"); pr=$?
result "plain pr keeps the behind-base refusal" test "$pr|$(grep -c 'refusing: task/R1 is behind origin/main by 1 commit(s)' "$T/plainrefuse.err")|$(git -C "$REPO" rev-parse HEAD)|$(line_count "$T/plainrefuse.count")" = "1|1|$before|0"

setup_catchup_repo detachskip "echo run >> $T/detachskip.count; echo CHECK-OK"
repo_dir=$REPO
printf 'doc\n' >"$repo_dir/docs/guide.md"
(cd "$repo_dir" && git add docs/guide.md && git commit -qm docs-only)
: >"$GH_LOG"
rm -f "$AGENT_RUNS_DIR/checks/R1.json"
(cd "$repo_dir" && agent-task check R1 --detach --pr >"$T/detachskip.start" 2>&1); ds=$?
detach_wait
skipped=$(grep -c '^check skipped: no code change' "$repo_dir/build/logs/R1.detach.txt")
got="$ds|$(detach_state)|$(detach_value pr_url)|$(line_count "$T/detachskip.count")|$(grep -c '^pr create ' "$GH_LOG")|$skipped"
result "detached check --pr skips repo.check on docs-only diff and still opens the PR" test "$got" = "0|pass|https://example.test/pr/1|0|1|1"

# 8. check catches up a clean behind branch before checking: clean disjoint merge reuses the P1 pass;
# a path changed on both sides runs the full suite; a git conflict aborts and restores HEAD and worktree.
setup_catchup_repo catchupadd "echo run >> $T/catchupadd.count; echo CHECK-OK"
printf 'task\n' >>"$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
(cd "$REPO" && agent-task check R1 >"$T/catchupadd.first" 2>&1); ca1=$?
advance_origin_main "$REPO" 'printf "main\n" >> other.txt' >/dev/null
git -C "$REPO" fetch -q origin main
(cd "$REPO" && agent-task check R1 >"$T/catchupadd.second" 2>&1); ca2=$?
result "check catches up behind branch and reuses P1 after clean disjoint merge" test "$ca1|$ca2|$(line_count "$T/catchupadd.count")|$(git -C "$REPO" rev-list --merges --count HEAD)|$(grep -c '^check reused after clean merge' "$T/catchupadd.second")" = "0|0|1|1|1"

setup_catchup_repo catchupshared "echo run >> $T/catchupshared.count; echo CHECK-OK"
sed -i '2s/.*/task-line/' "$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
(cd "$REPO" && agent-task check R1 >/dev/null 2>&1); cs1=$?
advance_origin_main "$REPO" "sed -i '4s/.*/main-line/' file.txt" >/dev/null
git -C "$REPO" fetch -q origin main
(cd "$REPO" && agent-task check R1 >"$T/catchupshared.out" 2>&1); cs2=$?
result "check runs full suite after clean catch-up with a path changed on both sides" test "$cs1|$cs2|$(line_count "$T/catchupshared.count")|$(git -C "$REPO" rev-list --merges --count HEAD)|$(grep -c '^clean-merge reuse: no (b: paths changed on both sides: file.txt)$' "$T/catchupshared.out")" = "0|0|2|1|1"

setup_catchup_repo catchupconflict "echo run >> $T/catchupconflict.count; echo CHECK-OK"
sed -i '2s/.*/task-line/' "$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
advance_origin_main "$REPO" "sed -i '2s/.*/main-line/' file.txt" >/dev/null
git -C "$REPO" fetch -q origin main
before=$(git -C "$REPO" rev-parse HEAD); before_status=$(git -C "$REPO" status --porcelain)
(cd "$REPO" && agent-task check R1 >"$T/catchupconflict.out" 2>&1); cc=$?
result "check catch-up conflict aborts, lists the path, and restores HEAD and porcelain" test "$((cc != 0))|$(git -C "$REPO" rev-parse HEAD)|$(git -C "$REPO" status --porcelain)|$(git -C "$REPO" rev-parse -q --verify MERGE_HEAD || true)|$(line_count "$T/catchupconflict.count")|$(grep -c '^catch-up conflict: file.txt$' "$T/catchupconflict.out")" = "1|$before|$before_status||0|1"

setup_catchup_repo catchupcurrent "echo run >> $T/catchupcurrent.count; echo CHECK-OK"
printf 'task\n' >>"$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
(cd "$REPO" && agent-task check R1 >"$T/catchupcurrent.out" 2>&1); cu=$?
result "check not behind creates no merge commit" test "$cu|$(git -C "$REPO" rev-list --merges --count HEAD)|$(line_count "$T/catchupcurrent.count")" = "0|0|1"

setup_catchup_repo catchupdirty "echo run >> $T/catchupdirty.count; echo CHECK-OK"
printf 'task\n' >>"$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
advance_origin_main "$REPO" 'printf "main\n" >> other.txt' >/dev/null
git -C "$REPO" fetch -q origin main
printf 'dirty\n' >>"$REPO/file.txt"
(cd "$REPO" && agent-task check R1 >"$T/catchupdirty.out" 2>&1); cdirty=$?
result "check on a dirty behind branch skips catch-up with one line and no merge" test "$cdirty|$(git -C "$REPO" rev-list --merges --count HEAD)|$(grep -c '^catch-up skipped: dirty tree$' "$T/catchupdirty.out")" = "0|0|1"

setup_catchup_repo catchupoff "echo run >> $T/catchupoff.count; echo CHECK-OK"
printf 'task\n' >>"$REPO/file.txt"
printf '[chain]\ncatch_up = "off"\n' >>"$REPO/.agent-kit.toml"
git -C "$REPO" add -A && git -C "$REPO" commit -qm task-work
advance_origin_main "$REPO" 'printf "main\n" >> other.txt' >/dev/null
git -C "$REPO" fetch -q origin main
(cd "$REPO" && agent-task check R1 >"$T/catchupoff.out" 2>&1); co=$?
result "chain.catch_up = off keeps check from merging a behind branch" test "$co|$(git -C "$REPO" rev-list --merges --count HEAD)|$(grep -c 'catch-up' "$T/catchupoff.out")" = "0|0|0"

# 9. pr after a check that caught up opens with no second merge or check; pr --catch-up after another
# base move applies the clean-merge reuse rule.
setup_catchup_repo catchuppr "echo run >> $T/catchuppr.count; echo CHECK-OK"
printf 'task\n' >>"$REPO/file.txt"
git -C "$REPO" add file.txt && git -C "$REPO" commit -qm task-work
(cd "$REPO" && agent-task check R1 >/dev/null 2>&1); cpr1=$?
advance_origin_main "$REPO" 'printf "main\n" >> other.txt' >/dev/null
git -C "$REPO" fetch -q origin main
(cd "$REPO" && agent-task check R1 >"$T/catchuppr.check" 2>&1); cpr2=$?
: >"$GH_LOG"
(cd "$REPO" && agent-task pr R1 >"$T/catchuppr.pr.out" 2>"$T/catchuppr.pr.err"); cpr3=$?
result "pr after catching-up check opens with no second merge and no second check" test "$cpr1|$cpr2|$cpr3|$(line_count "$T/catchuppr.count")|$(git -C "$REPO" rev-list --merges --count HEAD)|$(grep -c '^pr create ' "$GH_LOG")|$(grep -c '^check reused (' "$T/catchuppr.pr.err")" = "0|0|0|1|1|1|1"
advance_origin_main "$REPO" 'printf "main2\n" >> other.txt' >/dev/null
(cd "$REPO" && agent-task pr R1 --catch-up >"$T/catchuppr.pr2.out" 2>"$T/catchuppr.pr2.err"); cpr4=$?
result "pr --catch-up when base moved again reuses the clean merge" test "$cpr4|$(line_count "$T/catchuppr.count")|$(git -C "$REPO" rev-list --merges --count HEAD)|$(cat "$T/catchuppr.pr2.out" "$T/catchuppr.pr2.err" | grep -c '^check reused after clean merge')" = "0|1|2|1"

if [[ $FAIL == 0 ]]; then echo "PASS check-reuse-2"; else exit 1; fi
