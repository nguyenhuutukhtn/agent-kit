#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -euo pipefail
SOURCE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/tokencap.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/repo/docs" "$T/home/sessions/2026/11/13" "$T/runs"
export CODEX_HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_RUN_TOKENCAP_INTERVAL=1 AGENT_KIT_NO_ADDENDUM=1
export PATH="$SOURCE/bin:$PATH"
cd "$T/repo"
git init -q
printf '[pm]\npm_dir = "docs"\n' > .agent-kit.toml
python3 - "$T/repo/docs/scorecard.jsonl" <<'PY'
import json,sys
runs=[{'model':'m','role':'coding','usage':{'miss':x*1000}} for x in (1,2,3,4,5,100)]
with open(sys.argv[1], 'w') as f: f.write(json.dumps({'runs':runs})+'\n')
PY
CAP="$SOURCE/lib/tokencap.py"
[[ $(python3 "$CAP" caps --scorecard docs/scorecard.jsonl --model m --role coding) == 'cap soft=10500 hard=21000 median=3500 runs=6' ]]
[[ $(python3 "$CAP" caps --scorecard missing --model m --role coding) == 'cap none runs=0' ]]
[[ $(python3 "$CAP" caps --scorecard docs/scorecard.jsonl --model m --role review) == 'cap none runs=0' ]]
head -c 0 /dev/null > empty
python3 - docs/scorecard.jsonl > four <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); r['runs']=r['runs'][:4]; print(json.dumps(r))
PY
[[ $(python3 "$CAP" caps --scorecard four --model m --role coding) == 'cap none runs=4' ]]
python3 - <<'PYTEST'
import json
with open('fractional','w') as f:
 print(json.dumps({'runs':[{'model':'m','role':'coding','usage':{'miss':x}} for x in (1,2,3,4,5,6)]}),file=f)
PYTEST
[[ $(python3 "$CAP" caps --scorecard fractional --model m --role coding) == 'cap soft=12 hard=24 median=4 runs=6' ]]
thread=01a1d580-b22c-7253-8e15-bc361327d276
export thread
rollout="$CODEX_HOME/sessions/2026/11/13/rollout-2026-11-13T22-22-25-$thread.jsonl"
export rollout
printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread" > log
cat > "$rollout" <<'JSON'
{"timestamp":"2026-11-13T17:10:46.114Z","ordinal":322,"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2242940,"cached_input_tokens":2201088,"cache_write_input_tokens":0,"output_tokens":7121,"reasoning_output_tokens":504,"total_tokens":2250061},"last_token_usage":{"input_tokens":52476,"cached_input_tokens":52224,"cache_write_input_tokens":0,"output_tokens":40,"reasoning_output_tokens":0,"total_tokens":52516},"model_context_window":475000},"rate_limits":{}}}
{"timestamp":"2026-11-13T17:11:46Z","type":"event_msg","payload":{"type":"token_count","info":null}}
{"timestamp":"2026-11-13T17:12:46Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2252940,"cached_input_tokens":2201088}}}}
JSON
since=$(python3 -c 'import datetime; print(datetime.datetime.fromisoformat("2026-11-13T17:11:00+00:00").timestamp())')
[[ $(python3 "$CAP" codex-live --log log --since "$since") == uncached=10000 ]]
python3 - "$CAP" <<'PYTEST'
import subprocess,sys
r=subprocess.run([sys.executable,sys.argv[1],'caps','--model','m','--role','coding'],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
assert r.returncode == 2
PYTEST
ln -s log symlink-log
[[ $(python3 "$CAP" codex-live --log symlink-log --since "$since") == uncached=unknown ]]
printf '{"id":"d","model":"m","role":"coding","usage":{"miss":22000}}\n' > registry
[[ $(python3 "$CAP" check --registry registry --scorecard docs/scorecard.jsonl) == 'tokencap: d uncached 22000 > hard 21000 (3x median 3500, m coding, 6 runs)' ]]
cat > "$T/worker" <<'WORKER'
#!/usr/bin/env bash
printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread"
python3 - "$rollout" <<'PY'
import datetime,json,sys
with open(sys.argv[1], 'w') as f:
 print(json.dumps({'timestamp':datetime.datetime.now(datetime.timezone.utc).isoformat(),'type':'event_msg','payload':{'type':'token_count','info':{'total_token_usage':{'input_tokens':30000,'cached_input_tokens':0}}}}),file=f)
PY
sleep 3
WORKER
chmod +x "$T/worker"
"$SOURCE/bin/agent-run" soft --launcher agent-codex --model m --role coding -- "$T/worker" > /dev/null
[[ $(grep -c 'token cap: .* > soft' build/logs/soft.pm) == 1 ]]
grep -q 'token cap hard reached (soft-only mode)' build/logs/soft.pm
[[ ! -e build/logs/soft.inbox ]]
printf '\n[caps]\ntoken_hard = \"bad\"\n' >> .agent-kit.toml
if python3 "$SOURCE/lib/config.py" caps.token_hard >/dev/null 2>&1; then exit 1; fi
python3 -c 'p=".agent-kit.toml"; s=open(p).read().replace("token_hard = \"bad\"","token_hard = true"); open(p,"w").write(s)' 
set +e
"$SOURCE/bin/agent-run" hard --launcher agent-codex --model m --role coding -- "$T/worker" > /dev/null
status=$?
set -e
[[ $status == 124 ]]
grep -q '^token cap:' build/logs/hard.killed
"$SOURCE/bin/agent-run" other --launcher agent-deepseek --model m --role coding -- "$T/worker" > /dev/null
[[ ! -e build/logs/other.killed ]]
grep -q 'worker exit 0$' build/logs/other.pm
! grep -q 'token cap' build/logs/other.pm
# A resumed run has a large old cumulative total; only the new delta counts.
cat > "$T/resume-worker" <<'WORKER'
#!/usr/bin/env bash
printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread"
python3 - "$rollout" <<'PYRESUME'
import datetime,json,sys
with open(sys.argv[1], 'a') as f:
 print(json.dumps({'timestamp':datetime.datetime.now(datetime.timezone.utc).isoformat(),'type':'event_msg','payload':{'type':'token_count','info':{'total_token_usage':{'input_tokens':1005000,'cached_input_tokens':0}}}}),file=f)
PYRESUME
sleep 3
WORKER
chmod +x "$T/resume-worker"
python3 - "$rollout" <<'PYRESUME'
import datetime,json,sys
with open(sys.argv[1], 'w') as f:
 print(json.dumps({'timestamp':(datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(seconds=10)).isoformat(),'type':'event_msg','payload':{'type':'token_count','info':{'total_token_usage':{'input_tokens':1000000,'cached_input_tokens':0}}}}),file=f)
PYRESUME
"$SOURCE/bin/agent-run" soft --append --launcher agent-codex --model m --role coding -- "$T/resume-worker" >/dev/null
[[ ! -e build/logs/soft.killed ]]
[[ $(grep -c 'token cap: .* > soft' build/logs/soft.pm) == 1 ]]
mkdir -p "$T/deep-bin" "$T/deep-home"
cat > "$T/deep-bin/deepcode" <<'WORKER'
#!/usr/bin/env bash
python3 - <<'PYWORKER'
import hashlib,json,os
root=os.getcwd()
directory=os.path.join(os.path.expanduser('~'),'.deepcode','projects',os.path.basename(root)+'-'+hashlib.sha256(root.encode()).hexdigest()[:16])
os.makedirs(directory,exist_ok=True)
# The wrapper accepts a session file only when it carries the run's footer (issue #114).
with open(os.path.join(directory,'fake-session.jsonl'),'w') as f: f.write('agent-ask ds --inbox\n')
entry={'id':'fake-session','usage':{'prompt_tokens':30000,'prompt_tokens_details':{'cached_tokens':0},'completion_tokens':0},'usagePerModel':{'m':{'total_reqs':1}}}
with open(os.path.join(directory,'sessions-index.json'),'w') as f: json.dump({'entries':[entry]},f)
PYWORKER
WORKER
chmod +x "$T/deep-bin/deepcode"
HOME="$T/deep-home" PATH="$T/deep-bin:$PATH" "$SOURCE/bin/agent-deepseek" ds --model m --role coding prompt > "$T/deep.out" 2> "$T/deep.err"
grep -q 'tokencap: ds uncached 30000 > hard 21000' "$T/deep.err"
grep -q 'tokencap: ds uncached 30000 > hard 21000' build/logs/ds.pm
printf 'tokencap tests passed\n'
