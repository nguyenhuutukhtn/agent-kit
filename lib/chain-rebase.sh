# agent-chain module: rebase stage. Sourced by bin/agent-chain; defines functions only, sets no traps or shell options.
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

rebase_fail() { # $1 = reason
    rebase_undo
    p_stage code fail --ended now --edge rebase-conflict
    STATE="NEEDS-PM: rebase conflict: ${REBASE_FILES:-unknown} ($1; branch left as before the rebase)"
    finish
}

rebase_block() { # $1 = reason; the base cannot be checked, so the chain must not report READY
    rebase_undo
    p_stage code fail --ended now --edge rebase-blocked
    STATE="NEEDS-PM: rebase blocked: $1"
    finish
}

rebase_probe() { # sets REBASE_REF and REBASE_BEHIND; returns 1 when the base cannot be checked, 2 when not applicable
    [[ -z $WORKSPACE_BASE ]] || return 2
    local wd=${WORKTREE:-$ROOT} base
    base=$(resolve_base_branch)
    if git -C "$wd" rev-parse -q --verify "refs/remotes/origin/$base" >/dev/null 2>&1 || git -C "$wd" remote get-url origin >/dev/null 2>&1; then
        local src=origin; git -C "$wd" rev-parse -q --verify "refs/remotes/origin/$base" >/dev/null 2>&1 || src=$(git -C "$wd" remote get-url origin) # no tracking ref yet: fetch by URL so the probe does not create it
        git -C "$wd" fetch -q "$src" "$base" >>"$LOG" 2>&1 || { REBASE_ERR="cannot fetch origin/$base"; return 1; }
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
        "$ID" "$ID" "$ref" "$files" "$BRIEF" "${REBASE_OTHERS:-none}" "$REBASE_OTHERS_TEXT" "$ID" >"$PRIVATE/rebase.prompt"
    if [[ $AUTO_CODER == 1 ]]; then
        if [[ ! -s $PRIVATE/coder.base.json ]]; then
            local pj; pj=$(python3 "$LIB/pipeline.py" pick-route coding "$BRIEF_SIZE" "$BRIEF_RISK" "$ID" 2>>"$LOG") || pj=""
            [[ -n $pj ]] || rebase_fail 'no coding route available'
            python3 -c 'import json,sys; json.dump(json.loads(sys.argv[1])["argv"], open(sys.argv[2],"w"))' "$pj" "$PRIVATE/coder.base.json"
        fi
        python3 - "$PRIVATE/coder.base.json" "$PRIVATE/rebase.prompt" "$PRIVATE/rebase.cmd.json" <<'PYRB'
import json, sys
argv = json.load(open(sys.argv[1], encoding='utf-8')) + [open(sys.argv[2], encoding='utf-8').read()]
json.dump(argv, open(sys.argv[3], 'w', encoding='utf-8'))
PYRB
    else
        python3 - "$LIB" "$ROOT" "$ID" "$PRIVATE/rebase.prompt" "$PRIVATE/coder.cmd.json" "$PRIVATE/rebase.cmd.json" <<'PYRB' || rebase_fail 'cannot build coder command'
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
    case $CATCH_UP in
        merge|rebase) echo "$CATCH_UP" ;;
        *) if rebase_pushed; then echo merge; else echo rebase; fi ;;
    esac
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
            if [[ -f $wd/$f ]] && grep -qE '^(<<<<<<< |>>>>>>> )' "$wd/$f"; then rebase_fail "conflict markers left in $f"; fi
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

run_rebase_stage() {
    local wd=${WORKTREE:-$ROOT} ref behind rounds=0 f
    local -a unmerged=()
    if [[ $CATCH_UP == off ]]; then echo "catch-up off (chain.catch_up)" >> "$LOG"; return 0; fi
    rebase_probe; rc=$?
    [[ $rc -ne 2 ]] || return 0
    [[ $rc -eq 0 ]] || rebase_block "$REBASE_ERR"
    ref=$REBASE_REF; behind=$REBASE_BEHIND
    [[ $behind -gt 0 ]] || return 0
    echo "Rebase: $behind commit(s) behind $ref" >> "$LOG"
    REBASE_ORIG=$(git -C "$wd" rev-parse HEAD) || rebase_block 'cannot read HEAD'
    REBASE_WIP=$REBASE_ORIG
    # The base-side briefs come from the original branch and base, before the rebase moves HEAD.
    REBASE_OTHERS=$(git -C "$wd" log --format= --name-only "HEAD..$ref" -- docs/tasks 2>/dev/null | sort -u | paste -sd' ')
    REBASE_OTHERS_TEXT=
    for f in $REBASE_OTHERS; do # contents from the fetched base; a removed brief comes from the base history
        REBASE_OTHERS_TEXT+="--- $f"$'\n'"$( { git -C "$wd" show "$ref:$f" 2>/dev/null || git -C "$wd" log -p --format= -n 1 "$ref" -- "$f" 2>/dev/null; } | head -c 6000)"$'\n'
    done
    REBASE_INDEX=$(git -C "$wd" write-tree 2>>"$LOG") || rebase_block 'cannot save the index'
    if [[ -n $(git -C "$wd" status --porcelain 2>/dev/null) ]]; then
        if ! { git -C "$wd" add -A >>"$LOG" 2>&1 && git -C "$wd" -c user.name=agent-chain -c user.email=agent-chain@localhost commit -q --no-verify -m "$REBASE_WIP_MSG" >>"$LOG" 2>&1; }; then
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
                if [[ -f $wd/$f ]] && grep -qE '^(<<<<<<< |>>>>>>> )' "$wd/$f"; then rebase_fail "conflict markers left in $f"; fi
            done
            git -C "$wd" add -A -- "${unmerged[@]}" >>"$LOG" 2>&1 || rebase_fail 'cannot stage resolved files'
            GIT_EDITOR=true git -C "$wd" -c core.editor=true rebase --continue >>"$LOG" 2>&1 || true
        done
        git -C "$wd" merge-base --is-ancestor "$ref" HEAD 2>/dev/null || rebase_fail 'git rebase did not complete'
        REBASE_NOTE="resolved $REBASE_FILES"
    fi
    if [[ $REBASE_NOTE != merged:* && $REBASE_WIP != "$REBASE_ORIG" && $(git -C "$wd" log -1 --format=%s) == "$REBASE_WIP_MSG" ]]; then
        git -C "$wd" reset -q --mixed HEAD~1 >>"$LOG" 2>&1 || rebase_fail 'cannot restore the working tree'
    fi
    echo "Rebase: $REBASE_NOTE" >> "$LOG"
    tree "$PRIVATE/coded.json" || rebase_fail 'cannot snapshot the rebased tree'
    CURRENT_TREE_HASH=$(record_stage_tree code "$PRIVATE/coded.json") || CURRENT_TREE_HASH=
    [[ $REBASE_NOTE == clean ]] || p_stage code pass --ended now --edge rebase-resolved --tree "${CURRENT_TREE_HASH:-__NULL__}"
}
