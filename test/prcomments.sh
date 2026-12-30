#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/repo/build/logs"
export FIXTURE_DIR="$tmp" PATH="$tmp/bin:$PATH"
cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  'api user --jq .login') echo me ;;
  'pr view '* ) echo 7 ;;
  'repo view '* ) echo owner/repo ;;
  *'--method POST'*) cat >> "$FIXTURE_DIR/replies" ;;
  *'--paginate --slurp'*) printf '['; cat "$FIXTURE_DIR/gh.json"; printf ','; cat "$FIXTURE_DIR/gh2.json"; printf ']\n' ;;
  *'--paginate'*) cat "$FIXTURE_DIR/gh.json" "$FIXTURE_DIR/gh2.json" ;;
  *) exit 1 ;;
esac
EOF
cat > "$tmp/bin/glab" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  'api user') echo '{"username":"me"}' ;;
  'mr view '*) echo '{"iid":7}' ;;
  *'--method POST'*'--input -'*) cat >> "$FIXTURE_DIR/replies" ;;
  *'--paginate'*) cat "$FIXTURE_DIR/gl.json"; echo '[]' ;;
  *) exit 1 ;;
esac
EOF
cat > "$tmp/bin/agent-route" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FIXTURE_DIR/routes"
cp "$2" "$FIXTURE_DIR/findings"
if [[ ${ROUTE_FAIL:-0} == 1 ]]; then echo failure >&2; exit 4; fi
EOF
chmod +x "$tmp/bin/"*
cat > "$tmp/gh.json" <<'EOF'
[{"id":1,"user":{"login":"me"},"path":"a.py","line":3,"body":"/fix change this\nplease","created_at":"2026-01-01"},{"id":2,"user":{"login":"me"},"path":"b.py","line":4,"body":"/fixed no","created_at":"2026-01-02"},{"id":3,"user":{"login":"other"},"path":"c.py","line":5,"body":"/fix no","created_at":"2026-01-03"},{"id":4,"in_reply_to_id":1,"user":{"login":"me"},"path":"a.py","line":3,"body":"/fix reply"},{"id":5,"user":{"login":"me"},"path":"d.py","line":null,"original_line":9,"body":"/fix old"},{"id":6,"user":{"login":"me"},"path":"e.py","line":1,"body":"[AI review · result]"}]
EOF
python3 - "$tmp" <<'PYFIX'
import json, os, sys
root = sys.argv[1]
path = os.path.join(root, 'gh.json')
with open(path) as f: comments = json.load(f)
comments[1]['body'] = '/fixed no\nverbose second line'
comments += [dict(id=7, user={'login': 'me'}, path='bare.py', line=7, body='/fix', created_at='2026-01-04'),
             dict(id=8, user=None, path='deleted.py', line=8, body='/fix deleted author', created_at='2026-01-05')]
with open(path, 'w') as f: json.dump(comments[:3], f)
with open(os.path.join(root, 'gh2.json'), 'w') as f: json.dump(comments[3:], f)
PYFIX
cat > "$tmp/gl.json" <<'EOF'
[{"id":"thread","individual_note":false,"notes":[{"id":22077,"type":"DiffNote","body":"/fix shape probe for AK-pr-comment-fix","author":{"id":51,"username":"me"},"created_at":"2026-11-14T01:51:53.799Z","system":false,"resolvable":true,"resolved":false,"position":{"base_sha":"b63d58e1d8e2fadd3d67cce05765815d3886fd03","start_sha":"b63d58e1d8e2fadd3d67cce05765815d3886fd03","head_sha":"7985f26571ffeab0afccf8bca2101ee7488d350c","old_path":"akm1.txt","new_path":"akm1.txt","position_type":"text","old_line":1,"new_line":null,"line_range":null}}]},{"id":"missing-position","individual_note":false,"notes":[{"id":22078,"type":"DiffNote","system":false,"position":null}]},{"id":"plain","individual_note":true,"notes":[{"type":null}]},{"id":"resolved","individual_note":false,"notes":[{"type":"DiffNote","resolved":true}]}]
EOF
cd "$tmp/repo"
git init -q
git config user.email test@example.com
git config user.name test
git commit --allow-empty -qm initial
git init -q --bare "$tmp/remote.git"
git remote add origin "$tmp/remote.git"
run() { python3 "$root/lib/prcomments.py" "$@" --branch task --id T --logs-dir "$tmp/repo/build/logs"; }
run list --forge github --verbose > "$tmp/out"
grep -q 'fix gh:1 a.py:3 — change this please +1 replies' "$tmp/out"
grep -q 'fix gh:7 bare.py:7 — (see comment, no text)' "$tmp/out"
grep -q 'pm gh:8 deleted.py:8 @ — /fix deleted author' "$tmp/out"
grep -q '^  verbose second line$' "$tmp/out"
grep -q 'comments T: fix=2 routed=0 done=0 pm=3 outdated=1' "$tmp/out"
run fix --forge github --run X > "$tmp/out"
grep -qx -- '- a.py:3 — change this please' "$tmp/findings"
grep -qx -- '- bare.py:7 — (see comment, no text)' "$tmp/findings"
grep -qx X "$tmp/routes"
grep -q 'routed 2 to X' "$tmp/out"
python3 - "$tmp/gh.json" <<'PYFIX'
import json, sys
with open(sys.argv[1]) as f: comments = json.load(f)
comments[0]['line'] = None
with open(sys.argv[1], 'w') as f: json.dump(comments, f)
PYFIX
run list --forge github > "$tmp/out"
grep -q 'routed gh:1 a.py:- .* (outdated)' "$tmp/out"
grep -q 'comments T: fix=0 routed=2 done=0 pm=3 outdated=1' "$tmp/out"
run fix --forge github > "$tmp/out"
[[ $(wc -l < "$tmp/routes") -eq 1 ]]
grep -q 'routed=2' "$tmp/out"
set +e
run done --forge github > "$tmp/out"
status=$?
set -e
[[ $status -eq 5 ]]
grep -q 'refusing: HEAD not pushed' "$tmp/out"
git push -q origin HEAD:refs/heads/task
run done --forge github > "$tmp/out"
grep -q 'done 2 at ' "$tmp/out"
run list --forge github > "$tmp/out"
grep -q 'done gh:1 a.py:- .* (outdated)' "$tmp/out"
grep -q 'comments T: fix=0 routed=0 done=2 pm=3 outdated=1' "$tmp/out"
python3 - "$tmp/gh.json" <<'PYFIX'
import json, sys
with open(sys.argv[1]) as f: comments = json.load(f)
comments[0]['line'] = 3
with open(sys.argv[1], 'w') as f: json.dump(comments, f)
PYFIX
grep -q 'fixed in ' "$tmp/replies"
rm "$tmp/repo/build/logs/T.comments.json" "$tmp/replies"
set +e
ROUTE_FAIL=1 run fix --forge github > "$tmp/out" 2> "$tmp/err"
status=$?
set -e
[[ $status -eq 4 && ! -e "$tmp/repo/build/logs/T.comments.json" && ! -e "$tmp/replies" ]]
grep -q 'NEEDS-PM: route failed (exit 4): failure' "$tmp/out"
printf '{broken' > "$tmp/repo/build/logs/T.comments.json"
set +e
run list --forge github > "$tmp/out" 2> "$tmp/err"
status=$?
set -e
[[ $status -eq 3 && $(cat "$tmp/repo/build/logs/T.comments.json") == '{broken' ]]
rm "$tmp/repo/build/logs/T.comments.json"
run list --forge gitlab > "$tmp/out"
grep -q 'fix gl:22077 akm1.txt:1 — shape probe' "$tmp/out"
grep -q 'comments T: fix=1 routed=0 done=0 pm=0 outdated=0' "$tmp/out"
run fix --forge gitlab > "$tmp/out"
grep -q 'routed to worker run T' "$tmp/replies"
cat > "$tmp/bin/agent-kit" <<'EOF'
#!/usr/bin/env bash
printf '%s\nworkspace\n' "$FIXTURE_DIR/repo"
EOF
chmod +x "$tmp/bin/agent-kit"
set +e
"$root/bin/agent-task" comments T > "$tmp/out" 2> "$tmp/err"
status=$?
set -e
[[ $status -eq 2 ]]
grep -q 'agent-task: comments is single-repo only' "$tmp/err"
cat > "$tmp/bin/agent-kit" <<'EOF'
#!/usr/bin/env bash
printf '%s\nrepo\n' "$FIXTURE_DIR/repo"
EOF
rm "$tmp/repo/build/logs/T.comments.json"
"$root/bin/agent-task" comments T > "$tmp/out"
grep -q 'comments T: fix=2 routed=0 done=0 pm=3 outdated=1' "$tmp/out"
"$root/bin/agent-task" comments T --fix --run wrapper-X > "$tmp/out"
grep -qx wrapper-X "$tmp/routes"
grep -q 'routed 2 to wrapper-X' "$tmp/out"
# Regression: real public-guard blocks agent-task comments --done before any gh call.
pg="$tmp/pg"
pg_repo="$pg/repo"
mkdir -p "$pg/bin" "$pg_repo/build/logs" "$pg/guard"
cat > "$pg/guard/identity.json" <<'EOF'
{"name":"pub","email":"pub@example.com","allowed_identities":[{"name":"pub","email":"pub@example.com"}],"non_private_mailmap_emails":[],"allowed_home_names":["user"],"allowed_email_domains":["example.com"],"allowed_gitleaks_secrets":[]}
EOF
: > "$pg/guard/mailmap"
printf 'regex:(?i)acme-corp==>client-a\n' > "$pg/guard/replacements.txt"
printf 'private/\n' > "$pg/guard/dropped-paths.txt"
pg_gitleaks=""
if [[ -n ${AGENT_KIT_GITLEAKS:-} && -x ${AGENT_KIT_GITLEAKS} ]]; then
  pg_gitleaks="$AGENT_KIT_GITLEAKS"
elif [[ -x "$root/build/public-sync/gitleaks" ]]; then
  pg_gitleaks="$root/build/public-sync/gitleaks"
elif [[ -x "$HOME/.config/agent-kit/public-guard/gitleaks" ]]; then
  pg_gitleaks="$HOME/.config/agent-kit/public-guard/gitleaks"
else
  pg_common=$(git -C "$root" rev-parse --git-common-dir 2>/dev/null || true)
  if [[ -n $pg_common ]]; then
    [[ $pg_common == /* ]] || pg_common="$root/$pg_common"
    pg_candidate="$(cd "$pg_common/.." 2>/dev/null && pwd)/build/public-sync/gitleaks"
    [[ -x $pg_candidate ]] && pg_gitleaks="$pg_candidate"
  fi
fi
[[ -n $pg_gitleaks ]] || { echo "missing pinned gitleaks v8.24.3" >&2; exit 1; }
: > "$pg/gh.log"
cat > "$pg/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PG_GH_LOG"
exit 99
EOF
real_git=$(command -v git)
cat > "$pg/bin/git" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == rev-parse && "\${2:-}" == HEAD ]]; then echo "acme-corp123456789"; exit 0; fi
exec "$real_git" "\$@"
EOF
chmod +x "$pg/bin/gh" "$pg/bin/git"
(
  cd "$pg_repo"
  git init -q -b main
  git config user.name pub
  git config user.email pub@example.com
  git config commit.gpgsign false
  printf '[public]\nguard = true\n' > .agent-kit.toml
  git add .agent-kit.toml
  git commit -qm init
)
set +e
(cd "$pg_repo" && PATH="$root/bin:$pg/bin:$PATH" AGENT_KIT_PUBLIC_GUARD_DIR="$pg/guard" AGENT_KIT_GITLEAKS="$pg_gitleaks" PG_GH_LOG="$pg/gh.log" "$root/bin/agent-task" comments T --done) > "$pg/out" 2>&1
status=$?
set -e
[[ $status -ne 0 ]]
grep -q 'pr-comment-reply:.*private-pattern' "$pg/out"
! grep -Fqi 'acme-corp' "$pg/out"
[[ ! -s "$pg/gh.log" ]]
echo 'prcomments tests passed'  
