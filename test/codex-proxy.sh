#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HERE T
python3 - <<'PY'
import http.client, http.server, json, os, subprocess, sys, threading, time
from urllib.parse import urlsplit
root = os.environ['HERE']; tmp = os.environ['T']
seen = []; release = threading.Event()
class Upstream(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        seen.append((self.path, body, self.headers.get('Authorization')))
        if self.path == '/base/stream/responses':
            self.send_response(200); self.send_header('Content-Type', 'text/event-stream'); self.end_headers()
            self.wfile.write(b'first\n'); self.wfile.flush()
            assert release.wait(3)
            self.wfile.write(b'second\n'); self.wfile.flush(); return
        self.send_response(429 if self.path == '/base/error' else 200)
        self.send_header('Content-Length', '2'); self.end_headers(); self.wfile.write(b'ok')
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
threading.Thread(target=server.serve_forever, daemon=True).start()
def start(base):
    p = subprocess.Popen([sys.executable, root+'/lib/codex_proxy.py', base, '--max-output-tokens', '321'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return p, int(p.stdout.readline())
def request(port, path, body=b'', typ='application/json'):
    c = http.client.HTTPConnection('127.0.0.1', port, timeout=4)
    c.request('POST', path, body, {'Content-Type':typ, 'Authorization':'Bearer secret-test-key'})
    r = c.getresponse(); status, data = r.status, r.read(); c.close(); return status, data
p, port = start('http://127.0.0.1:%d/base' % server.server_port)
try:
    assert request(port, '/responses?q=1', b'{"a":1}')[0] == 200
    assert seen[-1][0] == '/base/responses?q=1' and json.loads(seen[-1][1]) == {'a':1,'max_output_tokens':321}
    assert seen[-1][2] == 'Bearer secret-test-key'
    for path, body, typ in [('/responses', b'{"max_output_tokens": 7}', 'application/json'), ('/other', b'{"a":1}', 'application/json'), ('/responses', b'abc', 'text/plain')]:
        request(port, path, body, typ); assert seen[-1][1] == body
    assert request(port, '/error')[0] == 429
    c = http.client.HTTPConnection('127.0.0.1', port, timeout=4)
    c.request('POST', '/stream/responses', b'{}', {'Content-Type':'application/json'})
    r = c.getresponse(); assert r.readline() == b'first\n'; release.set(); assert r.read() == b'second\n'; c.close()
finally:
    p.terminate(); p.wait(3)
    assert 'secret-test-key' not in p.stdout.read() + p.stderr.read()
server.shutdown(); server.server_close()
p, port = start('http://127.0.0.1:%d/base' % server.server_port)
try: assert request(port, '/responses', b'{}')[0] == 502
finally: p.terminate(); p.wait(3)
# A helper parent starts the proxy, prints its port and exits; the orphan must close its listener.
code = '''import subprocess,sys\np=subprocess.Popen([sys.executable,sys.argv[1],"http://127.0.0.1:1", "--max-output-tokens", "1"],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)\nprint(p.stdout.readline().decode().strip(),flush=True)'''
parent = subprocess.run([sys.executable, '-c', code, root+'/lib/codex_proxy.py'], capture_output=True, text=True, timeout=4)
port = int(parent.stdout.strip()); deadline = time.monotonic()+4
while True:
    try:
        c = http.client.HTTPConnection('127.0.0.1', port, timeout=.2); c.connect(); c.close()
    except OSError: break
    assert time.monotonic() < deadline
    time.sleep(.1)
print('ok proxy forwarding, streaming, errors and parent cleanup')
PY
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_LIB="$HERE/lib" AGENT_KIT_NO_ADDENDUM=1
mkdir -p "$HOME/.config/agent-kit/providers" "$AGENT_RUNS_DIR/tmp" "$T/bin"
chmod 700 "$HOME/.config/agent-kit/providers"
export PATH="$T/bin:$HERE/bin:$PATH" ARGV_FILE="$T/argv" ENV_FILE="$T/env"
export no_proxy="existing.lower" NO_PROXY="existing.upper"
cat >"$T/bin/agent-run" <<'SH2'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$ARGV_FILE"
while [[ "$1" != -- ]]; do shift; done
shift
"$@"
exit "${FAKE_STATUS:-0}"
SH2
cat >"$T/bin/codex" <<'SH2'
#!/usr/bin/env bash
printf '%s\n%s\n' "${no_proxy:-}" "${NO_PROXY:-}" >"$ENV_FILE"
while (($#)); do
    if [[ "$1" == -o && $# -ge 2 ]]; then : >"$2"; fi
    shift
done
SH2
chmod +x "$T/bin/agent-run" "$T/bin/codex"
profile="$HOME/.config/agent-kit/providers/p.json"
printf '%s\n' '{"api_key":"secret-test-key","codex_base_url":"http://example.test/v1","model":"m","models":{"m":{"max_output_tokens":321,"context_window":1000}}}' > "$profile"
chmod 600 "$profile"
for status in 0 1 124 75; do
    FAKE_STATUS="$status" agent-codex proxy --provider p prompt >"$T/out" 2>"$T/err" && result=0 || result=$?
    [[ "$result" == "$status" ]]
    grep -Fxq 'model_context_window=1000' "$ARGV_FILE"
    grep -Fxq 'existing.lower,127.0.0.1,localhost' "$ENV_FILE"
    grep -Fxq 'existing.upper,127.0.0.1,localhost' "$ENV_FILE"
    port="$(sed -n 's/.*base_url="http:\/\/127.0.0.1:\([0-9]*\)"/\1/p' "$ARGV_FILE")"
    [[ -n "$port" ]]
    python3 - "$port" <<'PY'
import socket,sys
s=socket.socket(); s.settimeout(.5)
assert s.connect_ex(('127.0.0.1',int(sys.argv[1]))) != 0
PY
done
# Resume carries both the provider and effective model from the run record.
printf '%s\n' '{"model":"m","provider":"p"}' >"$AGENT_RUNS_DIR/resumed.run.json"
agent-codex resumed --resume session prompt >"$T/out" 2>"$T/err"
grep -Fxq 'model_context_window=1000' "$ARGV_FILE"
grep -Eq 'model_providers\.p\.base_url="http://127\.0\.0\.1:[0-9]+"' "$ARGV_FILE"
grep -Fxq resume "$ARGV_FILE"
# Installed layout resolves the proxy from AGENT_KIT_LIB; a failing helper must never run codex.
mkdir -p "$T/installed/bin" "$T/badlib"
cp "$HERE/bin/agent-codex" "$T/installed/bin/agent-codex"
cp "$HERE"/lib/*.py "$T/badlib/"
printf '%s\n' 'raise SystemExit(1)' >"$T/badlib/codex_proxy.py"
rm -f "$ARGV_FILE" "$ENV_FILE"
AGENT_KIT_LIB="$T/badlib" "$T/installed/bin/agent-codex" failed --provider p prompt >"$T/out" 2>"$T/err" && exit 1 || result=$?
[[ "$result" == 2 ]]
grep -Fxq 'agent-codex: provider p: proxy failed to start' "$T/err"
[[ ! -e "$ARGV_FILE" && ! -e "$ENV_FILE" ]]
printf '%s\n' '{"api_key":"secret-test-key","codex_base_url":"http://example.test/v1","model":"m"}' > "$profile"
agent-codex proxy --provider p prompt >"$T/out" 2>"$T/err"
grep -Fxq 'model_providers.p.base_url="http://example.test/v1"' "$ARGV_FILE"
! grep -Eq 'model_context_window|127\.0\.0\.1' "$ARGV_FILE"
printf '%s\n' '{"api_key":"secret-test-key","codex_base_url":"http://example.test/v1","models":{"m":{"max_output_tokens":true}}}' > "$profile"
agent-codex proxy --provider p prompt >"$T/out" 2>"$T/err" && exit 1 || result=$?
[[ "$result" == 2 ]]
grep -q 'provider p: invalid models entry' "$T/err"
! grep -q 'secret-test-key' "$ARGV_FILE" "$T/out" "$T/err"
echo 'ok wrapper limits, cleanup and validation'
