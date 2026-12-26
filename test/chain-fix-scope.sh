#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Fix rounds run feature tests only: the fix prompt names failing + Verify tests; post-fix Verify reruns only failed/affected lines.
. "$(dirname "$0")/chain-lib.sh"
verify_two() { printf '## Verify\n\n```sh\necho A >> "$T/ranA"; true\necho B >> "$T/ranB"; cat tracked >/dev/null\n```\n' > brief.md; }
if case_wanted 'fix prompt lists only failing and named tests'; then
reset_case; verify_two; export REVIEW_VERDICT=FIX FIX_PATH=tracked; run_chain; unset REVIEW_VERDICT FIX_PATH
name='fix prompt: failing findings, the Verify lines, never the full suite'
check test "$code" -eq 0; check contains build/logs/task.fix.prompt 'a:1 — fix one'; check contains build/logs/task.fix.prompt 'echo A >> "$T/ranA"; true'
check contains build/logs/task.fix.prompt 'never the full suite'; check contains build/logs/task.fix.prompt 'Tests run:'; check not_contains build/logs/task.fix.prompt 'agent-brief verify'
fi
# Fixture suites: sA/sB write ranA/ranB; the map ties only `tracked` to sB. sF fails until the fix round changes tracked.
scope_fixture() {
 mkdir -p test; printf 'tracked sB sF\ntest/*.sh @self\n' > test/suite-map.txt
 printf 'echo A >> "$T/ranA"\n' > test/sA.sh; printf 'echo B >> "$T/ranB"\n' > test/sB.sh
 printf 'echo F >> "$T/ranF"; ! grep -qx initial tracked\n' > test/sF.sh
 rm -f "$T/ranA" "$T/ranB" "$T/ranC" "$T/ranF"
}
if case_wanted 'post-fix verify reruns only affected lines'; then
reset_case; scope_fixture
printf '## Verify\n\n```sh\nbash test/sA.sh\nbash test/sB.sh\necho C >> "$T/ranC"; cat tracked >/dev/null\n```\n' > brief.md
export REVIEW_VERDICT=FIX FIX_PATH=tracked; run_chain; unset REVIEW_VERDICT FIX_PATH
name='post-fix Verify: unmapped suite reused; mapped suite and literal-path line rerun'
check test "$code" -eq 0; check test "$(wc -l < "$T/ranA")" -eq 1; check test "$(wc -l < "$T/ranB")" -eq 2; check test "$(wc -l < "$T/ranC")" -eq 2; check contains build/logs/task.chain.md 'Verify reused: no changed path covered: tracked'
fi
if case_wanted 'post-fix verify reruns unknown coverage'; then
reset_case; scope_fixture
printf '## Verify\n\n```sh\necho A >> "$T/ranA"; true\n```\n' > brief.md
export REVIEW_VERDICT=FIX FIX_PATH=tracked; run_chain; unset REVIEW_VERDICT FIX_PATH
name='post-fix Verify: a line that is not a suite script reruns (fail closed)'
check test "$code" -eq 0; check test "$(wc -l < "$T/ranA")" -eq 2
fi
if case_wanted 'post-fix verify sees staged changes'; then
reset_case; scope_fixture
printf '## Verify\n\n```sh\nbash test/sB.sh\n```\n' > brief.md
export REVIEW_VERDICT=FIX FIX_PATH=tracked FIX_STAGE=1; run_chain; unset REVIEW_VERDICT FIX_PATH FIX_STAGE
name='post-fix Verify: a staged fix change reruns the covering line'
check test "$code" -eq 0; check test "$(wc -l < "$T/ranB")" -eq 2
git reset -q -- tracked; git checkout -- tracked
fi
if case_wanted 'post-fix verify reruns a failed line'; then
reset_case; scope_fixture
printf '## Verify\n\n```sh\nbash test/sA.sh\nbash test/sF.sh\n```\n' > brief.md
run_chain; first=$code; fails=$(wc -l < "$T/ranF")
echo fixed >> tracked; run_chain
name='Verify: a line that failed initially reruns after the fix and passes'
check test "$first" -eq 6; check test "$fails" -eq 2; check test "$code" -eq 0; check contains build/logs/task.chain.log 'Verify PASS: bash test/sF.sh'; check test "$(wc -l < "$T/ranF")" -eq 3
fi
if case_wanted 'post-fix verify from a Verify cwd subdir'; then
reset_case; scope_fixture; mkdir -p sub
printf '## Verify\nVerify cwd: sub\n\n```sh\nbash ../test/sA.sh\nbash ../test/sB.sh\n```\n' > brief.md
export REVIEW_VERDICT=FIX FIX_PATH=tracked; run_chain; unset REVIEW_VERDICT FIX_PATH
name='post-fix Verify: Verify cwd subdir resolves repo-root paths; mapped line reruns, unmapped is reused'
check test "$code" -eq 0; check test "$(wc -l < "$T/ranA")" -eq 1; check test "$(wc -l < "$T/ranB")" -eq 2
fi
suite_done
