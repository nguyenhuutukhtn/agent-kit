#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
export AGENT_AGY_NO_MODEL_CHECK=1
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_MODELS="$T/override.toml"
export AGENT_AGY_ACCOUNTS_DIR="$T/accounts"
export AGENT_KIT_LIB="$HERE/lib"  # resume paths read lib/config.py; the fake HOME has no installed lib
mkdir -p "$HOME" "$AGENT_RUNS_DIR/tmp" "$AGENT_AGY_ACCOUNTS_DIR" "$T/bin"
mkdir -m 700 -p "$HOME/.config/agent-kit/providers"
printf '{"api_key":"fake","codex_base_url":"https://example.test","model":"gpt-6-luna"}\n' >"$HOME/.config/agent-kit/providers/luna-relay.json"
chmod 600 "$HOME/.config/agent-kit/providers/luna-relay.json"
export PATH="$T/bin:$HERE/bin:$PATH"
cat >"$T/bin/agent-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$ARGV_FILE"
while (($#)); do
    # Only path values: agent-qwen's `-o stream-json` is an output format, not a file.
    if [[ "$1" == -o && $# -ge 2 && "$2" == */* ]]; then : >"$2"; fi
    shift
done
exit 0
EOF
chmod +x "$T/bin/agent-run"
export ARGV_FILE="$T/argv"
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
has() { grep -Fq "$1" "$ARGV_FILE"; }
ordered() { python3 - "$ARGV_FILE" <<'PY'
import sys
text = open(sys.argv[1], encoding='utf-8').read()
a = text.find('Append to the report after each Do item')
b = text.find('Check the PM inbox only by prefixing a command you already run')
print('yes' if a >= 0 and b > a else 'no')
PY
}
run_case() { rm -f "$ARGV_FILE"; "$@" >"$T/out" 2>"$T/err"; }

run_case agent-codex luna --provider luna-relay --model gpt-6-luna 'PROMPT'
ok 'codex luna-relay addendum' "$(ordered)" yes
ok 'codex filter footer' "$(has 'Large output (JSON, logs, long lists): filter it with a short python3 or jq command that prints only what you need; never read it raw.'; echo $?)" 0
ok 'codex pm-state footer' "$(has 'Do not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl.'; echo $?)" 0
ok 'codex reading-code footer' "$(has 'Reading code: locate with grep -n (or rg -n) first, then read at most about 150 lines per sed -n range; never cat a file over 16 KB.'; echo $?)" 0
ok 'codex reuse footer' "$(has 'Before writing new code, reuse what the repo, the standard library or the platform already provides; write the minimum the brief needs, never cutting validation, error handling or tests.'; echo $?)" 0
ok 'codex concise reasoning' "$(has 'model_reasoning_summary=concise'; echo $?)" 0
run_case agent-codex luna --model gpt-6-luna 'PROMPT'
ok 'codex luna subscription no addendum' "$(has 'Append to the report after each Do item'; echo $?)" 1
run_case agent-codex luna --resume abc --provider luna-relay --model gpt-6-luna 'PROMPT'
# The resume must reach agent-run (argv has the resume word), or the absence check proves nothing.
ok 'codex resume no addendum' "$(grep -qx resume "$ARGV_FILE" 2>/dev/null && ! has 'Append to the report after each Do item' && echo yes || echo no)" yes

run_case agent-deepseek ds --model deepseek-v4.1-flash --role review 'PROMPT'
ok 'deepseek review addendum' "$(has 'Write the findings and the PASS/FIX verdict by minute 8'; echo $?)" 0
ok 'deepseek filter footer' "$(has 'Large output (JSON, logs, long lists): filter it with a short python3 or jq command that prints only what you need; never read it raw.'; echo $?)" 0
ok 'deepseek pm-state footer' "$(has 'Do not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl.'; echo $?)" 0
ok 'deepseek reading-code footer' "$(has 'Reading code: locate with grep -n (or rg -n) first, then read at most about 150 lines per sed -n range; never cat a file over 16 KB.'; echo $?)" 0
ok 'deepseek reuse footer' "$(has 'Before writing new code, reuse what the repo, the standard library or the platform already provides; write the minimum the brief needs, never cutting validation, error handling or tests.'; echo $?)" 0
run_case agent-deepseek ds --model deepseek-v4.1-flash 'PROMPT'
ok 'deepseek non-review omits review addendum' "$(has 'Write the findings and the PASS/FIX verdict by minute 8'; echo $?)" 1
run_case agent-deepseek ds --resume session-123 --role review --model deepseek-v4.1-flash 'PROMPT'
ok 'deepseek resume no addendum' "$(grep -Fqx -- '-r' "$ARGV_FILE" 2>/dev/null && grep -Fq session-123 "$ARGV_FILE" && ! has 'Write the findings and the PASS/FIX verdict by minute 8' && echo yes || echo no)" yes

run_case agent-agy agy --auto-resume 0 'PROMPT'
ok 'agy default addendum' "$(grep -o 'Stay focused:' "$ARGV_FILE" | wc -l | tr -d ' ')" 1
ok 'agy filter footer' "$(has 'Large output (JSON, logs, long lists): filter it with a short python3 or jq command that prints only what you need; never read it raw.'; echo $?)" 0
ok 'agy pm-state footer' "$(has 'Do not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl.'; echo $?)" 0
ok 'agy reading-code footer' "$(has 'Reading code: locate with grep -n (or rg -n) first, then read at most about 150 lines per sed -n range; never cat a file over 16 KB.'; echo $?)" 0
ok 'agy reuse footer' "$(has 'Before writing new code, reuse what the repo, the standard library or the platform already provides; write the minimum the brief needs, never cutting validation, error handling or tests.'; echo $?)" 0
run_case agent-qwen qw 'PROMPT'
ok 'qwen footer 1' "$(has 'Do not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl.'; echo $?)" 0
ok 'qwen footer 2' "$(has 'Reading code: locate with grep -n (or rg -n) first, then read at most about 150 lines per sed -n range; never cat a file over 16 KB.'; echo $?)" 0
ok 'qwen footer 3' "$(has 'Before writing new code, reuse what the repo, the standard library or the platform already provides; write the minimum the brief needs, never cutting validation, error handling or tests.'; echo $?)" 0
# Installed launcher layout can contain an unrelated sibling lib directory; registry lookup must
# still use the configured agent-kit library so the default agy addendum is included.
. "$HERE/test/lib-installed.sh"
installed_layout_use
rm -f "$ARGV_FILE"
run_case env AGENT_KIT_LIB="$INST_LIB" AGENT_KIT_SHARE="$HERE" AGENT_KIT_MODELS="$HERE/share/models.toml" "$INST_BIN/agent-agy" agy --auto-resume 0 'PROMPT'
ok 'agy installed layout addendum' "$(grep -o 'Stay focused:' "$ARGV_FILE" | wc -l | tr -d ' ')" 1
run_case agent-agy agy --resume 12345678-1234-1234-1234-123456789abc --auto-resume 0 'PROMPT'
ok 'agy continued conversation no addendum' "$(grep -Fq -- '--conversation' "$ARGV_FILE" 2>/dev/null && grep -Fq '12345678-1234-1234-1234-123456789abc' "$ARGV_FILE" && ! has 'Stay focused:' && echo yes || echo no)" yes

cat >"$AGENT_KIT_MODELS" <<'EOF'
[model.luna-relay]
prompt_addendum = "OVERRIDE-MARK"
EOF
run_case agent-codex override --provider luna-relay --model gpt-6-luna 'PROMPT'
if has OVERRIDE-MARK && ! has 'Append to the report after each Do item'; then echo 'ok override replaces addendum'; else echo 'FAIL override replaces addendum'; FAIL=1; fi

rm -f "$AGENT_KIT_MODELS"
AGENT_KIT_NO_ADDENDUM=1 run_case agent-codex disabled --provider luna-relay --model gpt-6-luna 'PROMPT'
LUNA_LEN="$(python3 - "$HERE/share/models.toml" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]).resolve().parents[1] / 'lib'))
from models import load_registry
print(len(load_registry()['model.luna-relay']['prompt_addendum']))
PY
)"
ok 'no addendum env' "$(has 'Append to the report after each Do item'; echo $?)-$(grep -c 'agent-codex: addendum' "$T/err" || true)" '1-0'
run_case agent-codex stderr-line --provider luna-relay --model gpt-6-luna 'PROMPT'
ok 'codex addendum stderr line' "$(cat "$T/err")" "agent-codex: addendum luna-relay (${LUNA_LEN} chars)"
printf '[model.luna-relay]\nunknown_key = "bad"\n' >"$AGENT_KIT_MODELS"
run_case agent-codex unknown-key --provider luna-relay --model gpt-6-luna 'PROMPT'
ok 'unknown key override warns nothing in addendum' "$(test -f "$ARGV_FILE" && echo yes)-$(grep -c 'registry addendum skipped:' "$T/err" || true)-$(grep -c 'unknown key' "$T/err" || true)" 'yes-0-0'
ok 'unknown key override keeps addendum' "$(has 'Append to the report after each Do item'; echo $?)" 0
exit "$FAIL"
