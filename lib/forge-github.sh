#!/usr/bin/env bash
# GitHub forge adapter. A future adapter must implement these exact signatures:
#   forge_pr_state HEAD
#   forge_pr_url HEAD
#   forge_pr_body HEAD                     # prints the PR body
#   forge_pr_create BASE HEAD TITLE BODY_FILE
#   forge_pr_edit HEAD TITLE BODY_FILE
#   forge_pr_merged_head HEAD              # prints "STATE HEAD_OID"
#   forge_post_review MODE PR FILE          # MODE is inline (JSON) or summary (text)
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"

forge_pr_state() {
    gh pr view "$1" --json state --jq .state 2>/dev/null
}

forge_pr_url() {
    gh pr view "$1" --json url --jq .url 2>/dev/null
}

forge_pr_body() {
    local raw
    raw=$(gh pr view "$1" --json body) || return $?
    printf '%s' "$raw" | "$AGENT_KIT_PYTHON" -c 'import json,sys; sys.stdout.buffer.write(json.load(sys.stdin.buffer)["body"].encode("utf-8"))'
}

# Reset in-process PR-guard memo on source so external environment variables can never bypass the guard.
_FORGE_PR_GUARDED=""
_FORGE_PR_SURFACE="pr-body"

# Block outward GitHub text containing private data when public.guard is enabled.
# Arguments: $1 surface label, $2 text file path, $3 optional title text
# Returns: 0 when guard is disabled or passes, non-zero when blocked or misconfigured
forge_github_guard_text() {
    local surface=$1 file=$2 pr_title=${3:-} kit_binary guard_enabled
    kit_binary="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/agent-kit"
    [[ -x $kit_binary ]] || kit_binary=$(command -v agent-kit 2>/dev/null || true)
    [[ -n $kit_binary ]] || {
        echo "public-guard: agent-kit not found" >&2
        return 1
    }
    guard_enabled=$("$kit_binary" config public.guard) || return $?
    [[ $guard_enabled == true ]] || return 0
    if [[ -n $pr_title ]]; then
        "$kit_binary" public-guard check --text "$file" --surface "$surface" --title "$pr_title"
    else
        "$kit_binary" public-guard check --text "$file" --surface "$surface"
    fi
}

# Guard PR title/body unless already verified in-process by task-pr for this exact file and title.
# Arguments: $1 body file path, $2 PR title
_forge_guard_pr_once() {
    local body_path=$1 heading=$2
    if [[ "$_FORGE_PR_GUARDED" == "$body_path:$heading" ]]; then
        _FORGE_PR_GUARDED=""
        return 0
    fi
    forge_github_guard_text "$_FORGE_PR_SURFACE" "$body_path" "$heading"
}

# Create a GitHub PR after checking title and body with public-guard.
# Arguments: $1 base branch, $2 head branch, $3 PR title, $4 body file path
forge_pr_create() {
    _forge_guard_pr_once "$4" "$3" || return $?
    gh pr create --base "$1" --head "$2" --title "$3" --body-file "$4"
}

# Edit a GitHub PR after checking title and body with public-guard.
# Arguments: $1 head branch, $2 PR title, $3 body file path
forge_pr_edit() {
    _forge_guard_pr_once "$3" "$2" || return $?
    gh pr edit "$1" --title "$2" --body-file "$3" >/dev/null || return $?
    forge_pr_url "$1"
}

forge_pr_merged_head() {
    gh pr view "$1" --json state,headRefOid --jq '.state + " " + .headRefOid' 2>/dev/null
}

# Post an inline or summary review to GitHub after checking the composed file.
# Arguments: $1 review mode (inline|summary), $2 PR number, $3 review payload file path
forge_post_review() {
    local mode=$1 pr=$2 file=$3 owner_repo
    forge_github_guard_text "review-comment" "$file" || return $?
    if [[ $mode == summary ]]; then
        gh pr comment "$pr" --body-file "$file"
        return
    fi
    owner_repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
    gh api "repos/$owner_repo/pulls/$pr/reviews" --method POST --input - <"$file" |
        "$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.load(sys.stdin)["html_url"])'
}
