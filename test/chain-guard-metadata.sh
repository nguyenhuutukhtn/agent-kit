#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
set -uo pipefail
# Review worktree guard (bin/agent-opencode): own edits are caught, writes to shared Git metadata by other chains are not.
export AGENT_KIT_JAIL=off
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_PROVIDERS="$T/providers" AGENT_NOTIFY=0 AGENT_NOTIFY_CHILD_TIMEOUT=0.2 AGENT_KIT_NO_ADDENDUM=1
export PATH="$T/bin:$HERE/bin:$PATH" FAKE_ROOT="$T"
mkdir -p "$HOME" "$T/bin" "$AGENT_KIT_PROVIDERS"; chmod 700 "$AGENT_KIT_PROVIDERS"
printf '{"base_url":"https://api.deploy.com/api/v1","api_key":"K","model":"fake-model"}' > "$AGENT_KIT_PROVIDERS/deploycom.json"; chmod 600 "$AGENT_KIT_PROVIDERS/deploycom.json"
G="git -c user.name=t -c user.email=t@e.com"
git init -q -b main "$T/repo"; git -C "$T/repo" config user.name t; git -C "$T/repo" config user.email t@e.com
printf '[agents]\nallowed = ["opencode"]\n' > "$T/repo/.agent-kit.toml"
printf 'a\n' > "$T/repo/f.txt"; git -C "$T/repo" add .agent-kit.toml f.txt; git -C "$T/repo" commit -qm base
git -C "$T/repo" worktree add -q -b other "$T/other"
git -C "$T/repo" worktree add -q -b wt "$T/wt"
cat > "$T/bin/agent-run" <<SH
#!/usr/bin/env bash
export AGENT_KIT_JAIL=off
exec "$HERE/bin/agent-run" "\$@"
SH
chmod +x "$T/bin/agent-run"
cat > "$T/bin/opencode" <<'SH'
#!/usr/bin/env bash
case "${FAKE_CASE:-}" in
    shared-object) printf 'blob\n' | git -C "$FAKE_ROOT/other" hash-object -w --stdin >/dev/null; printf 'x\n' >> "$FAKE_ROOT/repo/.git/FETCH_HEAD" ;;
    other-index) printf 'n\n' > "$FAKE_ROOT/other/n.txt"; git -C "$FAKE_ROOT/other" add n.txt ;;
    other-commit) git -C "$FAKE_ROOT/other" -c user.name=t -c user.email=t@e.com commit -q --allow-empty -m pm ;;
    fetch) git -C "$FAKE_ROOT/other" fetch -q "$FAKE_ROOT/repo" main 2>/dev/null; git -C "$FAKE_ROOT/other" update-ref refs/remotes/origin/main HEAD ;;
    edit-tracked) printf 'edit\n' >> f.txt ;;
    edit-untracked) printf 'new\n' > reviewer-wrote.txt ;;
esac
printf '%s\n' '{"type":"text","sessionID":"s","part":{"text":"VERDICT: PASS"}}'
SH
chmod +x "$T/bin/opencode"
failed=0
run() { # $1 = case name, $2 = worktree dir
    local id=$1; shift
    ( cd "$1" && mkdir -p build/logs && FAKE_CASE=$id agent-opencode "G-$id" --role review hello >/dev/null 2>&1 ); echo $?
}
out() { cat "$1/build/logs/G-$2.out" 2>/dev/null; }
for c in shared-object other-index other-commit fetch; do
    rc=$(run $c "$T/wt")
    if [[ $rc == 0 ]] && out "$T/wt" $c | grep -qxF 'VERDICT: PASS'; then echo "ok   guard ignores shared git metadata: $c"; else echo "FAIL guard ignores shared git metadata: $c (rc $rc)"; failed=$((failed+1)); fi
done
rc=$(run shared-object "$T/repo")
if [[ $rc == 0 ]] && out "$T/repo" shared-object | grep -qxF 'VERDICT: PASS'; then echo "ok   guard ignores shared git metadata in main checkout"; else echo "FAIL guard ignores shared git metadata in main checkout"; failed=$((failed+1)); fi
for c in edit-tracked edit-untracked; do
    rc=$(run $c "$T/wt"); want=f.txt; [[ $c == edit-untracked ]] && want=reviewer-wrote.txt
    if [[ $rc != 0 ]] && out "$T/wt" $c | grep -qxF "NO VERDICT: reviewer modified the worktree ($want)"; then echo "ok   guard still catches own edit: $c"; else echo "FAIL guard still catches own edit: $c (rc $rc)"; failed=$((failed+1)); fi
    git -C "$T/wt" checkout -q -- f.txt; rm -f "$T/wt/reviewer-wrote.txt"
done
exit "$failed"
