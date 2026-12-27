#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Review severity: only BLOCK findings start a fix round; SHOULD/NOTE are follow-ups; diverging rounds stop (see test/chain-lib.sh)
. "$(dirname "$0")/chain-lib.sh"
seq_set() { rm -rf "$T/seq"; mkdir -p "$T/seq"; local i=1; for f in "$@"; do printf '%b' "$f" > "$T/seq/$i"; i=$((i+1)); done; export REVIEW_SEQ="$T/seq"; }
pr_body() { bash -c 'lib=$1; shift; source "$lib/task-common.sh"; pr_short_body "$@"' _ "$SOURCE/lib" brief.md brief.md task "$T/repo" main repo /dev/null build/logs/task.chain.md none; }
growing_coder() { printf 'for i in 1 2 3 4 5 6 7 8 9 10; do echo coder$i >> tracked; done\n' > "$T/coder-hook.sh"; export CODER_HOOK="$T/coder-hook.sh"; }
if case_wanted 'severity should-only passes'; then
reset_case; seq_set 'a:1 — SHOULD: tidy helper\nb:2 — NOTE: pre-existing nit\nVERDICT: FIX\n'; run_chain
name='severity SHOULD-only review passes without a fix round'; check test "$code" -eq 0; check count_is agent-route 0; check contains build/logs/task.chain.md 'State: READY'
check contains build/logs/task.chain.md 'Follow-ups (not blocking):'; check contains build/logs/task.chain.md '- a:1 — SHOULD: tidy helper'
body=$(pr_body); name='severity PR body lists follow-ups'; check test -n "$body"; check grep -Fq '## Follow-ups (not blocking)' <<<"$body"; check grep -Fq 'b:2 — NOTE: pre-existing nit' <<<"$body"
fi
if case_wanted 'severity level prefix should'; then
reset_case; seq_set 'a:1 — LEVEL: SHOULD: tidy helper\n**VERDICT: FIX**\n'; run_chain
name='severity LEVEL: SHOULD: with bold VERDICT: FIX passes without a fix round'; check test "$code" -eq 0; check count_is agent-route 0; check contains build/logs/task.chain.md 'State: READY'
check contains build/logs/task.chain.md '- a:1 — SHOULD: tidy helper'
fi
if case_wanted 'severity em dash note level'; then
reset_case; seq_set 'a:1 — LEVEL: NOTE — reword helper\nb:2 — LEVEL: SHOULD - clarify name\n**VERDICT: FIX**\n'; run_chain
name='severity em dash and hyphen level separators stay follow-ups, not BLOCK'; check test "$code" -eq 0; check count_is agent-route 0; check contains build/logs/task.chain.md 'State: READY'
check contains build/logs/task.chain.md '- a:1 — NOTE: reword helper'; check contains build/logs/task.chain.md '- b:2 — SHOULD: clarify name'
fi
if case_wanted 'severity bold block backtick'; then
reset_case; seq_set '`a:1` — **BLOCK**: wrong result\n`VERDICT: FIX`\n' '`VERDICT: PASS`\n'; run_chain
name='severity bold BLOCK and backticked VERDICT: FIX start a fix round; backticked PASS ends it'; check test "$code" -eq 0; check count_is agent-route 1; check contains "$T/routed" 'a:1 — wrong result'; check contains build/logs/task.chain.md 'State: READY (1 fix round)'
fi
if case_wanted 'severity block fix round'; then
reset_case; seq_set 'a:1 — BLOCK: wrong result\nb:2 — SHOULD: tidy helper\nVERDICT: FIX\n' 'VERDICT: PASS\n'; run_chain
name='severity BLOCK starts a fix round with only BLOCKs'; check test "$code" -eq 0; check count_is agent-route 1; check contains "$T/routed" 'a:1 — wrong result'; check not_contains "$T/routed" 'tidy helper'; check contains build/logs/task.chain.md 'State: READY (1 fix round)'; check contains build/logs/task.chain.md '- b:2 — SHOULD: tidy helper'
fi
if case_wanted 'severity cap spent'; then
reset_case; seq_set 'a:1 — BLOCK: wrong result\nVERDICT: FIX\n' 'c:3 — BLOCK: new problem\nVERDICT: FIX\n'; run_chain
name='severity new BLOCK on re-review counts toward the cap'; check test "$code" -eq 6; check count_is agent-route 1; check contains build/logs/task.chain.md 'State: NEEDS-PM: BLOCK after 1 fix rounds'
check contains build/logs/task.chain.md '| finding | level | round first seen |'; check contains build/logs/task.chain.md '| c:3 — new problem | BLOCK | 1 |'
fi
if case_wanted 'severity unlevelled'; then
reset_case; seq_set 'a:1 — fix one\nVERDICT: FIX\n' 'VERDICT: PASS\n'; run_chain
name='severity unlevelled output is all BLOCK'; check test "$code" -eq 0; check count_is agent-route 1; check contains "$T/routed" 'a:1 — fix one'; check contains build/logs/task.chain.md 'unlevelled findings treated as all BLOCK'
fi
if case_wanted 'severity diff growth'; then
reset_case; growing_coder; MAX_FIX_ROUNDS=2 FIX_PATH=tracked FIX_LINES=40; export MAX_FIX_ROUNDS FIX_PATH FIX_LINES
seq_set 'a:1 — BLOCK: one\nb:2 — BLOCK: two\nVERDICT: FIX\n' 'a:1 — BLOCK: one\nVERDICT: FIX\n'; run_chain; unset FIX_LINES
name='severity diff growth over the threshold is diverging'; check test "$code" -eq 6; check count_is agent-route 1; check contains build/logs/task.chain.md 'State: NEEDS-PM: fix rounds diverging'; check contains build/logs/task.chain.md '| round | diff lines | BLOCK count | findings by file |'
fi
if case_wanted 'severity block count'; then
reset_case; growing_coder; MAX_FIX_ROUNDS=2 FIX_PATH=tracked; export MAX_FIX_ROUNDS FIX_PATH
seq_set 'a:1 — BLOCK: one\nVERDICT: FIX\n' 'b:2 — BLOCK: other\nVERDICT: FIX\n'; run_chain
name='severity BLOCK count not dropping is diverging'; check test "$code" -eq 6; check count_is agent-route 1; check contains build/logs/task.chain.md 'State: NEEDS-PM: fix rounds diverging'; check contains build/logs/task.chain.md '| 1 |'
fi
if case_wanted 'severity design with PASS'; then
reset_case; seq_set 'DESIGN: which API?\nVERDICT: PASS\n'; run_chain
name='severity DESIGN finding with VERDICT: PASS still stops'; check test "$code" -eq 6; check contains build/logs/task.chain.md 'NEEDS-PM: design finding'
fi
if case_wanted 'severity replace keeps history'; then
reset_case; seq_set 'a:1 — BLOCK: wrong result\nb:2 — SHOULD: tidy helper\nVERDICT: FIX\n' 'c:3 — BLOCK: new problem\nVERDICT: FIX\n' 'VERDICT: PASS\n'; run_chain
"$SOURCE/bin/agent-chain" --replace-reviewer task --reviewer minimax >/dev/null 2>&1
name='severity follow-ups survive --replace-reviewer'; check contains build/logs/task.chain.md '- b:2 — SHOULD: tidy helper'
fi
suite_done
