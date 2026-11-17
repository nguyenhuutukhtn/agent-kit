#!/usr/bin/env bash
# Create a second Claude config directory that shares everything with ~/.claude except the login,
# and register it in ~/.config/claude-accounts/accounts.json. Usage: setup-account.sh <name> [dir]
set -euo pipefail
name=${1:?usage: setup-account.sh <name> [config-dir]}
# /account lowercases what the user types, so only lowercase names can ever be selected
[[ $name =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "setup-account.sh: name must match [a-z0-9][a-z0-9_-]*" >&2; exit 2; }
target=${2:-$HOME/.claude-$name}
source_dir=${CLAUDE_SOURCE_DIR:-$HOME/.claude}
accounts_dir=${CLAUDE_ACCOUNTS_DIR:-$HOME/.config/claude-accounts}
# Login and Claude's own remote-control daemon state stay per account
private_entries=" .credentials.json daemon daemon.log bridge-spawn "

mkdir -p "$target" "$accounts_dir"
chmod 700 "$target" "$accounts_dir"
shopt -s dotglob nullglob
for entry in "$source_dir"/*; do
  base=$(basename "$entry")
  [[ "$private_entries" == *" $base "* ]] && continue
  [[ -e "$target/$base" || -L "$target/$base" ]] || ln -s "$entry" "$target/$base"
done
if [[ ! -e "$target/.claude.json" && -f "$HOME/.claude.json" ]]; then
  python3 - "$HOME/.claude.json" "$target/.claude.json" <<'PY'
import json, sys
config = json.load(open(sys.argv[1]))
config.pop("oauthAccount", None)
json.dump(config, open(sys.argv[2], "w"), indent=2)
PY
  chmod 600 "$target/.claude.json"
fi
python3 - "$accounts_dir/accounts.json" "$name" "$target" <<'PY'
import json, os, sys
path, name, target = sys.argv[1:]
accounts = json.load(open(path)) if os.path.exists(path) else {"a": None}
accounts[name] = target
temporary = f"{path}.{os.getpid()}.tmp"
with open(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as handle:
    json.dump(accounts, handle)
os.replace(temporary, path)
PY
echo "account $name -> $target"
echo "log in once: CLAUDE_CONFIG_DIR=$target claude auth login   (use a private browser window)"
echo "check:       CLAUDE_CONFIG_DIR=$target claude auth status"
echo "rerun this script after adding files to $source_dir (new entries are not linked automatically)"
