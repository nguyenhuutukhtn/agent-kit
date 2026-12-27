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

forge_pr_create() {
    gh pr create --base "$1" --head "$2" --title "$3" --body-file "$4"
}

forge_pr_edit() {
    gh pr edit "$1" --title "$2" --body-file "$3" >/dev/null || return $?
    forge_pr_url "$1"
}

forge_pr_merged_head() {
    gh pr view "$1" --json state,headRefOid --jq '.state + " " + .headRefOid' 2>/dev/null
}

forge_post_review() {
    local mode=$1 pr=$2 file=$3 owner_repo
    if [[ $mode == summary ]]; then
        gh pr comment "$pr" --body-file "$file"
        return
    fi
    owner_repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
    gh api "repos/$owner_repo/pulls/$pr/reviews" --method POST --input - <"$file" |
        "$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.load(sys.stdin)["html_url"])'
}
