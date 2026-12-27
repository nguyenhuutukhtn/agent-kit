#!/usr/bin/env bash
# GitLab forge adapter. Keep these signatures in sync with forge-github.sh.
# Descriptions go through stdin: a snap-installed glab has a private /tmp and cannot open mktemp files.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"

_forge_gitlab_view_field() {
    local ref=$1 field=$2 json
    json=$(glab mr view "$ref" -F json 2>/dev/null) || return $?
    "$AGENT_KIT_PYTHON" -c 'import json,sys; value=json.load(sys.stdin).get(sys.argv[1]); print(value) if value is not None else sys.exit(1)' "$field" <<<"$json"
}

forge_pr_state() {
    local state
    state=$(_forge_gitlab_view_field "$1" state) || return $?
    case $state in
        opened) printf 'OPEN\n' ;;
        merged) printf 'MERGED\n' ;;
        closed|locked) printf 'CLOSED\n' ;;
        *) return 1 ;;
    esac
}

forge_pr_url() {
    _forge_gitlab_view_field "$1" web_url
}

_forge_gitlab_plain_body() {
    awk '
        /^[[:space:]]*```/ {
            if (!fence) {
                fence = 1
                print "(code block omitted)"
            } else {
                fence = 0
            }
            next
        }
        !fence {
            gsub(/`/, "")
            print
        }
    ' "${1:--}"
}

forge_pr_create() {
    local err
    if ! err=$(glab mr create --draft --source-branch "$2" --target-branch "$1" --title "$3" \
        --description-file - --remove-source-branch --yes <"$4" 2>&1 >/dev/null); then
        printf 'forge: GitLab rejected the MR body (%s); retried as plain text\n' "${err:-no output}" >&2
        _forge_gitlab_plain_body "$4" | glab mr create --draft --source-branch "$2" --target-branch "$1" --title "$3" \
            --description-file - --remove-source-branch --yes >/dev/null || return $?
    fi
    forge_pr_url "$2"
}

forge_pr_edit() {
    # GitLab keeps Draft in the title: a plain new title marks the MR ready, which only the user may do.
    local title=$2 err
    [[ $(_forge_gitlab_view_field "$1" draft 2>/dev/null) == True ]] && title="Draft: $title"
    if ! err=$(glab mr update "$1" --title "$title" --description-file - <"$3" 2>&1 >/dev/null); then
        printf 'forge: GitLab rejected the MR body (%s); retried as plain text\n' "${err:-no output}" >&2
        _forge_gitlab_plain_body "$3" | glab mr update "$1" --title "$title" --description-file - >/dev/null || return $?
    fi
    forge_pr_url "$1"
}

forge_pr_merged_head() {
    local json state sha
    json=$(glab mr view "$1" -F json 2>/dev/null) || return $?
    state=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.load(sys.stdin).get("state", ""))' <<<"$json")
    sha=$("$AGENT_KIT_PYTHON" -c 'import json,sys; print(json.load(sys.stdin).get("sha", ""))' <<<"$json")
    [[ $state == merged && -n $sha ]] || return 1
    printf 'MERGED %s\n' "$sha"
}

forge_post_review() {
    local mode=$1 pr=$2 file=$3
    if [[ $mode == inline ]]; then
        echo 'agent-review: inline review not supported on gitlab; posted as summary' >&2
    fi
    glab mr note "$pr" -m "$(cat "$file")" >/dev/null || return $?
    forge_pr_url "$pr"
}
