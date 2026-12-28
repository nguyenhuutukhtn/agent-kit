#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_KIT_CACHE="$T/cache"
unset CLAUDE_CONFIG_DIR
mkdir -p "$HOME"
FAIL=0
check() { if "$@"; then echo "ok $name"; else echo "FAIL $name"; FAIL=1; fi; }
# Instrument a copied quota implementation so the inline fallback cannot satisfy this check.
mkdir -p "$T/status-root/hooks" "$T/status-root/lib" "$T/status-root/agentkit/adapters"
cp "$HERE/hooks/claude-statusline.sh" "$T/status-root/hooks/"
cp "$HERE/lib/quota.py" "$HERE/lib/python.sh" "$T/status-root/lib/"
cp "$HERE/agentkit/__init__.py" "$T/status-root/agentkit/"
cp "$HERE/agentkit/adapters/__init__.py" "$T/status-root/agentkit/adapters/"
cp -R "$HERE/agentkit/adapters/quota" "$T/status-root/agentkit/adapters/"
printf '\ndef claude_cache_tag(cfg_dir):\n    return "from-quota", "proof", False\n' >> "$T/status-root/agentkit/adapters/quota/common.py"
name='statusline imports quota implementation'
printf '%s' '{"rate_limits":{"five_hour":{"used_percentage":10,"resets_at":1794710400}}}' | bash "$T/status-root/hooks/claude-statusline.sh" > "$T/out"
check python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["account"] == "from-quota"' "$AGENT_KIT_CACHE/claude-rate.proof.json"
name='statusline writes cache from rate_limits'
printf '%s' '{"model":{"display_name":"Sonnet"},"rate_limits":{"five_hour":{"used_percentage":23.5,"resets_at":1794710400},"seven_day":{"used_percentage":41,"resets_at":1795000000}}}' | CLAUDE_CONFIG_DIR= bash "$HERE/hooks/claude-statusline.sh" > "$T/out"
check python3 -c 'import json,sys,os; p=json.load(open(sys.argv[1])); assert p["five_hour"]["used_percentage"]==23.5 and p["seven_day"]["used_percentage"]==41 and os.stat(sys.argv[1]).st_mode & 0o777 == 0o600; assert open(sys.argv[2]).read().strip()=="Sonnet · 5h 76% · wk 59%"' "$AGENT_KIT_CACHE/claude-rate.json" "$T/out"
cp "$AGENT_KIT_CACHE/claude-rate.json" "$T/before"
name='statusline keeps cache when rate_limits absent'
printf '%s' '{"model":{"display_name":"Sonnet"}}' | bash "$HERE/hooks/claude-statusline.sh" > "$T/out"
check bash -c 'cmp -s "$1" "$2" && test "$(cat "$3")" = Sonnet' _ "$T/before" "$AGENT_KIT_CACHE/claude-rate.json" "$T/out"
name='statusline without model name'
printf '%s' '{"rate_limits":{"five_hour":{"used_percentage":23.5,"resets_at":1794710400},"seven_day":{"used_percentage":41,"resets_at":1795000000}}}' | bash "$HERE/hooks/claude-statusline.sh" > "$T/out"
check bash -c 'test "$(cat "$1")" = "5h 76% · wk 59%"' _ "$T/out"
name='statusline invalid json exits 0'
printf garbage | bash "$HERE/hooks/claude-statusline.sh" > "$T/out"; status=$?
check bash -c 'test "$1" = 0 && ! grep -q Traceback "$2"' _ "$status" "$T/out"
cp "$AGENT_KIT_CACHE/claude-rate.json" "$T/before"
name='statusline per-account snapshot with CLAUDE_CONFIG_DIR'
printf '%s' '{"model":{"display_name":"Sonnet"},"rate_limits":{"five_hour":{"used_percentage":10,"resets_at":1794710400}}}' | CLAUDE_CONFIG_DIR="$T/claude-b" bash "$HERE/hooks/claude-statusline.sh" > "$T/out"
check bash -c 'cmp -s "$1" "$2"' _ "$T/before" "$AGENT_KIT_CACHE/claude-rate.json"
check python3 -c 'import glob,json,sys,os; p=glob.glob(sys.argv[1]+"/claude-rate.*.json"); b=[x for x in p if json.load(open(x)).get("account")=="claude-b"]; assert len(b)==1; d=json.load(open(b[0])); assert d["five_hour"]["used_percentage"]==10 and d["account"]=="claude-b" and os.stat(b[0]).st_mode & 0o777 == 0o600' "$AGENT_KIT_CACHE"
name='statusline second non-default account does not overwrite first'
printf '%s' '{"model":{"display_name":"Sonnet"},"rate_limits":{"five_hour":{"used_percentage":30,"resets_at":1794710400}}}' | CLAUDE_CONFIG_DIR="$T/claude-c" bash "$HERE/hooks/claude-statusline.sh" > "$T/out"
check bash -c 'cmp -s "$1" "$2"' _ "$T/before" "$AGENT_KIT_CACHE/claude-rate.json"
check python3 -c 'import glob,json,sys; p=glob.glob(sys.argv[1]+"/claude-rate.*.json"); accs={json.load(open(x)).get("account"): json.load(open(x))["five_hour"]["used_percentage"] for x in p}; assert accs.get("claude-b")==10 and accs.get("claude-c")==30' "$AGENT_KIT_CACHE"
name='statusline non-default dir named claude does not overwrite default'
printf '%s' '{"model":{"display_name":"Sonnet"},"rate_limits":{"five_hour":{"used_percentage":40,"resets_at":1794710400}}}' | CLAUDE_CONFIG_DIR="$T/work/claude" bash "$HERE/hooks/claude-statusline.sh" > "$T/out"
check bash -c 'cmp -s "$1" "$2"' _ "$T/before" "$AGENT_KIT_CACHE/claude-rate.json"
check python3 -c 'import glob,json,sys; p=glob.glob(sys.argv[1]+"/claude-rate.*.json"); accs={json.load(open(x)).get("account"): json.load(open(x))["five_hour"]["used_percentage"] for x in p}; assert accs.get("claude")==40' "$AGENT_KIT_CACHE"
name='statusline explicit default dir normalizes to -'
printf '%s' '{"model":{"display_name":"Sonnet"},"rate_limits":{"five_hour":{"used_percentage":50,"resets_at":1794710400}}}' | CLAUDE_CONFIG_DIR="$HOME/.claude" bash "$HERE/hooks/claude-statusline.sh" > "$T/out"
check python3 -c 'import json,sys; d=json.load(open(sys.argv[1]+"/claude-rate.json")); assert d["account"]=="-" and d["five_hour"]["used_percentage"]==50' "$AGENT_KIT_CACHE"
name='install-hooks adds statusLine'
printf '{}\n' > "$T/settings"
python3 "$HERE/hooks/install_hooks.py" --settings "$T/settings" > /dev/null
check python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); assert p["statusLine"]["type"]=="command" and p["statusLine"]["command"].endswith("/hooks/claude-statusline.sh")' "$T/settings"
python3 - "$T/settings" <<'PYTEST'
import json, sys
p=sys.argv[1]; d=json.load(open(p)); d["statusLine"]["padding"]=2
with open(p, "w") as f: json.dump(d, f)
PYTEST
python3 "$HERE/hooks/install_hooks.py" --settings "$T/settings" > "$T/own-out" 2> "$T/own-err"
if [[ -s "$T/own-err" ]] || ! grep -q 'settings.json: no change' "$T/own-out"; then echo 'FAIL install-hooks recognizes statusLine with extra keys'; FAIL=1; fi
name='install-hooks keeps foreign statusLine'
printf '%s\n' '{"statusLine":{"type":"command","command":"foreign"}}' > "$T/foreign"
python3 "$HERE/hooks/install_hooks.py" --settings "$T/foreign" > /dev/null 2> "$T/err"
check bash -c 'grep -q "statusLine kept (not agent-kit): add hooks/claude-statusline.sh yourself to feed agent-quota" "$1" && python3 -c '\''import json,sys; assert json.load(open(sys.argv[1]))["statusLine"]["command"]=="foreign"'\'' "$2"' _ "$T/err" "$T/foreign"
exit "$FAIL"
