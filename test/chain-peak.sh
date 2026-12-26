#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on providers, peak, ready (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'chain-providers down fresh retry'; then
reset_case; provider_env
python3 "$SOURCE/lib/provider.py" mark-down --name default --reason 'http 5xx repeated'
export REVIEW_VERDICT=none
run_chain
name='chain-providers down fresh retry'; check test "$code" -eq 6; check count_is agent-deepseek 2; check not_contains "$T/calls" '--resume'; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (provider down)'
fi
if case_wanted 'chain-providers codex resume passes providers | chain-providers codex down after resume fresh retry PASS | chain-providers codex down after resume fresh retry none'; then
reset_case; provider_env codex; rm -f "$AGENT_KIT_CACHE/provider-health.json"; REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain
name='chain-providers codex resume passes providers'; check test "$code" -eq 0; check resume_ok agent-codex providers; check contains build/logs/task.chain.md 'State: READY'
for retry_verdict in PASS none; do
    reset_case; provider_env codex; rm -f "$AGENT_KIT_CACHE/provider-health.json"
    REVIEW_VERDICT=none RESUME_VERDICT=none DOWN_ON_RESUME=1 FRESH_RETRY_VERDICT=$retry_verdict
    export REVIEW_VERDICT RESUME_VERDICT DOWN_ON_RESUME FRESH_RETRY_VERDICT; run_chain
    name="chain-providers codex down after resume fresh retry $retry_verdict"; check count_is agent-codex 3; check contains build/logs/task.chain.log 'Reviewer provider default down after resume; retrying fresh'
    if [[ $retry_verdict == PASS ]]; then check test "$code" -eq 0; check contains build/logs/task.chain.md 'State: READY'; else check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (provider down)'; fi
done
fi
if case_wanted 'chain-providers codex down fresh retry'; then
reset_case; provider_env codex; rm -f "$AGENT_KIT_CACHE/provider-health.json"; python3 "$SOURCE/lib/provider.py" mark-down --name default --reason timeout
REVIEW_VERDICT=none; export REVIEW_VERDICT; run_chain
name='chain-providers codex down fresh retry'; check test "$code" -eq 6; check count_is agent-codex 2; check not_contains "$T/calls" '--resume'; check contains build/logs/task.chain.md 'NEEDS-PM: no reviewer verdict (provider down)'
unset REVIEWER
export AGENT_KIT_CACHE="$T/cache"
export AGENT_KIT_MODELS="$T/no-model-override.toml"
unset REVIEW_NO_SESSION
fi
if case_wanted 'peak refuses deepseek reviewer without allow-peak'; then
# AK-peak-review: DeepSeek review peak gate and --allow-peak.
reset_case
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" peak-deny --brief brief.md --reviewer deepseek -- agent-agy peak-deny prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='peak refuses deepseek reviewer without allow-peak'; check test "$code" -eq 2; check test "$(wc -l < "$T/stderr" | tr -d ' ')" -eq 1; check test "$(cat "$T/stderr")" = "$PEAK_MSG"; check test ! -s "$T/calls"; check test ! -e "$AGENT_RUNS_DIR/chains/peak-deny.json"
fi
if case_wanted 'peak accepts deepseek reviewer with allow-peak'; then
reset_case
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek --allow-peak -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='peak accepts deepseek reviewer with allow-peak'; check test "$code" -eq 0; check count_is agent-agy 1; check count_is agent-deepseek 1
fi
if case_wanted 'off-peak accepts deepseek reviewer without allow-peak'; then
reset_case
AGENT_KIT_NOW=2026-11-26T11:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='off-peak accepts deepseek reviewer without allow-peak'; check test "$code" -eq 0; check count_is agent-agy 1; check count_is agent-deepseek 1
fi
if case_wanted 'peak accepts codex reviewer without allow-peak'; then
reset_case
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:gpt-6-luna -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='peak accepts codex reviewer without allow-peak'; check test "$code" -eq 0; check count_is agent-agy 1; check count_is agent-codex 1
fi
if case_wanted 'peak ignores allow-peak on non-deepseek reviewer'; then
reset_case
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer codex:gpt-6-luna --allow-peak -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='peak ignores allow-peak on non-deepseek reviewer'; check test "$code" -eq 0; check count_is agent-agy 1; check count_is agent-codex 1
fi
if case_wanted 'replace-reviewer refuses deepseek in peak without allow-peak | replace-reviewer accepts deepseek in peak with allow-peak'; then
reset_case; run_chain; : > "$T/calls"
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek >"$T/stdout" 2>"$T/stderr"; swap_code=$?
name='replace-reviewer refuses deepseek in peak without allow-peak'; check test "$swap_code" -eq 2; check test "$(wc -l < "$T/stderr" | tr -d ' ')" -eq 1; check test "$(cat "$T/stderr")" = "$PEAK_MSG"; check test ! -s "$T/calls"
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer deepseek --allow-peak >"$T/stdout" 2>"$T/stderr"; swap_code=$?
name='replace-reviewer accepts deepseek in peak with allow-peak'; check test "$swap_code" -eq 0; check count_is agent-deepseek 1
fi
if case_wanted 'no-review rejects allow-peak'; then
reset_case; { printf 'Lane: quick\n'; cat brief.md; } > brief.quick; mv brief.quick brief.md
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --brief brief.md --no-review --allow-peak -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='no-review rejects allow-peak'; check test "$code" -eq 2; check test ! -s "$T/calls"
fi
if case_wanted 'detach accepts allow-peak before detach'; then
reset_case; rm -f "$AGENT_RUNS_DIR/chains/task.json"
AGENT_KIT_NOW=2026-11-26T07:00:00Z "$SOURCE/bin/agent-chain" task --allow-peak --detach --brief brief.md --reviewer deepseek -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='detach accepts allow-peak before detach'; check test "$code" -eq 0
"$SOURCE/bin/agent-chain" --wait task --new >/dev/null 2>&1; check test "$?" -eq 0

fi
if case_wanted 'agy Claude resume keeps authorization'; then
# Review input and replacement regressions.
reset_case; REVIEWER=agy:claude-sonnet-5-5-medium REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEWER REVIEW_VERDICT RESUME_VERDICT
run_chain; unset REVIEWER REVIEW_VERDICT RESUME_VERDICT
name='agy Claude resume keeps authorization'; check test "$code" -eq 0; check contains "$T/calls" $'--resume\tlast\t--minutes\t6\t--allow-claude'
fi
suite_done
