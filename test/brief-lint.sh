#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Offline tests for `agent-brief lint` / `agent-brief verify` and the lint that `agent-task start` prints.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/brief-lint-test.XXXXXX")"
export AGENT_AGY_ACCOUNTS_DIR="$T/no-agy-accounts"  # never see the host's real extra agy accounts
export AGENT_KIT_NO_ADDENDUM=1  # launchers skip the registry prompt addendum (tested in test/addendum.sh)
export AGENT_AGY_NO_MODEL_CHECK=1
T="$(cd "$T" && pwd -P)"
export AGENT_NOTIFY=0
export AGENT_RUNS_DIR="$T/runs"
trap 'rm -rf "$T"' EXIT
FAIL=0

ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }

mkdir -p "$T/bin"
cat >"$T/bin/agent-kit" <<'SH'
#!/usr/bin/env bash
mode=${AGENT_KIT_FAKE_MODE:-repo}
# Like the real resolver: the git toplevel inside a repository, else the current directory.
here=$(git rev-parse --show-toplevel 2>/dev/null) || here=$PWD
case $1 in
    root)
        case ${2:-} in
            --both) printf '%s\n' "$here"; printf '%s\n' "$mode" ;;
            --mode) printf '%s\n' "$mode" ;;
            *) printf '%s\n' "$here" ;;
        esac ;;
    config)
        case ${2:-} in
            pm.briefs_dir) printf '%s\n' "$here/docs/tasks" ;;
            repo.check) printf '%s\n' "${AGENT_KIT_FAKE_CHECK:-}" ;;
            repo.base_branch) printf '%s\n' "${AGENT_KIT_FAKE_BASE:-main}" ;;
            repo.branch_prefix) printf '%s\n' "${AGENT_KIT_FAKE_PREFIX:-task/}" ;;
            *) printf '\n' ;;
        esac ;;
esac
SH
chmod +x "$T/bin/agent-kit"
export PATH="$T/bin:$HERE/bin:$PATH"

git_init() {
    git init -q "$1"
    git -C "$1" config user.email test@example.com
    git -C "$1" config user.name test
}

# ---- repository fixture: base main with a small tracked tree on origin/main ----
R="$T/repo"; git_init "$R"
mkdir -p "$R/src/features" "$R/test" "$R/pkg" "$R/sub" "$R/ghost"
printf 'line one\nline two\nline three\n' >"$R/README.md"
printf 'export const app = 1\n' >"$R/src/app.ts"
printf 'export const a = 1\n' >"$R/src/a.ts"
printf 'export const b = 1\n' >"$R/src/b.ts"
printf 'export const feature = 1\n' >"$R/src/features/inner.ts"
printf 'pkg\n' >"$R/pkg/file.ts"
printf 'ok\n' >"$R/test/ok.sh"
printf 'inner\n' >"$R/sub/marker.txt"
printf 'export const sub = 1\n' >"$R/sub/index.ts"
printf '{"scripts":{"test":"node --test"}}\n' >"$R/sub/package.json"
cat >"$R/package.json" <<'JSON'
{"name": "fixture", "scripts": {"test": "node --test", "lint": "eslint ."}}
JSON
git -C "$R" add -A && git -C "$R" commit -qm base
git -C "$R" branch -M main
git -C "$R" remote add origin "$R"
git -C "$R" update-ref refs/remotes/origin/main HEAD
git -C "$R" config branch.main.remote origin
git -C "$R" config branch.main.merge refs/heads/main
mkdir -p "$R/docs/tasks"

# Local main advances past origin/main: lint must follow origin, not the local branch.
printf 'local only\n' >>"$R/README.md"
printf 'local only\n' >"$R/src/local-only.ts"
git -C "$R" add -A && git -C "$R" commit -qm 'local only'
printf 'line one\nline two\nline three\n' >"$R/README.md"
rm -f "$R/src/local-only.ts"

# A repository with no origin remote resolves its base from refs/heads.
N="$T/no-origin"; git_init "$N"
mkdir -p "$N/src"; printf 'n\n' >"$N/src/keep.ts"
git -C "$N" add -A; git -C "$N" commit -qm base
git -C "$N" branch -M main
mkdir -p "$N/docs/tasks"

# Most fixtures use single-file Owns; hide that one warning (and its count) unless SHOW_OWNS_HINT=1.
hide_owns_hint() {
    if [[ ${SHOW_OWNS_HINT:-} == 1 ]]; then cat; return; fi
    awk '/^warn: Owns: Owns lists only single files/ {n++; next} {lines[++c]=$0} END {for (i=1;i<=c;i++) {l=lines[i]; if (n && match(l,/^lint: [0-9]+ errors, [0-9]+ warnings/)) {split(l,a," "); l="lint: " a[2] " errors, " a[4]-n " warnings"}; print l}}'
}
lint_at() { # dir name [extra args...]
    local dir=$1 name=$2; shift 2
    local out status=0
    out=$(cd "$dir" && "$HERE/bin/agent-brief" lint --brief "$dir/docs/tasks/$name.md" "$@" 2>&1) || status=$?
    printf '%s\n' "$out" | hide_owns_hint
    printf 'STATUS=%s\n' "$status"
}
lint_repo() { lint_at "$R" "$@"; }
lint_id() { # name [extra args...]
    local name=$1; shift
    local out status=0
    out=$(cd "$R" && "$HERE/bin/agent-brief" lint "$name" "$@" 2>&1) || status=$?
    printf '%s\n' "$out" | hide_owns_hint
    printf 'STATUS=%s\n' "$status"
}
status_of() { printf '%s\n' "$1" | sed -n 's/^STATUS=//p'; }
body_of() { printf '%s\n' "$1" | sed '/^STATUS=/d' | tr '\n' '|' | sed 's/|$//'; }
lines_of() { printf '%s\n' "$1" | sed '/^STATUS=/d'; }
summary_of() { lines_of "$1" | tail -n 1; }
has() { if printf '%s\n' "$1" | grep -Fq -- "$2"; then echo yes; else echo no; fi; }

base_brief() { # name header-lines body
    local name=$1 header=$2 body=$3
    { printf '# %s — fixture\n' "$name"; printf '%s\n' "$header"; printf '%s\n' "$body"; } >"$R/docs/tasks/$name.md"
}

base_brief CLEAN 'Suggested agent: agent-codex (flash, default effort) · Owns: `src/app.ts`(+test), `src/brand-new.ts` (new)' '## Read only
- `src/app.ts` (whole file)

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo CLEAN)
ok "lint clean brief prints only summary" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief SIZE_L 'Size: L' '## Verify
```sh
bash test/ok.sh
```
'
out=$(lint_repo SIZE_L); ok "lint hints for Size L with 0 warnings" "$(has "$out" 'hint: Size L with one Owns set stays one chain; set a 150 min cap')|$(has "$out" 'split before launch')|$(summary_of "$out")|$(status_of "$out")" 'yes|no|lint: 0 errors, 0 warnings|0'
do_items=$(for i in 1 2 3 4 5 6 7 8 9; do printf '%s. item\n' "$i"; done)
base_brief SIZE_L_NINE_DO 'Size: L' "## Do
$do_items
## Verify
\`\`\`sh
bash test/ok.sh
\`\`\`
"
out=$(lint_repo SIZE_L_NINE_DO); ok "Size L with 9 Do items warns only for 9 Do items and keeps hint" "$(has "$out" 'warn: split before launch: 9 numbered Do items')|$(has "$out" 'hint: Size L with one Owns set stays one chain; set a 150 min cap')|$(summary_of "$out")|$(status_of "$out")" 'yes|yes|lint: 0 errors, 1 warnings|0'
base_brief NINE_DO 'Size: M' "## Do
$do_items
## Verify
\`\`\`sh
bash test/ok.sh
\`\`\`
"
out=$(lint_repo NINE_DO); ok "lint warns for 9 Do items" "$(has "$out" 'warn: split before launch: 9 numbered Do items')|$(status_of "$out")" 'yes|0'
nested_do='## Do
1. one
2. two
3. three
4. four
5. five
6. six
7. seven
8. eight
   1. sub-step
   2. sub-step
```text
1. not an item
2. not an item
3. not an item
```
## Verify

```sh
bash test/ok.sh
```
'
base_brief NESTED_DO 'Size: M' "$nested_do"
out=$(lint_repo NESTED_DO); ok "lint ignores nested and fenced Do numbering" "$(has "$out" 'warn: split before launch:')|$(status_of "$out")" 'no|0'
tall_do='## Do
1. one
2. two
3. three
4. four
5. five
6. six
7. seven
8. eight
9. nine
   1. sub-step
   2. sub-step
```text
1. not an item
```
## Verify

```sh
bash test/ok.sh
```
'
base_brief NINE_REAL_DO 'Size: M' "$tall_do"
out=$(lint_repo NINE_REAL_DO); ok "lint warns for 9 real Do items despite nested and fenced numbering" "$(has "$out" 'warn: split before launch: 9 numbered Do items')|$(status_of "$out")" 'yes|0'
base_brief ELEVEN_OWNS 'Suggested agent: agent-codex · Owns: `src/app.ts`, `src/a.ts`, `src/b.ts`, `src/features/inner.ts`, `pkg/file.ts`, `sub/index.ts`, `src/local-only.ts`, `src/x.ts`, `src/y.ts`, `src/z.ts`, `README.md`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo ELEVEN_OWNS); ok "lint warns for 11 Owns paths" "$(has "$out" 'warn: split before launch: 11 Owns paths')|$(status_of "$out")" 'yes|0'

base_brief BAD_LANE 'Size: M · Lane: direct' "$nested_do"
out=$(lint_repo BAD_LANE); ok "invalid lane" "$(has "$out" 'error: Lane:')|$(status_of "$out")" 'yes|1'
base_brief QUICK_L 'Size: L · Lane: quick' "$nested_do"
out=$(lint_repo QUICK_L); ok "quick size L" "$(has "$out" 'quick lane requires Size S or M')|$(status_of "$out")" 'yes|1'
# The fixture paths all have existing parents on the base.
paths9='`src/a1`, `src/a2`, `src/a3`, `src/a4`, `src/a5`, `src/a6`, `src/a7`, `src/a8`, `src/a9`'
paths8='`src/a1`, `src/a2`, `src/a3`, `src/a4`, `src/a5`, `src/a6`, `src/a7`, `src/a8`'
base_brief EXCLUDED "Size: M · Owns: $paths8, "'`test/a`, `test/b`, `src/i18n`' "$nested_do"
out=$(lint_repo EXCLUDED); ok "test and locale excluded" "$(has "$out" 'split before launch')|$(status_of "$out")" 'no|0'
base_brief WEIGHTED "Size: M · Owns: $paths9, "'`src/a10`, `src/a11`, `test/a`, `test/b`' "$nested_do"
out=$(lint_repo WEIGHTED); ok "weighted owns warning" "$(has "$out" '11 Owns paths (2 test/locale excluded)')|$(status_of "$out")" 'yes|0'
base_brief ACCEPT 'Size: M · Lane: quick · Split: accepted — mechanical batch' "$tall_do"
out=$(lint_repo ACCEPT); ok "accepted split" "$(has "$out" 'split accepted: 9 numbered Do items (mechanical batch)')|$(status_of "$out")" 'yes|0'
base_brief ACCEPT_ASCII 'Size: M · Lane: quick · Split: accepted - mechanical batch' "$tall_do"
out=$(lint_repo ACCEPT_ASCII); ok "accepted ASCII split" "$(has "$out" 'split accepted: 9 numbered Do items (mechanical batch)')|$(status_of "$out")" 'yes|0'
for split in 'acceptd — x' pending; do
    base_brief INVALID_SPLIT "Size: M · Lane: quick · Split: $split" "$nested_do"
    out=$(lint_repo INVALID_SPLIT); ok "invalid split $split" "$(has "$out" 'error: Split:')|$(status_of "$out")" 'yes|1'
done
base_brief NO_REASON 'Size: M · Lane: quick · Split: accepted' "$nested_do"
out=$(lint_repo NO_REASON); ok "split requires reason" "$(has "$out" 'Split acceptance requires Lane: quick and a reason')|$(status_of "$out")" 'yes|1'
base_brief WRONG_LANE 'Size: M · Split: accepted - reason' "$nested_do"
out=$(lint_repo WRONG_LANE); ok "split requires quick" "$(has "$out" 'Split acceptance requires Lane: quick and a reason')|$(status_of "$out")" 'yes|1'

owns10_annotated='`src/app.ts`, `src/a.ts`, `src/b.ts`, `src/features/inner.ts`, `pkg/file.ts`, `sub/index.ts`, `README.md`, `src/keep.ts`, `src/local-only.ts`, `src/brand-new.ts` (only if x) `(only if x)` (only to call a moved helper)'
base_brief OWNS_ANNOTATED "Size: M · Owns: $owns10_annotated" '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo OWNS_ANNOTATED); ok "lint ignores annotation tokens when counting Owns paths" "$(has "$out" 'warn: split before launch:')|$(status_of "$out")" 'no|0'

owns10='`src/app.ts`, `src/a.ts`, `src/b.ts`, `src/features/inner.ts`, `pkg/file.ts`, `sub/index.ts`, `README.md`, `src/keep.ts`, `src/local-only.ts`, `src/brand-new.ts`'
do8=$(for i in 1 2 3 4 5 6 7 8; do printf '%s. item\n' "$i"; done)
base_brief UNDER_LIMITS "Size: M · Owns: $owns10" "## Do
$do8
## Verify

\`\`\`sh
bash test/ok.sh
\`\`\`
"
out=$(lint_repo UNDER_LIMITS); ok "lint quiet at Size M and 8 Do / 10 Owns limits" "$(has "$out" 'warn: split before launch:')|$(status_of "$out")" 'no|0'

base_brief EXTRA 'Base: release-x (cut from main)' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo EXTRA)
ok "lint base with extra text" "$(has "$out" 'error: Base:')|$(status_of "$out")" "yes|1"

base_brief NOBRANCH 'Base: nope-not-there' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo NOBRANCH)
ok "lint base missing on remote" "$(has "$out" 'refs/remotes/origin/nope-not-there does not exist')|$(status_of "$out")" "yes|1"

base_brief NEWFILE 'Owns: `src/fresh-module.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo NEWFILE)
ok "lint owns new file under existing dir" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief TOPLEVEL 'Owns: `brand-new-top.ts`, `src/app.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo TOPLEVEL)
ok "lint owns new top level file" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief GHOSTOWN 'Owns: `ghost/dir/file.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo GHOSTOWN)
ok "lint owns missing parent" "$(has "$out" 'warn: Owns: ghost/dir/file.ts')|$(has "$out" 'error: Owns:')|$(status_of "$out")" "yes|no|0"

base_brief BRACE 'Owns: `ghost/{a,b}.ts`, `ghost/**`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo BRACE)
ok "lint owns brace and glob" "$(has "$out" 'warn: Owns: ghost/a.ts')|$(has "$out" 'warn: Owns: ghost/b.ts')|$(has "$out" 'warn: Owns: ghost/**')|$(has "$out" 'Owns: ghost/ does not exist')" "yes|yes|no|no"

base_brief UNQUOTED 'Owns: src/app.ts, src/a.ts' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo UNQUOTED)
ok "lint owns unquoted warns" "$(has "$out" 'warn: Owns: Owns not checked (no backticked paths)')|$(summary_of "$out")|$(status_of "$out")" "yes|lint: 0 errors, 1 warnings|0"

base_brief RANGE 'Owns: `src/app.ts`' '## Read only
- `README.md` (whole file)
- `README.md:9` (past the end)
- `README.md:2-99` (past the end)
- `src/app.ts` lines 1-9 (past the end)
- `src/app.ts:1`, `src/app.ts:7` (two tokens, second past the end)

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo RANGE)
ok "lint read only line range past end" "$(has "$out" 'README.md has 4 lines, line 9 is past the end (asked for 9)')|$(has "$out" 'README.md has 4 lines, line 99 is past the end (asked for 2-99)')|$(has "$out" 'src/app.ts has 2 lines, line 9 is past the end (asked for 1-9)')|$(has "$out" 'src/app.ts has 2 lines, line 7 is past the end (asked for 7)')|$(summary_of "$out")" "yes|yes|yes|yes|lint: 4 errors, 0 warnings"

base_brief CONFIGKEY 'Owns: `src/app.ts`' '## Read only
- `src/app.ts` and the config keys `agy.allow` and `repo.check` (settings, not files)

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo CONFIGKEY)
ok "lint read only skips config keys" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief SCRIPT 'Owns: `src/app.ts`' '## Verify

```sh
pnpm run deploy
```
'
out=$(lint_repo SCRIPT)
ok "lint verify missing package script" "$(has "$out" 'package.json has no script deploy')|$(status_of "$out")" "yes|1"

base_brief GNOSCRIPT 'Owns: `src/app.ts`' '## Verify

```sh
npm --filter web run deploy
```
'
out=$(lint_repo GNOSCRIPT)
ok "lint verify workspace selection skipped" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief NPMTEST 'Owns: `src/app.ts`' '## Verify

```sh
npm --filter web test
pnpm ls
```
'
out=$(lint_repo NPMTEST)
ok "lint verify package skip list" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

# Separate base ref: package manifests exist only beneath web and sub/web.
P="$T/package-dirs"; git_init "$P"
mkdir -p "$P/web" "$P/sub/web" "$P/src" "$P/docs/tasks"
printf '{"scripts":{"test":"true"}}\n' >"$P/web/package.json"
printf '{"scripts":{"test":"true"}}\n' >"$P/sub/web/package.json"
printf 'fixture\n' >"$P/src/app.ts"
git -C "$P" add -A && git -C "$P" commit -qm base
git -C "$P" branch -M main
package_case() { # name, command, expected output, status
    local name=$1 command=$2 expected=$3 status=$4 out
    printf '# %s — fixture\nOwns: `src/app.ts`\n## Verify\n\n```sh\n%s\n```\n' "$name" "$command" >"$P/docs/tasks/$name.md"
    out=$(lint_at "$P" "$name")
    ok "lint package directory $name" "$(has "$out" "$expected")|$(status_of "$out")" "yes|$status"
}
package_case PNPMC 'pnpm -C web test' 'lint: 0 errors, 0 warnings' 0
package_case PNPMDIR 'pnpm --dir=web run test' 'lint: 0 errors, 0 warnings' 0
package_case PNPMSCRIPTARG 'pnpm -C web run test -- --dir=api' 'lint: 0 errors, 0 warnings' 0
package_case NPMPREFIX 'npm --prefix web test' 'lint: 0 errors, 0 warnings' 0
package_case YARNCWD 'yarn --cwd web test' 'lint: 0 errors, 0 warnings' 0
package_case PNPMABSENT 'pnpm -C web run absent' 'pnpm run absent: package.json has no script absent' 1
package_case PNPMNOPE 'pnpm -C nope test' 'no package.json at nope for pnpm test' 1
package_case PNPMSUB 'cd sub && pnpm -C web test' 'lint: 0 errors, 0 warnings' 0
package_case PNPMFILTER 'pnpm --filter web run deploy' 'lint: 0 errors, 0 warnings' 0
package_case NPMWORKSPACE 'npm --workspace=web test' 'lint: 0 errors, 0 warnings' 0

base_brief GHOSTTEST 'Owns: `src/app.ts`' '## Verify

```sh
bash test/ghost.sh
```
'
out=$(lint_repo GHOSTTEST)
ok "lint verify missing test file not in owns" "$(has "$out" 'error: Verify: test/ghost.sh does not exist and is not in Owns')|$(status_of "$out")" "yes|1"

base_brief NEWTEST 'Owns: `src/app.ts`, `test/new.test.sh` (new)' '## Verify

```sh
bash test/new.test.sh
```
'
out=$(lint_repo NEWTEST)
ok "lint verify new test file in owns" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief CWDMISS 'Owns: `src/app.ts`' '## Verify
Verify cwd: nowhere

```sh
bash test/ok.sh
```
'
out=$(lint_repo CWDMISS)
ok "lint verify cwd missing" "$(has "$out" 'Verify cwd must be a relative existing directory: nowhere')|$(status_of "$out")" "yes|1"

base_brief CWDBLOB 'Owns: `src/app.ts`' '## Verify
Verify cwd: README.md

```sh
bash test/ok.sh
```
'
out=$(lint_repo CWDBLOB)
ok "lint verify cwd must be a tree" "$(has "$out" 'Verify cwd must be a relative existing directory: README.md')|$(status_of "$out")" "yes|1"

base_brief UNKNOWNBIN 'Owns: `src/app.ts`' '## Verify

```sh
frobnicate --all
```
'
out=$(lint_repo UNKNOWNBIN)
ok "lint verify unknown binary" "$(has "$out" 'error: Verify: unknown command frobnicate')|$(status_of "$out")" "yes|1"

base_brief SELFREF 'Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh
agent-brief verify SELFREF
```
'
out=$(lint_id SELFREF)
ok "lint verify self reference" "$(has "$out" 'error: Verify: self-reference: agent-brief verify runs this list')|$(status_of "$out")|$(summary_of "$out")" "yes|1|lint: 1 errors, 0 warnings"

base_brief AGYCOMPOUND 'Suggested agent: agent-agy (flash)' '## Verify

```sh
bash test/ok.sh && bash test/ok.sh
```
'
out=$(lint_id AGYCOMPOUND)
ok "lint agy compound ok" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief CDNPM 'Owns: `src/app.ts`' '## Verify

```sh
cd sub && npm test
```
'
out=$(lint_repo CDNPM)
ok "lint verify cd then npm test" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief CDMISS 'Owns: `src/app.ts`' '## Verify

```sh
cd ghost-dir && true
```
'
out=$(lint_repo CDMISS)
ok "lint verify cd missing" "$(has "$out" 'error: Verify: cd ghost-dir does not exist')|$(status_of "$out")" "yes|1"

base_brief BACKTICKHEAD 'Base: `main` · Suggested agent: `agent-agy`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo BACKTICKHEAD)
ok "lint header backticks are not base text" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief KEYWORDS 'Owns: `src/app.ts`' '## Verify

```sh
[[ -f src/app.ts ]] && echo yes
{ bash test/ok.sh; } || true
```
'
out=$(lint_repo KEYWORDS)
ok "lint verify bash grouping forms" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief PIPEFAILOK 'Owns: `src/app.ts`' '## Verify

```sh
(set -o pipefail; bash test/ok.sh | tail -n 40)
```
'
out=$(lint_repo PIPEFAILOK)
ok "lint verify pipefail wrapper accepted" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief PIPEFAILPIPE 'Owns: `src/app.ts`' '## Verify

```sh
(set -o pipefail; bash test/ok.sh | grep ok | tail -n 5)
```
'
out=$(lint_repo PIPEFAILPIPE)
ok "lint verify pipefail wrapper accepts any pipeline" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief PIPEFAILBAD 'Owns: `src/app.ts`' '## Verify

```sh
(set -o pipefail; frobnicate | tail -n 40)
```
'
out=$(lint_repo PIPEFAILBAD)
ok "lint verify pipefail wrapper still rejects bad command" "$(has "$out" 'error: Verify: unknown command frobnicate')|$(status_of "$out")" "yes|1"

base_brief PIPEFAILSTAGE 'Owns: `src/app.ts`' '## Verify

```sh
(set -o pipefail; bash test/ok.sh | frobnicate)
```
'
out=$(lint_repo PIPEFAILSTAGE)
ok "lint verify pipefail wrapper checks every pipeline command" "$(has "$out" 'error: Verify: unknown command frobnicate')|$(status_of "$out")" "yes|1"

base_brief PIPEFAILFILE 'Owns: `src/app.ts`' '## Verify

```sh
(set -o pipefail; bash test/ghost.sh | tail -n 40)
```
'
out=$(lint_repo PIPEFAILFILE)
ok "lint verify pipefail wrapper still rejects missing file" "$(has "$out" 'error: Verify: test/ghost.sh does not exist')|$(status_of "$out")" "yes|1"

base_brief PIPEFAILPLAIN 'Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh | frobnicate
```
'
out=$(lint_repo PIPEFAILPLAIN)
ok "lint verify unwrapped pipeline stays rejected" "$(has "$out" 'error: Verify: unknown command frobnicate')|$(status_of "$out")" "yes|1"

base_brief NODEABSOLUTE 'Owns: `src/app.ts`' "## Verify

\`\`\`sh
$T/script.sh
\`\`\`
"
printf '#!/usr/bin/env bash\n' >"$T/script.sh"; chmod +x "$T/script.sh"
out=$(lint_repo NODEABSOLUTE)
ok "lint verify absolute executable head" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief SUGGESTED2 'Suggested agent: agent-deepseek (flash, default effort) · Base: `main`' '## Verify

```sh
bash test/ok.sh | tee "$T/tee"
```
'
out=$(lint_repo SUGGESTED2)
ok "lint tool from suggested agent" "$(body_of "$out")" "lint: 0 errors, 0 warnings"

# Origin/main is behind the local branch: the extra file must not be visible to lint.
base_brief ORIGIN 'Owns: `src/local-only/deep.ts`, `src/app.ts`' '## Read only
- `src/local-only.ts` (local commit only)

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo ORIGIN)
ok "lint follows origin not local branch" "$(has "$out" 'warn: Owns: src/local-only/deep.ts will be created')|$(has "$out" 'error: Read only: src/local-only.ts does not exist')|$(has "$out" 'Owns: src/local-only.ts does not')" "yes|yes|no"

# A Read only file committed on the matching task branch is visible by ID and --brief.
git -C "$R" branch task/TASKREAD refs/remotes/origin/main
printf 'task branch only\n' >"$R/src/task-only.ts"
git -C "$R" add src/task-only.ts
task_tree=$(git -C "$R" write-tree)
task_commit=$(printf 'task fixture\n' | git -C "$R" commit-tree "$task_tree" -p refs/remotes/origin/main)
git -C "$R" update-ref refs/heads/task/TASKREAD "$task_commit"
git -C "$R" reset -q HEAD -- src/task-only.ts
rm -f "$R/src/task-only.ts"
base_brief TASKREAD 'Owns: `src/app.ts`' '## Read only
- `src/task-only.ts`
- `src/absent-everywhere.ts`

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo TASKREAD)
out_id=$(lint_id TASKREAD)
ok "lint read only sees task branch" "$(has "$out" 'Read only: src/task-only.ts does not exist')|$(has "$out_id" 'Read only: src/task-only.ts does not exist')|$(has "$out" 'Read only: src/absent-everywhere.ts does not exist')" "no|no|yes"

git -C "$R" update-ref refs/heads/custom/TASKREAD "$task_commit"
git -C "$R" update-ref -d refs/heads/task/TASKREAD
out=$(AGENT_KIT_FAKE_PREFIX=custom/ lint_repo TASKREAD)
out_id=$(AGENT_KIT_FAKE_PREFIX=custom/ lint_id TASKREAD)
ok "lint read only sees configured task branch" "$(has "$out" 'Read only: src/task-only.ts does not exist')|$(has "$out_id" 'Read only: src/task-only.ts does not exist')|$(has "$out" 'Read only: src/absent-everywhere.ts does not exist')" "no|no|yes"

{ printf '# NOORIGIN\nOwns: `src/keep.ts`, `src/fresh.ts`\n\n## Verify\n\n```sh\nbash -n src/keep.ts\n```\n'; } >"$N/docs/tasks/NOORIGIN.md"
out=$(lint_at "$N" NOORIGIN)
ok "lint repo with no origin uses refs/heads" "$(summary_of "$out")|$(status_of "$out")|$(cd "$N" && git rev-parse --verify --quiet refs/remotes/origin/main >/dev/null && echo remote || echo none)" "lint: 0 errors, 0 warnings|0|none"

rm -rf "$R/pkg"
printf 'working tree only\n' >"$R/src/added.ts"
mkdir -p "$R/newdir"; printf 'working tree only\n' >"$R/newdir/added.ts"
base_brief REFONLY 'Owns: `pkg/file.ts`, `src/app.ts`, `newdir/added.ts` (new)' '## Read only
- `pkg/file.ts` (whole file)

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo REFONLY)
ok "lint reads base not working tree" "$(has "$out" 'error: Read only: pkg/file.ts does not exist')|$(has "$out" 'error: Owns: newdir/added.ts')|$(has "$out" 'Owns: pkg/file.ts')|$(has "$out" 'Read only: pkg')|$(summary_of "$out")" "no|no|no|no|lint: 0 errors, 0 warnings"
base_brief NEWOWNS 'Owns: `pkg/__init__.py` (new), `pkg/sub/mod.py` (new)' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo NEWOWNS)
ok "new Owns paths use nearest base ancestor" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"
base_brief OWNSTYPO 'Owns: `pkgg/existing.py`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo OWNSTYPO)
ok "unmarked Owns missing parent is a note" "$(has "$out" 'warn: Owns: pkgg/existing.py will be created')|$(status_of "$out")" "yes|0"
base_brief OWNMARK 'Owns: `deep/x/y.ts`, `src/app.ts` (new)' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo OWNMARK)
ok "Owns new marker does not leak" "$(has "$out" 'warn: Owns: deep/x/y.ts will be created')|$(status_of "$out")" "yes|0"
mkdir -p "$R/pkg"; printf 'pkg\n' >"$R/pkg/file.ts"
rm -rf "$R/newdir"; rm -f "$R/src/added.ts"

# Verify snapshots use the checked-out matching task branch, never dirty files.
V="$T/verify-snapshot"; git_init "$V"
mkdir -p "$V/src" "$V/test" "$V/docs/tasks"
printf 'base\n' >"$V/src/base.txt"
printf '.venv/\n' >"$V/.gitignore"
git -C "$V" add src/base.txt .gitignore; git -C "$V" commit -qm base
git -C "$V" branch -M main
git -C "$V" remote add origin "$V"
git -C "$V" update-ref refs/remotes/origin/main HEAD
git -C "$V" checkout -qb task/SNAPSHOT
mkdir -p "$V/newpkg"
printf '#!/bin/sh\ntrue\n' >"$V/test/scaffold.sh"
chmod +x "$V/test/scaffold.sh"
printf '{"scripts":{"check":"true"}}\n' >"$V/newpkg/package.json"
git -C "$V" add test/scaffold.sh newpkg/package.json
git -C "$V" commit -qm scaffold
printf '# SNAPSHOT\nOwns: `src/base.txt`\n\n## Verify\n\n```sh\nbash test/scaffold.sh\n./test/scaffold.sh\n```\n' >"$V/docs/tasks/SNAPSHOT.md"
out=$(lint_at "$V" SNAPSHOT)
ok "verify committed scaffold" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"
printf '# SNAPSHOT\nOwns: `src/base.txt`\n\n## Verify\nVerify cwd: newpkg\n\n```sh\nnpm run check\n```\n' >"$V/docs/tasks/SNAPSHOT.md"
out=$(lint_at "$V" SNAPSHOT)
ok "verify committed package cwd" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"
printf '#!/bin/sh\n' >"$V/test/dirty.sh"; chmod +x "$V/test/dirty.sh"
printf '# SNAPSHOT\nOwns: `src/base.txt`\n\n## Verify\n\n```sh\n./test/dirty.sh\nbash test/dirty.sh\n```\n' >"$V/docs/tasks/SNAPSHOT.md"
out=$(lint_at "$V" SNAPSHOT)
ok "verify dirty scaffold rejected" "$(has "$out" 'test/dirty.sh does not exist')|$(status_of "$out")" "yes|1"
printf '# SNAPSHOT\nOwns: `src/base.txt`\n\n## Verify\n\n```sh\nbash test/missing.sh\n```\n' >"$V/docs/tasks/SNAPSHOT.md"
out=$(lint_at "$V" SNAPSHOT)
ok "verify missing scaffold rejected" "$(has "$out" 'test/missing.sh does not exist')|$(status_of "$out")" "yes|1"
printf '# SNAPSHOT\nOwns: `src/base.txt`\n\n## Verify\n\n```sh\nbash test/scaffold.sh\n```\n' >"$V/docs/tasks/SNAPSHOT.md"
git -C "$V" checkout -qb unrelated
out=$(lint_at "$V" SNAPSHOT)
ok "verify unrelated branch uses base" "$(has "$out" 'test/scaffold.sh does not exist')|$(status_of "$out")" "yes|1"
git -C "$V" checkout -q task/SNAPSHOT

# Gitignored local interpreters are valid Verify paths; absent paths and dirty unignored files are not.
mkdir -p "$V/.venv/bin"; printf '#!/bin/sh\n' >"$V/.venv/bin/python"; chmod +x "$V/.venv/bin/python"
printf '# SNAPSHOT\nOwns: `src/base.txt`\n\n## Verify\n\n```sh\n.venv/bin/python -m pytest -q\n./.venv/bin/python -m pytest -q\n```\n' >"$V/docs/tasks/SNAPSHOT.md"
out=$(lint_at "$V" SNAPSHOT)
ok "verify gitignored interpreter accepted" "$(summary_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"
rm -rf "$V/.venv"
out=$(lint_at "$V" SNAPSHOT)
ok "verify missing ignored interpreter rejected" "$(has "$out" '.venv/bin/python does not exist')|$(status_of "$out")" "yes|1"

# ---- workspace fixture: two repositories plus workspace-root PM docs ----
W="$T/workspace"; mkdir -p "$W/app/a" "$W/lib/b" "$W/docs/tasks" "$W/docs/web-app"
printf '[workspace]\nrepos = ["app/*", "lib/*"]\nworktrees_dir = "wt"\n[pm]\nbriefs_dir = "docs/tasks"\n' >"$W/.agent-kit.toml"
for pair in "app/a" "lib/b"; do
    repo="$W/$pair"; git_init "$repo"
    mkdir -p "$repo/src"; printf 'x\n' >"$repo/src/only-$(basename "$pair").txt"
    printf '{"scripts":{"test":"node --test"}}\n' >"$repo/package.json"
    git -C "$repo" add -A; git -C "$repo" commit -qm base
    git -C "$repo" branch -M dev
    git -C "$repo" remote add origin "$repo"
    git -C "$repo" update-ref refs/remotes/origin/dev HEAD
done
printf 'Decision: keep the CRM web shell thin.\n' >"$W/docs/web-app/decisions.md"
ws_lint() { # name
    local status=0
    local out
    out=$(cd "$W" && AGENT_KIT_FAKE_MODE=workspace "$HERE/bin/agent-brief" lint "$1" 2>&1) || status=$?
    printf '%s\n' "$out" | hide_owns_hint
    printf 'STATUS=%s\n' "$status"
}

printf '# W1 — workspace\nRepo: app/a, lib/b · Base: dev · Hotfix: no\nOwns: `app/a/src/only-a.txt`, `lib/b/src/fresh-in-b.ts`\n\n## Read only\n\n- `docs/web-app/decisions.md` (workspace root, outside git)\n- `lib/b/src/only-b.txt` (repository prefixed)\n\n## Verify\n\nVerify cwd: app/a\n\n```sh\nnpm test\n```\n' >"$W/docs/tasks/W1.md"
ws_out=$(ws_lint W1)
ok "lint workspace root doc" "$(body_of "$ws_out")|$(status_of "$ws_out")" "lint: 0 errors, 0 warnings|0"
ok "lint workspace two repos" "$(has "$ws_out" 'lint:')|$(status_of "$ws_out")" "yes|0"

# Each group resolves paths and package scripts in its own selected repository.
for pair in "app/a" "lib/b"; do git -C "$W/$pair" checkout -qb task/WSNAP; done
mkdir -p "$W/app/a/checks" "$W/app/a/newpkg"
printf 'true\n' >"$W/app/a/checks/scaffold.sh"
printf '{"scripts":{"only-a":"true"}}\n' >"$W/app/a/newpkg/package.json"
git -C "$W/app/a" add checks/scaffold.sh newpkg/package.json
git -C "$W/app/a" commit -qm scaffold
printf '%s\n' '# WSNAP' 'Repo: app/a, lib/b · Base: dev' 'Owns: `app/a/src/only-a.txt`' '' '## Verify' '' 'Verify cwd: app/a' '' '```sh' 'bash checks/scaffold.sh' 'cd newpkg && npm run only-a' '```' >"$W/docs/tasks/WSNAP.md"
ws_out=$(ws_lint WSNAP)
ok "verify workspace committed scaffold" "$(summary_of "$ws_out")|$(status_of "$ws_out")" "lint: 0 errors, 0 warnings|0"
printf '%s\n' '# WSNAP' 'Repo: app/a, lib/b · Base: dev' 'Owns: `app/a/src/only-a.txt`' '' '## Verify' '' 'Verify cwd: lib/b' '' '```sh' 'bash checks/scaffold.sh' 'npm --prefix newpkg run only-a' '```' >"$W/docs/tasks/WSNAP.md"
ws_out=$(ws_lint WSNAP)
ok "verify workspace repo isolation" "$(has "$ws_out" 'checks/scaffold.sh does not exist')|$(has "$ws_out" 'no package.json at newpkg')|$(status_of "$ws_out")" "yes|yes|1"

printf '%s\n' '# W2 — workspace missing' 'Repo: app/a, lib/b · Base: dev' 'Owns: `src/ghost/deep/never.ts`' '' '## Verify' '' 'Verify cwd: app/a' '' '```sh' 'npm run absent' '```' >"$W/docs/tasks/W2.md"
ws_bad_out=$(ws_lint W2)
ok "lint workspace missing parent" "$(has "$ws_bad_out" 'warn: Owns: src/ghost/deep/never.ts will be created')|$(has "$ws_bad_out" 'package.json has no script absent')|$(status_of "$ws_bad_out")" "yes|yes|1"

printf '%s\n' '# W3 — one repo only' 'Repo: app/a, lib/b · Base: dev' 'Owns: `lib/b/src/only-b.txt`, `src/only-a.txt`' '' '## Verify' '' 'Verify cwd: app/a' '' '```sh' 'npm test' '```' >"$W/docs/tasks/W3.md"
ws_one_out=$(ws_lint W3)
ok "lint workspace path in only one repo" "$(has "$ws_one_out" 'error: Owns: src/only-a.txt')|$(has "$ws_one_out" 'Owns: lib/b/src/only-b.txt')|$(lines_of "$ws_one_out" | grep -c '^error:')" "no|no|0"

printf '%s\n' '# W7 — missing Verify group' 'Repo: app/a, lib/b · Base: dev' 'Owns: `src/only-a.txt`' '' '## Verify' '' '```sh' 'npm test' '```' >"$W/docs/tasks/W7.md"
ws_ungrouped_out=$(ws_lint W7)
ok "lint multi repo needs group cwd" "$(has "$ws_ungrouped_out" 'error: Verify: multi-repo Verify needs Verify cwd: <Repo> before each group')|$(status_of "$ws_ungrouped_out")" "yes|1"

printf '%s\n' '# W4 — no base' 'Repo: app/a, lib/b' 'Owns: `src/only-a.txt`' '' '## Verify' '' '```sh' 'npm test' '```' >"$W/docs/tasks/W4.md"
ws_nobase_out=$(ws_lint W4)
ok "lint workspace missing base" "$(has "$ws_nobase_out" 'error: Base: workspace brief requires a Base header')|$(status_of "$ws_nobase_out")" "yes|1"

printf '%s\n' '# W5 — no repo' 'Base: dev' 'Owns: `src/only-a.txt`' '' '## Verify' '' '```sh' 'npm test' '```' >"$W/docs/tasks/W5.md"
ws_norepo_out=$(ws_lint W5)
ok "lint workspace missing repo" "$(body_of "$ws_norepo_out")|$(status_of "$ws_norepo_out")" "error: Repo: workspace brief requires Repo|lint: 1 errors, 0 warnings|1"

printf '%s\n' '# W6 — one bad base' 'Repo: app/a, lib/b · Base: nope' 'Owns: `src/only-a.txt`' '' '## Verify' '' '```sh' 'npm test' '```' >"$W/docs/tasks/W6.md"
ws_onebad_out=$(ws_lint W6)
ok "lint workspace one bad base" "$(lines_of "$ws_onebad_out" | grep -c '^error: Base:')|$(lines_of "$ws_onebad_out" | grep -c '^error: Owns:')|$(status_of "$ws_onebad_out")" "2|0|1"

# ---- verify ----
cd "$R" || exit 1
base_brief SELFVERIFY 'Owns: `src/app.ts`' '## Verify

```sh
agent-brief verify SELFVERIFY
```
'
verify_self=0
self_out=$("$HERE/bin/agent-brief" verify SELFVERIFY --brief "$R/docs/tasks/SELFVERIFY.md" 2>&1) || verify_self=$?
ok "verify refuses self reference" "$(printf '%s\n' "$self_out")|$verify_self" "agent-brief: Verify command calls agent-brief verify (self-reference)|2"

# Indirect recursion the pattern cannot see: the depth guard must end it.
base_brief INDIRECT 'Owns: `src/app.ts`' '## Verify

```sh
bash -c "agent-brief verify INDIRECT --brief $PWD/docs/tasks/INDIRECT.md"
```
'
verify_ind=0
ind_out=$("$HERE/bin/agent-brief" verify INDIRECT --brief "$R/docs/tasks/INDIRECT.md" 2>&1) || verify_ind=$?
ok "verify depth guard stops indirect recursion" "$(printf '%s\n' "$ind_out" | grep -c 'nested agent-brief verify refused (depth 3, max 3)')|$verify_ind" "1|2"

# A Verify that runs a suite which calls agent-brief verify once more still works.
base_brief NESTOK 'Owns: `src/app.ts`' '## Verify

```sh
true
```
'
base_brief NESTOUTER 'Owns: `src/app.ts`' '## Verify

```sh
bash -c "agent-brief verify NESTOK --brief $PWD/docs/tasks/NESTOK.md"
```
'
nest_status=0
nest_out=$("$HERE/bin/agent-brief" verify NESTOUTER --brief "$R/docs/tasks/NESTOUTER.md" 2>&1) || nest_status=$?
ok "verify allows one nested run" "$(printf '%s\n' "$nest_out" | grep -c '^Verify PASS')|$nest_status" "2|0"

base_brief VCWD 'Owns: `src/app.ts`' '## Verify
Verify cwd: sub

```sh
pwd -P
```
'
cd_want=$(cd "$R/sub" && pwd -P)
verify_status=0
verify_out=$("$HERE/bin/agent-brief" verify VCWD --brief "$R/docs/tasks/VCWD.md" 2>&1) || verify_status=$?
ok "verify runs in verify cwd" "$(printf '%s\n' "$verify_out" | sed -n '1p')|$verify_status|$(printf '%s\n' "$verify_out" | grep -c "Verify PASS: pwd -P")" "$cd_want|0|1"

# A relative --brief must survive the wrapper's cd to the repo root.
mkdir -p "$R/sub/deeper"
relative_status=0
relative_out=$(cd "$R/sub/deeper" && "$HERE/bin/agent-brief" verify VCWD --brief ../../docs/tasks/VCWD.md 2>&1) || relative_status=$?
ok "verify accepts relative brief from any directory" "$(printf '%s\n' "$relative_out" | sed -n '1p')|$relative_status" "$cd_want|0"

base_brief VINDEX 'Owns: `src/app.ts`' '## Verify

```sh
echo first
echo second
echo third
```
'
verify_index=0
index_out=$("$HERE/bin/agent-brief" verify VINDEX 2 --brief "$R/docs/tasks/VINDEX.md" 2>&1) || verify_index=$?
ok "verify single command index" "$(printf '%s\n' "$index_out" | tr '\n' '|')|$verify_index" "second|Verify PASS: echo second||0"

base_brief VSTOP 'Owns: `src/app.ts`' "## Verify

\`\`\`sh
echo one
false
echo three > \"$T/three\"
\`\`\`
"
verify_stop=0
stop_out=$("$HERE/bin/agent-brief" verify VSTOP --brief "$R/docs/tasks/VSTOP.md" 2>&1) || verify_stop=$?
ok "verify stops at first failure" "$(printf '%s\n' "$stop_out" | grep -c 'Verify FAIL: false')|$verify_stop|$([[ -e $T/three ]] && echo ran || echo stopped)" "1|1|stopped"

WT="$T/worktree"; git_init "$WT"
printf 'worktree\n' >"$WT/marker.txt"
git -C "$WT" add -A; git -C "$WT" commit -qm base
mkdir -p "$R/build/tasks"
base_brief VWORK 'Owns: `src/app.ts`' '## Verify

```sh
pwd -P
```
'
python3 - "$R/build/tasks/VWORK.json" "$WT" <<'PYSTATE'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump({"id": "VWORK", "base": "main", "repos": [{"repo": "app/a", "worktree": sys.argv[2]}]}, handle)
PYSTATE
verify_ws=0
ws_verify_out=$("$HERE/bin/agent-brief" verify VWORK --brief "$R/docs/tasks/VWORK.md" 2>&1) || verify_ws=$?
ok "verify uses workspace worktree" "$(printf '%s\n' "$ws_verify_out" | sed -n '1p')|$verify_ws" "$(cd "$WT" && pwd -P)|0"

WT2="$T/worktree-two"; git_init "$WT2"
printf 'worktree two\n' >"$WT2/marker.txt"
git -C "$WT2" add -A; git -C "$WT2" commit -qm base
base_brief VMULTI 'Owns: `src/app.ts`' '## Verify

Verify cwd: a

```sh
pwd -P
```

Verify cwd: b

- pwd -P
'
python3 - "$R/build/tasks/VMULTI.json" "$WT" "$WT2" <<'PYSTATE'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump({"id": "VMULTI", "base": "main", "repos": [{"repo": "a", "worktree": sys.argv[2]}, {"repo": "b", "worktree": sys.argv[3]}]}, handle)
PYSTATE
verify_multi=0
multi_out=$("$HERE/bin/agent-brief" verify VMULTI --brief "$R/docs/tasks/VMULTI.md" 2>&1) || verify_multi=$?
ok "verify multi repo groups" "$(printf '%s\n' "$multi_out" | grep -c '^Verify PASS: pwd -P$')|$verify_multi" "2|0"
multi_first=0
multi_first_out=$("$HERE/bin/agent-brief" verify VMULTI 1 --brief "$R/docs/tasks/VMULTI.md" 2>&1) || multi_first=$?
ok "verify multi repo first group dir" "$(printf '%s\n' "$multi_first_out" | sed -n '1p')|$multi_first" "$(cd "$WT" && pwd -P)|0"
verify_multi_index=0
multi_index_out=$("$HERE/bin/agent-brief" verify VMULTI 2 --brief "$R/docs/tasks/VMULTI.md" 2>&1) || verify_multi_index=$?
ok "verify multi repo index" "$(printf '%s\n' "$multi_index_out" | sed -n '1p')|$verify_multi_index" "$(cd "$WT2" && pwd -P)|0"
rm -f "$R/build/tasks/VMULTI.json" "$R/build/tasks/VWORK.json"

# ---- agent-task start ----
start_repo() { # dir
    local dir=$1; mkdir -p "$dir/docs/tasks"
    git_init "$dir"
    mkdir -p "$dir/src"; printf 'x\n' >"$dir/src/keep.ts"
    git -C "$dir" add -A; git -C "$dir" commit -qm base
    git -C "$dir" branch -M main
    git -C "$dir" remote add origin "$dir"
    git -C "$dir" update-ref refs/remotes/origin/main HEAD
    git -C "$dir" config branch.main.remote origin
    git -C "$dir" config branch.main.merge refs/heads/main
}
S1="$T/start-findings"; start_repo "$S1"
printf '# S1\nSuggested agent: agent-codex\nOwns: `ghost/x.ts`\n\n## Verify\n\n```sh\ntrue\n```\n' >"$S1/docs/tasks/S1.md"
start_status=0
(cd "$S1" && agent-task start S1 >"$T/s1.out" 2>"$T/s1.err") || start_status=$?
ok "start prints lint findings" "$(grep -c '^lint: warn: Owns: ghost/x.ts' "$T/s1.err")|$(grep -c '^lint: 0 errors, 2 warnings$' "$T/s1.err")|$start_status" "1|1|0"

S2="$T/start-clean"; start_repo "$S2"
printf '# S2\nSuggested agent: agent-codex\nOwns: `src/`\n\n## Verify\n\n```sh\ntrue\n```\n' >"$S2/docs/tasks/S2.md"
clean_start=0
(cd "$S2" && agent-task start S2 >"$T/s2.out" 2>"$T/s2.err") || clean_start=$?
ok "start clean brief is quiet" "$(grep -c 'lint:' "$T/s2.err")|$clean_start" "0|0"

S3="$T/start-status"; start_repo "$S3"
printf '# S3\nOwns: `ghost/x.ts`\n\n## Verify\n\n```sh\ntrue\n```\n' >"$S3/docs/tasks/S3.md"
git -C "$S3" branch task/S3
status_start=0
(cd "$S3" && agent-task start S3 >"$T/s3.out" 2>"$T/s3.err") || status_start=$?
ok "start existing branch refuses before lint" "$(grep -c '^lint: error: Owns:' "$T/s3.err")|$(grep -c '^refusing: branch exists: task/S3$' "$T/s3.err")|$status_start" "0|1|1"

# Twelve findings: start must print ten finding lines plus the summary, and nothing more.
S4="$T/start-many"; start_repo "$S4"
{ printf '# S4\nOwns:'; for n in 1 2 3 4 5 6 7 8 9 10 11 12; do printf ' `ghost/n%s.ts`' "$n"; done; printf '\n\n## Verify\n\n```sh\ntrue\n```\n'; } >"$S4/docs/tasks/S4.md"
many_start=0
(cd "$S4" && agent-task start S4 >"$T/s4.out" 2>"$T/s4.err") || many_start=$?
ok "start caps lint findings at ten" "$(grep -c '^lint: warn:' "$T/s4.err")|$(grep -c '^lint: 0 errors, 14 warnings$' "$T/s4.err")|$(grep -c '^lint:' "$T/s4.err")|$many_start" "10|1|11|0"

# Workspace start: the same advisory lint, resolved through the workspace root.
WS="$T/workspace-start"; mkdir -p "$WS/app/a" "$WS/lib/b" "$WS/docs/tasks"
printf '[workspace]\nrepos = ["app/*", "lib/*"]\nworktrees_dir = "wt"\n[pm]\nbriefs_dir = "docs/tasks"\n' >"$WS/.agent-kit.toml"
for pair in "app/a" "lib/b"; do
    repo="$WS/$pair"; git_init "$repo"
    mkdir -p "$repo/src"; printf 'x\n' >"$repo/src/keep.txt"
    git -C "$repo" add -A; git -C "$repo" commit -qm base
    git -C "$repo" branch -M main
    git -C "$repo" remote add origin "$repo"
    git -C "$repo" update-ref refs/remotes/origin/main HEAD
done
printf '# WS1\nRepo: app/a, lib/b · Base: main\nOwns: `ghost/never.ts`\n\n## Verify\n\nVerify cwd: app/a\n\n```sh\ntrue\n```\n' >"$WS/docs/tasks/WS1.md"
ws_start=0
(cd "$WS" && AGENT_KIT_FAKE_MODE=workspace agent-task start WS1 >"$T/ws1.out" 2>"$T/ws1.err") || ws_start=$?
ok "start workspace prints lint findings" "$(grep -c '^lint: warn: Owns: ghost/never.ts' "$T/ws1.err")|$(grep -c '^lint: 0 errors, 2 warnings$' "$T/ws1.err")|$ws_start" "1|1|0"

# ---- installed layout: bin dir without a sibling lib/ ----
. "$HERE/test/lib-installed.sh"
installed_layout_use
installed_status=0
installed_out=$(cd "$R" && AGENT_KIT_LIB="$INST_LIB" "$INST_BIN/agent-brief" lint --brief "$R/docs/tasks/CLEAN.md" 2>&1 | hide_owns_hint) || installed_status=$?
ok "installed layout finds lib" "$(printf '%s\n' "$installed_out")|$installed_status" "lint: 0 errors, 0 warnings|0"

installed_status=0
printf '# SNAPSHOT\nOwns: `src/base.txt`\n\n## Verify\n\n```sh\nbash test/scaffold.sh\n```\n' >"$V/docs/tasks/SNAPSHOT.md"
installed_out=$(cd "$V" && AGENT_KIT_LIB="$INST_LIB" "$INST_BIN/agent-brief" lint --brief "$V/docs/tasks/SNAPSHOT.md" 2>&1 | hide_owns_hint) || installed_status=$?
ok "verify installed committed scaffold" "$installed_out|$installed_status" "lint: 0 errors, 0 warnings|0"

# ---- bug briefs (Bug: header segment) ----
base_brief BUG_STUB 'Suggested agent: agy · Session: new · Size: S · Lane: quick · Bug: https://project.larksuite.com/demo01/bug/detail/10000001
Wave: none · Owns: TODO · Depends on: none · Checkpoint after: no' '## Bug

- Title: Tab is not restored

## Repro

1. Open page.

## Attachments

- (none)

## Cause

TODO

## Fix

TODO

## Verify

```sh
TODO
```

## Retest

1. Open page.
'
out=$(lint_repo BUG_STUB)
ok "bug stub fails with TODO errors" "$(has "$out" 'error: bug brief: header still TODO')|$(has "$out" 'error: bug brief: Cause still TODO')|$(has "$out" 'error: bug brief: Fix still TODO')|$(has "$out" 'error: bug brief: Verify still TODO')|$(status_of "$out")" "yes|yes|yes|yes|1"

base_brief BUG_FILLED 'Suggested agent: agy · Session: new · Size: S · Lane: quick · Bug: https://project.larksuite.com/demo01/bug/detail/10000001
Wave: none · Owns: `src/app.ts` · Depends on: none · Checkpoint after: no' '## Bug

- Title: Tab is not restored

## Repro

1. Open page.

## Cause

State was reset on unmount.

## Fix

Persist selected tab in session state.

## Verify

```sh
bash test/ok.sh
```

## Retest

1. Open page and return; tab stays selected.
'
out=$(lint_repo BUG_FILLED)
ok "filled Size S bug brief passes without Read only" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief BUG_MISSING_RETEST 'Suggested agent: agy · Size: S · Lane: quick · Bug: https://project.larksuite.com/demo01/bug/detail/10000001
Owns: `src/app.ts`' '## Repro

Steps here.

## Cause

Root cause.

## Fix

Fix description.

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo BUG_MISSING_RETEST)
ok "bug brief missing Retest fails" "$(has "$out" 'error: bug brief: missing or empty Retest section')|$(status_of "$out")" "yes|1"

base_brief BUG_BAD_OWNS 'Suggested agent: agy · Size: L · Lane: quick · Bug: https://project.larksuite.com/demo01/bug/detail/10000001
Owns: `ghost/nope/x.ts`' '## Repro

Steps.

## Cause

Cause.

## Fix

Fix.

## Verify

```sh
bash test/ok.sh
```

## Retest

Steps.
'
out=$(lint_repo BUG_BAD_OWNS)
ok "bug brief keeps Owns and Lane checks" "$(has "$out" 'error: Lane: quick lane requires Size S or M')|$(has "$out" 'warn: Owns: ghost/nope/x.ts')|$(status_of "$out")" "yes|yes|1"

# ---- follow-up briefs (Parent: header segment) and new template form ----
p1_wt="$T/p1-wt"
git -C "$R" worktree add -q -b task/P1 "$p1_wt" refs/remotes/origin/main
mkdir -p "$p1_wt/p1only"
printf 'export const p1 = 1\n' >"$p1_wt/p1only/only-on-p1.ts"
printf 'true\n' >"$p1_wt/test/p1-check.sh"
git -C "$p1_wt" add p1only/only-on-p1.ts test/p1-check.sh
git -C "$p1_wt" commit -qm 'parent branch files'
git -C "$R" worktree remove -f "$p1_wt"

base_brief P1-quality 'Suggested agent: agy · Session: new · Size: S · Lane: chain · Parent: P1
Wave: none · Owns: `p1only/only-on-p1.ts` · Depends on: none · Tester: none · Checkpoint after: no' '## Input

Follow-up quality round on parent branch.

## Output

- Parent-only paths resolve without error.

## Read only

- `p1only/only-on-p1.ts`

## Verify

```sh
bash test/p1-check.sh
bash test/ok.sh
```

## Out of scope

Nothing else.
'
out=$(lint_repo P1-quality)
ok "follow-up brief lints against Parent task branch then base" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"
ok "brief.py reads Parent header" "$(python3 "$HERE/lib/brief.py" "$R/docs/tasks/P1-quality.md" Parent)|$(python3 "$HERE/lib/brief.py" "$R/docs/tasks/CLEAN.md" Parent)" "P1|"

p1_own_wt="$T/p1-own-wt"
git -C "$R" worktree add -q -b task/P1-own "$p1_own_wt" refs/heads/task/P1
mkdir -p "$p1_own_wt/docs/tasks"
printf 'true\n' >"$p1_own_wt/test/own-check.sh"
git -C "$p1_own_wt" add test/own-check.sh
git -C "$p1_own_wt" commit -qm 'own follow-up verify script'
printf '# P1-own — fixture\nSuggested agent: agy · Size: S · Lane: chain · Parent: P1\nOwns: `p1only/only-on-p1.ts`\n\n## Verify\n\n```sh\nbash test/own-check.sh\nbash test/p1-check.sh\n```\n' >"$p1_own_wt/docs/tasks/P1-own.md"
out=$(lint_at "$p1_own_wt" P1-own)
ok "follow-up brief on own task branch uses HEAD then Parent then base" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"
git -C "$R" worktree remove -f "$p1_own_wt"
git -C "$R" branch -D -q task/P1-own

git -C "$R" update-ref refs/heads/custom/P1 refs/heads/task/P1
out=$(AGENT_KIT_FAKE_PREFIX=custom/ lint_repo P1-quality)
ok "follow-up brief uses repo task branch prefix" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"
git -C "$R" update-ref -d refs/heads/custom/P1

base_brief P1-no-parent 'Suggested agent: agy · Session: new · Size: S · Lane: chain
Wave: none · Owns: `p1only/only-on-p1.ts` · Depends on: none · Tester: none · Checkpoint after: no' '## Read only

- `p1only/only-on-p1.ts`

## Verify

```sh
bash test/p1-check.sh
```
'
out=$(lint_repo P1-no-parent)
ok "same brief without Parent behaves as today" "$(has "$out" 'warn: Owns: p1only/only-on-p1.ts')|$(has "$out" 'error: Read only: p1only/only-on-p1.ts does not exist')|$(has "$out" 'error: Verify: test/p1-check.sh does not exist')|$(status_of "$out")" "yes|yes|yes|1"

base_brief P1-nope 'Suggested agent: agy · Session: new · Size: S · Lane: chain · Parent: NOPE
Wave: none · Owns: `p1only/only-on-p1.ts` · Depends on: none · Tester: none · Checkpoint after: no' '## Verify

```sh
bash test/p1-check.sh
```
'
out=$(lint_repo P1-nope)
ok "missing Parent branch produces one lint error naming the branch" "$(has "$out" 'task/NOPE')|$(summary_of "$out")|$(status_of "$out")" "yes|lint: 1 errors, 0 warnings|1"

base_brief NEW_TEMPLATE 'Suggested agent: agy · Session: new · Size: S · Lane: chain · Device check: user
Wave: none · Owns: `src/app.ts` · Depends on: none · Tester: none · Checkpoint after: no' '## Input

Short input section.

## Output

- Short output bullet.

## Verify

```sh
bash test/ok.sh
```

## Out of scope

Other work.
'
out=$(lint_repo NEW_TEMPLATE)
ok "new template form lints with 0 errors and 0 warnings" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

# Owns ancestor rules (with and without Parent:)
base_brief OWNS_ANCESTOR_BASE 'Owns: `src/newsub/deep/out.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo OWNS_ANCESTOR_BASE)
ok "absent Owns path with existing non-root ancestor warns" "$(has "$out" 'warn: Owns: src/newsub/deep/out.ts will be created')|$(summary_of "$out")|$(status_of "$out")" "yes|lint: 0 errors, 1 warnings|0"

base_brief OWNS_NO_ANCESTOR_BASE 'Owns: `nowhere/deep/out.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo OWNS_NO_ANCESTOR_BASE)
ok "absent Owns path with no non-root ancestor warns" "$(has "$out" 'warn: Owns: nowhere/deep/out.ts will be created')|$(summary_of "$out")|$(status_of "$out")" "yes|lint: 0 errors, 1 warnings|0"

base_brief OWNS_PARENT_IMMEDIATE 'Parent: P1 · Owns: `p1only/fresh-on-p1.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo OWNS_PARENT_IMMEDIATE)
ok "Parent Owns path with immediate parent on task branch gives 0 warnings" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief OWNS_PARENT_ANCESTOR 'Parent: P1 · Owns: `p1only/newsub/out.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo OWNS_PARENT_ANCESTOR)
ok "Parent Owns path with non-root ancestor on task branch warns" "$(has "$out" 'warn: Owns: p1only/newsub/out.ts will be created')|$(summary_of "$out")|$(status_of "$out")" "yes|lint: 0 errors, 1 warnings|0"

base_brief OWNS_PARENT_NO_ANCESTOR 'Parent: P1 · Owns: `nowhere/deep/out.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo OWNS_PARENT_NO_ANCESTOR)
ok "Parent Owns path with no non-root ancestor warns" "$(has "$out" 'warn: Owns: nowhere/deep/out.ts will be created')|$(summary_of "$out")|$(status_of "$out")" "yes|lint: 0 errors, 1 warnings|0"

# Stages header lint checks
base_brief STAGES_VALID 'Size: M · Stages: code, test, review, check, pr · Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo STAGES_VALID)
ok "Stages valid list lints cleanly" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief STAGES_SUBSET 'Size: M · Stages: code, review · Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo STAGES_SUBSET)
ok "Stages subset (code, review) lints cleanly" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief STAGES_BOGUS 'Size: M · Stages: code, bogus · Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo STAGES_BOGUS)
ok "Stages unknown stage fails with file:line: Stages: unknown stage bogus" "$(has "$out" "$R/docs/tasks/STAGES_BOGUS.md:2: Stages: unknown stage bogus")|$(summary_of "$out")|$(status_of "$out")" "yes|lint: 1 errors, 0 warnings|1"

base_brief STAGES_EMPTY 'Size: M · Stages: · Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo STAGES_EMPTY)
ok "Stages empty header fails lint" "$(has "$out" "$R/docs/tasks/STAGES_EMPTY.md:2: Stages:")|$(status_of "$out")" "yes|1"


# Consumer list warning for Risk: high / contract change; quality in Stages
base_brief CONSUMERS_MISSING 'Size: M · Risk: high · Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo CONSUMERS_MISSING)
ok "Risk: high brief without consumer list warns" "$(has "$out" 'warn: Consumers: Risk: high brief has no consumer list')|$(summary_of "$out")|$(status_of "$out")" "yes|lint: 0 errors, 1 warnings|0"

base_brief CONSUMERS_PRESENT 'Size: M · Risk: high · Consumers: `src/app.ts` -> `test/ok.sh` · Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo CONSUMERS_PRESENT)
ok "Risk: high brief with Consumers header does not warn" "$(has "$out" 'warn: Consumers:')|$(summary_of "$out")|$(status_of "$out")" "no|lint: 0 errors, 0 warnings|0"

base_brief CONTRACT_MISSING 'Size: M · Contract: yes · Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo CONTRACT_MISSING)
ok "contract-change brief without consumer list warns" "$(has "$out" 'warn: Consumers: contract change brief has no consumer list')|$(summary_of "$out")|$(status_of "$out")" "yes|lint: 0 errors, 1 warnings|0"

base_brief CONTRACT_PRESENT 'Size: M · Contract: yes · Owns: `src/app.ts`' '## Consumers
- `src/app.ts` -> `test/ok.sh`

## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo CONTRACT_PRESENT)
ok "contract-change brief with ## Consumers section does not warn" "$(has "$out" 'warn: Consumers:')|$(summary_of "$out")|$(status_of "$out")" "no|lint: 0 errors, 0 warnings|0"

base_brief STAGES_QUALITY 'Size: M · Stages: code, review, quality · Owns: `src/app.ts`' '## Verify

```sh
bash test/ok.sh
```
'
out=$(lint_repo STAGES_QUALITY)
ok "Stages: quality is a valid stage" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

# ---- Owns file-count vs Size ----
vbody='## Verify

```sh
bash test/ok.sh
```
'
f5='`src/a1`, `src/a2`, `src/a3`, `src/a4`, `src/a5`'
f4='`src/a1`, `src/a2`, `src/a3`, `src/a4`'
base_brief S_FIVE "Size: S · Owns: $f5" "$vbody"
out=$(lint_repo S_FIVE); ok "size rule: S with 5 owned files warns" "$(has "$out" 'warn: Size: Size S owns 5 files')|$(status_of "$out")" 'yes|0'
base_brief S_FOUR "Size: S · Owns: $f4" "$vbody"
out=$(lint_repo S_FOUR); out5=$(lint_repo S_FIVE); ok "size rule: S with 4 owned files does not warn, 5 does" "$(has "$out" 'warn: Size:')|$(status_of "$out")|$(has "$out5" 'warn: Size: Size S owns 5 files')" 'no|0|yes'
base_brief M_ELEVEN "Size: M · Owns: $paths9, "'`src/a10`, `src/a11`' "$vbody"
out=$(lint_repo M_ELEVEN); ok "size rule: M with 11 owned files warns" "$(has "$out" 'warn: Size: Size M owns 11 files')|$(status_of "$out")" 'yes|0'
base_brief S_DOCS_TESTS "Size: S · Owns: $f4, "'`docs/tasks/n1.md` (new), `docs/tasks/n2.md` (new), `test/a`, `test/ok.sh`' "$vbody"
base_brief S_DOCS_FIVE "Size: S · Owns: $f5, "'`docs/tasks/n1.md` (new), `test/a`, `test/ok.sh`' "$vbody"
out5=$(lint_repo S_DOCS_FIVE)
out=$(lint_repo S_DOCS_TESTS); ok "size rule: docs and tests are not counted" "$(has "$out" 'warn: Size:')|$(status_of "$out")|$(has "$out5" 'warn: Size: Size S owns 5 files')" 'no|0|yes'

base_brief M_DOCS_SPLIT "Size: M · Owns: $paths9, "'`docs/tasks/n1.md` (new), `docs/tasks/n2.md` (new)' "$vbody"
out=$(lint_repo M_DOCS_SPLIT); ok "size rule: docs do not trigger split before launch" "$(has "$out" 'split before launch')|$(has "$out" 'warn: Size:')" 'no|no'

out=$(lint_repo M_ELEVEN); ok "size rule: M with 11 counted files prints exactly one count warning" "$(printf '%s\n' "$out" | grep -c -E 'owns 11 files|11 Owns paths')|$(has "$out" 'split before launch')" '1|no'

# ---- Tester header lint checks ----
base_brief TESTER_NONE 'Size: S · Owns: `src/app.ts` · Tester: none' "$vbody"
out=$(lint_repo TESTER_NONE)
ok "Tester: none passes lint" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

base_brief TESTER_MISSING 'Size: M · Owns: `src/app.ts` · Tester: AK-missing' "$vbody"
out=$(lint_repo TESTER_MISSING)
ok "Tester missing acceptance script errors with expected path and guidance" "$(has "$out" 'error: Tester:')|$(has "$out" 'test/AK-missing-acceptance.sh')|$(has "$out" 'write none or a tester ID')|$(status_of "$out")" "yes|yes|yes|1"

base_brief TESTER_YES 'Size: M · Owns: `src/app.ts` · Tester: yes' "$vbody"
out=$(lint_repo TESTER_YES)
ok "Tester: yes fails lint" "$(has "$out" 'error: Tester:')|$(has "$out" 'test/<ID>-acceptance.sh')|$(has "$out" 'write none or a tester ID')|$(status_of "$out")" "yes|yes|yes|1"

base_brief TESTER_NO 'Size: M · Owns: `src/app.ts` · Tester: no' "$vbody"
out=$(lint_repo TESTER_NO)
ok "Tester: no fails lint" "$(has "$out" 'error: Tester:')|$(has "$out" 'test/<ID>-acceptance.sh')|$(has "$out" 'write none or a tester ID')|$(status_of "$out")" "yes|yes|yes|1"

base_brief TESTER_FREETEXT 'Size: M · Owns: `src/app.ts` · Tester: independent (Owns src/app.ts)' "$vbody"
out=$(lint_repo TESTER_FREETEXT)
ok "Tester free text with spaces and parentheses fails lint" "$(has "$out" 'error: Tester:')|$(has "$out" 'test/<ID>-acceptance.sh')|$(has "$out" 'write none or a tester ID')|$(status_of "$out")" "yes|yes|yes|1"

base_brief TESTER_EMPTY 'Size: M · Owns: `src/app.ts` · Tester:' "$vbody"
out=$(lint_repo TESTER_EMPTY)
ok "Tester empty header fails lint" "$(has "$out" 'error: Tester:')|$(has "$out" 'write none or a tester ID')|$(status_of "$out")" "yes|yes|1"

TT="$T/tester-repo"; git_init "$TT"
mkdir -p "$TT/src" "$TT/test" "$TT/tests" "$TT/docs/tasks"
printf 'export const x = 1\n' >"$TT/src/app.ts"
printf 'true\n' >"$TT/test/ok.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$TT/test/T1-acceptance.sh"
printf 'print(1)\n' >"$TT/tests/T2-acceptance.py"
printf '#!/usr/bin/env bash\nexit 0\n' >"$TT/test/yes-acceptance.sh"
git -C "$TT" add -A && git -C "$TT" commit -qm base
git -C "$TT" branch -M main

printf '# TESTER_OK — fixture\nSize: M · Owns: `src/app.ts` · Tester: T1\n\n## Verify\n\n```sh\nbash test/ok.sh\n```\n' >"$TT/docs/tasks/TESTER_OK.md"
out=$(lint_at "$TT" TESTER_OK)
ok "Tester ID with existing test/<ID>-acceptance.sh passes lint" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

printf '# TESTER_TST — fixture\nSize: M · Owns: `src/app.ts` · Tester: TST-T1\n\n## Verify\n\n```sh\nbash test/ok.sh\n```\n' >"$TT/docs/tasks/TESTER_TST.md"
out=$(lint_at "$TT" TESTER_TST)
ok "Tester TST-prefixed ID with existing acceptance script passes lint" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

printf '# TESTER_PY — fixture\nSize: M · Owns: `src/app.ts` · Tester: T2\n\n## Verify\n\n```sh\nbash test/ok.sh\n```\n' >"$TT/docs/tasks/TESTER_PY.md"
out=$(lint_at "$TT" TESTER_PY)
ok "Tester ID with existing tests/<ID>-acceptance.py passes lint" "$(body_of "$out")|$(status_of "$out")" "lint: 0 errors, 0 warnings|0"

printf '# TESTER_YES_FILE — fixture\nSize: M · Owns: `src/app.ts` · Tester: yes\n\n## Verify\n\n```sh\nbash test/ok.sh\n```\n' >"$TT/docs/tasks/TESTER_YES_FILE.md"
out=$(lint_at "$TT" TESTER_YES_FILE)
ok "Tester: yes fails lint even if test/yes-acceptance.sh exists" "$(has "$out" 'error: Tester:')|$(status_of "$out")" "yes|1"

# ---- Owns is a planning hint: single-file-only Owns warns, area level does not ----
printf '# AREA1\nOwns: `src/app.ts`, `src/a.ts`\n\n## Verify\n\n```sh\ntrue\n```\n' >"$R/docs/tasks/AREA1.md"
printf '# AREA2\nOwns: `src/`, `src/app.ts`\n\n## Verify\n\n```sh\ntrue\n```\n' >"$R/docs/tasks/AREA2.md"
printf '# AREA3\nOwns: `src/*.ts`\n\n## Verify\n\n```sh\ntrue\n```\n' >"$R/docs/tasks/AREA3.md"
out1=$(SHOW_OWNS_HINT=1 lint_repo AREA1); out2=$(SHOW_OWNS_HINT=1 lint_repo AREA2); out3=$(SHOW_OWNS_HINT=1 lint_repo AREA3)
ok "lint warns (not errors) on single-file-only Owns" "$(has "$out1" 'warn: Owns: Owns lists only single files: write Owns at area level')|$(has "$out1" 'error:')|$(status_of "$out1")" "yes|no|0"
ok "lint does not warn on area-level Owns" "$(has "$out2" 'only single files')|$(has "$out3" 'only single files')" "no|no"

mkdir -p "$R/src/v1.0"; printf 'x\n' >"$R/Makefile"; printf 'x\n' >"$R/src/v1.0/x.txt"
git -C "$R" add -A; git -C "$R" commit -qm "owns fixtures"; git -C "$R" update-ref refs/remotes/origin/main HEAD 2>/dev/null || true
printf '# AREA4\nOwns: `Makefile`\n\n## Verify\n\n```sh\ntrue\n```\n' >"$R/docs/tasks/AREA4.md"
printf '# AREA5\nOwns: `src/v1.0/`\n\n## Verify\n\n```sh\ntrue\n```\n' >"$R/docs/tasks/AREA5.md"
out4=$(SHOW_OWNS_HINT=1 lint_repo AREA4); out5=$(SHOW_OWNS_HINT=1 lint_repo AREA5)
printf '# AREA6\nOwns: `src/brand-new.ts` (new)\n\n## Verify\n\n```sh\ntrue\n```\n' >"$R/docs/tasks/AREA6.md"
out6=$(SHOW_OWNS_HINT=1 lint_repo AREA6)
ok "lint warns on a single-file Owns whose file does not exist yet" "$(has "$out6" 'only single files')" "yes"
ok "lint warns on an extensionless single file, not on a dotted directory" "$(has "$out4" 'only single files')|$(has "$out5" 'only single files')" "yes|no"

# Whole-suite Verify rules (AK-test-fix-scope).
. "$HERE/test/brief-lint-scope.sh"

# Task-worktree path resolution cases live in test/brief-lint-paths.sh (sourced).
. "$HERE/test/brief-lint-paths.sh"

# ---- brief rules: report Output item, unrun mapped suites ----
mkdir -p "$R/lib"; printf 'x\n' >"$R/lib/mapped.py"
for n in alpha beta gamma delta eps zeta eta; do printf 'ok\n' >"$R/test/$n.sh"; done
printf 'lib/mapped.py alpha beta gamma delta eps zeta eta\ntest/*.sh @self\n' >"$R/test/suite-map.txt"
rule_brief() { # name output-text verify-line
    base_brief "$1" 'Owns: `lib/mapped.py`, `test/alpha.sh`, `test/beta.sh`, `test/gamma.sh`, `test/delta.sh`, `test/eps.sh`, `test/zeta.sh`, `test/eta.sh`' "## Output

$2

## Verify

\`\`\`sh
$3
\`\`\`"
}
rule_brief RULE_REPORT '1. Report docs/reports/RULE_REPORT.md maps items.' 'bash test/alpha.sh\nbash test/beta.sh\nbash test/gamma.sh\nbash test/delta.sh\nbash test/eps.sh\nbash test/zeta.sh\nbash test/eta.sh'
out=$(lint_repo RULE_REPORT); ok "lint errors on a report Output item" "$(has "$out" 'error: Output: item 1 is about writing the report')|$(has "$out" 'put the report requirement under ## Verify')|$(status_of "$out")" 'yes|yes|1'
rule_brief RULE_OK '1. The feature works.' 'bash test/alpha.sh
bash test/beta.sh
bash test/gamma.sh
bash test/delta.sh
bash test/eps.sh
bash test/zeta.sh
bash test/eta.sh'
out=$(lint_repo RULE_OK); ok "lint is quiet when Verify covers every mapped suite" "$(has "$out" 'maps to suites')|$(has "$out" 'item 1 is about')" 'no|no'
rule_brief RULE_MISS '1. The feature works.' 'bash test/alpha.sh'
out=$(lint_repo RULE_MISS); ok "lint warns listing missing mapped suites capped at 5" "$(has "$out" 'warn: Verify: Owns lib/mapped.py')|$(has "$out" 'bash test/beta.sh')|$(has "$out" 'bash test/eps.sh')|$(has "$out" 'bash test/eta.sh')|$(has "$out" '(+1 more)')|$(status_of "$out")" 'yes|yes|yes|no|yes|0'
rule_brief RULE_OTHER '1. Keep the format of docs/reports/OTHER_TASK.md unchanged.' 'bash test/alpha.sh'
out=$(lint_repo RULE_OTHER); ok "lint ignores an Output item naming another task's report" "$(has "$out" 'item 1 is about')" 'no'
base_brief RULE_NOROW 'Owns: `lib/mapped.py`, `lib/fresh.py` (new)' '## Verify

```sh
true
```'
out=$(lint_repo RULE_NOROW); ok "lint warns when an Owns path has no suite-map row" "$(has "$out" 'warn: Owns: lib/fresh.py has no test/suite-map.txt row; the check will run every suite')|$(has "$out" 'warn: Owns: lib/mapped.py has no test/suite-map.txt row')|$(status_of "$out")" 'yes|no|0'
base_brief RULE_MAPPEDROW 'Owns: `lib/mapped.py`' '## Verify

```sh
true
```'
out=$(lint_repo RULE_MAPPEDROW); ok "lint is quiet when every Owns path has a suite-map row" "$(has "$out" 'has no test/suite-map.txt row')" 'no'
printf 'lib/none.py none\nlib/*.py alpha\n' >>"$R/test/suite-map.txt"; printf 'x\n' >"$R/lib/none.py"
base_brief RULE_NONE 'Owns: `lib/none.py`' "## Verify

\`\`\`sh
bash test/beta.sh
\`\`\`"
out=$(lint_repo RULE_NONE); ok "suite map is first-match-wins for an explicit file" "$(has "$out" 'maps to suites')" 'no'
rm -f "$R/lib/none.py"
base_brief RULE_SELF 'Owns: `test/alpha.sh`' "## Verify

\`\`\`sh
bash test/beta.sh
\`\`\`"
out=$(lint_repo RULE_SELF); ok "an explicit @self test file counts as a mapped suite" "$(has "$out" 'maps to suites no Verify command runs')|$(has "$out" 'bash test/alpha.sh')" 'yes|yes'
base_brief RULE_SELFDIR 'Owns: `test/`' "## Verify

\`\`\`sh
bash test/beta.sh
\`\`\`"
out=$(lint_repo RULE_SELFDIR); ok "a directory Owns never expands to @self suites" "$(has "$out" 'bash test/alpha.sh')|$(has "$out" 'bash test/eta.sh')" 'no|no'
rm -f "$R/test/suite-map.txt" "$R/lib/mapped.py"

# ---- Owns overlap: glob-vs-glob intersection, not only glob-vs-literal ----
ovl() { PYTHONPATH="$HERE/lib" python3 -c 'import sys; from brief_lint import owns_overlap as o; print("yes" if o(sys.argv[1], sys.argv[2]) else "no")' "$1" "$2"; }
ok "owns overlap: lib/*.py vs lib/chain_*.py" "$(ovl 'lib/*.py' 'lib/chain_*.py')" yes
ok "owns overlap: test/** vs test/pipeline-*.sh" "$(ovl 'test/**' 'test/pipeline-*.sh')" yes
ok "owns overlap: lib/a*.py vs lib/*b.py (glob-vs-glob, neither matches the other)" "$(ovl 'lib/a*.py' 'lib/*b.py')" yes
ok "owns no overlap: lib/*.py vs docs/*.md" "$(ovl 'lib/*.py' 'docs/*.md')" no
ok "owns no overlap: lib/*.py vs lib/*.sh" "$(ovl 'lib/*.py' 'lib/*.sh')" no

# legacy-file tooling edits: warn, and name the config/baseline pattern; silent when the brief uses it
HDR='Suggested agent: agent-codex (flash, default effort) · Owns: `src/app.ts`(+test)'
VERIFY_BODY='## Verify

```sh
bash test/ok.sh
```
'
base_brief LEGACY_NOQA "$HDR" "## Output

1. Add \`# noqa\` to the legacy files so ruff passes.

$VERIFY_BODY"
out=$(lint_repo LEGACY_NOQA)
ok "lint warns on noqa in legacy files and names per-file-ignores" "$(has "$out" 'Output: mentions `noqa`')|$(has "$out" 'per-file-ignores')|$(status_of "$out")" "yes|yes|0"
base_brief LEGACY_CFG "$HDR" "## Output

1. Record the ruff findings in per-file-ignores; no noqa lines in legacy files.

$VERIFY_BODY"
out=$(lint_repo LEGACY_CFG)
ok "lint stays silent when the brief uses per-file-ignores" "$(has "$out" 'legacy files')|$(has "$out" 'mentions')|$(status_of "$out")" "no|no|0"
base_brief LEGACY_BASELINE "$HDR" "## Output

1. Record the diagnostics in basedpyright-baseline.json; do not ruff format the legacy files.

$VERIFY_BODY"
out=$(lint_repo LEGACY_BASELINE)
ok "lint stays silent when the brief uses basedpyright-baseline.json" "$(has "$out" 'legacy files')|$(has "$out" 'mentions')|$(status_of "$out")" "no|no|0"

exit "$FAIL"
