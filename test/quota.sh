#!/usr/bin/env bash
export AGENT_KIT_JAIL=off
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d); SERVER_PID=; trap 'if [[ -n $SERVER_PID ]]; then kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; fi; rm -rf "$T"' EXIT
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
if [[ $(wc -l < "$T/rows") -eq 1 ]] && grep -q '^claude - weekly 59% ' "$T/rows" && ! grep -q 'ago' "$T/rows"; then echo 'ok claude expired window dropped'; else echo 'FAIL claude expired window dropped'; FAIL=1; fi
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
if python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert len(r)==1 and r[0]["window"]=="weekly" and r[0]["remaining"]==59 and type(r[0]["remaining"]) is int and abs(r[0]["age"]-7200)<5' "$T/rows"; then echo 'ok claude 2h cache json remaining and age'; else echo 'FAIL claude 2h cache json remaining and age'; FAIL=1; fi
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
ok 'claude all expired shows stale hint' "$("$CLI" --pool claude)" 'claude - - n/a (last snapshot 5h ago) -'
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
exit "$FAIL"
