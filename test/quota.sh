#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d); SERVER_PID=; CLAUDE_SERVER_PID=; GO_SERVER_PID=; trap 'if [[ -n $SERVER_PID ]]; then kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; fi; if [[ -n $CLAUDE_SERVER_PID ]]; then kill "$CLAUDE_SERVER_PID" 2>/dev/null || true; wait "$CLAUDE_SERVER_PID" 2>/dev/null || true; fi; if [[ -n $GO_SERVER_PID ]]; then kill "$GO_SERVER_PID" 2>/dev/null || true; wait "$GO_SERVER_PID" 2>/dev/null || true; fi; rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_KIT_MODELS="$T/no-models.toml" AGENT_QUOTA_CODEX_DIR="$T/sessions" AGENT_KIT_NOW=2026-11-12T00:00:00Z
export AGENT_KIT_CACHE="$T/cache" AGENT_KIT_PROVIDERS="$T/providers"
export no_proxy=127.0.0.1,localhost NO_PROXY=127.0.0.1,localhost
mkdir -p "$HOME" "$AGENT_QUOTA_CODEX_DIR" "$T/bin" "$AGENT_KIT_CACHE" "$AGENT_KIT_PROVIDERS"
chmod 700 "$AGENT_KIT_PROVIDERS"
CLI="$HERE/bin/agent-quota"
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
cat >"$T/bin/agy" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
== default
Gemini Models	Weekly Limit Remaining	98%	2026-11-18T14:28:42Z
Claude and GPT models	Weekly Limit Remaining	90%	2026-11-18T14:29:53Z
== acc2
Gemini Models	Weekly Limit Remaining	100%	2026-11-18T16:54:05Z
Gemini Models	Five Hour Limit Remaining	100%	2026-11-11T21:54:05Z
Claude and GPT models	Weekly Limit Remaining	100%	2026-11-18T16:54:05Z
Claude and GPT models	Five Hour Limit Remaining	100%	2026-11-11T21:54:05Z
== acc4: not logged in
OUT
exit 1  # real agent-agy --account all exits 1 when an account is not logged in
EOF
chmod +x "$T/bin/agy"
export AGENT_QUOTA_AGY="$T/bin/agy"
"$CLI" --pool agy-claude >"$T/agy"
if grep -q '^agy-claude default weekly 90% ' "$T/agy" && grep -q '^agy-claude acc2 5h 100% ' "$T/agy" && grep -q '^agy-claude acc4 - not-logged-in -$' "$T/agy"; then echo 'ok agy rows per account'; else echo "FAIL agy rows per account: $(cat "$T/agy")"; FAIL=1; fi
export AGENT_AGY_ACCOUNTS_DIR="$T/accounts" AGENT_AGY_LOG_DIR="$T/logs"
mkdir -p "$AGENT_AGY_ACCOUNTS_DIR/acc2/.gemini/antigravity-cli" "$AGENT_AGY_LOG_DIR"
printf '%s\n' 'authenticated successfully as default-user@example.test' > "$AGENT_AGY_LOG_DIR/log"
printf '%s\n' '{"id_token_email":"named-user@example.test","secret":"fake-secret-value"}' > "$AGENT_AGY_ACCOUNTS_DIR/acc2/.gemini/antigravity-cli/antigravity-oauth-token"
ln -s "$T/missing-log" "$AGENT_AGY_LOG_DIR/broken"
"$CLI" --pool agy-claude --json > "$T/labels"
"$CLI" --pool agy-claude > "$T/plain-labels"
if python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert {x["account"]: x.get("label") for x in r} == {"default":"default-user", "acc2":"named-user", "acc4":None}' "$T/labels" && ! grep -qE 'example.test|fake-secret-value|default-user|named-user' "$T/plain-labels" && ! grep -qE 'example.test|fake-secret-value' "$T/labels" && ! grep -r -qE 'example.test|fake-secret-value' "$AGENT_KIT_CACHE"; then echo 'ok agy labels and privacy'; else echo 'FAIL agy labels and privacy'; FAIL=1; fi
mkdir -p "$T/.gemini/antigravity-cli"
printf '%s\n' '{"id_token_email":"escaped@example.test"}' > "$T/.gemini/antigravity-cli/antigravity-oauth-token"
if python3 - "$HERE/lib/quota.py" <<'PYTEST'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("quota", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
assert module.agy_label(".") is None and module.agy_label("..") is None
PYTEST
then echo 'ok invalid account paths'; else echo 'FAIL invalid account paths'; FAIL=1; fi
python3 - "$AGENT_AGY_LOG_DIR" <<'PYTEST'
import os, pathlib, sys
root = pathlib.Path(sys.argv[1])
(root / "log").unlink()
for i in range(21):
    p = root / ("log%02d" % i)
    p.write_text("authenticated successfully as too-old@example.test\n" if i == 0 else "nothing\n")
    os.utime(p, (1000 + i, 1000 + i))
PYTEST
"$CLI" --pool agy-claude --json > "$T/labels"
if python3 -c 'import json,sys; assert all("label" not in x for x in json.load(open(sys.argv[1])) if x["account"] == "default")' "$T/labels"; then echo 'ok newest 20 logs only'; else echo 'FAIL newest 20 logs only'; FAIL=1; fi
python3 - "$AGENT_AGY_LOG_DIR/log20" <<'PYTEST'
import pathlib, sys
pathlib.Path(sys.argv[1]).write_bytes(b"authenticated successfully as too-far@example.test\n" + b"x" * (1024 * 1024))
PYTEST
"$CLI" --pool agy-claude --json > "$T/labels"
if python3 -c 'import json,sys; assert all("label" not in x for x in json.load(open(sys.argv[1])) if x["account"] == "default")' "$T/labels"; then echo 'ok log tail limit'; else echo 'FAIL log tail limit'; FAIL=1; fi
printf '%s' '{bad' > "$AGENT_AGY_ACCOUNTS_DIR/acc2/.gemini/antigravity-cli/antigravity-oauth-token"
"$CLI" --pool agy-claude --json > "$T/labels"
if python3 -c 'import json,sys; assert all("label" not in x for x in json.load(open(sys.argv[1])) if x["account"] == "acc2")' "$T/labels"; then echo 'ok malformed label'; else echo 'FAIL malformed label'; FAIL=1; fi
write_session() { file=$1; provider=$2; used1=$3; reset1=$4; used2=$5; reset2=$6; mkdir -p "$(dirname "$file")"; cat >"$file" <<EOF
{"timestamp":"2026-11-12T00:00:00Z","ordinal":0,"type":"session_meta","payload":{"model_provider":"$provider"}}
{"rate_limits":{"primary":{"used_percent":$used1,"window_minutes":300,"resets_at":$reset1},"secondary":{"used_percent":$used2,"window_minutes":10080,"resets_at":$reset2}}}
EOF
}
write_session "$AGENT_QUOTA_CODEX_DIR/2026/11/11/rollout-a.jsonl" openai 5 1794607200 1 1795194000
"$CLI" --pool codex >"$T/codex"
if grep -q '^codex - 5h 95% ' "$T/codex" && grep -q '^codex - weekly 99% ' "$T/codex"; then echo 'ok codex snapshot remaining'; else echo "FAIL codex snapshot remaining: $(cat "$T/codex")"; FAIL=1; fi
write_session "$AGENT_QUOTA_CODEX_DIR/2026/11/11/rollout-b.jsonl" luna-relay 88 1999999999 88 1999999999
"$CLI" --pool codex >"$T/codex"
if grep -q '^codex - 5h 95% ' "$T/codex"; then echo 'ok codex ignores relay sessions'; else echo "FAIL codex ignores relay sessions: $(cat "$T/codex")"; FAIL=1; fi
export AGENT_KIT_NOW=2030-01-01T00:00:00Z
"$CLI" --pool codex >"$T/codex"
if grep -q '^codex - 5h 100% ' "$T/codex"; then echo 'ok codex past reset is full'; else echo "FAIL codex past reset is full: $(cat "$T/codex")"; FAIL=1; fi
export AGENT_KIT_NOW=2026-11-12T00:00:00Z
write_session "$AGENT_QUOTA_CODEX_DIR/2026/11/12/rollout-c.jsonl" openai 90 1794434455 90 1795021255
printf '%s\n' '{"timestamp":"2026-11-12T00:00:00Z","ordinal":0,"type":"session_meta","payload":{"model_provider":"openai"}}' '{"type":"event_msg","payload":{"type":"error","message":"hit your usage limit, try again at 2026-11-13T10:00:00Z"}}' >"$AGENT_QUOTA_CODEX_DIR/2026/11/12/rollout-c.jsonl"
"$CLI" --pool codex >"$T/codex"
if grep -q '^codex - 5h 0% 2026-11-13T10:00:00Z$' "$T/codex"; then echo 'ok codex limit hit'; else echo "FAIL codex limit hit: $(cat "$T/codex")"; FAIL=1; fi
printf '%s\n' '{"timestamp":"2026-11-12T00:00:00Z","ordinal":0,"type":"session_meta","payload":{"model_provider":"openai"}}' '{"type":"event_msg","payload":{"type":"error","message":"hit your usage limit, try again at 2026-11-13T10:00:00Z'\''"}}' >"$AGENT_QUOTA_CODEX_DIR/2026/11/12/rollout-c.jsonl"
"$CLI" --pool codex >"$T/codex"
if grep -q '^codex - 5h 0% 2026-11-13T10:00:00Z$' "$T/codex"; then echo 'ok codex limit hit strips trailing quote'; else echo "FAIL codex limit hit strips trailing quote: $(cat "$T/codex")"; FAIL=1; fi
cat >"$AGENT_QUOTA_CODEX_DIR/2026/11/12/rollout-c.jsonl" <<'EOF'
{"timestamp":"2026-11-12T00:00:00Z","ordinal":0,"type":"session_meta","payload":{"model_provider":"openai"}}
{"type":"response_item","payload":{"type":"function_call_output","output":"hit your usage limit, try again at 2026-11-13T10:00:00Z"}}
{"rate_limits":{"primary":{"used_percent":10,"window_minutes":300,"resets_at":1794607200},"secondary":{"used_percent":20,"window_minutes":10080,"resets_at":1795194000}}}
EOF
"$CLI" --pool codex >"$T/codex"
if grep -q '^codex - 5h 90% ' "$T/codex" && ! grep -q ' 0% ' "$T/codex"; then echo 'ok codex response_item false hit ignored'; else echo "FAIL codex response_item false hit ignored: $(cat "$T/codex")"; FAIL=1; fi
cat >"$AGENT_QUOTA_CODEX_DIR/2026/11/12/rollout-c.jsonl" <<'EOF'
{"timestamp":"2026-11-12T00:00:00Z","ordinal":0,"type":"session_meta","payload":{"model_provider":"openai"}}
{"type":"event_msg","payload":{"type":"error","message":"hit your usage limit, try again at 2026-11-11T10:00:00Z"}}
{"rate_limits":{"primary":{"used_percent":15,"window_minutes":300,"resets_at":1794607200},"secondary":{"used_percent":25,"window_minutes":10080,"resets_at":1795194000}}}
EOF
"$CLI" --pool codex >"$T/codex"
if grep -q '^codex - 5h 85% ' "$T/codex" && ! grep -q ' 0% ' "$T/codex"; then echo 'ok codex past reset uses file snapshot'; else echo "FAIL codex past reset uses file snapshot: $(cat "$T/codex")"; FAIL=1; fi
printf '%s\n' '{"timestamp":"2026-11-12T00:00:00Z","ordinal":0,"type":"session_meta","payload":{"model_provider":"openai"}}' '{"type":"event_msg","payload":{"type":"error","message":"hit your usage limit, try again at 2026-11-11T10:00:00Z"}}' >"$AGENT_QUOTA_CODEX_DIR/2026/11/12/rollout-c.jsonl"
"$CLI" --pool codex >"$T/codex"
if grep -q '^codex - 5h 95% ' "$T/codex" && ! grep -q ' 0% ' "$T/codex"; then echo 'ok codex past reset falls through to older file'; else echo "FAIL codex past reset falls through to older file: $(cat "$T/codex")"; FAIL=1; fi
"$CLI" --pool deepseek >"$T/na"; ok 'n/a pools' "$(cat "$T/na")" 'deepseek - - n/a -'
"$CLI" --gate agy-claude 95 >"$T/gate"; status=$?
if [[ $status -eq 0 ]] && grep -q '^agy-claude acc2 ' "$T/gate" && ! grep -q '^agy-claude default ' "$T/gate"; then echo 'ok gate passes on one good account'; else echo "FAIL gate passes on one good account: status=$status $(cat "$T/gate")"; FAIL=1; fi
"$CLI" --gate agy-claude 101 >/dev/null 2>&1; status=$?; ok 'gate bad pct' "$status" 2
"$CLI" --gate agy-claude 101 >/dev/null 2>&1
# Test a valid threshold failure using a separate fake with low quotas.
cat >"$T/bin/low" <<'EOF'
#!/usr/bin/env bash
printf '== only\nClaude and GPT models\tWeekly Limit Remaining\t10%%\t2026-11-18T00:00:00Z\n'
EOF
chmod +x "$T/bin/low"; AGENT_QUOTA_AGY="$T/bin/low" "$CLI" --gate agy-claude 50 >"$T/gate"; status=$?
if [[ $status -eq 4 ]] && grep -q ' 10% ' "$T/gate"; then echo 'ok gate fails below pct'; else echo "FAIL gate fails below pct: status=$status $(cat "$T/gate")"; FAIL=1; fi
"$CLI" --gate deepseek 50 >"$T/gate"; status=$?; if [[ $status -eq 0 ]] && grep -q 'n/a' "$T/gate"; then echo 'ok gate n/a pool'; else echo "FAIL gate n/a pool: status=$status"; FAIL=1; fi
"$CLI" --gate bogus 50 >/dev/null 2>&1; status=$?; ok 'gate unknown pool' "$status" 2
cat >"$T/bin/fail" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$T/bin/fail"; AGENT_QUOTA_AGY="$T/bin/fail" "$CLI" --gate agy-claude 50 >/dev/null; status=$?; ok 'gate source error' "$status" 3
D40="$T/codex40"; mkdir -p "$D40/2026/11/12"
write_session "$D40/2026/11/12/rollout-openai.jsonl" openai 5.0 1894434455 1.0 1895021255
sleep 1
for i in $(seq 1 40); do write_session "$D40/2026/11/12/rollout-relay-$i.jsonl" luna-relay 0 1 0 1; done
ok 'codex finds openai past 40 relay sessions' "$(AGENT_QUOTA_CODEX_DIR="$D40" "$CLI" --pool codex | head -1 | cut -d' ' -f3-4)" "5h 95%"
"$CLI" --pool deepseek >"$T/filter"; ok 'pool filter' "$(wc -l <"$T/filter" | tr -d ' ')" 1
"$CLI" --pool deepseek --json >"$T/json"
python3 - "$T/json" "$T/filter" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1]))
assert isinstance(rows,list) and len(rows)==len(open(sys.argv[2]).read().splitlines())
PY
if [[ $? -eq 0 ]]; then echo 'ok json output'; else echo 'FAIL json output'; FAIL=1; fi
# Local credits service; a deadline prevents a stranded server.
cat > "$T/server.py" <<'PYTEST'
import http.server, pathlib, sys, threading
root = pathlib.Path(sys.argv[1])
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with (root / "hits").open("a") as f: f.write("hit\n")
        code, body = (root / "response").read_text().split("\n", 1)
        self.send_response(int(code)); self.end_headers(); self.wfile.write(body.encode())
    def log_message(self, *args): pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
(root / "port").write_text(str(server.server_port))
timer = threading.Timer(50, server.shutdown); timer.daemon = True; timer.start()
server.serve_forever()
PYTEST
printf '200\n{"balance":"0.41325833","token_pass":null,"total_used":"4.58674167"}' > "$T/response"
: > "$T/hits"
python3 "$T/server.py" "$T" & SERVER_PID=$!
for i in $(seq 1 100); do [[ -s "$T/port" ]] && break; sleep 0.05; done
export AGENT_KIT_VERCEL_CREDITS_URL="http://127.0.0.1:$(cat "$T/port")/v1/credits"
cat > "$AGENT_KIT_CACHE/claude-rate.json" <<'PYTEST'
{"updated":1794441600,"five_hour":{"used_percentage":23.5,"resets_at":1794710400},"seven_day":{"used_percentage":41,"resets_at":1795000000}}
PYTEST
"$CLI" --pool claude --json > "$T/rows"
if python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert [(x["window"],x["remaining"],x["reset"]) for x in r]==[("5h",76,"2026-11-15T02:40:00Z"),("weekly",59,"2026-11-18T11:06:40Z")]' "$T/rows"; then echo 'ok claude rows from statusline cache'; else echo 'FAIL claude rows from statusline cache'; FAIL=1; fi
python3 - "$AGENT_KIT_CACHE/claude-rate.json" <<'PYTEST'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["five_hour"]["resets_at"]=1; json.dump(d,open(p,"w"))
PYTEST
"$CLI" --pool claude > "$T/rows"
if [[ $(wc -l < "$T/rows") -eq 2 ]] && grep -q '^claude - 5h 100% -$' "$T/rows" && grep -q '^claude - weekly 59% ' "$T/rows" && ! grep -q 'ago' "$T/rows"; then echo 'ok claude past reset shows 100'; else echo 'FAIL claude past reset shows 100'; FAIL=1; fi
mkdir -p "$T/installed/bin"
cp "$CLI" "$T/installed/bin/agent-quota"
AGENT_KIT_LIB="$HERE/lib" "$T/installed/bin/agent-quota" --pool claude > "$T/rows"
if grep -q '^claude - weekly 59% ' "$T/rows" && ! grep -q 'ago' "$T/rows"; then echo 'ok installed layout claude rows'; else echo 'FAIL installed layout claude rows'; FAIL=1; fi
python3 - "$AGENT_KIT_CACHE/claude-rate.json" <<'PYTEST'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["updated"]-=2*3600; json.dump(d,open(p,"w"))
PYTEST
"$CLI" --pool claude > "$T/rows"
if grep -q '^claude - weekly 59% (2h ago) ' "$T/rows"; then echo 'ok claude 2h cache shows age'; else echo 'FAIL claude 2h cache shows age'; FAIL=1; fi
"$CLI" --pool claude --json > "$T/rows"
if python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert [(x["window"],x["remaining"],x["reset"]) for x in r]==[("5h",100,"-"),("weekly",59,"2026-11-18T11:06:40Z")] and abs(r[0]["age"]-7200)<5 and abs(r[1]["age"]-7200)<5' "$T/rows"; then echo 'ok claude 2h cache json remaining and age'; else echo 'FAIL claude 2h cache json remaining and age'; FAIL=1; fi
python3 - "$AGENT_KIT_CACHE/claude-rate.json" <<'PYTEST'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["updated"]=True; json.dump(d,open(p,"w"))
PYTEST
ok 'claude bool updated is n/a' "$("$CLI" --pool claude)" 'claude - - n/a -'
python3 - "$AGENT_KIT_CACHE/claude-rate.json" <<'PYTEST'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["updated"]="nan"; json.dump(d,open(p,"w"))
PYTEST
ok 'claude string updated is n/a' "$("$CLI" --pool claude)" 'claude - - n/a -'
for bad in nan inf; do
python3 - "$AGENT_KIT_CACHE/claude-rate.json" "$bad" <<'PYTEST'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["updated"]=float(sys.argv[2]); json.dump(d,open(p,"w"))
PYTEST
ok "claude $bad updated is n/a" "$("$CLI" --pool claude)" 'claude - - n/a -'
done
rm "$AGENT_KIT_CACHE/claude-rate.json"
ok 'claude no cache is n/a' "$("$CLI" --pool claude)" 'claude - - n/a -'
cat > "$AGENT_KIT_CACHE/claude-rate.default.json" <<'PYTEST'
{"updated":1794441600,"account":"-","five_hour":{"used_percentage":10,"resets_at":1794710400}}
PYTEST
cat > "$AGENT_KIT_CACHE/claude-rate.acc2.json" <<'PYTEST'
{"updated":1794441600,"account":"claude-b","five_hour":{"used_percentage":20,"resets_at":1794710400}}
PYTEST
"$CLI" --pool claude > "$T/multi"
if grep -q '^claude - 5h 90% ' "$T/multi" && grep -q '^claude claude-b 5h 80% ' "$T/multi"; then echo 'ok claude multi-account rows'; else echo "FAIL claude multi-account rows: $(cat "$T/multi")"; FAIL=1; fi
rm -f "$AGENT_KIT_CACHE/claude-rate.default.json"
cat > "$AGENT_KIT_CACHE/claude-rate.acc2.json" <<'PYTEST'
{"updated":1794423600,"account":"claude-b","five_hour":{"used_percentage":20,"resets_at":1}}
PYTEST
ok 'claude past reset with age shows 100' "$("$CLI" --pool claude)" 'claude claude-b 5h 100% (5h ago) -'
cat > "$AGENT_KIT_CACHE/claude-rate.acc2.json" <<'PYTEST'
{"updated":1794423600,"account":"claude-b"}
PYTEST
ok 'claude no usable windows shows stale hint' "$("$CLI" --pool claude)" 'claude - - n/a (last snapshot 5h ago) -'
rm -f "$AGENT_KIT_CACHE/claude-rate.acc2.json"
python3 - "$HERE/lib" <<'PYTEST'
import os, sys
sys.path.insert(0, sys.argv[1])
from quota import resolve_claude_account, claude_cache_tag
assert resolve_claude_account("") == ("-", "default", True)
assert resolve_claude_account(None) == ("-", "default", True)
assert resolve_claude_account("~/.claude") == ("-", "default", True)
assert resolve_claude_account(os.path.expanduser("~/.claude")) == ("-", "default", True)
acc, key, is_def = resolve_claude_account("~/work/claude")
assert acc == "claude" and not is_def and key == os.path.realpath(os.path.expanduser("~/work/claude"))
acc_b, key_b, is_def_b = resolve_claude_account("~/.claude-b")
assert acc_b == "claude-b" and not is_def_b
tag_acc, tag_val, tag_def = claude_cache_tag("~/.claude-b")
assert tag_acc == "claude-b" and not tag_def and len(tag_val) == 16
tag_acc0, tag_val0, tag_def0 = claude_cache_tag("")
assert tag_acc0 == "-" and tag_def0 and len(tag_val0) == 16
PYTEST
if [[ $? -eq 0 ]]; then echo 'ok claude resolve_claude_account helper'; else echo 'FAIL claude resolve_claude_account helper'; FAIL=1; fi
"$CLI" --pool vercel > "$T/rows"
if grep -q '^vercel - - n/a -$' "$T/rows" && [[ ! -s "$T/hits" ]]; then echo 'ok vercel no profile no request'; else echo 'FAIL vercel no profile no request'; FAIL=1; fi
printf '%s\n' '{"api_key":"test-secret-key","base_url":"https://example.com"}' > "$AGENT_KIT_PROVIDERS/vercel.json"
chmod 600 "$AGENT_KIT_PROVIDERS/vercel.json"
"$CLI" --pool vercel > "$T/rows"
"$CLI" --pool vercel --json > "$T/json"
if grep -q '^vercel - balance \$0.41 -$' "$T/rows" && python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))[0]["balance_usd"]==0.41325833' "$T/json"; then echo 'ok vercel balance row'; else echo 'FAIL vercel balance row'; FAIL=1; fi
ok 'vercel cache reused' "$(wc -l < "$T/hits" | tr -d ' ')" 1
rm "$AGENT_KIT_CACHE/vercel-credits.json"
printf '500\nerror' > "$T/response"
"$CLI" --pool vercel > "$T/rows"; status=$?
"$CLI" --gate vercel 10 > "$T/gate-error"; gate_status=$?
if [[ $status -eq 0 && $gate_status -eq 3 ]] && grep -q '^vercel - - error http 500$' "$T/rows" && grep -q '^vercel - - error http 500$' "$T/gate-error" && ! grep -q 'test-secret-key' "$T/rows" "$T/gate-error"; then echo 'ok vercel http error row'; else echo 'FAIL vercel http error row'; FAIL=1; fi
printf '200\n{"balance":"0.12"}' > "$T/response"
"$CLI" --gate vercel 10 > /dev/null; low=$?
rm -f "$AGENT_KIT_CACHE/vercel-credits.json"
printf '200\n{"balance":"0.41"}' > "$T/response"
"$CLI" --gate vercel 10 > /dev/null; high=$?
if [[ $low -eq 4 && $high -eq 0 ]]; then echo 'ok vercel gate below floor'; else echo "FAIL vercel gate below floor: $low $high"; FAIL=1; fi

# OpenCode Go usage endpoint tests with a local HTTP stub
cat > "$T/go_server.py" <<'PYTEST'
import http.server, pathlib, sys, threading
root = pathlib.Path(sys.argv[1])
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with (root / "go_hits").open("a") as f: f.write("hit\n")
        with (root / "go_auth").open("a") as f: f.write(self.headers.get("Authorization", "") + "\n")
        code, body = (root / "go_response").read_text().split("\n", 1)
        self.send_response(int(code)); self.end_headers(); self.wfile.write(body.encode())
    def log_message(self, *args): pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
(root / "go_port").write_text(str(server.server_port))
timer = threading.Timer(50, server.shutdown); timer.daemon = True; timer.start()
server.serve_forever()
PYTEST
printf '200\n{"usage":{}}' > "$T/go_response"
: > "$T/go_hits"
: > "$T/go_auth"
python3 "$T/go_server.py" "$T" & GO_SERVER_PID=$!
for i in $(seq 1 100); do [[ -s "$T/go_port" ]] && break; sleep 0.05; done
export AGENT_KIT_OPENCODE_GO_USAGE_URL="http://127.0.0.1:$(cat "$T/go_port")/inference/go/v1/usage"
unset AGENT_KIT_OPENCODE_AUTH
rm -f "$HOME/.local/share/opencode/auth.json" "$AGENT_KIT_CACHE/opencode-go-usage.json"
"$CLI" --pool opencode-go > "$T/go"
ok 'opencode-go missing credentials is n/a' "$(cat "$T/go")" 'opencode-go - - n/a -'
ok 'opencode-go missing credentials no request' "$(wc -l < "$T/go_hits" | tr -d ' ')" 0
mkdir -p "$HOME/.local/share/opencode"
printf '%s\n' '{"opencode-go":{"type":"api","key":"SECRET_GO_KEY"},"other":{"key":"SECRET_OTHER_KEY"}}' > "$HOME/.local/share/opencode/auth.json"
chmod 600 "$HOME/.local/share/opencode/auth.json"
printf '200\n{"usage":{"rolling":{"status":"ok","percent":3,"resetsAt":"2026-12-27T02:26:29.000Z"},"weekly":{"status":"ok","percent":36,"resetsAt":"2026-12-28T00:00:00.000Z"},"monthly":{"status":"ok","percent":55,"resetsAt":"2027-01-09T08:02:24.000Z"}}}' > "$T/go_response"
"$CLI" --pool opencode-go > "$T/go"
"$CLI" --pool opencode-go --json > "$T/go.json"
if grep -q '^opencode-go - 5h 97% 2026-12-27T02:26:29Z$' "$T/go" &&
   grep -q '^opencode-go - weekly 64% 2026-12-28T00:00:00Z$' "$T/go" &&
   grep -q '^opencode-go - monthly 45% 2027-01-09T08:02:24Z$' "$T/go" &&
   python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert [(x["window"],x["remaining"],x["reset"]) for x in r]==[("5h",97,"2026-12-27T02:26:29Z"),("weekly",64,"2026-12-28T00:00:00Z"),("monthly",45,"2027-01-09T08:02:24Z")]' "$T/go.json"; then
    echo 'ok opencode-go three windows parse'
else
    echo "FAIL opencode-go three windows parse: $(cat "$T/go")"; FAIL=1
fi
if grep -qx 'Bearer SECRET_GO_KEY' "$T/go_auth" && ! grep -qE 'SECRET_GO_KEY|SECRET_OTHER_KEY' "$T/go" "$T/go.json" && ! grep -r -qE 'SECRET_GO_KEY|SECRET_OTHER_KEY' "$AGENT_KIT_CACHE"; then
    echo 'ok opencode-go request auth and credential redaction'
else
    echo 'FAIL opencode-go request auth and credential redaction'; FAIL=1
fi
ok 'opencode-go cache reused' "$(wc -l < "$T/go_hits" | tr -d ' ')" 1
"$CLI" --gate opencode-go 46 >/dev/null; go_gate_high=$?
"$CLI" --gate opencode-go 45 >/dev/null; go_gate_ok=$?
if [[ $go_gate_high -eq 4 && $go_gate_ok -eq 0 ]]; then echo 'ok opencode-go gate uses the most constrained window'; else echo "FAIL opencode-go gate uses the most constrained window: $go_gate_high $go_gate_ok"; FAIL=1; fi
export AGENT_KIT_NOW=2026-11-12T00:11:00Z
printf '500\nerror' > "$T/go_response"
"$CLI" --pool opencode-go > "$T/go-stale"
ok 'opencode-go stale cache shows age on failure' "$(cat "$T/go-stale")" "$(printf 'opencode-go - 5h 97%% (11m ago) 2026-12-27T02:26:29Z\nopencode-go - weekly 64%% (11m ago) 2026-12-28T00:00:00Z\nopencode-go - monthly 45%% (11m ago) 2027-01-09T08:02:24Z')"
export AGENT_KIT_NOW=2026-11-12T00:00:00Z
rm -f "$AGENT_KIT_CACHE/opencode-go-usage.json"
AGENT_KIT_OPENCODE_GO_USAGE_URL="http://127.0.0.1:1/inference/go/v1/usage" "$CLI" --pool opencode-go > "$T/go-down"; go_down_rc=$?
ok 'opencode-go unreachable is n/a' "$(cat "$T/go-down")|$go_down_rc" 'opencode-go - - n/a -|0'
printf '200\n{"usage":{"rolling":{"percent":60,"resetsAt":"2026-11-11T00:00:00.000Z"},"weekly":{"percent":20,"resetsAt":"2026-12-28T00:00:00.000Z"},"monthly":{"percent":10,"resetsAt":"2027-01-09T08:02:24.000Z"}}}' > "$T/go_response"
"$CLI" --pool opencode-go > "$T/go-past"
if grep -q '^opencode-go - 5h 100% -$' "$T/go-past"; then echo 'ok opencode-go past reset is full'; else echo "FAIL opencode-go past reset is full: $(cat "$T/go-past")"; FAIL=1; fi
rm -f "$HOME/.local/share/opencode/auth.json" "$AGENT_KIT_CACHE/opencode-go-usage.json"
"$CLI" --pool opencode-go > "$T/go-noauth"
ok 'opencode-go missing credentials with no cache is n/a' "$(cat "$T/go-noauth")" 'opencode-go - - n/a -'

# Claude live usage tests with local HTTP stub
cat > "$T/claude_server.py" <<'PYTEST'
import http.server, json, pathlib, sys, threading
root = pathlib.Path(sys.argv[1])
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        req = {
            "path": self.path,
            "auth": self.headers.get("Authorization"),
            "beta": self.headers.get("anthropic-beta"),
            "accept": self.headers.get("Accept"),
        }
        with (root / "claude_reqs.jsonl").open("a") as f:
            f.write(json.dumps(req) + "\n")
        resp_file = root / "claude_response"
        if resp_file.exists():
            code, body = resp_file.read_text().split("\n", 1)
            self.send_response(int(code))
            self.end_headers()
            self.wfile.write(body.encode())
            return
        auth = self.headers.get("Authorization", "")
        if auth == "Bearer token-account-default":
            body = json.dumps({
                "five_hour": {"utilization": 20.0, "resets_at": "2026-11-15T02:40:00Z"},
                "seven_day": {"utilization": 30.0, "resets_at": "2026-11-18T11:06:40Z"}
            })
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body.encode())
        elif auth == "Bearer token-account-b":
            body = json.dumps({
                "five_hour": {"utilization": 40.0, "resets_at": "2026-11-15T02:40:00Z"},
                "seven_day": {"utilization": 50.0, "resets_at": "2026-11-18T11:06:40Z"}
            })
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body.encode())
        else:
            self.send_response(401)
            self.end_headers()
            self.wfile.write(b'{"error": "unauthorized"}')
    def log_message(self, *args): pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
(root / "claude_port").write_text(str(server.server_port))
timer = threading.Timer(50, server.shutdown)
timer.daemon = True
timer.start()
server.serve_forever()
PYTEST
python3 "$T/claude_server.py" "$T" & CLAUDE_SERVER_PID=$!
for i in $(seq 1 100); do [[ -s "$T/claude_port" ]] && break; sleep 0.05; done
export AGENT_KIT_CLAUDE_USAGE_URL="http://127.0.0.1:$(cat "$T/claude_port")/api/oauth/usage"

D_DEF="$HOME/.claude"
D_B="$T/claude-b"
mkdir -p "$D_DEF" "$D_B" "$HOME/.config/claude-accounts"
cat > "$D_DEF/.credentials.json" <<'EOF'
{"claudeAiOauth":{"accessToken":"token-account-default","expiresAt":1894441600000}}
EOF
cat > "$D_B/.credentials.json" <<'EOF'
{"claudeAiOauth":{"accessToken":"token-account-b","expiresAt":1894441600000}}
EOF
cat > "$HOME/.config/claude-accounts/accounts.json" <<EOF
{"claude-b":"$D_B"}
EOF

TAG_B=$(python3 -c "import hashlib,os; print(hashlib.sha256(os.path.realpath('$D_B').encode()).hexdigest()[:16])")
TAG_DEF=$(python3 -c "import hashlib; print(hashlib.sha256(b'default').hexdigest()[:16])")

cp "$D_DEF/.credentials.json" "$T/cred_def.orig"
cp "$D_B/.credentials.json" "$T/cred_b.orig"
assert_creds_identical() {
    if ! cmp -s "$D_DEF/.credentials.json" "$T/cred_def.orig" || ! cmp -s "$D_B/.credentials.json" "$T/cred_b.orig"; then
        echo "FAIL credentials modified"
        FAIL=1
    fi
}
assert_no_tokens_leaked() {
    for arg in "$@"; do
        if grep -q 'token-account-' "$arg" 2>/dev/null; then
            echo "FAIL token leaked in $arg"
            FAIL=1
        fi
    done
    if grep -q -r 'token-account-' "$AGENT_KIT_CACHE" 2>/dev/null; then
        echo "FAIL token leaked in cache files"
        FAIL=1
    fi
}

# 1. Two accounts with valid tokens and stale caches
cat > "$AGENT_KIT_CACHE/claude-rate.json" <<EOF
{"updated":1794440000,"config_dir":"$D_DEF","source":"statusline","five_hour":{"used_percentage":90,"resets_at":1794710400},"seven_day":{"used_percentage":90,"resets_at":1795000000}}
EOF
cat > "$AGENT_KIT_CACHE/claude-rate.$TAG_B.json" <<EOF
{"updated":1794440000,"account":"claude-b","config_dir":"$D_B","source":"statusline","five_hour":{"used_percentage":90,"resets_at":1794710400},"seven_day":{"used_percentage":90,"resets_at":1795000000}}
EOF
: > "$T/claude_reqs.jsonl"
"$CLI" --pool claude > "$T/c_live.out" 2> "$T/c_live.err"; status=$?
ok 'two accounts live status' "$status" 0
if grep -q '^claude - 5h 80% 2026-11-15T02:40:00Z$' "$T/c_live.out" && \
   grep -q '^claude - weekly 70% 2026-11-18T11:06:40Z$' "$T/c_live.out" && \
   grep -q '^claude claude-b 5h 60% 2026-11-15T02:40:00Z$' "$T/c_live.out" && \
   grep -q '^claude claude-b weekly 50% 2026-11-18T11:06:40Z$' "$T/c_live.out"; then
    echo 'ok two accounts get rows from stub'
else
    echo "FAIL two accounts get rows from stub: $(cat "$T/c_live.out")"
    FAIL=1
fi
python3 - "$AGENT_KIT_CACHE" "$TAG_DEF" "$TAG_B" <<'PYTEST'
import json, sys, pathlib
cache = pathlib.Path(sys.argv[1])
tag_def, tag_b = sys.argv[2], sys.argv[3]
d_def = json.loads((cache / f"claude-rate.{tag_def}.json").read_text())
d_legacy = json.loads((cache / "claude-rate.json").read_text())
d_b = json.loads((cache / f"claude-rate.{tag_b}.json").read_text())
assert d_def["source"] == "api" and d_def["updated"] == 1794441600
assert d_legacy["source"] == "api" and d_legacy["updated"] == 1794441600
assert d_b["source"] == "api" and d_b["updated"] == 1794441600
assert d_def["five_hour"]["used_percentage"] == 20.0
assert d_b["five_hour"]["used_percentage"] == 40.0
PYTEST
if [[ $? -eq 0 ]]; then echo 'ok cache files rewritten with api snapshot'; else echo 'FAIL cache files rewritten with api snapshot'; FAIL=1; fi
python3 - "$T/claude_reqs.jsonl" <<'PYTEST'
import json, sys
reqs = [json.loads(line) for line in open(sys.argv[1])]
assert len(reqs) == 2
auths = {r["auth"] for r in reqs}
assert auths == {"Bearer token-account-default", "Bearer token-account-b"}
for r in reqs:
    assert r["beta"] == "oauth-2025-04-20"
    assert r["accept"] == "application/json"
PYTEST
if [[ $? -eq 0 ]]; then echo 'ok stub saw right auth and beta header'; else echo 'FAIL stub saw right auth and beta header'; FAIL=1; fi
assert_creds_identical
assert_no_tokens_leaked "$T/c_live.out" "$T/c_live.err"

# 2. Fresh cache (< 600 s): no request
REQS_BEFORE=$(wc -l < "$T/claude_reqs.jsonl" | tr -d ' ')
"$CLI" --pool claude > "$T/c_fresh.out" 2> "$T/c_fresh.err"; status=$?
ok 'fresh cache status' "$status" 0
REQS_AFTER=$(wc -l < "$T/claude_reqs.jsonl" | tr -d ' ')
ok 'fresh cache makes no request' "$REQS_AFTER" "$REQS_BEFORE"
if cmp -s "$T/c_live.out" "$T/c_fresh.out"; then echo 'ok fresh cache output identical'; else echo 'FAIL fresh cache output identical'; FAIL=1; fi
assert_creds_identical
assert_no_tokens_leaked "$T/c_fresh.out" "$T/c_fresh.err"

# 3. Expired token: no request; cached rows shown; a cached window past its reset shows 100 with reset -
cat > "$D_DEF/.credentials.json" <<'EOF'
{"claudeAiOauth":{"accessToken":"token-account-default","expiresAt":1000}}
EOF
cp "$D_DEF/.credentials.json" "$T/cred_def.orig"
cat > "$AGENT_KIT_CACHE/claude-rate.json" <<EOF
{"updated":1794440000,"config_dir":"$D_DEF","source":"statusline","five_hour":{"used_percentage":25,"resets_at":1},"seven_day":{"used_percentage":35,"resets_at":1795000000}}
EOF
cat > "$AGENT_KIT_CACHE/claude-rate.$TAG_DEF.json" <<EOF
{"updated":1794440000,"config_dir":"$D_DEF","source":"statusline","five_hour":{"used_percentage":25,"resets_at":1},"seven_day":{"used_percentage":35,"resets_at":1795000000}}
EOF
cat > "$AGENT_KIT_CACHE/claude-rate.$TAG_B.json" <<EOF
{"updated":1794441600,"account":"claude-b","config_dir":"$D_B","source":"api","five_hour":{"used_percentage":40,"resets_at":1794710400},"seven_day":{"used_percentage":50,"resets_at":1795000000}}
EOF
REQS_BEFORE=$(wc -l < "$T/claude_reqs.jsonl" | tr -d ' ')
"$CLI" --pool claude > "$T/c_exp.out" 2> "$T/c_exp.err"; status=$?
ok 'expired token status' "$status" 0
REQS_AFTER=$(wc -l < "$T/claude_reqs.jsonl" | tr -d ' ')
ok 'expired token makes no request' "$REQS_AFTER" "$REQS_BEFORE"
if grep -q '^claude - 5h 100% (26m ago) -$' "$T/c_exp.out" && \
   grep -q '^claude - weekly 65% (26m ago) 2026-11-18T11:06:40Z$' "$T/c_exp.out"; then
    echo 'ok expired token shows cached rows and past reset shows 100'
else
    echo "FAIL expired token shows cached rows: $(cat "$T/c_exp.out")"
    FAIL=1
fi
assert_creds_identical
assert_no_tokens_leaked "$T/c_exp.out" "$T/c_exp.err"

# 4. Stub returns 500, 401 and invalid JSON
cat > "$D_DEF/.credentials.json" <<'EOF'
{"claudeAiOauth":{"accessToken":"token-account-default","expiresAt":1894441600000}}
EOF
cp "$D_DEF/.credentials.json" "$T/cred_def.orig"
cat > "$AGENT_KIT_CACHE/claude-rate.json" <<EOF
{"updated":1794440000,"config_dir":"$D_DEF","source":"statusline","five_hour":{"used_percentage":15,"resets_at":1794710400},"seven_day":{"used_percentage":25,"resets_at":1795000000}}
EOF
cat > "$AGENT_KIT_CACHE/claude-rate.$TAG_DEF.json" <<EOF
{"updated":1794440000,"config_dir":"$D_DEF","source":"statusline","five_hour":{"used_percentage":15,"resets_at":1794710400},"seven_day":{"used_percentage":25,"resets_at":1795000000}}
EOF
cat > "$AGENT_KIT_CACHE/claude-rate.$TAG_B.json" <<EOF
{"updated":1794440000,"account":"claude-b","config_dir":"$D_B","source":"statusline","five_hour":{"used_percentage":35,"resets_at":1794710400},"seven_day":{"used_percentage":45,"resets_at":1795000000}}
EOF
cp "$AGENT_KIT_CACHE/claude-rate.json" "$T/rate_def.saved"
cp "$AGENT_KIT_CACHE/claude-rate.$TAG_B.json" "$T/rate_b.saved"

printf '500\n{"error":"internal server error"}' > "$T/claude_response"
"$CLI" --pool claude > "$T/c_500.out" 2> "$T/c_500.err"; status_500=$?
ok 'stub 500 status' "$status_500" 0
"$CLI" --pool agy-claude > "$T/c_agy.out" 2> "$T/c_agy.err"; status_agy=$?
ok 'stub 500 other pools unaffected' "$status_agy" 0
if cmp -s "$AGENT_KIT_CACHE/claude-rate.json" "$T/rate_def.saved" && \
   cmp -s "$AGENT_KIT_CACHE/claude-rate.$TAG_B.json" "$T/rate_b.saved"; then
    echo 'ok stub 500 cached files unchanged'
else
    echo 'FAIL stub 500 cached files unchanged'
    FAIL=1
fi
if grep -q '^claude - 5h 85% (26m ago) ' "$T/c_500.out" && \
   grep -q '^claude claude-b 5h 65% (26m ago) ' "$T/c_500.out"; then
    echo 'ok stub 500 cached rows displayed'
else
    echo "FAIL stub 500 cached rows displayed: $(cat "$T/c_500.out")"
    FAIL=1
fi
assert_creds_identical
assert_no_tokens_leaked "$T/c_500.out" "$T/c_500.err"

printf '401\n{"error":"invalid_token"}' > "$T/claude_response"
"$CLI" --pool claude > "$T/c_401.out" 2> "$T/c_401.err"; status_401=$?
ok 'stub 401 status' "$status_401" 0
"$CLI" --pool codex > /dev/null 2>&1; status_codex=$?
ok 'stub 401 other pools unaffected' "$status_codex" 0
if cmp -s "$AGENT_KIT_CACHE/claude-rate.json" "$T/rate_def.saved" && \
   cmp -s "$AGENT_KIT_CACHE/claude-rate.$TAG_B.json" "$T/rate_b.saved"; then
    echo 'ok stub 401 cached files unchanged'
else
    echo 'FAIL stub 401 cached files unchanged'
    FAIL=1
fi
assert_creds_identical
assert_no_tokens_leaked "$T/c_401.out" "$T/c_401.err"

printf '200\n{"five_hour": {bad json' > "$T/claude_response"
"$CLI" --pool claude > "$T/c_bad.out" 2> "$T/c_bad.err"; status_bad=$?
ok 'stub bad json status' "$status_bad" 0
"$CLI" --pool deepseek > /dev/null 2>&1; status_deep=$?
ok 'stub bad json other pools unaffected' "$status_deep" 0
if cmp -s "$AGENT_KIT_CACHE/claude-rate.json" "$T/rate_def.saved" && \
   cmp -s "$AGENT_KIT_CACHE/claude-rate.$TAG_B.json" "$T/rate_b.saved"; then
    echo 'ok stub bad json cached files unchanged'
else
    echo 'FAIL stub bad json cached files unchanged'
    FAIL=1
fi
assert_creds_identical
assert_no_tokens_leaked "$T/c_bad.out" "$T/c_bad.err"
rm -f "$T/claude_response"
exit "$FAIL"
