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

if [[ $FAIL == 0 ]]; then echo "PASS check-reuse-2"; else exit 1; fi
