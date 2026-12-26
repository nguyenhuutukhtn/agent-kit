#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Acceptance tests for repo.check_ignore_paths, check record reuse (manual check, pr, chain) and the fix round running Verify lines only.
export AGENT_NOTIFY=0
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"
T="$(cd "$T" && pwd -P)"
trap '[[ -n ${KEEP:-} ]] || rm -rf "$T"' EXIT
export AGENT_RUNS_DIR="$T/runs"
FAIL=0

result() {
    local label=$1
    shift
    if "$@"; then echo "ok   $label"; else echo "FAIL $label"; FAIL=1; fi
}

FAKEBIN="$T/fakebin"; mkdir -p "$FAKEBIN"
export GH_LOG="$T/gh.log" GH_BODY_LOG="$T/gh-body.log"
touch "$GH_LOG" "$GH_BODY_LOG"
export PATH="$FAKEBIN:$PATH"
cat >"$FAKEBIN/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    if [[ ${args[i]} == --body-file ]]; then
        cat "${args[i+1]}" >>"$GH_BODY_LOG"
    fi
done
if [[ $1 == pr && $2 == view ]]; then
    if [[ "$*" == *"state"* ]]; then
        [[ -n ${GH_STATE:-} ]] || exit 1
        echo "$GH_STATE"
    elif [[ "$*" == *"url"* ]]; then
        [[ -n ${GH_URL:-} ]] || exit 1
        echo "$GH_URL"
    fi
elif [[ $1 == pr && $2 == create ]]; then
    echo "https://example.test/pr/1"
elif [[ $1 == pr && $2 == edit ]]; then
    :
fi
GH
chmod +x "$FAKEBIN/gh"

new_repo() {
    local name=$1 repo bare
    repo="$T/$name"
    bare="$T/$name.git"
    git init -q --bare "$bare"
    git init -q -b main "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    mkdir -p "$repo/docs/tasks" "$repo/docs/reports"
    printf 'initial\n' >"$repo/file.txt"
    printf 'status\n' >"$repo/docs/STATUS.md"
    printf 'build/\n' >"$repo/.gitignore"
    git -C "$repo" add file.txt docs/STATUS.md .gitignore
    git -C "$repo" commit -qm initial
    git -C "$repo" remote add origin "$bare"
    git -C "$repo" push -q -u origin main
    printf '%s\n' "$repo"
}

setup_check_repo() {
    local name=$1 check_cmd=$2 extra_repo_toml=${3:-}
    REPO=$(new_repo "$name")
    cat >"$REPO/.agent-kit.toml" <<TOML
[repo]
forge = "github"
base_branch = "main"
check = "$check_cmd"
$extra_repo_toml

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "none"
TOML
    git -C "$REPO" add .agent-kit.toml
    git -C "$REPO" commit -qm config
    git -C "$REPO" push -q -u origin main
    printf '# R1 — Reuse test\n\n## Goal\nG\n\n## Acceptance\nA\n' >"$REPO/docs/tasks/R1.md"
    (cd "$REPO" && agent-task start R1 >/dev/null 2>&1)
    printf 'work\n' >>"$REPO/file.txt"
    git -C "$REPO" commit -qam work
    unset GH_STATE GH_URL
}

# 1. Config default and validation for repo.check_ignore_paths.
RCFG=$(new_repo cfg)
cfg_def=$(cd "$RCFG" && agent-kit config repo.check_ignore_paths)
printf '[repo]\ncheck_ignore_paths = "docs/STATUS.md"\n' >"$RCFG/.agent-kit.toml"
(cd "$RCFG" && agent-kit config repo.check_ignore_paths >/dev/null 2>&1); cfg_bad=$?
printf '[repo]\ncheck_ignore_paths = ["docs/STATUS.md", "docs/tasks/*"]\n' >"$RCFG/.agent-kit.toml"
cfg_ok=$(cd "$RCFG" && agent-kit config repo.check_ignore_paths)
cfg_exp=$(printf 'docs/STATUS.md\ndocs/tasks/*')
result "config repo.check_ignore_paths default, validation, and array read" test "$cfg_def|$cfg_bad|$cfg_ok" = "|2|$cfg_exp"

# 2. Dirty ignored path does not block pr, is not committed, and pr skips repo.check.
setup_check_repo dirty-ign "echo run >> $T/dirty-ign.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md", "docs/tasks/*", "docs/reports/*"]'
printf 'pm edit\n' >>"$REPO/docs/STATUS.md"
git -C "$REPO" add docs/STATUS.md
: >"$GH_BODY_LOG"
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/dirty-ign.pr.err"); st_pr=$?
dirty_ign_count=$([[ -e $T/dirty-ign.count ]] && wc -l <"$T/dirty-ign.count" | tr -d ' ' || echo 0)
result "dirty ignored path allows pr without committing it and pr skips check" test "$st_pr|$dirty_ign_count|$(grep -c 'reusing check' "$T/dirty-ign.pr.err")|$(grep -c 'CHECK-OK' "$GH_BODY_LOG")|$(git -C "$REPO" status --porcelain -- docs/STATUS.md)|$(git -C "$REPO" show HEAD:docs/STATUS.md)" = "0|0|0|0|M  docs/STATUS.md|status"

# 3. Dirty non-ignored path still blocks pr without running check.
setup_check_repo dirty-nonign "echo run >> $T/dirty-nonign.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md"]'
printf 'dirty code\n' >>"$REPO/file.txt"
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/dirty-nonign.pr.err"); st_dirty=$?
dirty_nonign_count=$([[ -e $T/dirty-nonign.count ]] && wc -l <"$T/dirty-nonign.count" | tr -d ' ' || echo 0)
result "dirty non-ignored path still blocks pr and never runs check" test "$st_dirty|$dirty_nonign_count|$(grep -c 'working tree is dirty' "$T/dirty-nonign.pr.err")" = "1|0|1"

# 4. Manual check records a pass; reuse across check and pr; invalidation; failure; --force.
# Every case first proves a reuse, so each fails where no record exists (the base branch).
cnt() { [[ -e $1 ]] && wc -l <"$1" | tr -d ' ' || echo 0; }
reused() { grep -c '^check reused (' "$1"; }
setup_check_repo reuse "echo run >> $T/reuse.count; echo CHECK-OK" 'check_ignore_paths = ["docs/STATUS.md"]'
(cd "$REPO" && agent-task check R1 >"$T/reuse.o1" 2>&1); r1=$?
(cd "$REPO" && agent-task check R1 >"$T/reuse.o2" 2>&1); r2=$?
short=$(git -C "$REPO" rev-parse --short HEAD)
result "manual check reuses a passing record for the same HEAD" test "$r1|$r2|$(cnt "$T/reuse.count")|$(grep -c "^check reused ($short, [0-9-]*)$" "$T/reuse.o2")" = "0|0|1|1"
(cd "$REPO" && agent-task pr R1 >/dev/null 2>"$T/reuse.pr.err"); rp=$?
result "pr reuses the record for the same HEAD" test "$rp|$(cnt "$T/reuse.count")|$(reused "$T/reuse.pr.err")" = "0|1|1"
(cd "$REPO" && agent-task check R1 --force >"$T/reuse.o3" 2>&1); r3=$?
result "check --force reruns despite a record" test "$(reused "$T/reuse.o2")|$r3|$(cnt "$T/reuse.count")|$(grep -c 'reused' "$T/reuse.o3")" = "1|0|2|0"
(cd "$REPO" && agent-task check R1 >"$T/reuse.o4" 2>&1)
printf 'more\n' >>"$REPO/file.txt"
git -C "$REPO" commit -qam more
(cd "$REPO" && agent-task check R1 >"$T/reuse.o5" 2>&1)
result "new commit invalidates the record" test "$(reused "$T/reuse.o4")|$(cnt "$T/reuse.count")|$(reused "$T/reuse.o5")" = "1|3|0"
(cd "$REPO" && agent-task check R1 >"$T/reuse.o6" 2>&1)
printf 'dirty\n' >>"$REPO/file.txt"
(cd "$REPO" && agent-task check R1 >"$T/reuse.o7" 2>&1)
(cd "$REPO" && agent-task check R1 >"$T/reuse.o8" 2>&1)
git -C "$REPO" checkout -q -- file.txt
result "dirty tree invalidates the record and is never reused" test "$(reused "$T/reuse.o6")|$(cnt "$T/reuse.count")|$(reused "$T/reuse.o7")$(reused "$T/reuse.o8")" = "1|5|00"
setup_check_repo failing "echo run >> $T/fail.count; if [ -e $T/fail.flag ]; then exit 1; fi"
(cd "$REPO" && agent-task check R1 >/dev/null 2>&1); f1=$?
(cd "$REPO" && agent-task check R1 >"$T/fail.o2" 2>&1); f2=$?
touch "$T/fail.flag"
(cd "$REPO" && agent-task check R1 --force >/dev/null 2>&1); f3=$?
(cd "$REPO" && agent-task check R1 >"$T/fail.o4" 2>&1); f4=$?
rm -f "$T/fail.flag"
(cd "$REPO" && agent-task check R1 >"$T/fail.o5" 2>&1); f5=$?
result "failed check is never reused" test "$f1|$f2|$(reused "$T/fail.o2")|$f3|$f4|$f5|$(cnt "$T/fail.count")|$(reused "$T/fail.o4")$(reused "$T/fail.o5")" = "0|0|1|1|1|0|4|00"
setup_check_repo repoA "echo run >> $T/other.count; echo OK"
(cd "$REPO" && agent-task check R1 >/dev/null 2>&1)
(cd "$REPO" && agent-task check R1 >"$T/other.oA" 2>&1)
setup_check_repo repoB "echo run >> $T/other.count; echo OK"
(cd "$REPO" && agent-task check R1 >"$T/other.oB" 2>&1)
result "record from a different repo is not reused" test "$(reused "$T/other.oA")|$(reused "$T/other.oB")|$(cnt "$T/other.count")" = "1|0|2"
# Record store is best-effort; reuse rejects an empty or corrupt record.
setup_check_repo storefail "echo run >> $T/storefail.count; echo CHECK-OK"
(cd "$REPO" && agent-task check R1 >/dev/null 2>&1)
(cd "$REPO" && agent-task check R1 >"$T/storefail.o0" 2>&1)
store="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)/agent-kit-check"
rm -rf "$store"; : >"$store"
(cd "$REPO" && agent-task check R1 >"$T/storefail.o1" 2>&1); sf=$?
(cd "$REPO" && agent-task check R1 >"$T/storefail.o2" 2>&1)
result "unwritable record store keeps a passing check at exit 0" test "$(reused "$T/storefail.o0")|$sf|$(grep -c 'CHECK PASS' "$T/storefail.o1")|$(reused "$T/storefail.o2")|$(cnt "$T/storefail.count")" = "1|0|1|0|3"
setup_check_repo corrupt "echo run >> $T/corrupt.count; echo CHECK-OK"
(cd "$REPO" && agent-task check R1 >/dev/null 2>&1)
(cd "$REPO" && agent-task check R1 >"$T/corrupt.o1" 2>&1)
rec=$(printf '%s\n' "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)"/agent-kit-check/*)
: >"$rec"
(cd "$REPO" && agent-task check R1 >"$T/corrupt.o2" 2>&1)
printf 'garbage\n' >"$rec"
(cd "$REPO" && agent-task check R1 >"$T/corrupt.o3" 2>&1)
result "empty or corrupt record is not reused" test "$(reused "$T/corrupt.o1")|$(cnt "$T/corrupt.count")|$(reused "$T/corrupt.o2")$(reused "$T/corrupt.o3")" = "1|3|00"
# Record key includes the base merge-base: moving origin/<base> under the same HEAD misses.
setup_check_repo basekey "echo run >> $T/basekey.count; echo OK"
(cd "$REPO" && agent-task check R1 >/dev/null 2>&1)
(cd "$REPO" && agent-task check R1 >"$T/basekey.o1" 2>&1)
git -C "$REPO" update-ref refs/remotes/origin/main HEAD~3
(cd "$REPO" && agent-task check R1 >"$T/basekey.o2" 2>&1)
result "record key includes the base merge-base" test "$(reused "$T/basekey.o1")|$(reused "$T/basekey.o2")|$(cnt "$T/basekey.count")" = "1|0|2"
# A failed manual or --force check drops the chain cache <ID>.check.json.
setup_check_repo cachefail "echo run >> $T/cachefail.count; if [ -e $T/cachefail.flag ]; then exit 1; fi"
cache_file=$(cd "$HERE" && python3 -c 'import sys; sys.path.insert(0, "lib"); import pipeline; print(pipeline.check_cache_path("R1"))')
(cd "$HERE" && python3 -c 'import sys; sys.path.insert(0, "lib"); import pipeline; pipeline.write_check_cache("R1", "r", "h", 0, "head1")')
had=$([[ -e $cache_file ]] && echo 1 || echo 0)
touch "$T/cachefail.flag"
(cd "$REPO" && agent-task check R1 --force >/dev/null 2>&1); cf=$?
rm -f "$T/cachefail.flag"
result "failed check removes the chain check cache" test "$had|$cf|$([[ -e $cache_file ]] && echo 1 || echo 0)" = "1|1|0"
# Chain cache: only a pass on the same tree hash and HEAD is reused.
result "chain cache ignores a failed result or another HEAD" bash -c 'cd "$1" && export AGENT_RUNS_DIR="$2" && python3 -c "
import sys; sys.path.insert(0, \"lib\")
import pipeline
pipeline.write_check_cache(\"X1\", \"r\", \"h\", 1, \"head1\")
assert pipeline.read_check_cache(\"X1\", \"r\", \"h\", \"head1\") is None
pipeline.write_check_cache(\"X1\", \"r\", \"h\", 0, \"head1\")
assert pipeline.read_check_cache(\"X1\", \"r\", \"h\", \"head1\")
assert pipeline.read_check_cache(\"X1\", \"r\", \"h\", \"head2\") is None
"' _ "$HERE" "$T/runs"

# 4b. Chain: the check stage records its pass on the uncommitted tree; after commit, manual
# check and pr reuse it; a fix round runs only the brief Verify lines.
export AGENT_AGY_ACCOUNTS_DIR="$T/no-agy-accounts" AGENT_KIT_NO_ADDENDUM=1 AGENT_AGY_NO_MODEL_CHECK=1
export AGENT_KIT_CACHE="$T/cache" AGENT_KIT_NOW=2026-11-26T11:00:00Z
export AGENT_CHAIN_POLL_SECONDS=0.1 AGENT_CHAIN_WAIT_POLL_SECONDS=0.1 AGENT_CHAIN_WAIT_REGISTER_SECONDS=5
export AGENT_KIT_MODELS="$T/models.toml" FAKE_T="$T"
printf '[routing]\ncoding_high = ["codex-terra"]\n' >"$AGENT_KIT_MODELS"
cat >"$FAKEBIN/chain-fake" <<'SH'
#!/usr/bin/env bash
name=${0##*/}
case $name in
    agent-status|agent-notify) exit 0 ;;
    agent-route)
        [[ ${1:-} != pick ]] || exit 1
        printf 'fixed\n' >>"$FAKE_FIX_TOUCH"; exit 0 ;;
esac
id=$1; shift; prompt=
while [[ $# -gt 0 ]]; do case $1 in --*) shift 2 ;; *) prompt=$1; shift ;; esac; done
mkdir -p build/logs
if [[ $id == *-review ]]; then
    n=$(( $(cat "$FAKE_T/review.$id" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$FAKE_T/review.$id"
    set -- $FAKE_REVIEW_VERDICTS; shift $((n - 1)); v=${1:-PASS}
    if [[ $v == FIX ]]; then printf 'session: s\nfile.txt:1 — fix it\nVERDICT: FIX\n' >"build/logs/$id.out"
    else printf 'session: s\nVERDICT: PASS\n' >"build/logs/$id.out"; fi
    exit 0
fi
printf 'coded\n' >>file.txt
printf '# C1 report\n' >"docs/reports/$id.md"
printf '1. Change file — file.txt:1\n' >>"docs/reports/$id.md"
if [[ -n ${FAKE_EDIT_OUTSIDE:-} ]]; then
    printf 'coded-outside\n' >>outside.txt
    printf 'Outside Owns: outside.txt\n' >>"docs/reports/$id.md"
fi
printf '%s\n' '- Change file — file.txt:1' >"build/logs/$id.out"
SH
chmod +x "$FAKEBIN/chain-fake"
for x in agent-agy agent-deepseek agent-route agent-status agent-notify; do ln -sf chain-fake "$FAKEBIN/$x"; done
setup_chain_repo() {
    local name=$1
    REPO=$(new_repo "$name")
    mkdir -p "$REPO/test"
    printf 'echo v-file >> %s/%s.verify # covers file.txt\n' "$T" "$name" >"$REPO/test/v-file.sh"
    printf 'echo v-other >> %s/%s.verify # covers other.txt\n' "$T" "$name" >"$REPO/test/v-other.sh"
    printf 'file.txt v-file\nother.txt v-other\ntest/*.sh @self\n' >"$REPO/test/suite-map.txt"
    cat >"$REPO/.agent-kit.toml" <<TOML
[repo]
forge = "github"
base_branch = "main"
check = "echo run >> $T/$name.count; echo CHECK-OK"
check_ignore_paths = ["docs/STATUS.md", "docs/tasks/*", "docs/reports/*"]

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "none"
TOML
    git -C "$REPO" add .agent-kit.toml test
    git -C "$REPO" commit -qm config
    git -C "$REPO" push -q -u origin main
    printf '# C1 — Chain reuse\nSize: S · Owns: `file.txt`\n\n## Output\n- Change file\n\n## Verify\n```sh\nbash test/v-file.sh\nbash test/v-other.sh\n```\n' >"$REPO/docs/tasks/C1.md"
    (cd "$REPO" && agent-task start C1 >/dev/null 2>&1)
}
setup_chain_repo chainreuse
export FAKE_REVIEW_VERDICTS=PASS
(cd "$REPO" && agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/chain1.out" 2>&1); c1=$?
git -C "$REPO" add -A && git -C "$REPO" commit -qm coded
chain_head=$(git -C "$REPO" rev-parse --short HEAD)
(cd "$REPO" && agent-task check C1 >"$T/chain1.check" 2>&1); c2=$?
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/chain1b.out" 2>&1); c4=$?
(cd "$REPO" && agent-task pr C1 >/dev/null 2>"$T/chain1.pr"); c3=$?
result "chain check pass is reused by manual check and pr after commit" test "$c1|$c2|$c3|$(cnt "$T/chainreuse.count")|$(reused "$T/chain1.check")|$(reused "$T/chain1.pr")" = "0|0|0|1|1|1"
result "chain check stage reuses the HEAD record" test "$c4|$(grep -c "^check reused ($(git -C "$REPO" rev-parse --short HEAD~1), " "$REPO/build/logs/C1.chain.md")" = "0|1"

setup_chain_repo chainfix
rm -f "$T/review.C1-review"
export FAKE_REVIEW_VERDICTS='FIX PASS' FAKE_FIX_TOUCH="$REPO/file.txt"
(cd "$REPO" && agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/chain2.out" 2>&1); f1=$?
fx="$(grep -c "^v-file$" "$T/chainfix.verify")|$(grep -c "^v-other$" "$T/chainfix.verify")"
result "fix round reruns the Verify line covering the changed file, reuses the other; full check once" test "$f1|$fx|$(cnt "$T/chainfix.count")" = "0|2|1|1"
unset FAKE_REVIEW_VERDICTS FAKE_FIX_TOUCH

# Outside-Owns edit after a passing check changes the tree hash: rerun --from check reruns the check, --from join re-Verifies.
setup_chain_repo chainout
rm -f "$T/review.C1-review"; export FAKE_REVIEW_VERDICTS=PASS
(cd "$REPO" && agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/out.chain" 2>&1)
th() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["tree_hash"])' "$AGENT_RUNS_DIR/chains/C1.entry"; }
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/out0.out" 2>&1); o0=$?
h_before=$(th); n0=$(cnt "$T/chainout.count")
result "unchanged tree: rerun --from check reuses the check" test "$o0|$(grep -c 'check reused' "$REPO/build/logs/C1.chain.md")|$n0" = "0|1|1"
printf 'outside\n' >"$REPO/outside.txt"
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/out1.out" 2>&1); o1=$?
result "outside-Owns edit changes the tree hash" test "$h_before" != "$(th)"
result "outside-Owns edit: rerun --from check runs check again" test "$o1|$(cnt "$T/chainout.count")" = "0|$((n0 + 1))"
rm -f "$T/chainout.verify"
printf 'outside2\n' >>"$REPO/outside.txt"
(cd "$REPO" && agent-chain --rerun C1 --from join >"$T/out2.out" 2>&1)
result "outside-Owns edit: rerun --from join re-runs Verify" test -s "$T/chainout.verify"
# Deleting a clean tracked outside-Owns file also changes the hash and reruns the check.
git -C "$REPO" add outside.txt && git -C "$REPO" commit -qm tracked-outside
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/out3.out" 2>&1)
h_tracked=$(th); n1=$(cnt "$T/chainout.count")
rm -f "$REPO/outside.txt"
(cd "$REPO" && agent-chain --rerun C1 --from check >"$T/out4.out" 2>&1); o4=$?
result "outside-Owns tracked deletion changes the tree hash" test "$h_tracked" != "$(th)"
result "outside-Owns tracked deletion: rerun --from check runs check again" test "$o4|$(cnt "$T/chainout.count")" = "0|$((n1 + 1))"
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

# 5. Workspace mode: pr skips check and allows dirty ignored tracked/untracked files without committing them.
WS="$T/ws"
mkdir -p "$WS/repos" "$WS/docs/tasks"
git init -q --bare "$T/ws-app.git"
git init -q -b main "$WS/repos/app"
git -C "$WS/repos/app" config user.email test@example.com
git -C "$WS/repos/app" config user.name Test
mkdir -p "$WS/repos/app/docs"
printf 'app\n' >"$WS/repos/app/file.txt"
printf 'status\n' >"$WS/repos/app/docs/STATUS.md"
git -C "$WS/repos/app" add file.txt docs/STATUS.md
git -C "$WS/repos/app" commit -qm init
git -C "$WS/repos/app" remote add origin "$T/ws-app.git"
git -C "$WS/repos/app" push -q -u origin main
cat >"$WS/.agent-kit.toml" <<TOML
[workspace]
repos = ["repos/*"]
worktrees_dir = "wt"

[repo]
forge = "github"
base_branch = "main"
check = "echo run >> $T/ws.count; echo WS-OK"
check_ignore_paths = ["docs/STATUS.md", "docs/ignored-*"]

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "none"
TOML
cat >"$WS/docs/tasks/W1.md" <<'MD'
# W1 — Workspace pr skips check
Repo: repos/app · Base: main

## Goal
G

## Acceptance
A
MD
wt=$(cd "$WS" && agent-task start W1 2>/dev/null)
printf 'feature\n' >>"$wt/file.txt"
git -C "$wt" commit -qam feature
printf 'uncommitted workspace edit\n' >>"$wt/docs/STATUS.md"
printf 'untracked\n' >"$wt/docs/ignored-new"
unset GH_STATE GH_URL
(cd "$WS" && agent-task pr W1 >/dev/null 2>"$T/ws.pr.err"); ws_pr=$?
ws_count=$([[ -e $T/ws.count ]] && wc -l <"$T/ws.count" | tr -d ' ' || echo 0)
result "workspace pr skips check and allows dirty ignored files without committing them" test "$ws_pr|$ws_count|$(grep -c 'reusing check' "$T/ws.pr.err")|$(git -C "$wt" status --porcelain -- docs/STATUS.md)|$(git -C "$wt" show HEAD:docs/STATUS.md)" = "0|0|0| M docs/STATUS.md|status"
git -C "$wt" checkout -q -- docs/STATUS.md
rm "$wt/docs/ignored-new"

printf 'dirty code\n' >>"$wt/file.txt"
export GH_STATE=OPEN GH_URL=https://example.test/pr/1
(cd "$WS" && agent-task pr W1 >/dev/null 2>"$T/ws.dirty.err"); ws_dirty=$?
ws_count2=$([[ -e $T/ws.count ]] && wc -l <"$T/ws.count" | tr -d ' ' || echo 0)
result "workspace pr refuses dirty non-ignored file without running check" test "$ws_dirty|$ws_count2|$(grep -c 'working tree is dirty' "$T/ws.dirty.err")" = "1|0|1"

git -C "$wt" checkout -q -- file.txt
(cd "$WS" && agent-task check W1 >"$T/ws.c1" 2>&1); w1=$?
(cd "$WS" && agent-task check W1 >"$T/ws.c2" 2>&1); w2=$?
(cd "$WS" && agent-task pr W1 >/dev/null 2>"$T/ws.c3"); w3=$?
result "workspace check and pr never record or reuse" test "$w1|$w2|$w3|$(cnt "$T/ws.count")|$(cat "$T/ws.c1" "$T/ws.c2" "$T/ws.c3" | grep -c 'check reused')" = "0|0|0|2|0"

# Regression for consumer outside Owns: agent-task pr reuses the chain check record
# after commit when the checked tree included an outside-Owns edit.
setup_chain_repo chainpr
unset GH_STATE GH_URL
rm -f "$T/review.C1-review"
export FAKE_REVIEW_VERDICTS=PASS
(cd "$REPO" && FAKE_EDIT_OUTSIDE=1 agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/chainpr.out" 2>&1); p1=$?
git -C "$REPO" add -A && git -C "$REPO" commit -qm coded-outside
pcount=$(cnt "$T/chainpr.count")
(cd "$REPO" && agent-task pr C1 >/dev/null 2>"$T/chainpr.pr"); p2=$?
result "consumer agent-task pr reuses chain check record with outside-Owns change" test "$p1|$p2|$(cnt "$T/chainpr.count")|$pcount|$(reused "$T/chainpr.pr")" = "0|0|1|1|1"
# Consumer invalidation: a later outside-Owns change must not reuse the stale check record.
printf 'outside-again\n' >>"$REPO/outside.txt"
git -C "$REPO" commit -qam outside-again
(cd "$REPO" && agent-task pr C1 >/dev/null 2>"$T/chainpr2.pr"); p3=$?
result "consumer agent-task pr does not reuse check after a later outside-Owns change" test "$p3|$(cnt "$T/chainpr.count")|$(reused "$T/chainpr2.pr")" = "0|1|0"
# Consumer invalidation (manual check): a chain pass is not reused after an outside-Owns edit.
setup_chain_repo chainmanual
rm -f "$T/review.C1-review"; export FAKE_REVIEW_VERDICTS=PASS
(cd "$REPO" && agent-chain C1 --brief docs/tasks/C1.md --reviewer deepseek -- agent-agy C1 prompt >"$T/chainmanual.out" 2>&1); m1=$?
git -C "$REPO" add -A && git -C "$REPO" commit -qm coded
mcount=$(cnt "$T/chainmanual.count")
(cd "$REPO" && agent-task check C1 >"$T/chainmanual.c1" 2>&1); m2=$?
printf 'outside\n' >>"$REPO/outside.txt"
(cd "$REPO" && agent-task check C1 >"$T/chainmanual.c2" 2>&1); m3=$?
result "consumer manual check does not reuse chain record after outside-Owns edit" test "$m1|$m2|$m3|$(reused "$T/chainmanual.c1")|$(reused "$T/chainmanual.c2")|$(cnt "$T/chainmanual.count")" = "0|0|0|1|0|$((mcount + 1))"
# Gitignored files are excluded from the tree hash: an ignored edit keeps the hash and reuse.
printf 'ignored.out\n' >>"$REPO/.gitignore"
git -C "$REPO" add -A && git -C "$REPO" commit -qm settle
(cd "$REPO" && agent-task check C1 >"$T/chainmanual.c3" 2>&1)
mcount2=$(cnt "$T/chainmanual.count")
printf 'ignored\n' >"$REPO/ignored.out"
(cd "$REPO" && agent-task check C1 >"$T/chainmanual.c4" 2>&1); m4=$?
result "gitignored file edit keeps the tree hash and reuses the check" test "$m4|$(reused "$T/chainmanual.c4")|$(cnt "$T/chainmanual.count")" = "0|1|$mcount2"
unset FAKE_REVIEW_VERDICTS

# 5. check/pr from the main checkout use the task's worktree; no worktree keeps the refusal.
setup_check_repo wtmain "echo run >> $T/wtmain.count; echo CHECK-OK"
git -C "$REPO" checkout -q main
git -C "$REPO" worktree add -q "$T/wtmain-R1" task/R1
(cd "$REPO" && agent-task check R1 >"$T/wtmain.o1" 2>&1); w1=$?
result "check from the main checkout runs in the task worktree" test "$w1|$(cnt "$T/wtmain.count")|$(git -C "$REPO" branch --show-current)" = "0|1|main"
git -C "$REPO" worktree remove --force "$T/wtmain-R1"
(cd "$REPO" && agent-task check R1 >"$T/wtmain.o2" 2>&1); w2=$?
result "check from the main checkout without a worktree still refuses" test "$w2|$(grep -c 'refusing: must be on' "$T/wtmain.o2")" = "1|1"

# 6. check --detach through the CLI: from the main checkout, --base, --pr, and refusal without a worktree.
detach_state() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/checks/R1.json" 2>/dev/null; }
detach_wait() { local i; for i in $(seq 1 150); do [[ $(detach_state) == running || -z $(detach_state) ]] || return 0; sleep 0.2; done; return 1; }
setup_check_repo detach "echo run >> $T/detach.count; echo CHECK-OK"
git -C "$REPO" checkout -q main
(cd "$REPO" && agent-task check R1 --detach --base main >"$T/detach.o0" 2>&1); d0=$?
result "check --detach without a worktree refuses at once" test "$d0|$(grep -c 'refusing: must be on' "$T/detach.o0")|$(detach_state)" = "1|1|"
git -C "$REPO" worktree add -q "$T/detach-R1" task/R1
: >"$GH_LOG"
(cd "$REPO" && agent-task check R1 --detach --pr --base main >"$T/detach.o1" 2>&1); d1=$?
detach_wait
result "check --detach --pr --base from the main checkout passes in the worktree" test "$d1|$(detach_state)|$(cnt "$T/detach.count")|$(grep -c '^pr ' "$GH_LOG")" = "0|pass|1|$(grep -c '^pr ' "$GH_LOG")" -a "$(grep -c '^pr ' "$GH_LOG")" -ge 1
result "check --detach log lives in the task worktree" test -s "$T/detach-R1/build/logs/R1.detach.txt"
git -C "$REPO" worktree remove --force "$T/detach-R1"

if [[ $FAIL == 0 ]]; then echo "PASS check-reuse"; else exit 1; fi
