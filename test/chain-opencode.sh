#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# agent-chain cases on opencode, verify (see test/chain-lib.sh for the shared fixture)
. "$(dirname "$0")/chain-lib.sh"
if case_wanted 'chain opencode fix'; then
reset_case; oc_models; REVIEWER=opencode REVIEW_VERDICT=FIX; export REVIEW_VERDICT; run_chain; name='chain opencode fix'; check test "$code" -eq 0; check contains "$T/routed" 'a:1 — fix one'; check contains build/logs/task.chain.md 'READY (1 fix round)'
fi
if case_wanted 'chain opencode resume'; then
reset_case; oc_models; REVIEWER=opencode REVIEW_VERDICT=none RESUME_VERDICT=PASS; export REVIEW_VERDICT RESUME_VERDICT; run_chain; name='chain opencode resume'; check test "$code" -eq 0; check resume_ok agent-opencode
fi
if case_wanted 'chain opencode no session'; then
reset_case; oc_models; REVIEWER=opencode REVIEW_NO_SESSION=1; export REVIEW_NO_SESSION; run_chain; name='chain opencode no session'; check test "$code" -eq 6; check count_is agent-opencode 1; check contains build/logs/task.chain.md 'no reviewer verdict'
fi
if case_wanted 'chain opencode effort refused'; then
reset_case; oc_models; REVIEWER=opencode; EXTRA=(--review-effort high); run_chain; name='chain opencode effort refused'; check test "$code" -eq 2; check test ! -s "$T/calls"; EXTRA=()
fi
if case_wanted 'chain opencode model refused'; then
reset_case; oc_models; REVIEWER=opencode:x; run_chain; name='chain opencode model refused'; check test "$code" -eq 2; check test ! -s "$T/calls"
fi
if case_wanted 'chain opencode named reviewer launches picked model'; then
reset_case; AGENT_KIT_MODELS="$T/opencode-go.toml" REVIEWER=opencode:opencode-go run_chain
name='chain opencode named reviewer launches picked model'; check test "$code" -eq 0; check argv_ok 1 agent-opencode task-review --model opencode-go/deepseek-v4.1-flash --role review --minutes 75; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'chain opencode named reviewer diff file'; then
reset_case; echo modified >> tracked; AGENT_KIT_MODELS="$T/opencode-go.toml" "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode:opencode-go -- agent-qwen task prompt >/dev/null 2>&1; code=$?
name='chain opencode named reviewer diff file'; check test "$code" -eq 0; check count_is agent-opencode 1; check contains build/logs/task-review.diff 'initialmodified'; check contains "$T/review-1.argv" 'do not run git'
fi
if case_wanted 'chain opencode reviewer prompt honours review.shell true'; then
reset_case; echo modified >> tracked; REVIEW_SHELL=true AGENT_KIT_MODELS="$T/opencode-go.toml" "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode:opencode-go -- agent-qwen task prompt >/dev/null 2>&1; code=$?
name='chain opencode reviewer prompt honours review.shell true'; check test "$code" -eq 0; check contains "$T/review-1.argv" 'may run git read commands'; check not_contains "$T/review-1.argv" 'do not run git'
fi
if case_wanted 'chain opencode unknown key lists valid keys'; then
reset_case; AGENT_KIT_MODELS="$T/opencode-go.toml" "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode:no-such-key -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?
name='chain opencode unknown key lists valid keys'; check test "$code" -eq 2; check contains "$T/stderr" 'opencode:no-such-key'; check contains "$T/stderr" "no-such-key"; check contains "$T/stderr" 'valid keys'; check contains "$T/stderr" 'opencode-go'; check test ! -s "$T/calls"
fi
if case_wanted 'chain opencode paused refused'; then
reset_case; REVIEWER=opencode; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer "$REVIEWER" -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; name='chain opencode paused refused'; check test "$code" -eq 2; check contains "$T/stderr" 'opencode-deploy is not active'; check test ! -s "$T/calls"
fi
if case_wanted 'opencode coder reaches review'; then
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder reaches review'; check test "$code" -eq 0; check count_is agent-opencode 1; check count_is agent-deepseek 1; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'opencode coder requires coding role'; then
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder requires coding role'; check test "$code" -eq 2; check test ! -s "$T/calls"; check contains "$T/stderr" 'agent-opencode coder requires --role coding'
fi
if case_wanted 'opencode coder rejects review role'; then
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role review 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder rejects review role'; check test "$code" -eq 2; check test ! -s "$T/calls"; check contains "$T/stderr" 'agent-opencode coder requires --role coding'
fi
if case_wanted 'opencode coder accepts opencode reviewer'; then
reset_case; oc_models; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode -- agent-opencode task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder accepts opencode reviewer'; check test "$code" -eq 0; check count_is agent-opencode 2; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'opencode coder fix minutes 60'; then
reset_case; oc_models; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer opencode -- agent-opencode task --role coding 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
name='opencode coder fix minutes 60'; check test "$code" -eq 0; check grep -q $'^agent-route\ttask\t.*\t--minutes\t60$' "$T/calls"; check contains build/logs/task.chain.md 'READY (1 fix round)'
fi
if case_wanted 'opencode-free coder resolves opencode-free pool'; then
reset_case; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role coding --model opencode/deepseek-v4.1-flash-free 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
opencode_free_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/task.json")
name='opencode-free coder resolves opencode-free pool'; check test "$code" -eq 0; check test "$opencode_free_pool" = "opencode-free"; check grep -q $'^agent-opencode\ttask\t--role\tcoding\t--model\topencode/deepseek-v4.1-flash-free\tprompt$' "$T/calls"; check contains build/logs/task.chain.md 'State: READY'
fi
if case_wanted 'opencode-free coder fix round routes with 60m cap'; then
reset_case; REVIEW_VERDICT=FIX; export REVIEW_VERDICT; "$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role coding --model opencode/deepseek-v4.1-flash-free 'prompt' >"$T/stdout" 2>"$T/stderr"; code=$?
opencode_free_fix_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/task.json")
name='opencode-free coder fix round routes with 60m cap'; check test "$code" -eq 0; check test "$opencode_free_fix_pool" = "opencode-free"; check grep -q $'^agent-route\ttask\t.*\t--minutes\t60$' "$T/calls"; check contains build/logs/task.chain.md 'READY (1 fix round)'
fi
if case_wanted 'opencode-free resumed coder resolves opencode-free pool'; then
reset_case; mkdir -p "$AGENT_RUNS_DIR"; printf '{"cwd":"%s","model":"opencode/deepseek-v4.1-flash-free","provider":"opencode"}\n' "$T/repo" > "$AGENT_RUNS_DIR/task.run.json"
"$SOURCE/bin/agent-chain" task --brief brief.md --reviewer deepseek -- agent-opencode task --role coding --resume last 'continue' >"$T/stdout" 2>"$T/stderr"; code=$?
opencode_free_resume_pool=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pool") or "")' "$AGENT_RUNS_DIR/chains/task.json")
name='opencode-free resumed coder resolves opencode-free pool'; check test "$code" -eq 0; check test "$opencode_free_resume_pool" = "opencode-free"
rm -f "$AGENT_RUNS_DIR/task.run.json"
fi
if case_wanted 'chain opencode missing row refused'; then
# Installed layout with a registry predating the opencode row.
reset_case; AGENT_KIT_LIB="$T/old-install/lib" "$T/old-install/bin/agent-chain" task --brief brief.md --reviewer opencode -- agent-agy task prompt >"$T/stdout" 2>"$T/stderr"; code=$?; name='chain opencode missing row refused'; check test "$code" -eq 2; check contains "$T/stderr" 'opencode-deploy is missing'; check test ! -s "$T/calls"
fi
if case_wanted 'chain bullet verify'; then
# Workspace task state points at a separate repository and a base unlike config's main.
reset_case; REVIEWER=deepseek; printf '## Verify\n- `echo one > "$T/bullet-one"`\n- echo two > "$T/bullet-two"\n' > brief.md; run_chain
name='chain bullet verify'; check test "$code" -eq 0; check test -f "$T/bullet-one"; check test -f "$T/bullet-two"
printf '## Verify\n- false\n' > brief.md; run_chain; check test "$code" -eq 6; check contains build/logs/task.chain.md 'verify failed: false'
fi
if case_wanted 'chain verify error names check'; then
reset_case; printf 'no section\n' > brief.md; run_err; name='chain verify error names check'; check test "$code" -eq 2; check contains "$T/stderr" 'brief has no ## Verify section'
printf '## Verify\ntext\n' > brief.md; run_err; check test "$code" -eq 2; check contains "$T/stderr" '## Verify has no sh block or bullet commands'
fi
if case_wanted 'chain verify cwd'; then
reset_case; mkdir -p subdir; printf '## Verify\n  Verify cwd: subdir\n- pwd -P > "$T/cwd"\n' > brief.md; run_chain; name='chain verify cwd'; check test "$code" -eq 0; check test "$(cat "$T/cwd")" = "$(cd "$T/repo/subdir" && pwd -P)"
ln -s "$T" outside-link
for invalid in ../bad subdir/../.. /tmp missing outside-link; do printf '## Verify\nVerify cwd: %s\n- true\n' "$invalid" > brief.md; run_err; check test "$code" -eq 2; check contains "$T/stderr" "Verify cwd must be a relative existing directory: $invalid"; done
fi
suite_done
