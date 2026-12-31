# agent-chain module: rebase stage. Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"
rebase_undo() {
    [[ -n $REBASE_ORIG && -n $REBASE_UNDO ]] || return 0
    local wd=${WORKTREE:-$ROOT} target=${REBASE_WIP:-$REBASE_ORIG}
    git -C "$wd" rebase --abort >/dev/null 2>&1 || true
    git -C "$wd" merge --abort >/dev/null 2>&1 || true
    git -C "$wd" reset -q --hard "$target" >>"$LOG" 2>&1 || true
    [[ $target == "$REBASE_ORIG" ]] || git -C "$wd" reset -q --mixed "$REBASE_ORIG" >>"$LOG" 2>&1 || true
    [[ -z ${REBASE_INDEX:-} ]] || git -C "$wd" read-tree "$REBASE_INDEX" >>"$LOG" 2>&1 || true
    REBASE_UNDO=
}

# Finish the rebase timing row.
# Arguments: $1 = note, $2 = 1 for a zero-second skipped row.
rebase_timing_done() {
    local note=$1 zero=${2:-0} start=${REBASE_TIMING_START:-}
    [[ -n $start ]] || return 0
    REBASE_TIMING_START=
    if [[ $zero == 1 ]]; then timing_add rebase --zero --note "$note"
    else timing_add rebase --start "$start" --note "$note"; fi
}

rebase_fail() { # $1 = reason
    REBASE_TIMING_NOTE=conflict
    rebase_undo
    chain_transition "$(printf '{"stage":"rebase","event":"conflict","files":%s,"reason":%s}' "$(json_string "${REBASE_FILES:-unknown}")" "$(json_string "$1")")"
    p_stage code fail --ended now --edge "$TR_EDGE"
    STATE=$TR_STATE
    finish
}

rebase_block() { # $1 = reason; the base cannot be checked, so the chain must not report READY
    REBASE_TIMING_NOTE=blocked
    rebase_undo
    chain_transition "$(printf '{"stage":"rebase","event":"blocked","reason":%s}' "$(json_string "$1")")"
    p_stage code fail --ended now --edge "$TR_EDGE"
    STATE=$TR_STATE
    finish
}

rebase_probe() { # sets REBASE_REF and REBASE_BEHIND; returns 1 when the base cannot be checked, 2 when not applicable
    [[ $CATCH_UP != at-check && -z $WORKSPACE_BASE ]] || return 2
    local wd=${WORKTREE:-$ROOT} base fetch_source
    base=$(resolve_base_branch)
    if git -C "$wd" rev-parse -q --verify "refs/remotes/origin/$base" >/dev/null 2>&1 || git -C "$wd" remote get-url origin >/dev/null 2>&1; then
        fetch_source=$(chain_py rebase fetch-source "$(git -C "$wd" rev-parse -q --verify "refs/remotes/origin/$base" >/dev/null 2>&1 && echo 1 || echo 0)" "$(git -C "$wd" remote get-url origin 2>/dev/null || true)") # no tracking ref: fetch by URL so the probe does not create it
        git -C "$wd" fetch -q "$fetch_source" "$base" >>"$LOG" 2>&1 || { REBASE_ERR="cannot fetch origin/$base"; return 1; }
        REBASE_REF=$(git -C "$wd" rev-parse -q --verify FETCH_HEAD 2>/dev/null) || { REBASE_ERR="cannot resolve origin/$base after fetch"; return 1; } # the commit just fetched, never a possibly stale origin/<base>
    elif git -C "$wd" rev-parse -q --verify "refs/heads/$base" >/dev/null 2>&1; then REBASE_REF=refs/heads/$base
    else REBASE_ERR="base branch $base not found"; return 1; fi
    REBASE_BEHIND=$(git -C "$wd" rev-list --count "HEAD..$REBASE_REF" 2>/dev/null) || { REBASE_ERR="cannot compare HEAD with $REBASE_REF"; return 1; }
}

rebase_resolve() { # $1 = worktree, $2 = base ref, $3... = conflicted files; one coder run over them
    local wd=$1 ref=$2 files
    shift 2
    files=$(printf '%s ' "$@")
    REBASE_FILES=$(printf '%s\n' "${REBASE_FILES//,/$'\n'}" "$@" | sed '/^$/d' | sort -u | paste -sd,)
    printf 'Rebase conflict for %s: %s was rebased onto %s and stopped on conflicts.\nConflicted files (resolve every conflict marker, keep both sides'"'"' intent): %s\nThis task brief: %s\nBriefs that landed on the base meanwhile (the other side): %s\n%s\nEdit only to resolve conflicts, run no git rebase/commit/add yourself, leave changes uncommitted, and keep your report (build/logs/%s.out) current.\n' \
        "$ID" "$ID" "$ref" "$files" "$BRIEF_PROMPT" "${REBASE_OTHERS:-none}" "$REBASE_OTHERS_TEXT" "$ID" >"$PRIVATE/rebase.prompt"
    if [[ $AUTO_CODER == 1 ]]; then
        if [[ ! -s $PRIVATE/coder.base.json ]]; then
            local pj; pj=$("$AGENT_KIT_PYTHON" "$LIB/pipeline.py" pick-route coding "$BRIEF_SIZE" "$BRIEF_RISK" "$ID" 2>>"$LOG") || pj=""
            [[ -n $pj ]] || rebase_fail 'no coding route available'
            "$AGENT_KIT_PYTHON" -c 'import json,sys; json.dump(json.loads(sys.argv[1])["argv"], open(sys.argv[2],"w"))' "$pj" "$PRIVATE/coder.base.json"
        fi
        "$AGENT_KIT_PYTHON" - "$PRIVATE/coder.base.json" "$PRIVATE/rebase.prompt" "$PRIVATE/rebase.cmd.json" <<'PYRB'
import json, sys
argv = json.load(open(sys.argv[1], encoding='utf-8')) + [open(sys.argv[2], encoding='utf-8').read()]
json.dump(argv, open(sys.argv[3], 'w', encoding='utf-8'))
PYRB
    else
        "$AGENT_KIT_PYTHON" - "$LIB" "$ROOT" "$ID" "$PRIVATE/rebase.prompt" "$PRIVATE/coder.cmd.json" "$PRIVATE/rebase.cmd.json" <<'PYRB' || rebase_fail 'cannot build coder command'
import json, sys
sys.path.insert(0, sys.argv[1])
import pipeline
orig = json.load(open(sys.argv[5], encoding='utf-8'))
json.dump(pipeline.build_resume_cmd(orig, sys.argv[2], sys.argv[3], open(sys.argv[4], encoding='utf-8').read()), open(sys.argv[6], 'w', encoding='utf-8'))
PYRB
    fi
    run_coder_with_held "$PRIVATE/rebase.cmd.json" rebase rebase-conflict 0
    [[ $CODER_EXIT -eq 0 ]] || rebase_fail "coder exit $CODER_EXIT"
}

rebase_pushed() { # 0 when the remote has a branch of the same name or the branch has an upstream
    local wd=${WORKTREE:-$ROOT} br
    br=$(git -C "$wd" branch --show-current 2>/dev/null) || return 1
    [[ -n $br ]] || return 1
    git -C "$wd" rev-parse -q --verify "$br@{upstream}" >/dev/null 2>&1 && return 0
    git -C "$wd" remote get-url origin >/dev/null 2>&1 && git -C "$wd" ls-remote --exit-code --heads origin "refs/heads/$br" >/dev/null 2>&1
}

rebase_method() { # prints merge or rebase for the configured chain.catch_up
    local pushed=0
    [[ $CATCH_UP == auto || $CATCH_UP == off ]] && rebase_pushed && pushed=1
    chain_py rebase method "$CATCH_UP" "$pushed"
}

rebase_merge() { # $1 = worktree, $2 = base ref; merges the base into the branch, the coder resolves conflicts
    local wd=$1 ref=$2 f base rounds=0
    local -a unmerged=()
    base=$(resolve_base_branch)
    if [[ $REBASE_WIP != "$REBASE_ORIG" ]]; then git -C "$wd" reset -q --hard "$REBASE_ORIG" >>"$LOG" 2>&1 || rebase_fail 'cannot set the work aside'; fi
    if git -C "$wd" merge -q -m "Merge origin/$base into $(git -C "$wd" branch --show-current)" "$ref" >>"$LOG" 2>&1; then
        REBASE_NOTE=clean
    else
        git -C "$wd" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 || rebase_fail 'git merge failed'
        rounds=1
        while IFS= read -r -d '' f; do unmerged+=("$f"); done < <(git -C "$wd" diff --name-only --diff-filter=U -z)
        (( ${#unmerged[@]} > 0 )) || rebase_fail 'merge stopped without conflicted files'
        rebase_resolve "$wd" "$ref" "${unmerged[@]}"
        for f in "${unmerged[@]}"; do
            if [[ -f $wd/$f ]] && chain_py rebase conflict-markers "$wd/$f"; then rebase_fail "conflict markers left in $f"; fi
        done
        git -C "$wd" add -A -- "${unmerged[@]}" >>"$LOG" 2>&1 || rebase_fail 'cannot stage resolved files'
        git -C "$wd" diff --name-only --diff-filter=U | grep -q . && rebase_fail 'unresolved files remain'
        git -C "$wd" commit -q --no-edit >>"$LOG" 2>&1 || rebase_fail 'cannot complete the merge'
        REBASE_NOTE="resolved $REBASE_FILES"
    fi
    git -C "$wd" merge-base --is-ancestor "$ref" HEAD 2>/dev/null || rebase_fail 'git merge did not complete'
    if [[ $REBASE_WIP != "$REBASE_ORIG" ]]; then # carry the uncommitted work back on top of the merge
        git -C "$wd" cherry-pick -n "$REBASE_WIP" >>"$LOG" 2>&1 || rebase_fail 'cannot carry the working tree across the merge'
        git -C "$wd" reset -q >>"$LOG" 2>&1 || true
    fi
    REBASE_NOTE="merged: $REBASE_NOTE"
}

rebase_in_progress() { [[ -d $(git -C "$1" rev-parse --git-path rebase-merge) || -d $(git -C "$1" rev-parse --git-path rebase-apply) ]]; }

merge_in_progress() { # $1 = worktree; a merge, rebase, cherry-pick or revert is unfinished
    local gdir
    gdir=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 1
    chain_py rebase merge-in-progress "$gdir"
}

# Before the coder: the brief marks a catch-up (line "Catch-up: merge") or chain.catch_up = merge, and the branch is
# behind its base: merge here, outside the jail (a jailed coder cannot write the worktree gitdir). A clean merge is
# committed; on conflicts the merge stays open, the conflict list goes into the coder prompt (CATCHUP_NOTE) and the
# merge is committed after Verify passes (commit_catchup_merge).
CATCHUP_PENDING=0 CATCHUP_NOTE= CATCHUP_PATHS=()
precode_catch_up() {
    local wd=${WORKTREE:-$ROOT} ref base f
    local -a unmerged=()
    if merge_in_progress "$wd"; then
        chain_transition "$(printf '{"stage":"rebase","event":"merge-in-progress","worktree":%s}' "$(json_string "$wd")")"
        STATE=$TR_STATE
        finish
    fi
    chain_py rebase precode-merge "$CATCH_UP" "$BRIEF" || return 0
    rebase_probe; [[ $? -eq 0 ]] || return 0
    ref=$REBASE_REF; [[ $REBASE_BEHIND -gt 0 ]] || return 0
    base=$(resolve_base_branch)
    echo "Catch-up: merging $REBASE_BEHIND commit(s) of $ref before the coder" >> "$LOG"
    if git -C "$wd" merge -q --no-edit -m "Merge origin/$base into $(git -C "$wd" branch --show-current)" "$ref" >>"$LOG" 2>&1; then
        REBASE_NOTE="merged: clean"; return 0
    fi
    git -C "$wd" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 || { chain_transition '{"stage":"rebase","event":"catchup-failed"}'; STATE=$TR_STATE; finish; }
    while IFS= read -r -d '' f; do unmerged+=("$f"); done < <(git -C "$wd" diff --name-only --diff-filter=U -z)
    CATCHUP_PENDING=1 CATCHUP_PATHS=(${unmerged[@]+"${unmerged[@]}"})
    echo "Catch-up conflicts: ${unmerged[*]-}" >> "$LOG"
    CATCHUP_NOTE=$'\nCatch-up merge of '"$ref"$' is in progress in the worktree with conflicts in: '"${unmerged[*]-}"$'\nResolve every conflict marker keeping both sides'"'"' intent, then do the task; run no git merge/commit/add yourself, the chain commits the merge after Verify passes.\n'
    REBASE_NOTE="merged: resolved ${unmerged[*]-}"
    if [[ $AUTO_CODER != 1 ]]; then # explicit coder command: the prompt is its last argument
        "$AGENT_KIT_PYTHON" -c 'import json,sys; p=sys.argv[1]; a=json.load(open(p)); a[-1:]=[a[-1]+sys.argv[2]] if a else []; json.dump(a,open(p,"w"))' "$PRIVATE/coder.cmd.json" "$CATCHUP_NOTE" || { chain_transition '{"stage":"rebase","event":"catchup-note-failed"}'; STATE=$TR_STATE; finish; }
    fi
}

commit_catchup_merge() { # after Verify passed
    [[ $CATCHUP_PENDING == 1 ]] || return 0
    local wd=${WORKTREE:-$ROOT} f left=
    while IFS= read -r -d '' f; do # files the merge left unmerged must be free of conflict markers
        if [[ -f $wd/$f ]] && chain_py rebase conflict-markers "$wd/$f" strict; then left+="${left:+,}$f"; fi
    done < <(printf '%s\0' ${CATCHUP_PATHS[@]+"${CATCHUP_PATHS[@]}"})
    if [[ -n $left ]]; then
        chain_transition "$(printf '{"stage":"rebase","event":"catchup-conflict","files":%s,"worktree":%s}' "$(json_string "$left")" "$(json_string "$wd")")"
        p_stage code fail --ended now --edge "$TR_EDGE"
        STATE=$TR_STATE
        finish
    fi
    git -C "$wd" add -- ${CATCHUP_PATHS[@]+"${CATCHUP_PATHS[@]}"} >>"$LOG" 2>&1 && git -C "$wd" -c user.name=agent-chain -c user.email=agent-chain@localhost commit -q --no-verify --no-edit >>"$LOG" 2>&1 \
        || { chain_transition '{"stage":"rebase","event":"catchup-commit-failed"}'; STATE=$TR_STATE; finish; }
    CATCHUP_PENDING=0
}

# Read base-side brief contents with git and render sections via agentkit.chain.rebase.
# Arguments: $1 worktree path, $2 base ref, $3... brief paths: repo-relative (read with git) or absolute hub files (read directly)
rebase_others_text() {
    local worktree=$1 base_ref=$2 brief_path content
    shift 2
    (( $# > 0 )) || return 0
    for brief_path in "$@"; do
        # Fall back to the last patch when a landed brief was removed on the base branch.
        if [[ $brief_path == /* ]]; then content=$(cat -- "$brief_path" 2>/dev/null || true)  # hub brief, outside the repo
        else content=$(git -C "$worktree" show "$base_ref:$brief_path" 2>/dev/null || git -C "$worktree" log -p --format= -n 1 "$base_ref" -- "$brief_path" 2>/dev/null || true); fi
        printf '%s\0%s\0' "$brief_path" "$content"
    done | chain_py rebase others-text
}

# Print the briefs of tasks that landed on the base, one per line (space-free names, as the caller splits words).
# A briefs dir inside the repo: repo-relative paths changed in HEAD..ref. An external hub has no history here:
# absolute paths of briefs (open or archived) whose task id appears in a base commit message.
# Arguments: $1 worktree path, $2 base ref
rebase_other_briefs() {
    local wd=$1 ref=$2 root briefs pm subjects f id
    root=$(cd "$ROOT" && pwd -P)
    briefs=$(cd "$ROOT" && "$AGENT_KIT_PYTHON" "$LIB/config.py" pm.briefs_dir 2>/dev/null) || briefs=
    briefs=${briefs:-$root/docs/tasks}
    [[ $briefs == /* ]] || briefs=$root/$briefs
    if [[ $briefs == "$root"/* || $briefs == "$ROOT"/* ]]; then
        briefs=${briefs#"$root"/}
        git -C "$wd" log --format= --name-only "HEAD..$ref" -- "${briefs#"$ROOT"/}" 2>/dev/null | sort -u
        return 0
    fi
    pm=$(cd "$ROOT" && "$AGENT_KIT_PYTHON" "$LIB/config.py" pm.pm_dir 2>/dev/null) || pm=
    subjects=$(git -C "$wd" log --format=%B "HEAD..$ref" 2>/dev/null)
    for f in "$briefs"/*.md ${pm:+"$pm"/archive/tasks/*.md}; do
        [[ -f $f && $f != *[[:space:]]* ]] || continue
        id=${f##*/}; id=${id%.md}
        if grep -qE "(^|[^A-Za-z0-9_-])${id//./\\.}($|[^A-Za-z0-9_-])" <<<"$subjects"; then printf '%s\n' "$f"; fi
    done
}

run_rebase_stage() {
    local wd=${WORKTREE:-$ROOT} ref behind rounds=0 f
    local -a unmerged=()
    REBASE_TIMING_START=$(timing_now) REBASE_TIMING_NOTE=
    if [[ $CATCHUP_PENDING == 1 ]]; then rebase_timing_done "catch-up merged" 1; return 0; fi
    if merge_in_progress "$wd"; then
        REBASE_TIMING_NOTE=blocked
        chain_transition "$(printf '{"stage":"rebase","event":"merge-in-progress","worktree":%s}' "$(json_string "$wd")")"
        STATE=$TR_STATE
        finish
    fi
    if [[ $CATCH_UP == off || $CATCH_UP == at-check ]]; then echo "catch-up $CATCH_UP (chain.catch_up)" >> "$LOG"; rebase_timing_done "$CATCH_UP" 1; return 0; fi
    rebase_probe; rc=$?
    if [[ $rc -eq 2 ]]; then rebase_timing_done "skipped (workspace)" 1; return 0; fi
    [[ $rc -eq 0 ]] || rebase_block "$REBASE_ERR"
    ref=$REBASE_REF; behind=$REBASE_BEHIND
    [[ $behind -gt 0 ]] || { rebase_timing_done "up-to-date" 1; return 0; }
    echo "Rebase: $behind commit(s) behind $ref" >> "$LOG"
    REBASE_ORIG=$(git -C "$wd" rev-parse HEAD) || rebase_block 'cannot read HEAD'
    REBASE_WIP=$REBASE_ORIG
    # The base-side briefs come from the original branch and base, before the rebase moves HEAD.
    REBASE_OTHERS=$(rebase_other_briefs "$wd" "$ref" | paste -sd' ')
    REBASE_OTHERS_TEXT=$(rebase_others_text "$wd" "$ref" $REBASE_OTHERS)
    REBASE_INDEX=$(git -C "$wd" write-tree 2>>"$LOG") || rebase_block 'cannot save the index'
    if [[ -n $(git -C "$wd" status --porcelain 2>/dev/null) ]]; then
        if ! { git -C "$wd" add -A >>"$LOG" 2>&1 && git -C "$wd" -c user.name=agent-chain -c user.email=agent-chain@localhost commit -q --no-verify -m "$REBASE_WIP_MESSAGE" >>"$LOG" 2>&1; }; then
            git -C "$wd" reset -q --mixed "$REBASE_ORIG" >/dev/null 2>&1; git -C "$wd" read-tree "$REBASE_INDEX" >/dev/null 2>&1
            REBASE_ORIG=; rebase_block 'cannot save the working tree'
        fi
        REBASE_WIP=$(git -C "$wd" rev-parse HEAD)
    fi
    REBASE_UNDO=1
    if [[ $(rebase_method) == merge ]]; then
        rebase_merge "$wd" "$ref"
    elif git -C "$wd" rebase "$ref" >>"$LOG" 2>&1; then
        REBASE_NOTE=clean
    else
        rebase_in_progress "$wd" || rebase_fail 'git rebase failed'
        while rebase_in_progress "$wd"; do
            rounds=$((rounds + 1))
            (( rounds <= 5 )) || rebase_fail 'too many conflict rounds'
            unmerged=()
            while IFS= read -r -d '' f; do unmerged+=("$f"); done < <(git -C "$wd" diff --name-only --diff-filter=U -z)
            (( ${#unmerged[@]} > 0 )) || rebase_fail 'rebase stopped without conflicted files'
            rebase_resolve "$wd" "$ref" "${unmerged[@]}"
            for f in "${unmerged[@]}"; do
                if [[ -f $wd/$f ]] && chain_py rebase conflict-markers "$wd/$f"; then rebase_fail "conflict markers left in $f"; fi
            done
            git -C "$wd" add -A -- "${unmerged[@]}" >>"$LOG" 2>&1 || rebase_fail 'cannot stage resolved files'
            GIT_EDITOR=true git -C "$wd" -c core.editor=true rebase --continue >>"$LOG" 2>&1 || true
        done
        git -C "$wd" merge-base --is-ancestor "$ref" HEAD 2>/dev/null || rebase_fail 'git rebase did not complete'
        REBASE_NOTE="resolved $REBASE_FILES"
    fi
    if [[ $REBASE_NOTE != merged:* && $REBASE_WIP != "$REBASE_ORIG" && $(git -C "$wd" log -1 --format=%s) == "$REBASE_WIP_MESSAGE" ]]; then
        git -C "$wd" reset -q --mixed HEAD~1 >>"$LOG" 2>&1 || rebase_fail 'cannot restore the working tree'
    fi
    echo "Rebase: $REBASE_NOTE" >> "$LOG"
    tree "$PRIVATE/coded.json" || rebase_fail 'cannot snapshot the rebased tree'
    CURRENT_TREE_HASH=$(record_stage_tree code "$PRIVATE/coded.json") || CURRENT_TREE_HASH=
    [[ $REBASE_NOTE == clean ]] || p_stage code pass --ended now --edge rebase-resolved --tree "${CURRENT_TREE_HASH:-__NULL__}"
    rebase_timing_done "${REBASE_NOTE:-clean}"
}
