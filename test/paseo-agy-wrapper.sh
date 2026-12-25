#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/paseo-agy-wrapper.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/home" "$TMP/accounts/acc2/.gemini/antigravity-cli" "$TMP/accounts/acc8/.gemini/antigravity-cli" "$TMP/accounts/empty/.gemini/antigravity-cli"
printf token > "$TMP/accounts/acc2/.gemini/antigravity-cli/antigravity-oauth-token"
printf token > "$TMP/accounts/acc8/.gemini/antigravity-cli/antigravity-oauth-token-unified"
printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n' > "$TMP/home/models.txt"
printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n' > "$TMP/accounts/acc2/models.txt"
printf 'gemini-4-neon-high\tGemini 4 Neon (High)\ngemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n' > "$TMP/accounts/acc8/models.txt"

cat > "$TMP/bin/agy" <<'FAKE'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
if args == ["--version"]:
    print("1.1.15")
    raise SystemExit(0)
if args == ["models"]:
    path = os.path.join(os.environ.get("HOME", ""), "models.txt")
    if os.path.exists(path):
        sys.stdout.write(open(path, encoding="utf-8").read())
    raise SystemExit(0)
with open(os.environ["AGY_LOG"], "a", encoding="utf-8") as handle:
    handle.write(json.dumps({"argv": args, "env": {k: os.environ.get(k) for k in (
        "HOME", "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "SSH_AUTH_SOCK",
        "AGENT_REAL_HOME", "GIT_CONFIG_GLOBAL", "PATH", "KEEP" )}}) + "\n")
FAKE
chmod +x "$TMP/bin/agy"

export HOME="$TMP/home"
export AGENT_AGY_ACCOUNTS_DIR="$TMP/accounts"
export AGY_LOG="$TMP/calls.jsonl"
unset AGENT_REAL_HOME AGY_REAL_BIN PASEO_AGY_REAL_BIN SSH_CONNECTION SSH_CLIENT SSH_TTY SSH_AUTH_SOCK
ORIG_PATH="$PATH"
WRAPPER="$ROOT/paseo-agy-accounts/bin/agy-wrapper"

PATH="$TMP/bin:$PATH" "$WRAPPER" models > "$TMP/models.out" 2> "$TMP/models.err"
python3 - "$TMP/models.out" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read().splitlines()
assert "default/gemini-4-hydrogen-high\tdefault · Gemini 4 Hydrogen (High)" in text
assert "acc2/gemini-4-hydrogen-high\tacc2 · Gemini 4 Hydrogen (High)" in text
assert "acc8/gemini-4-neon-high\tacc8 · Gemini 4 Neon (High)" in text
assert all(not line.startswith("empty/") for line in text)
PY

PATH="$TMP/bin:$PATH" "$WRAPPER" --version > "$TMP/version.out"
grep -qx '1.1.15' "$TMP/version.out"

PATH="~/bin:\$HOME/lib:$TMP/bin:$ORIG_PATH" KEEP=yes "$WRAPPER" --model acc8/gemini-4-neon-high --input-format stream-json > /dev/null
python3 - "$AGY_LOG" "$TMP/home" "$TMP/accounts/acc8" "$TMP/bin:$ORIG_PATH" <<'PY'
import json, os, sys
log, home, account, tail = sys.argv[1:]
call = json.loads(open(log, encoding="utf-8").read().splitlines()[-1])
assert call["argv"] == ["--model", "gemini-4-neon-high", "--input-format", "stream-json"], call
env = call["env"]
assert env["HOME"] == account
assert env["SSH_CONNECTION"] == "127.0.0.1 0 127.0.0.1 22"
assert env["AGENT_REAL_HOME"] == home
assert env["GIT_CONFIG_GLOBAL"] == os.path.join(home, ".gitconfig")
assert env["KEEP"] == "yes"
assert env["PATH"].startswith(home + "/bin:" + home + "/lib:"), env["PATH"]
PY

HOME="$TMP/accounts/acc2" AGENT_REAL_HOME="$TMP/home" SSH_CONNECTION="1 2 3 4" PATH="$TMP/bin:$ORIG_PATH" "$WRAPPER" --model default/gemini-4-hydrogen-high > /dev/null
python3 - "$AGY_LOG" "$TMP/home" <<'PY'
import json, sys
log, home = sys.argv[1:]
call = json.loads(open(log, encoding="utf-8").read().splitlines()[-1])
env = call["env"]
assert call["argv"] == ["--model", "gemini-4-hydrogen-high"], call
assert env["HOME"] == home
assert env["SSH_CONNECTION"] is None
PY

HOME="$TMP/accounts/acc2" AGENT_REAL_HOME="$TMP/home" PATH="$TMP/bin:$ORIG_PATH" "$WRAPPER" --model=plain-model > /dev/null
python3 - "$AGY_LOG" "$TMP/accounts/acc2" <<'PY'
import json, sys
log, acc2 = sys.argv[1:]
call = json.loads(open(log, encoding="utf-8").read().splitlines()[-1])
assert call["argv"] == ["--model=plain-model"], call
assert call["env"]["HOME"] == acc2
PY

set +e
PATH="$TMP/bin:$ORIG_PATH" "$WRAPPER" --model empty/gemini-4-neon-high > "$TMP/empty.out" 2> "$TMP/empty.err"
status=$?
set -e
[ "$status" = 2 ] && grep -q 'account empty is not logged in' "$TMP/empty.err"

echo 'all paseo-agy-wrapper tests passed'
