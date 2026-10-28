#!/usr/bin/env bash
# Offline acceptance tests for configuration, task/PR lifecycle, review posting and brief lookup.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "$T"' EXIT
FAIL=0

result() {
    local label=$1
    shift
    if "$@"; then echo "ok   $label"; else echo "FAIL $label"; FAIL=1; fi
}

new_repo() {
    local name=$1 base=${2:-main} repo bare
    repo="$T/$name"
    bare="$T/$name.git"
    git init -q --bare "$bare"
    git init -q -b "$base" "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf 'initial\n' >"$repo/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm initial
    git -C "$repo" remote add origin "$bare"
    git -C "$repo" push -q -u origin "$base"
    printf '%s\n' "$repo"
}

FAKEBIN="$T/fakebin"; mkdir -p "$FAKEBIN"
export GH_LOG="$T/gh.log" GH_BODY_LOG="$T/gh-body.log" GH_INPUT_LOG="$T/gh-input.log"
touch "$GH_LOG" "$GH_BODY_LOG" "$GH_INPUT_LOG"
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
    if [[ "$*" == *"headRefOid"* ]]; then
        [[ -n ${GH_STATE:-} ]] || exit 1
        echo "${GH_STATE} ${GH_HEAD:-}"
    elif [[ "$*" == *"state"* ]]; then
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
elif [[ $1 == pr && $2 == comment ]]; then
    echo "https://example.test/comment/1"
elif [[ $1 == repo && $2 == view ]]; then
    echo "owner/repo"
elif [[ $1 == api ]]; then
    cat >>"$GH_INPUT_LOG"
    echo '{"html_url":"https://example.test/review/1"}'
fi
GH
chmod +x "$FAKEBIN/gh"

# 1. Defaults.
R1=$(new_repo defaults)
defaults=$(cd "$R1" && {
    agent-kit config repo.base_branch
    agent-kit config repo.branch_prefix
    agent-kit config pm.briefs_dir
    agent-kit config agents.allowed
})
expected=$(printf 'main\ntask/\n%s/docs/tasks\ncodex\ndeepseek\nqwen\nclaude' "$R1")
result "config defaults and four allowed agents" test "$defaults" = "$expected"

# 2. Invalid enum and unknown key.
R2=$(new_repo invalid)
printf '[review]\npost = "loud"\n' >"$R2/.agent-kit.toml"
(cd "$R2" && agent-kit config review.post >"$T/invalid.out" 2>"$T/invalid.err"); invalid_status=$?
rm "$R2/.agent-kit.toml"
(cd "$R2" && agent-kit config repo.foo >"$T/unknown.out" 2>"$T/unknown.err"); unknown_status=$?
invalid_ok() { [[ $invalid_status == 2 && $unknown_status == 2 ]] && grep -q review.post "$T/invalid.err" && grep -q repo.foo "$T/unknown.err"; }
result "invalid value and unknown key exit 2 with key" invalid_ok

# 3. Configured base branch and prefix.
R3=$(new_repo branch develop)
printf '[repo]\nbase_branch = "develop"\nbranch_prefix = "feat/"\n' >"$R3/.agent-kit.toml"
mkdir -p "$R3/docs/tasks"; printf '# X1 — Branch\n\n## Goal\nG\n' >"$R3/docs/tasks/X1.md"
git -C "$R3" add .agent-kit.toml; git -C "$R3" commit -qm config; git -C "$R3" push -q
git -C "$R3" branch main; git -C "$R3" switch -q main
(cd "$R3" && agent-task start X1 >"$T/start-main.out" 2>"$T/start-main.err"); main_status=$?
git -C "$R3" switch -q develop
(cd "$R3" && agent-task start X1 >"$T/start-dev.out" 2>"$T/start-dev.err"); dev_status=$?
branch_ok() { [[ $main_status == 1 && $dev_status == 0 && $(git -C "$R3" branch --show-current) == feat/X1 ]]; }
result "start honors base branch and branch prefix" branch_ok

# 4/5. External brief, check output and attribution none.
R4=$(new_repo external)
PM="$T/external-pm"; mkdir -p "$PM/tasks"
printf '# E1 — External\n\n## Goal\nOutside goal text\n\n## Acceptance\nWorks\n' >"$PM/tasks/E1.md"
printf '[repo]\ncheck = "echo CHECK-OK"\n\n[pm]\npm_dir = "%s"\nattribution = "none"\n' "$PM" >"$R4/.agent-kit.toml"
git -C "$R4" add .agent-kit.toml; git -C "$R4" commit -qm config; git -C "$R4" push -q
before=$(git -C "$R4" rev-parse HEAD)
(cd "$R4" && agent-task start E1 >/dev/null); start_external=$?
after=$(git -C "$R4" rev-parse HEAD)
: >"$GH_BODY_LOG"; unset GH_STATE GH_URL
(cd "$R4" && agent-task pr E1 >"$T/external-pr.out"); pr_external=$?
external_ok() { [[ $start_external == 0 && $before == "$after" && $pr_external == 0 && -f "$PM/tasks/E1.md" ]] && grep -q 'Outside goal text' "$GH_BODY_LOG"; }
body_ok() { grep -q CHECK-OK "$GH_BODY_LOG" && ! grep -q 'Claude Code' "$GH_BODY_LOG"; }
result "outside brief is neither committed nor removed and supplies Goal" external_ok
result "PR body includes check output and honors attribution none" body_ok

# 6. Done refuses before merge and removes branch after merge.
R6=$(new_repo done)
mkdir -p "$R6/docs/tasks"; printf '# D1 — Done\n\n## Goal\nG\n' >"$R6/docs/tasks/D1.md"
(cd "$R6" && agent-task start D1 >/dev/null)
unset GH_STATE GH_HEAD
(cd "$R6" && agent-task done D1 >"$T/done-no.out" 2>"$T/done-no.err"); done_no=$?
git -C "$R6" merge -q --no-ff task/D1 -m merge
git -C "$R6" push -q origin main
(cd "$R6" && agent-task done D1 >"$T/done-yes.out" 2>"$T/done-yes.err"); done_yes=$?
done_ok() { [[ $done_no == 1 && $done_yes == 0 ]] && grep -q 'not merged' "$T/done-no.err" && ! git -C "$R6" show-ref --verify --quiet refs/heads/task/D1; }
result "done refuses unmerged branch and deletes it after merge" done_ok

# 7. Inline review demotion and post=none.
R7=$(new_repo review)
printf '[review]\npost = "inline"\nlabel = "AI review"\n' >"$R7/.agent-kit.toml"
git -C "$R7" add .agent-kit.toml; git -C "$R7" commit -qm config; git -C "$R7" switch -qc review
printf 'initial\nadded\n' >"$R7/file.txt"; git -C "$R7" add file.txt; git -C "$R7" commit -qm change
printf 'file.txt:2 — in diff\nfile.txt:99 — out of diff\n' >"$T/findings.txt"
: >"$GH_LOG"; : >"$GH_INPUT_LOG"
(cd "$R7" && agent-review 12 "$T/findings.txt" --reviewer codex >/dev/null); review_status=$?
review_ok() {
    [[ $review_status == 0 ]] &&
    python3 - "$GH_INPUT_LOG" <<'PY'
import json, sys
p=json.load(open(sys.argv[1]))
assert len(p["comments"]) == 1
assert p["comments"][0]["body"].startswith("[AI review · codex]")
assert p["body"].startswith("[AI review · codex]")
assert "out of diff" in p["body"]
PY
}
result "review posts one prefixed inline and one prefixed body finding" review_ok
printf '[review]\npost = "none"\nlabel = "AI review"\n' >"$R7/.agent-kit.toml"
: >"$GH_LOG"
(cd "$R7" && agent-review 12 "$T/findings.txt" --reviewer codex >"$T/review-none.out"); none_status=$?
none_ok() { [[ $none_status == 0 && ! -s "$GH_LOG" ]] && grep -q '\[AI review · codex\]' "$T/review-none.out"; }
result "review post none prints locally without calling gh" none_ok

# 8. agent-run finds a configured briefs directory.
R8=$(new_repo runbrief)
mkdir -p "$R8/pm/tasks"; printf '# T9\n\n## Goal\nConfigured\n' >"$R8/pm/tasks/T9.md"
printf '[pm]\nbriefs_dir = "pm/tasks"\n' >"$R8/.agent-kit.toml"
export AGENT_RUNS_DIR="$T/runs"; mkdir -p "$AGENT_RUNS_DIR"
(cd "$R8" && agent-run T9 -- true >/dev/null)
brief=$(python3 -c "import json; print(json.load(open('$AGENT_RUNS_DIR/T9.run.json'))['brief'])")
result "agent-run registry uses configured briefs_dir" test "$brief" = "$R8/build/logs/T9.brief.md"

exit "$FAIL"
