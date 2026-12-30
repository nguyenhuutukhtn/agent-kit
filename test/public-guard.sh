#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Offline acceptance tests for agent-kit public-guard (commit, push, forge text, hooks, opt-in).
export AGENT_NOTIFY=0
set -euo pipefail

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

export PATH="$REPO_ROOT/bin:$PATH"
export AGENT_RUNS_DIR="$WORK_DIR/runs"
mkdir -p "$AGENT_RUNS_DIR"

PUB_NAME="public.handle"
PUB_EMAIL="12345+pubhandle""@""users.noreply.github.com"
PRIV_NAME="Private Person"
PRIV_EMAIL="person""@""acme-corp.internal"
SECRET_TOKEN="acme""-corp"
PRIV_HOME="/home""/secretosuser"

# Write a minimal fake guard config directory without duplicating public-sync fixtures.
# Arguments: $1 target config dir
write_guard_config() {
    local target=$1
    mkdir -p "$target"
    printf '{"name":"%s","email":"%s","allowed_identities":[{"name":"%s","email":"%s"}],"non_private_mailmap_emails":[],"allowed_home_names":["user"],"allowed_email_domains":["example.com","anthropic.com"],"allowed_gitleaks_secrets":[]}\n' \
        "$PUB_NAME" "$PUB_EMAIL" "$PUB_NAME" "$PUB_EMAIL" >"$target/identity.json"
    printf '%s <%s> %s <%s>\n' "$PUB_NAME" "$PUB_EMAIL" "$PRIV_NAME" "$PRIV_EMAIL" >"$target/mailmap"
    printf 'regex:(?i)%s==>client-a\n' "$SECRET_TOKEN" >"$target/replacements.txt"
    printf 'private/\n' >"$target/dropped-paths.txt"
}

GUARD_DIR="$WORK_DIR/guard-config"
write_guard_config "$GUARD_DIR"

# Locate the pinned gitleaks v8.24.3 binary from env, repo build dir, guard dir, or common worktree parent.
resolve_gitleaks() {
    local candidate common_dir
    if [[ -n ${AGENT_KIT_GITLEAKS:-} && -x ${AGENT_KIT_GITLEAKS} ]]; then
        printf '%s\n' "$AGENT_KIT_GITLEAKS"
        return 0
    fi
    for candidate in "$REPO_ROOT/build/public-sync/gitleaks" "$HOME/.config/agent-kit/public-guard/gitleaks"; do
        if [[ -x $candidate ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    common_dir=$(git -C "$REPO_ROOT" rev-parse --git-common-dir 2>/dev/null || true)
    if [[ -n $common_dir ]]; then
        if [[ $common_dir != /* ]]; then
            common_dir="$REPO_ROOT/$common_dir"
        fi
        candidate="$(cd "$common_dir/.." 2>/dev/null && pwd)/build/public-sync/gitleaks"
        if [[ -x $candidate ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi
    echo "FAIL: pinned gitleaks v8.24.3 not found (set AGENT_KIT_GITLEAKS or install at build/public-sync/gitleaks)" >&2
    return 1
}

REAL_GITLEAKS=$(resolve_gitleaks)
export AGENT_KIT_PUBLIC_GUARD_DIR="$GUARD_DIR"
export AGENT_KIT_GITLEAKS="$REAL_GITLEAKS"

# Count lines in a file with whitespace stripped.
# Arguments: $1 file path
line_count() {
    wc -l <"$1" | tr -d ' '
}

# Write a file using a printf format string with the synthetic private token substituted.
# Arguments: $1 destination file, $2 printf format string
write_secret_file() {
    # shellcheck disable=SC2059
    printf "$2" "$SECRET_TOKEN" >"$1"
}

# Run a command in the current working directory and assert it exits non-zero.
# Arguments: $1 label, $2... command and args
expect_fail() {
    local label=$1 output
    shift
    if output=$("$@" 2>&1); then
        echo "FAIL: expected failure for $label" >&2
        return 1
    fi
    printf '%s\n' "$output"
}

# Clear the stubbed gh call log, run a command expected to fail, and verify zero gh calls.
# Arguments: $1 label, $2 expected substring, $3... command and args
expect_blocked_without_gh() {
    local label=$1 expected=$2 output count
    shift 2
    : >"$GH_CALL_LOG"
    output=$(expect_fail "$label" env PATH="$STUB_BIN:$PATH" "$@")
    grep -Fq "$expected" <<<"$output"
    count=$(line_count "$GH_CALL_LOG")
    [[ "$count" == "0" ]] || {
        echo "FAIL: expected 0 gh calls for $label, got $count" >&2
        return 1
    }
}

# Create a temp git repo with a local bare origin and public author identity.
# Arguments: $1 directory name, $2 opt-in ("true" or "false"), $3 optional bare origin path
make_repo() {
    local name=$1 opt_in=$2 target bare
    target="$WORK_DIR/$name"
    bare=${3:-"$WORK_DIR/$name.git"}
    mkdir -p "$(dirname "$bare")" "$(dirname "$target")"
    git init -q --bare "$bare"
    git init -q -b main "$target"
    (
        cd "$target"
        git config user.name "$PUB_NAME"
        git config user.email "$PUB_EMAIL"
        git config commit.gpgsign false
        printf 'build/\n' >.gitignore
        printf 'initial\n' >file.txt
        printf '[public]\nguard = %s\n' "$opt_in" >.agent-kit.toml
        git add -A
        git commit -qm "initial"
        git remote add origin "$bare"
        git push -q -u origin main
    )
    printf '%s\n' "$target"
}

# ---- Output 1: commit block, label-only stderr, override succeeds & logs ----
REPO_COMMIT=$(make_repo repo-commit true)
(
    cd "$REPO_COMMIT"
    agent-kit public-guard install >/dev/null
    write_secret_file notes.txt 'line one\nclient: %s\n'
    git add notes.txt
    COMMIT_OUTPUT=$(expect_fail "private commit" git commit -m "add notes")
    grep -Fq "notes.txt:2 private-pattern" <<<"$COMMIT_OUTPUT"
    if grep -Fqi "acme" <<<"$COMMIT_OUTPUT"; then
        echo "FAIL: commit output leaked private word: $COMMIT_OUTPUT" >&2
        exit 1
    fi
    AGENT_KIT_ALLOW_PRIVATE="approved demo reason" git commit -qm "add notes"
    test -f "$GUARD_DIR/overrides.log"
    [[ "$(line_count "$GUARD_DIR/overrides.log")" == "1" ]]
    grep -Fq $'\tstaged\tapproved demo reason\t' "$GUARD_DIR/overrides.log"

    # Home paths are blocked; allowed public identity email passes in text surfaces.
    printf 'home: %s/project\n' "$PRIV_HOME" >home.txt
    git add home.txt
    HOME_OUTPUT=$(expect_fail "private home path" git commit -m "add home")
    grep -Fq "home.txt:1 generic-home-path" <<<"$HOME_OUTPUT"
    git reset -q HEAD home.txt && rm -f home.txt

    printf 'contact: %s\n' "$PUB_EMAIL" >contact.txt
    git add contact.txt
    git commit -qm "allow public identity email"
)

# ---- Output 2: push blocks earlier commit (not tip), new branch leak, and non-public author ----
REPO_PUSH=$(make_repo repo-push true)
REMOTE_BEFORE=$(git -C "$REPO_PUSH.git" rev-parse refs/heads/main)
(
    cd "$REPO_PUSH"
    agent-kit public-guard install >/dev/null
    write_secret_file early.txt 'leak: %s\n'
    git add early.txt
    AGENT_KIT_ALLOW_PRIVATE="plant earlier commit" git commit -qm "earlier commit"
    printf 'clean now\n' >early.txt
    git add early.txt
    git commit -qm "clean tip"
    PUSH_OUTPUT=$(expect_fail "push with earlier leak" git push origin main)
    grep -Fq "early.txt:1 private-pattern" <<<"$PUSH_OUTPUT"
    if grep -Fqi "acme" <<<"$PUSH_OUTPUT"; then
        echo "FAIL: push output leaked private word: $PUSH_OUTPUT" >&2
        exit 1
    fi
)
[[ "$(git -C "$REPO_PUSH.git" rev-parse refs/heads/main)" == "$REMOTE_BEFORE" ]]

REPO_AUTHOR=$(make_repo repo-push-author true)
REMOTE_B_BEFORE=$(git -C "$REPO_AUTHOR.git" rev-parse refs/heads/main)
(
    cd "$REPO_AUTHOR"
    agent-kit public-guard install >/dev/null
    printf 'clean content\n' >clean.txt
    git add clean.txt
    GIT_AUTHOR_NAME="Private Author" GIT_AUTHOR_EMAIL="other@example.com" git commit -qm "wrong author"
    PUSH_AUTHOR_OUTPUT=$(expect_fail "push with non-public author" git push origin main)
    grep -Fq "identity" <<<"$PUSH_AUTHOR_OUTPUT"
    [[ "$(git -C "$REPO_AUTHOR.git" rev-parse refs/heads/main)" == "$REMOTE_B_BEFORE" ]]

    # New branch with leak is blocked before anything reaches remote; clean new branch and delete succeed.
    git reset -q --hard "$REMOTE_B_BEFORE"
    git switch -qc feature/bad
    write_secret_file bad-branch.txt 'branch leak %s\n'
    git add bad-branch.txt
    AGENT_KIT_ALLOW_PRIVATE="plant branch leak" git commit -qm "branch leak"
    NEW_BRANCH_OUTPUT=$(expect_fail "new branch leak push" git push origin feature/bad)
    grep -Fq "bad-branch.txt:1 private-pattern" <<<"$NEW_BRANCH_OUTPUT"
    ! git -C "$REPO_AUTHOR.git" show-ref --verify --quiet refs/heads/feature/bad

    git switch -q main
    git switch -qc feature/clean
    printf 'safe feature\n' >feat.txt
    git add feat.txt
    git commit -qm "clean feature"
    git push -q origin feature/clean
    git push -q origin --delete feature/clean
)

# ---- Output 3: forge posting paths block before ANY gh call (zero calls recorded) ----
STUB_BIN="$WORK_DIR/stubbin"
mkdir -p "$STUB_BIN"
export GH_CALL_LOG="$WORK_DIR/gh-calls.log"
: >"$GH_CALL_LOG"
cat >"$STUB_BIN/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALL_LOG"
exit 99
GH
chmod +x "$STUB_BIN/gh"

REPO_FORGE=$(make_repo repo-forge true)
(
    cd "$REPO_FORGE"
    mkdir -p docs/tasks build/logs
    write_secret_file docs/tasks/T1.md '# T1 — Clean title\n\n## Goal\nMentions %s in body.\n'
    git add docs/tasks/T1.md
    git commit -qm "add brief"
    git push -q origin main
    agent-task start T1 >/dev/null 2>&1

    expect_blocked_without_gh "agent-task pr private body" "private-pattern" agent-task pr T1

    # agent-review posting (inline and summary) blocks before any gh call.
    write_secret_file "$WORK_DIR/findings.txt" 'file.txt:1 — finding mentioning %s\n'
    expect_blocked_without_gh "agent-review inline" "review-comment:" agent-review 1 "$WORK_DIR/findings.txt" --reviewer codex

    printf '[public]\nguard = true\n\n[review]\npost = "summary"\n' >.agent-kit.toml
    expect_blocked_without_gh "agent-review summary" "review-comment:" agent-review 1 "$WORK_DIR/findings.txt" --reviewer codex

    # agent-task comments --fix and --done block before any gh call.
    expect_blocked_without_gh "agent-task comments fix" "pr-comment-reply:" agent-task comments T1 --fix --run "$SECRET_TOKEN"

    DONE_GUARD_DIR="$WORK_DIR/done-guard-config"
    cp -a "$GUARD_DIR" "$DONE_GUARD_DIR"
    printf 'regex:(?i)fixed in==>replaced\n' >>"$DONE_GUARD_DIR/replacements.txt"
    expect_blocked_without_gh "agent-task comments done" "pr-comment-reply:" \
        env AGENT_KIT_PUBLIC_GUARD_DIR="$DONE_GUARD_DIR" agent-task comments T1 --done
)

# Workspace agent-task pr blocks before any gh call and before any partial push across repos.
WS_ROOT="$WORK_DIR/ws"
mkdir -p "$WS_ROOT/repos" "$WS_ROOT/docs/tasks"
printf '[workspace]\nrepos = ["repos/*"]\nworktrees_dir = "wt"\n\n[public]\nguard = true\n' >"$WS_ROOT/.agent-kit.toml"
WS_A_BARE="$WORK_DIR/origins/repo-a.git"
WS_B_BARE="$WORK_DIR/origins/repo-b.git"
make_repo ws/repos/repo-a true "$WS_A_BARE" >/dev/null
make_repo ws/repos/repo-b true "$WS_B_BARE" >/dev/null
WS_A_BEFORE=$(git -C "$WS_A_BARE" rev-parse refs/heads/main)
WS_B_BEFORE=$(git -C "$WS_B_BARE" rev-parse refs/heads/main)
write_secret_file "$WS_ROOT/docs/tasks/W1.md" '# W1 — Workspace PR\nRepo: repos/repo-a, repos/repo-b\nBase: main\n\n## Goal\nWorkspace body mentions %s.\n'
(
    cd "$WS_ROOT"
    agent-task start W1 >/dev/null 2>&1
    printf 'change a\n' >wt/repos.repo-a@task-W1/a.txt
    git -C wt/repos.repo-a@task-W1 add a.txt && git -C wt/repos.repo-a@task-W1 commit -qm "change a"
    printf 'change b\n' >wt/repos.repo-b@task-W1/b.txt
    git -C wt/repos.repo-b@task-W1 add b.txt && git -C wt/repos.repo-b@task-W1 commit -qm "change b"
    expect_blocked_without_gh "workspace agent-task pr" "private-pattern" agent-task pr W1
)
[[ "$(git -C "$WS_A_BARE" rev-parse refs/heads/main)" == "$WS_A_BEFORE" ]]
[[ "$(git -C "$WS_B_BARE" rev-parse refs/heads/main)" == "$WS_B_BEFORE" ]]
! git -C "$WS_A_BARE" show-ref --verify --quiet refs/heads/task/W1
! git -C "$WS_B_BARE" show-ref --verify --quiet refs/heads/task/W1

# ---- Output 4: missing config or missing gitleaks fail closed; non-opted-in repo unaffected ----
REPO_MISSING=$(make_repo repo-missing true)
(
    cd "$REPO_MISSING"
    agent-kit public-guard install >/dev/null
    printf 'hello\n' >ok.txt
    git add ok.txt
    MISSING_CONFIG_OUTPUT=$(expect_fail "missing config commit" env AGENT_KIT_PUBLIC_GUARD_DIR="$WORK_DIR/no-such-dir" git commit -m "ok")
    grep -Fq "config directory missing" <<<"$MISSING_CONFIG_OUTPUT"

    EMPTY_ALLOWED_DIR="$WORK_DIR/empty-allowed-guard"
    cp -a "$GUARD_DIR" "$EMPTY_ALLOWED_DIR"
    printf '{"name":"%s","email":"%s","allowed_identities":[],"non_private_mailmap_emails":[],"allowed_home_names":["user"],"allowed_email_domains":["example.com","anthropic.com"],"allowed_gitleaks_secrets":[]}\n' \
        "$PUB_NAME" "$PUB_EMAIL" >"$EMPTY_ALLOWED_DIR/identity.json"
    EMPTY_ALLOWED_OUTPUT=$(expect_fail "empty allowed_identities commit" env AGENT_KIT_PUBLIC_GUARD_DIR="$EMPTY_ALLOWED_DIR" git commit -m "ok")
    grep -Fq "allowed_identities" <<<"$EMPTY_ALLOWED_OUTPUT"

    MISSING_GITLEAKS_OUTPUT=$(expect_fail "missing gitleaks commit" env -u AGENT_KIT_GITLEAKS git commit -m "ok")
    grep -Fq "gitleaks" <<<"$MISSING_GITLEAKS_OUTPUT"

    git commit -qm "ok"
    MISSING_PUSH_CONFIG=$(expect_fail "missing config push" env AGENT_KIT_PUBLIC_GUARD_DIR="$WORK_DIR/no-such-dir" git push origin main)
    grep -Fq "config directory missing" <<<"$MISSING_PUSH_CONFIG"

    MISSING_PUSH_GITLEAKS=$(expect_fail "missing gitleaks push" env -u AGENT_KIT_GITLEAKS git push origin main)
    grep -Fq "gitleaks" <<<"$MISSING_PUSH_GITLEAKS"
)

REPO_OPT_OUT=$(make_repo repo-opt-out false)
(
    cd "$REPO_OPT_OUT"
    agent-kit public-guard install >/dev/null
    write_secret_file private-ok.txt 'mentions %s freely\n'
    git add private-ok.txt
    env -u AGENT_KIT_GITLEAKS AGENT_KIT_PUBLIC_GUARD_DIR="$WORK_DIR/no-such-dir" git commit -qm "opt-out commit"
)

# ---- Output 5: install idempotent, chains user hooks, works in worktree, manual check ----
REPO_HOOKS=$(make_repo repo-hooks true)
HOOK_LOG="$WORK_DIR/user-hooks.log"
WT_HOOKS="$WORK_DIR/repo-hooks-wt"
(
    cd "$REPO_HOOKS"
    mkdir -p .git/hooks
    printf '#!/usr/bin/env bash\necho "user-pre-commit" >>"%s"\n' "$HOOK_LOG" >.git/hooks/pre-commit
    printf '#!/usr/bin/env bash\nstdin_data=$(cat)\nprintf "user-pre-push:%%s\\n" "$stdin_data" >>"%s"\n' "$HOOK_LOG" >.git/hooks/pre-push
    chmod +x .git/hooks/pre-commit .git/hooks/pre-push

    agent-kit public-guard install >/dev/null
    agent-kit public-guard install >/dev/null

    printf 'safe change\n' >safe.txt
    git add safe.txt
    git commit -qm "clean with chained hook"
    git push -q origin main
    grep -Fq "user-pre-commit" "$HOOK_LOG"
    grep -Fq "user-pre-push:refs/heads/main" "$HOOK_LOG"

    git worktree add -q -b wt-branch "$WT_HOOKS"
    agent-kit public-guard check --range HEAD
)
(
    cd "$WT_HOOKS"
    agent-kit public-guard install >/dev/null
    write_secret_file wt-leak.txt 'wt leak %s\n'
    git add wt-leak.txt
    WORKTREE_OUTPUT=$(expect_fail "worktree private commit" git commit -m "wt leak")
    grep -Fq "wt-leak.txt:1 private-pattern" <<<"$WORKTREE_OUTPUT"

    MANUAL_STAGED=$(expect_fail "manual check staged" agent-kit public-guard check --staged)
    grep -Fq "wt-leak.txt:1 private-pattern" <<<"$MANUAL_STAGED"
)

printf 'clean text\n' >"$WORK_DIR/clean-text.txt"
write_secret_file "$WORK_DIR/bad-text.txt" 'bad %s text\n'
(cd "$REPO_HOOKS" && agent-kit public-guard check --text "$WORK_DIR/clean-text.txt")
MANUAL_TEXT=$(cd "$REPO_HOOKS" && expect_fail "manual check text" agent-kit public-guard check --text "$WORK_DIR/bad-text.txt")
grep -Fq "text:1 private-pattern" <<<"$MANUAL_TEXT"

echo "ok public-guard"
