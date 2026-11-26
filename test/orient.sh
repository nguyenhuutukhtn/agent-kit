#!/usr/bin/env bash
set -uo pipefail
export AGENT_KIT_JAIL=off
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_KIT_JAIL=off
mkdir -p "$HOME" "$T/repo/docs/tasks" "$T/bin"
cd "$T/repo" || exit 1
git init -q || exit 1
printf '## Now\n- a\n- b\n## Backlog\n- c\n' > docs/STATUS.md
touch docs/tasks/X-1.md docs/tasks/WAVE-A.md
cat > "$T/bin/agent-quota" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' 'codex - 5h 33% t' 'agy acc3 5h 100% t' 'agy acc4 - not-logged-in -' 'agy acc5 - n/a -'
STUB
cat > "$T/bin/agent-route" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "1 $3 $5" '  command one' '2 other' '  command two' 'skip other reason'
STUB
chmod +x "$T/bin/agent-quota" "$T/bin/agent-route"
export PATH="$T/bin:$PATH"
output=$("$HERE/bin/agent-kit" orient --size S) || exit 1
expected=$(printf '%s\n' '== now ==' '- a' '- b' '== git ==' "$(git branch --show-current)" '?? docs/' '== briefs ==' 'X-1.md' '== quota ==' 'codex - 5h 33% t' 'agy acc3 5h 100% t' '== route ==' 'coding: 1 coding S' '  command one' 'review: 1 review S' '  command one')
if [[ $output != "$expected" ]]; then printf 'FAIL orient output\n%s\n' "$output"; exit 1; fi
rm "$T/bin/agent-route"
# Hide any installed route command while keeping system tools available.
mkdir "$T/system"
for cmd in bash python3 dirname readlink git awk; do ln -s "$(command -v "$cmd")" "$T/system/$cmd"; done
output=$(PATH="$T/bin:$T/system" "$HERE/bin/agent-kit" orient)
[[ $? -eq 0 && $output == *$'== route ==\nunavailable: agent-route' ]] || { echo 'FAIL missing route'; exit 1; }
"$HERE/bin/agent-kit" orient --size X >"$T/out" 2>"$T/err"; status=$?
[[ $status -eq 2 && ! -s $T/out && $(<"$T/err") == usage:* ]] || { echo 'FAIL invalid size'; exit 1; }
rm docs/STATUS.md
output=$("$HERE/bin/agent-kit" orient)
[[ $output == *$'== now ==\nunavailable:'* && $output == *'== route =='* ]] || { echo 'FAIL missing status'; exit 1; }
echo 'ok orient'
