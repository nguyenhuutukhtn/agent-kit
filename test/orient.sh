#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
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
for cmd in bash python3 dirname readlink git awk mktemp rm; do ln -s "$(command -v "$cmd")" "$T/system/$cmd"; done
output=$(PATH="$T/bin:$T/system" "$HERE/bin/agent-kit" orient)
[[ $? -eq 0 && $output == *$'== route ==\nunavailable: agent-route' ]] || { echo 'FAIL missing route'; exit 1; }
"$HERE/bin/agent-kit" orient --size X >"$T/out" 2>"$T/err"; status=$?
[[ $status -eq 2 && ! -s $T/out && $(<"$T/err") == usage:* ]] || { echo 'FAIL invalid size'; exit 1; }
rm docs/STATUS.md
output=$("$HERE/bin/agent-kit" orient)
[[ $output == *$'== now ==\nunavailable:'* && $output == *'== route =='* ]] || { echo 'FAIL missing status'; exit 1; }
# Named test: workspace orient lists one line per repo with right counts.
W="$T/ws"; mkdir -p "$W/up" "$W/a" "$W/b"
printf '[workspace]\nrepos = ["a", "b"]\n' > "$W/.agent-kit.toml"
for r in a b; do
    git init -q --bare "$W/up/$r.git"  # one remote per repo: independent root commits never collide
    git -C "$W/$r" init -q; git -C "$W/$r" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one
    git -C "$W/$r" remote add origin "$W/up/$r.git"; git -C "$W/$r" push -q origin HEAD:refs/heads/main 2>/dev/null
    git -C "$W/$r" branch -q --set-upstream-to=origin/main 2>/dev/null || { git -C "$W/$r" fetch -q origin; git -C "$W/$r" branch -q --set-upstream-to=origin/main; }
done
echo x > "$W/a/dirty.txt"
git -C "$W/b" -c user.email=t@t -c user.name=t commit -q --allow-empty -m two
cat > "$T/bin/agent-route" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "1 $3 $5" '  command one'
STUB
chmod +x "$T/bin/agent-route"
output=$(cd "$W" && "$HERE/bin/agent-kit" orient)
gitsec=$(printf '%s\n' "$output" | sed -n '/^== git ==$/,/^== briefs ==$/p')
[[ $gitsec == *$'\na '*' dirty 1 ahead 0 behind 0 '*$'\nb '*' dirty 0 ahead 1 behind 0 '* ]] || { printf 'FAIL workspace git lines\n%s\n' "$gitsec"; exit 1; }
# Named test: orient reads the quota source once and shares it with both route picks.
cat > "$T/bin/agent-quota" <<STUB
#!/usr/bin/env bash
echo q >> "$T/quota-calls"; echo 'codex - 5h 33% t'
STUB
cat > "$T/bin/agent-route" <<STUB
#!/usr/bin/env bash
[[ -n \${AGENT_KIT_QUOTA_CACHE:-} ]] && echo c >> "$T/cache-seen"
printf '%s\n' "1 \$3 \$5" '  command one'
STUB
chmod +x "$T/bin/agent-quota" "$T/bin/agent-route"
(cd "$T/repo" && "$HERE/bin/agent-kit" orient >/dev/null)
[[ $(wc -l < "$T/quota-calls") -eq 1 && $(wc -l < "$T/cache-seen") -eq 2 ]] || { echo 'FAIL quota shared once'; exit 1; }
python3 - "$HERE/lib" "$T" <<'PY' || { echo 'FAIL quota cache'; exit 1; }
import os, sys
sys.path.insert(0, sys.argv[1])
import quota
os.environ["AGENT_KIT_QUOTA_CACHE"] = sys.argv[2] + "/qc.json"
n = []
quota.collect_rows_uncached = lambda pools: (n.append(1) or [{"pool": p, "account": "-", "window": "-", "remaining": 5, "reset": "-"} for p in pools], [])
a = quota.collect_rows(["codex"]); b = quota.collect_rows(["codex"])
assert a == b and len(n) == 1, (a, b, n)
PY
echo 'ok orient'
