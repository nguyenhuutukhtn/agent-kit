#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Produces one fake-worker chain run and prints the runs dir listing; sourced fixture is test/pipeline-lib.sh.
# Usage: bash test/contract-case.sh <out-dir>   (copies the run.json / pipeline.json files to <out-dir>)
export AGENT_KIT_JAIL=off
set -uo pipefail
OUT=${1:?out dir}
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"
reset_repo
cat > "$T/brief-s.md" <<'MD'
# S1 — Small task
Size: S · Owns: `app.txt`

## Output
- Add greeting output
- Pass verification check

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Add greeting output — implemented in app.txt:1\n- Pass verification check — verified by true exit 0\n'
"$SOURCE/bin/agent-chain" S1 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy S1 --model gemini-4-hydrogen-high prompt >"$T/s1.out" 2>"$T/s1.err" || { cat "$T/s1.err" >&2; exit 1; }
mkdir -p "$OUT"
cp "$AGENT_RUNS_DIR"/chains/S1.pipeline.json "$OUT"/ || exit 1
# run.json of a finished worker run (fake worker: a plain command under agent-run)
AGENT_RUN_RECORD_EXTRA='{"attached":false}' "$SOURCE/bin/agent-run" CT -- bash -c 'echo hi' >/dev/null 2>&1 || exit 1
cp "$AGENT_RUNS_DIR"/CT.run.json "$OUT"/ || exit 1
