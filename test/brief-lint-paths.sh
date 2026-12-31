. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Sourced by test/brief-lint.sh (shares its fixtures and helpers); run that suite on its own.
export AGENT_KIT_JAIL=off
if [[ -z ${R:-} ]]; then
    exec bash "$(dirname "${BASH_SOURCE[0]}")/brief-lint.sh"
fi
# ---- brief paths resolve against the started task's worktree ----
git -C "$R" worktree add -q -b task/WT1 "$T/repo-WT1" main
mkdir -p "$T/repo-WT1/src"; printf 'only in worktree\n' >"$T/repo-WT1/src/wt-only.ts"
base_brief WT1 'Owns: `newowned/brand-new-owned.ts`' '## Read only
- `src/wt-only.ts`

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_id WT1)
ok "missing Owns file is not an error" "$(has "$out" 'error: Owns:')|$(has "$out" 'newowned/brand-new-owned.ts')" "no|yes"
ok "Read only path present only in task worktree is not an error" "$(has "$out" 'error: Read only:')|$(status_of "$out")" "no|0"
git -C "$R" worktree add -q -b task/WT2 "$T/repo-WT2" main
mkdir -p "$T/repo-WT2/src"; printf 'only in worktree\n' >"$T/repo-WT2/src/wt-only.ts"
printf '\377\376bin\n' >"$T/repo-WT2/src/latin.bin"
base_brief WT2 'Owns: `src/app.ts`' '## Read only
- `src/wt-only.ts`
- `src/latin.bin`
- `src/nowhere-at-all.ts`

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_id WT2)
ok "path missing everywhere is still an error" "$(has "$out" 'error: Read only: src/nowhere-at-all.ts does not exist')|$(has "$out" 'error: Read only: src/wt-only.ts')|$(has "$out" 'error: Read only: src/latin.bin')|$(status_of "$out")" "yes|no|no|1"
git -C "$R" worktree remove --force "$T/repo-WT1"; git -C "$R" branch -D task/WT1 -q
git -C "$R" worktree remove --force "$T/repo-WT2"; git -C "$R" branch -D task/WT2 -q
rm -f "$R/docs/tasks/WT1.md" "$R/docs/tasks/WT2.md"

# ---- workspace started task: per-repo worktrees come from build/tasks/<ID>.json ----
mkdir -p "$W/build/tasks" "$T/wsw/a/src" "$T/wsw/a/checks" "$T/wsw/b"
printf 'wt\n' >"$T/wsw/a/src/wt-only.txt"; printf 'true\n' >"$T/wsw/a/checks/wt.sh"
printf '{"id":"WW1","repos":[{"repo":"app/a","worktree":"%s"},{"repo":"lib/b","worktree":"%s"}]}\n' "$T/wsw/a" "$T/wsw/b" >"$W/build/tasks/WW1.json"
printf '%s\n' '# WW1' 'Repo: app/a, lib/b · Base: dev' 'Owns: `app/a/src/new-out.ts`' '' '## Read only' '' '- `app/a/src/wt-only.txt`' '' '## Verify' '' 'Verify cwd: app/a' '' '```sh' 'bash checks/wt.sh' '```' >"$W/docs/tasks/WW1.md"
ws_out=$(ws_lint WW1)
ok "workspace Read only and Verify resolve in the task worktree" "$(summary_of "$ws_out")|$(status_of "$ws_out")" "lint: 0 errors, 0 warnings|0"
rm -f "$W/build/tasks/WW1.json"
ws_out=$(ws_lint WW1)
ok "workspace without task state still errors on worktree-only paths" "$(has "$ws_out" 'error: Read only: app/a/src/wt-only.txt does not exist')|$(status_of "$ws_out")" "yes|1"

# ---- verify checks and non-relative Owns ----
git -C "$R" worktree add -q -b task/WT3 "$T/repo-WT3" main
mkdir -p "$T/repo-WT3/checks"; printf 'true\n' >"$T/repo-WT3/checks/wt-only.sh"
printf '{"scripts":{"wtonly":"true"}}\n' >"$T/repo-WT3/package.json"
base_brief WT3 'Owns: `src/app.ts`' '## Verify

```sh
bash checks/wt-only.sh
npm run wtonly
```
'
out=$(lint_id WT3)
ok "Verify script and package.json present only in worktree are not errors" "$(has "$out" 'error: Verify:')|$(status_of "$out")" "no|0"
git -C "$R" worktree remove --force "$T/repo-WT3"; git -C "$R" branch -D task/WT3 -q
base_brief WT4 'Owns: `/etc/passwd`, `../outside.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo WT4)
ok "non-repo-relative Owns paths stay errors" "$(has "$out" 'error: Owns: /etc/passwd is not a repo-relative path')|$(has "$out" 'error: Owns: ../outside.ts is not a repo-relative path')|$(status_of "$out")" "yes|yes|1"
rm -f "$R/docs/tasks/WT3.md" "$R/docs/tasks/WT4.md" "$W/docs/tasks/WW1.md"

# ---- worktree lookup: brief-path fallback, registration check, symlink escape ----
git -C "$R" worktree add -q -b task/WT5 "$T/repo-WT5" main
mkdir -p "$T/repo-WT5/src"; printf 'x\n' >"$T/repo-WT5/src/wt5-only.ts"
base_brief WT5 'Owns: `src/app.ts`' '## Read only
- `src/wt5-only.ts`

## Verify

```sh
bash test/ok.sh
```
'
out=$(cd "$R" && "$HERE/bin/agent-brief" lint --brief docs/tasks/WT5.md 2>&1; printf 'STATUS=%s\n' $?)
ok "lint --brief without --id finds the task worktree from the filename" "$(has "$out" 'error: Read only:')|$(status_of "$out")" "no|0"
base_brief WT6 'Owns: `src/app.ts`' '## Read only
- `src/wt6-only.ts`

## Verify

```sh
bash test/ok.sh
```
'
mkdir -p "$T/repo-WT6/src"; git -C "$T/repo-WT6" init -q; printf 'x\n' >"$T/repo-WT6/src/wt6-only.ts"
out=$(lint_id WT6)
ok "unregistered sibling repo-<ID> checkout is not used as the worktree" "$(has "$out" 'error: Read only: src/wt6-only.ts does not exist')|$(status_of "$out")" "yes|1"
git -C "$R" worktree add -q -b other-WT7 "$T/repo-WT7" main
printf 'x\n' >"$T/repo-WT7/wt7-only.ts"
base_brief WT7 'Owns: `src/app.ts`' '## Read only
- `wt7-only.ts`

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_id WT7)
ok "sibling worktree on a different branch is not used" "$(has "$out" 'error: Read only: wt7-only.ts does not exist')|$(status_of "$out")" "yes|1"
printf 'secret\n' >"$T/outside-secret.txt"; ln -s "$T/outside-secret.txt" "$T/repo-WT5/src/link.ts"
base_brief WT8 'Owns: `src/app.ts`' '## Read only
- `src/link.ts`

## Verify

```sh
bash test/ok.sh
```
'
cp "$R/docs/tasks/WT8.md" "$R/docs/tasks/WT5.md"
out=$(lint_id WT5)
ok "symlink escaping the task worktree is not followed" "$(has "$out" 'error: Read only: src/link.ts does not exist')|$(status_of "$out")" "yes|1"
git -C "$R" worktree remove --force "$T/repo-WT5"; git -C "$R" branch -D task/WT5 -q
git -C "$R" worktree remove --force "$T/repo-WT7"; git -C "$R" branch -D other-WT7 -q
rm -rf "$T/repo-WT6"; rm -f "$R/docs/tasks/"WT[5-8].md

# ---- file deleted in the task worktree but present on base is an error ----
git -C "$R" worktree add -q -b task/WT3 "$T/repo-WT3" main
rm -f "$T/repo-WT3/src/app.ts"
base_brief WT3 'Owns: `src/other.ts`' '## Read only
- `src/app.ts`

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_id WT3)
ok "Read only file deleted in task worktree is an error" "$(has "$out" 'error: Read only: src/app.ts does not exist')|$(status_of "$out")" "yes|1"
git -C "$R" worktree remove --force "$T/repo-WT3"; git -C "$R" branch -D task/WT3 -q
rm -f "$R/docs/tasks/WT3.md"

# ---- Owns with .. is rejected even when its parent exists ----
base_brief OWNDOTS 'Owns: `src/..`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo OWNDOTS)
ok "Owns src/.. is not repo-relative" "$(has "$out" 'error: Owns: src/.. is not a repo-relative path')" "yes"
rm -f "$R/docs/tasks/OWNDOTS.md"

# ---- workspace: known task worktree is not bypassed by the base checkout ----
git -C "$W/app/a" worktree add -q -b task/WSWT "$T/ws-wt-a" dev
rm -f "$T/ws-wt-a/src/only-a.txt"
mkdir -p "$W/build/tasks"
printf '{"repos":[{"repo":"app/a","worktree":"%s"}]}\n' "$T/ws-wt-a" >"$W/build/tasks/WSWT.json"
printf '%s\n' '# WSWT' 'Repo: app/a, lib/b · Base: dev' 'Owns: `lib/b/src/fresh.ts`' '' '## Read only' '' '- `app/a/src/only-a.txt`' '- `docs/web-app/decisions.md`' '' '## Verify' '' 'Verify cwd: lib/b' '' '```sh' 'npm test' '```' >"$W/docs/tasks/WSWT.md"
ws_out=$(ws_lint WSWT)
ok "workspace Read only missing in known worktree is an error, root doc still ok" "$(has "$ws_out" 'error: Read only: app/a/src/only-a.txt does not exist')|$(has "$ws_out" 'decisions.md')" "yes|no"
git -C "$W/app/a" worktree remove --force "$T/ws-wt-a"; git -C "$W/app/a" branch -D task/WSWT -q
rm -rf "$W/build" "$W/docs/tasks/WSWT.md"
