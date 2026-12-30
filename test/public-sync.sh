#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -euo pipefail

# Smoke test for agent-kit public-sync build and scan on a tiny invented repository.
REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

SOURCE_REPO="$WORK_DIR/source"
CONFIG_DIR="$WORK_DIR/config"
OUTPUT_DIR="$WORK_DIR/public"

# Construct non-allowlisted fixture values at runtime so this test file stays clean under generic scans.
PUB_EMAIL="12345+pubuser""@""users.noreply.github.com"
PRIV_EMAIL="person""@""inventedcorp.internal"
PRIV_HOME="/home""/privateuser"

mkdir -p "$SOURCE_REPO/private/public-sync" "$CONFIG_DIR"

cat >"$CONFIG_DIR/identity.json" <<EOF
{
  "name": "public.handle",
  "email": "$PUB_EMAIL",
  "allowed_identities": [],
  "non_private_mailmap_emails": [],
  "allowed_home_names": ["user"],
  "allowed_email_domains": ["example.com", "anthropic.com"],
  "allowed_gitleaks_secrets": []
}
EOF

cat >"$CONFIG_DIR/mailmap" <<EOF
public.handle <$PUB_EMAIL> Private Person <$PRIV_EMAIL>
EOF

cat >"$CONFIG_DIR/replacements.txt" <<EOF
regex:(?i)inventedcorp==>client-a
regex:$PRIV_HOME(?![A-Za-z0-9._-])==>~
EOF

cat >"$CONFIG_DIR/dropped-paths.txt" <<'EOF'
private/
EOF

cat >"$CONFIG_DIR/extra-patterns.txt" <<'EOF'
regex:(?i)unlistedsecret
EOF

git -C "$SOURCE_REPO" init -q -b main
printf 'Owner: public.handle\nClient: inventedcorp\nHome: %s/dev\n' "$PRIV_HOME" >"$SOURCE_REPO/README.md"
printf 'keep private\n' >"$SOURCE_REPO/private/public-sync/mailmap"
git -C "$SOURCE_REPO" add -A
GIT_AUTHOR_NAME='Private Person' \
    GIT_AUTHOR_EMAIL="$PRIV_EMAIL" \
    GIT_COMMITTER_NAME='Private Person' \
    GIT_COMMITTER_EMAIL="$PRIV_EMAIL" \
    git -C "$SOURCE_REPO" -c commit.gpgsign=false commit -qm 'Initial inventedcorp commit'

BUILD_OUT="$("$REPO_ROOT/bin/agent-kit" public-sync build "$OUTPUT_DIR" --source "$SOURCE_REPO" --config "$CONFIG_DIR")"
grep -q '^commits_after: 1$' <<<"$BUILD_OUT"
test ! -e "$OUTPUT_DIR/private"
grep -q 'Client: client-a' "$OUTPUT_DIR/README.md"

SCAN_OUT="$("$REPO_ROOT/bin/agent-kit" public-sync scan "$OUTPUT_DIR" --config "$CONFIG_DIR")"
grep -q '^scan PASS:' <<<"$SCAN_OUT"

# Plant a leak and verify scan fails non-zero with a masked finding.
printf 'Leak: unlistedsecret\n' >"$OUTPUT_DIR/leak.txt"
git -C "$OUTPUT_DIR" add leak.txt
GIT_AUTHOR_NAME='public.handle' \
    GIT_AUTHOR_EMAIL="$PUB_EMAIL" \
    GIT_COMMITTER_NAME='public.handle' \
    GIT_COMMITTER_EMAIL="$PUB_EMAIL" \
    git -C "$OUTPUT_DIR" -c commit.gpgsign=false commit -qm 'plant leak'

if FAIL_OUT="$("$REPO_ROOT/bin/agent-kit" public-sync scan "$OUTPUT_DIR" --config "$CONFIG_DIR" 2>&1)"; then
    echo "FAIL: expected scan to fail on planted leak" >&2
    exit 1
fi
grep -q '^scan FAIL:' <<<"$FAIL_OUT"
grep -q 'LEAK \[private-pattern\]' <<<"$FAIL_OUT"
if grep -q 'unlistedsecret' <<<"$FAIL_OUT"; then
    echo "FAIL: scan printed unmasked leak value" >&2
    exit 1
fi

echo "ok public-sync smoke"
