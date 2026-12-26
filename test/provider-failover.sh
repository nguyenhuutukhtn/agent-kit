#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; SERVER_PID=""; trap '[[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null || true; rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_CACHE="$T/cache" AGENT_KIT_PROVIDERS="$T/providers"
export AGENT_KIT_JAIL=off AGENT_NOTIFY=0 AGENT_KIT_NO_ADDENDUM=1 AGENT_NOTIFY_CHILD_TIMEOUT=0.2
export AGENT_RUN_WATCHDOG_INTERVAL=0.05 AGENT_RUN_NETWATCH_INTERVAL=0.02
export PATH="$T/bin:$HERE/bin:$PATH" AGENT_KIT_NOW=2026-11-18T00:00:00Z
mkdir -p "$HOME" "$T/bin" "$T/repo/build/logs" "$AGENT_KIT_PROVIDERS"; chmod 700 "$AGENT_KIT_PROVIDERS"
git -C "$T/repo" init -q
cd "$T/repo" || exit 1
printf '[providers]\ndown_minutes = 1\n' > .agent-kit.toml
cat > "$T/server.py" <<'PY'
import http.server, os, sys
root=sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
 def do_POST(self):
  self.rfile.read(int(self.headers.get('Content-Length',0)))
  name=self.path.split('/')[1]
  with open(root+'/requests','a') as f: f.write(name+'\n')
  try: code=int(open(root+'/'+name+'.status').read())
  except (OSError,ValueError): code=200
  self.send_response(code); self.end_headers()
 def log_message(self,*args): pass
s=http.server.HTTPServer(('127.0.0.1',0),H)
open(root+'/port','w').write(str(s.server_port))
s.serve_forever()
PY
python3 "$T/server.py" "$T" & SERVER_PID=$!
i=0; while [[ ! -s "$T/port" && $i -lt 100 ]]; do sleep 0.02; i=$((i+1)); done
PORT=$(cat "$T/port")
for name in a b c d e; do
    printf '{"base_url":"http://127.0.0.1:%s/%s","codex_base_url":"http://127.0.0.1:%s/%s","api_key":"FAILOVER_SECRET_MARKER","model":"fake"}' "$PORT" "$name" "$PORT" "$name" > "$AGENT_KIT_PROVIDERS/$name.json"
    chmod 600 "$AGENT_KIT_PROVIDERS/$name.json"
done
printf '{"base_url":"http://127.0.0.1:1","codex_base_url":"http://127.0.0.1:1","api_key":"FAILOVER_SECRET_MARKER","model":"fake"}' > "$AGENT_KIT_PROVIDERS/connect.json"; chmod 600 "$AGENT_KIT_PROVIDERS/connect.json"
P="$HERE/lib/provider.py"; FAIL=0
ok() { case $1 in chain-providers*) label="$1" ;; *) label="failover $1" ;; esac; if [[ "$2" == "$3" ]]; then echo "ok $label"; else echo "FAIL $label: got '$2' want '$3'"; FAIL=1; fi; }
python3 "$P" strike --name strike-test --reason 'http 5xx'; ok 'chain-providers first strike' "$?" 0
python3 "$P" status --name strike-test; ok 'chain-providers first not down' "$?" 0
python3 "$P" strike --name strike-test --reason 'http 5xx' 2>"$T/strike.err"; ok 'chain-providers second strike' "$?" 3
ok 'chain-providers strike message' "$(cat "$T/strike.err")" 'agent-kit: provider strike-test: down (http 5xx repeated)'
python3 "$P" status --name strike-test; ok 'chain-providers down' "$?" 3
AGENT_KIT_NOW=2026-11-18T00:00:00Z python3 "$P" strike --name expired --reason 'http 5xx'
AGENT_KIT_NOW=2026-11-18T00:16:00Z python3 "$P" strike --name expired --reason 'http 5xx'; ok 'chain-providers expired strike' "$?" 0
printf '{"legacy":{"down_until":9999999999,"reason":"http 503","at":1}}' > "$AGENT_KIT_CACHE/provider-health.json"
python3 "$P" status --name legacy; ok 'chain-providers old cache' "$?" 3
rm -f "$AGENT_KIT_CACHE/provider-health.json"
for pair in a:429 b:401 c:503 d:400; do name=${pair%:*}; code=${pair#*:}; echo "$code" > "$T/$name.status"; python3 "$P" probe --name "$name" --kind deepseek 2>"$T/probe.err"; status=$?; if [[ $name == d ]]; then want=0; else want=3; fi; ok "probe $code" "$status" "$want"; done
python3 "$P" probe --name connect --kind deepseek 2>"$T/probe.err"; ok 'probe connect' "$?" 3
health=$(python3 "$P" health); [[ $health == *'a down until '* && $health == *'http 429'* ]]; ok 'health display' "$?" 0
python3 "$P" mark-down --name e --reason 'manual test'; health=$(python3 "$P" health); [[ $health == *'e down until '* && $health == *'manual test'* ]]; ok 'mark down' "$?" 0
AGENT_KIT_PROVIDER_PROBE=0 python3 "$P" probe --name b --kind codex; ok 'probe disabled' "$?" 0
python3 "$P" probe --name default --kind codex; ok 'codex default unprobed' "$?" 0
printf '{"api_key":"FAILOVER_SECRET_MARKER"}' > "$AGENT_KIT_PROVIDERS/nobase.json"; chmod 600 "$AGENT_KIT_PROVIDERS/nobase.json"
python3 "$P" probe --name nobase --kind deepseek; ok 'missing base unprobed' "$?" 0

# Validate an in-memory registry row containing a non-string array member.
python3 - "$HERE/lib" <<'PYMODEL'
import sys
sys.path.insert(0, sys.argv[1])
import models
data = models.load_registry()
data["model.codex-terra"]["providers"] = [42]
origins = {section: {key: ("test", 1) for key in values} for section, values in data.items()}
sections = {section: ("test", 1) for section in data}
try:
    models.validate(data, {}, origins, sections)
except models.RegistryError as exc:
    assert "invalid providers list" in str(exc)
else:
    raise AssertionError("non-string provider accepted")
PYMODEL
ok 'non-string provider validation' "$?" 0
mkdir -p "$HOME/.deepcode"
printf '{"env":{"BASE_URL":null,"API_KEY":null,"MODEL":null}}' > "$HOME/.deepcode/settings.json"
python3 "$P" probe --name default --kind deepseek 2>"$T/null.err"; ok 'null default base' "$?" 0
printf '{"env":{"BASE_URL":"http://127.0.0.1:%s/d","API_KEY":null,"MODEL":null}}' "$PORT" > "$HOME/.deepcode/settings.json"
python3 "$P" probe --name default --kind deepseek 2>"$T/null.err"; ok 'null default key and model' "$?" 0
printf '{"base_url":null,"codex_base_url":"http://localhost","api_key":null,"model":null}' > "$AGENT_KIT_PROVIDERS/nulls.json"; chmod 600 "$AGENT_KIT_PROVIDERS/nulls.json"
before=$(wc -l < "$T/requests")
python3 "$P" probe --name nulls --kind codex 2>"$T/null.err"; status=$?; after=$(wc -l < "$T/requests")
ok 'null codex base unprobed' "$status|$before" "0|$after"
printf '{"base_url":"http://127.0.0.1:%s/d","api_key":null,"model":null}' "$PORT" > "$AGENT_KIT_PROVIDERS/nulls.json"
python3 "$P" probe --name nulls --kind deepseek 2>"$T/null.err"; ok 'null profile key and model' "$?" 0

printf '[providers]\nallowed = ["a", "d", "missing"]\ndown_minutes = 1\n' > .agent-kit.toml
plan=$(python3 "$P" plan --providers 'a,b,missing,d' --kind deepseek 2>"$T/plan.err"); status=$?
ok 'plan order' "$plan|$status" 'd|0'
for reason in 'not allowed' 'no profile' 'down until'; do grep -q "$reason" "$T/plan.err"; ok "plan $reason" "$?" 0; done
export AGENT_KIT_NOW=2026-11-18T00:01:01Z
plan=$(python3 "$P" plan --providers a --kind deepseek 2>/dev/null); ok 'expiry' "$plan" a
printf 'not json' > "$AGENT_KIT_CACHE/provider-health.json"
plan=$(python3 "$P" plan --providers a --kind deepseek 2>/dev/null); ok 'corrupt cache' "$plan" a
python3 -c 'import json,os;json.load(open(os.environ["AGENT_KIT_CACHE"]+"/provider-health.json"))'; ok 'cache rewritten' "$?" 0
printf '[providers]\ndown_minutes = 1\n' > .agent-kit.toml
cat > "$T/bin/deepcode" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_ROOT/argv"
case "${DEEPCODE_BASE_URL:-}" in */a) echo 503 > "$FAKE_ROOT/a.status"; exit 7;; esac
exit 0
SH
chmod +x "$T/bin/deepcode"
cat > "$T/bin/codex" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_ROOT/argv"
case " $* " in *'model_provider=a'*) echo 503 > "$FAKE_ROOT/a.status"; if [[ ${FAKE_OUTPUT:-0} == 1 ]]; then echo '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":5}}'; fi; exit 7;; esac
exit 0
SH
chmod +x "$T/bin/codex"; export FAKE_ROOT="$T"
rm -f "$AGENT_KIT_CACHE/provider-health.json"; echo 429 > "$T/a.status"; echo 200 > "$T/b.status"
agent-deepseek FPROBE --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
provider=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("provider",""))' "$AGENT_RUNS_DIR/FPROBE.run.json")
ok 'probe skips first' "$status|$provider" '0|b'
rm -f "$AGENT_KIT_CACHE/provider-health.json"; echo 200 > "$T/a.status"
agent-deepseek FRETRY --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
provider=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("provider",""))' "$AGENT_RUNS_DIR/FRETRY.run.json")
grep -q 'provider a down (http 503); retrying on b' build/logs/FRETRY.out; found=$?
ok 'retry no output' "$status|$provider|$found" '0|b|0'
# The probe remains healthy while the worker reports repeated server failures.
cat > "$T/bin/deepcode" <<'SH'
#!/usr/bin/env bash
case "${DEEPCODE_BASE_URL:-}" in */a) echo 'Execution failed: HTTP 500'; exit 7;; esac
exit 0
SH
chmod +x "$T/bin/deepcode"
rm -f "$AGENT_KIT_CACHE/provider-health.json"; echo 200 > "$T/a.status"; echo 200 > "$T/b.status"
agent-deepseek FHTTP --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
provider=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("provider",""))' "$AGENT_RUNS_DIR/FHTTP.run.json")
grep -q 'provider a: http 5xx; retrying once' build/logs/FHTTP.out; first=$?
grep -q 'provider a down (http 5xx repeated); retrying on b' build/logs/FHTTP.out; second=$?
ok 'chain-providers repeated 5xx failover' "$status|$provider|$first|$second" '0|b|0|0'
# Timeouts and mixed execution failures are retried and classified per attempt.
cat > "$T/bin/deepcode" <<'SH'
#!/usr/bin/env bash
name=${DEEPCODE_BASE_URL##*/}
printf '%s\n' "$name" >> "$FAKE_ROOT/timeout-calls"
if [[ $name == a ]]; then
    count=$(grep -c '^a$' "$FAKE_ROOT/timeout-calls")
    if [[ ${TIMEOUT_MODE:-} == output ]]; then
        dir="$HOME/.deepcode/projects/$(basename "$PWD")-$(python3 -c 'import hashlib,os; print(hashlib.sha256(os.getcwd().encode()).hexdigest()[:16])')"
        mkdir -p "$dir"
        printf '%s\n' "$*" > "$dir/fake-session.jsonl"
        printf '%s\n' '{"version":1,"entries":[{"id":"fake-session","usage":{"prompt_tokens":10,"completion_tokens":5},"usagePerModel":{"fake":{"total_reqs":1}}}]}' > "$dir/sessions-index.json"
    fi
    if [[ ${TIMEOUT_MODE:-} == once && $count -gt 1 ]]; then exit 0; fi
    if [[ ${TIMEOUT_MODE:-} == mixed && $count == 1 ]]; then echo 'Execution failed: HTTP 500'; else echo 'Execution failed: Request timed out.'; fi
    exit 1
fi
exit 0
SH
chmod +x "$T/bin/deepcode"
for mode in twice once mixed; do
    rm -f "$AGENT_KIT_CACHE/provider-health.json" "$T/timeout-calls"
    TIMEOUT_MODE=$mode agent-deepseek "FTIME-$mode" --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
    count_a=$(grep -c '^a$' "$T/timeout-calls" || true); count_b=$(grep -c '^b$' "$T/timeout-calls" || true)
    if [[ $mode == once ]]; then
        ok 'timeout once then ok' "$status|$count_a|$count_b" '0|2|0'
    else
        reason=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["a"]["reason"])' "$AGENT_KIT_CACHE/provider-health.json")
        grep -q 'retrying on b' "build/logs/FTIME-$mode.out"; note=$?
        if [[ $mode == twice ]]; then
            grep -q 'provider a: timeout; retrying once' "build/logs/FTIME-$mode.out"; first=$?
            ok 'timeout retries then fails over' "$status|$count_a|$count_b|$note|$first|$reason" '0|2|1|0|0|timeout repeated'
        else
            ok 'mixed 5xx then timeout' "$status|$count_a|$count_b|$note|$reason" '0|2|1|0|provider failure repeated'
        fi
    fi
done
rm -f "$AGENT_KIT_CACHE/provider-health.json" "$T/timeout-calls"
TIMEOUT_MODE=output agent-deepseek FTIME-output --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
count_a=$(grep -c '^a$' "$T/timeout-calls" || true); count_b=$(grep -c '^b$' "$T/timeout-calls" || true)
grep -q 'output=5' build/logs/FTIME-output.out; has_usage=$?
ok 'timeout with output no failover' "$status|$count_a|$count_b|$has_usage" '1|1|0|0'
rm -f "$AGENT_KIT_CACHE/provider-health.json" "$T/timeout-calls"
printf '{"provider":"b"}' > "$AGENT_RUNS_DIR/FSTAY.run.json"
agent-deepseek FSTAY --resume S --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
count_b=$(grep -c '^b$' "$T/timeout-calls" || true)
python3 "$P" mark-down --name b --reason timeout
rm -f "$T/timeout-calls"
agent-deepseek FSTAY --resume S --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; down_status=$?
grep -q 'provider b down; cannot resume on it' build/logs/FSTAY.out; note=$?
[[ ! -e "$T/timeout-calls" ]]; no_call=$?
ok 'resume stays on provider' "$status|$count_b|$down_status|$note|$no_call" '0|1|75|0|0'
rm -f "$AGENT_KIT_CACHE/provider-health.json" "$T/argv"
printf '{"provider":"b"}' > "$AGENT_RUNS_DIR/FCSTAY.run.json"
agent-codex FCSTAY --resume S --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
grep -q "model_provider=b.*127.0.0.1:$PORT/b.*resume S" "$T/argv"; called=$?
python3 "$P" mark-down --name b --reason timeout
rm -f "$T/argv"
agent-codex FCSTAY --resume S --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; down_status=$?
grep -q 'provider b down; cannot resume on it' build/logs/FCSTAY.out; note=$?
[[ ! -e "$T/argv" ]]; no_call=$?
ok 'codex resume stays on provider' "$status|$called|$down_status|$note|$no_call" '0|0|75|0|0'
cat > "$T/bin/deepcode" <<'SH'
#!/usr/bin/env bash
printf 'run\n' >> "$FAKE_ROOT/http-invocations"
case ${FAKE_HTTP_MODE:-} in
  old) echo 'Execution failed: HTTP 500'; exit 0 ;;
  new) echo 'Execution failed: HTTP 500'; exit 7 ;;
  fail) echo 'ordinary failure'; exit 7 ;;
esac
SH
chmod +x "$T/bin/deepcode"
rm -f "$AGENT_KIT_CACHE/provider-health.json" "$T/http-invocations"
FAKE_HTTP_MODE=old agent-deepseek FOFFSET --provider a prompt >>"$T/stdout" 2>>"$T/stderr"
FAKE_HTTP_MODE=fail agent-deepseek FOFFSET --provider a --resume fake-session prompt >>"$T/stdout" 2>>"$T/stderr"
python3 - "$AGENT_KIT_CACHE/provider-health.json" <<'PYOFFSET'
import json, sys
try:
    with open(sys.argv[1]) as f: data = json.load(f)
except OSError: data = {}
assert 'strike_at' not in data.get('a', {})
PYOFFSET
ok 'chain-providers old 5xx ignored' "$?" 0
rm -f "$AGENT_KIT_CACHE/provider-health.json" "$T/http-invocations"
FAKE_HTTP_MODE=new agent-deepseek FRESUME --provider a --resume fake-session prompt >>"$T/stdout" 2>>"$T/stderr"; resume_status=$?
python3 - "$AGENT_KIT_CACHE/provider-health.json" <<'PYSTRIKE'
import json, sys
with open(sys.argv[1]) as f: data = json.load(f)
assert 'strike_at' in data['a']
PYSTRIKE
strike_status=$?
count=$(wc -l < "$T/http-invocations" | tr -d ' ')
ok 'chain-providers resume strike no failover' "$resume_status|$strike_status|$count" '7|0|1'
cat > "$T/bin/deepcode" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_ROOT/argv"
case "${DEEPCODE_BASE_URL:-}" in */a) echo 503 > "$FAKE_ROOT/a.status"; exit 7;; esac
exit 0
SH
chmod +x "$T/bin/deepcode"
rm -f "$AGENT_KIT_CACHE/provider-health.json"; echo 200 > "$T/a.status"
agent-codex FCRETRY --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
provider=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("provider",""))' "$AGENT_RUNS_DIR/FCRETRY.run.json")
grep -q 'provider a down (http 503); retrying on b' build/logs/FCRETRY.out; found=$?
ok 'codex retry' "$status|$provider|$found" '0|b|0'
for id in FRETRY FCRETRY; do
    python3 - "build/logs/$id.out" <<'PYORDER'
import sys
lines = open(sys.argv[1]).read().splitlines()
usage = [i for i, line in enumerate(lines) if line.startswith("usage: ")]
notes = [i for i, line in enumerate(lines) if line == "provider a down (http 503); retrying on b"]
assert len(usage) == 2 and len(notes) == 1 and usage[0] < notes[0] < usage[1]
PYORDER
    ok "$id retry order" "$?" 0
done
for worker in deepseek codex; do
    rm -f "$AGENT_KIT_CACHE/provider-health.json"; echo 200 > "$T/a.status"; echo 503 > "$T/b.status"
    "agent-$worker" "FEXHAUST-$worker" --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
    python3 - "build/logs/FEXHAUST-$worker.out" <<'PYEXHAUST'
import sys
lines = open(sys.argv[1]).read().splitlines()
note = lines.index("provider a down (http 503)")
end = next(i for i, line in enumerate(lines) if "no usable provider" in line)
assert note < end
PYEXHAUST
    ok "$worker exhausted pending note" "$status|$?" '75|0'
done
echo 200 > "$T/b.status"
rm -f "$AGENT_KIT_CACHE/provider-health.json"; echo 200 > "$T/a.status"
agent-codex FDEFAULT --providers a,default prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
provider=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("provider", ""))' "$AGENT_RUNS_DIR/FDEFAULT.run.json")
ok 'default recorded empty' "$status|$provider" '0|'
agent-deepseek FBOTH --provider a --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; ok 'mutually exclusive flags' "$?" 2
rm -f "$AGENT_KIT_CACHE/provider-health.json"; echo 200 > "$T/a.status"
FAKE_OUTPUT=1 agent-codex FOUTPUT --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
provider=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("provider",""))' "$AGENT_RUNS_DIR/FOUTPUT.run.json")
grep -q 'output=5' build/logs/FOUTPUT.out; found=$?
ok 'output tokens prevent retry' "$status|$provider|$found" '7|a|0'
rm -f "$AGENT_KIT_CACHE/provider-health.json"; echo 503 > "$T/a.status"; echo 429 > "$T/b.status"
agent-deepseek FDOWN --providers a,b prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
grep -q 'no usable provider' build/logs/FDOWN.out; ok 'all down' "$status|$?" '75|0'
printf '[providers]\nallowed = ["b"]\n' > .agent-kit.toml
before=$(wc -l < "$T/requests")
agent-codex FDENY --provider a prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?
after=$(wc -l < "$T/requests"); grep -q 'provider a: not allowed in this repo' "$T/stderr"; ok 'explicit denied before request' "$status|$before|$?" "2|$after|0"
agent-deepseek FDEFAULTDENY prompt >>"$T/stdout" 2>>"$T/stderr"; status=$?; grep -q 'provider default: not allowed in this repo' "$T/stderr"; ok 'default denied' "$status|$?" '2|0'

if grep -R 'FAILOVER_SECRET_MARKER\|Authorization' "$T/repo/build/logs" "$AGENT_KIT_CACHE" "$T/argv" "$T/stdout" "$T/stderr" >/dev/null 2>&1; then leaked=1; else leaked=0; fi
ok 'secret absent' "$leaked" 0
exit "$FAIL"
