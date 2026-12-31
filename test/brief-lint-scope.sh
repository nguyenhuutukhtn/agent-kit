. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
if [[ -z ${R:-} ]]; then
    exec bash "$(dirname "${BASH_SOURCE[0]}")/brief-lint.sh"
fi
# Sourced by test/brief-lint.sh: Verify runs feature tests only; the whole suite is the PR gate.
scope_brief() { # name verify-command [extra header line]
    printf '# %s\nOwns: `lib/`\n%s\n\n## Verify\n\n```sh\n%s\n```\n' "$1" "${3:-}" "$2" >"$R/docs/tasks/$1.md"
}
scope_lint() { lint_repo "$1"; }
mkdir -p "$R/lib"; printf 'x\n' >"$R/lib/x.txt"; git -C "$R" add -A; git -C "$R" commit -qm scope-fixtures
scope_brief SC1 'for f in test/chain-*.sh; do bash "$f"; done'
scope_brief SC2 'bash test/all.sh'
scope_brief SC3 'make check'
scope_brief SC4 'true'
scope_brief SC5 'bash test/*.sh'
scope_brief SC6 'true' 'Verify-full: yes'
scope_brief SC7 'bash test/all.sh' 'Verify-full: yes — release gate'
scope_brief SC9 'npm test -- test/foo.test.js'
scope_brief SC10 'cd app && npm test'
scope_brief SC11 'true' $'Verify-full: yes\nReason: release gate needs everything'
scope_brief SC12 'true' $'Verify-full: yes\nReason:'
scope_brief SC13 $'bash test/a.sh\nbash test/b.sh\nbash test/c.sh\nbash test/d.sh\nbash test/e.sh'
scope_brief SC8 'echo test/a.sh test/b.sh test/c.sh test/d.sh test/e.sh'
out=$(scope_lint SC1); ok "lint rejects a loop over all suites of a kind" "$(has "$out" 'whole-suite Verify')|$(has "$out" 'suite-map')" "yes|yes"
out=$(scope_lint SC5); ok "lint rejects a glob over test files" "$(has "$out" 'whole-suite Verify')" "yes"
out=$(scope_lint SC2); ok "lint rejects test/all.sh" "$(has "$out" 'whole-suite Verify (full-check')" "yes"
out=$(AGENT_KIT_FAKE_CHECK='make check' scope_lint SC3); ok "lint rejects the repo.check command" "$(has "$out" 'whole-suite Verify (full-check')" "yes"
out=$(scope_lint SC3); ok "lint accepts make check when it is not repo.check" "$(has "$out" 'whole-suite')" "no"
out=$(scope_lint SC8); ok "lint rejects more than 4 suite files" "$(has "$out" '5 suite files, max 4')" "yes"
out=$(scope_lint SC13); ok "lint counts suite files across Verify lines" "$(has "$out" '5 suite files, max 4')" "yes"
out=$(scope_lint SC4); ok "lint accepts a focused Verify" "$(has "$out" 'whole-suite')" "no"
out=$(scope_lint SC7); ok "Verify-full: yes with a reason is allowed" "$(has "$out" 'whole-suite')|$(has "$out" 'Verify-full')" "no|no"
out=$(scope_lint SC6); ok "Verify-full: yes without a reason is an error" "$(has "$out" 'Verify-full: yes needs a reason')" "yes"
out=$(AGENT_KIT_FAKE_CHECK='npm test' scope_lint SC9); ok "lint accepts a focused command that merely contains repo.check" "$(has "$out" 'whole-suite')" "no"
out=$(AGENT_KIT_FAKE_CHECK='npm test' scope_lint SC10); ok "lint rejects repo.check as a command segment" "$(has "$out" 'whole-suite Verify (full-check')" "yes"
out=$(scope_lint SC11); ok "Verify-full: yes with a Reason: line is allowed" "$(has "$out" 'Verify-full')" "no"
out=$(scope_lint SC12); ok "Verify-full: yes with an empty Reason: line is an error" "$(has "$out" 'needs a reason')" "yes"
