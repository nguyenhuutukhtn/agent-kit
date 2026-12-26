#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline tester smoke pre-step and header discovery
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# ==============================================================================
# 21. Tester smoke pre-step: missing acceptance script or ref -> test held (harness:), review still runs,
#     no tester FAIL / no fix round; complete harness runs tester normally
# ==============================================================================
reset_repo
cat > "$T/brief-smoke.md" <<'MD'
# SMK1 — Smoke harness test
Size: M · Owns: `app.txt`

## Acceptance
- Run `bash test/accept.sh` and assert exit 0

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Implement feature in app.txt — updated app.txt:1\n'
"$SOURCE/bin/agent-chain" SMK1 --brief "$T/brief-smoke.md" --reviewer deepseek -- agent-agy SMK1 prompt >"$T/smk1.out" 2>"$T/smk1.err"
smk1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMK1.pipeline.json" <<'PY' && smk1_ok=1 || smk1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['fix_rounds'] == 0, p
assert s['test']['status'] == 'held', s['test']
assert (s['test'].get('question') or '').startswith('harness:'), s['test']
assert 'test/accept.sh' in (s['test'].get('question') or ''), s['test']
assert s['review']['status'] == 'pass', s['review']
PY
ok "Tester smoke: missing acceptance script -> test held (harness:), review still runs, 0 fix rounds" "$([[ $smk1_rc -eq 6 && $smk1_ok -eq 1 && ! -f "$T/test-count.SMK1" && -f "$T/review-count.SMK1" ]] && echo 1 || echo 0)"

# Missing origin/main ref -> test held (harness:), review still runs (against local main), 0 fix rounds
reset_repo
mkdir -p test
printf '#!/usr/bin/env bash\nexit 0\n' > test/accept.sh
git update-ref -d refs/remotes/origin/main
export FAKE_CODER_REPORT='- Implement feature in app.txt — updated app.txt:1\n'
"$SOURCE/bin/agent-chain" SMK2 --brief "$T/brief-smoke.md" --reviewer deepseek -- agent-agy SMK2 prompt >"$T/smk2.out" 2>"$T/smk2.err"
smk2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMK2.pipeline.json" <<'PY' && smk2_ok=1 || smk2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['fix_rounds'] == 0, p
assert s['test']['status'] == 'held', s['test']
assert (s['test'].get('question') or '').startswith('harness:'), s['test']
assert 'refs/remotes/origin/main' in (s['test'].get('question') or ''), s['test']
assert s['review']['status'] == 'pass', s['review']
PY
ok "Tester smoke: missing ref -> test held (harness:), review still runs, 0 fix rounds" "$([[ $smk2_rc -eq 6 && $smk2_ok -eq 1 && ! -f "$T/test-count.SMK2" && -f "$T/review-count.SMK2" ]] && echo 1 || echo 0)"

# Complete harness -> tester runs normally and chain reaches READY
git update-ref refs/remotes/origin/main refs/heads/main
"$SOURCE/bin/agent-chain" SMK3 --brief "$T/brief-smoke.md" --reviewer deepseek -- agent-agy SMK3 prompt >"$T/smk3.out" 2>"$T/smk3.err"
smk3_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMK3.pipeline.json" <<'PY' && smk3_ok=1 || smk3_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['status'] == 'pass' and s['review']['status'] == 'pass', (s['test'], s['review'])
PY
ok "Tester smoke: complete harness -> tester runs normally -> READY" "$([[ $smk3_rc -eq 0 && $smk3_ok -eq 1 && -f "$T/test-count.SMK3" ]] && echo 1 || echo 0)"

# ==============================================================================
# 25. Tester smoke: checks harness stubs/commands beyond agent-task and checks scripts only in worktree
# ==============================================================================
reset_repo
mkdir -p test
printf '#!/usr/bin/env bash\nexit 0\n' > test/accept.sh
cat > "$T/brief-smoke-stub.md" <<'MD'
# SMKSTUB — Harness stub requirement test
Size: M · Stubs: missing-harness-stub · Owns: `app.txt`

## Acceptance
- Run `bash test/accept.sh` using `test/stubs/fake-svc`

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Implement feature in app.txt — updated app.txt:1\n'
"$SOURCE/bin/agent-chain" SMKSTUB --brief "$T/brief-smoke-stub.md" --reviewer deepseek -- agent-agy SMKSTUB prompt >"$T/smkstub.out" 2>"$T/smkstub.err"
smkstub_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMKSTUB.pipeline.json" <<'PY' && smkstub_ok=1 || smkstub_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['fix_rounds'] == 0, p
assert s['test']['status'] == 'held', s['test']
q = s['test'].get('question') or ''
assert q.startswith('harness:') and ('fake-svc' in q or 'missing-harness-stub' in q), s['test']
assert s['review']['status'] == 'pass', s['review']
PY
ok "Tester smoke: missing acceptance harness stub/command -> test held (harness:), 0 fix rounds" "$([[ $smkstub_rc -eq 6 && $smkstub_ok -eq 1 && ! -f "$T/test-count.SMKSTUB" ]] && echo 1 || echo 0)"

# Worktree vs root: script present only in root must NOT let smoke pass when absent in tester's worktree
git worktree add -q -b task/SMKWT "$T/wt-smk" HEAD
rm -f "$T/wt-smk/test/accept.sh"
python3 - "$SOURCE/lib" "$T/brief-smoke.md" "$T/wt-smk" "$T/repo" <<'PY' && smkwt_ok=1 || smkwt_ok=0
import os, sys
sys.path.insert(0, sys.argv[1])
import pipeline
brief, wt, root = sys.argv[2], sys.argv[3], sys.argv[4]
assert os.path.isfile(os.path.join(root, 'test/accept.sh'))
assert not os.path.isfile(os.path.join(wt, 'test/accept.sh'))
ok_smoke, reason = pipeline.tester_smoke(brief, wt, 'main', root=root)
assert not ok_smoke, (ok_smoke, reason)
assert reason.startswith('harness:') and 'test/accept.sh' in reason, reason
PY
git worktree remove --force "$T/wt-smk" >/dev/null 2>&1 || true
ok "Tester smoke: acceptance script only in root (absent in tester worktree) fails smoke with harness:" "$smkwt_ok"

# ==============================================================================
# 27. Tester smoke: agent-task required only when needed; full-script command/stub inspection (>30 lines)
# ==============================================================================
reset_repo
mkdir -p test "$T/no-agent-task-bin"
# Minimal PATH without agent-task (only standard system bins)
NO_AT_PATH="/usr/bin:/bin"
cat > test/plain-accept.sh <<'SH'
#!/usr/bin/env bash
my_helper() { true; }
my_helper
cat > "$T/fake-self-stub" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
exit 0
SH
chmod +x test/plain-accept.sh
cat > "$T/brief-no-at.md" <<'MD'
# SMKNAT — Smoke without agent-task
Size: M · Owns: `app.txt`

## Acceptance
- Run `bash test/plain-accept.sh` and assert exit 0

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
PATH="$NO_AT_PATH" python3 - "$SOURCE/lib" "$T/brief-no-at.md" "$T/repo" <<'PY' && smk_noat_ok=1 || smk_noat_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
ok_smoke, reason = pipeline.tester_smoke(sys.argv[2], sys.argv[3], 'main', root=sys.argv[3])
assert ok_smoke, (ok_smoke, reason)
PY
ok "Tester smoke passes without agent-task on PATH when harness does not require it" "$smk_noat_ok"

# Script requiring a stub/command AFTER line 30 (e.g. line 45) must fail smoke with harness:
python3 - "$T/repo/test/late-req.sh" <<'PY'
import sys
lines = ["#!/usr/bin/env bash"] + [f"# padding line {i}" for i in range(1, 42)]
lines.append("agent-task check ID")
lines.append("test/stubs/late-stub arg")
with open(sys.argv[1], "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
PY
chmod +x "$T/repo/test/late-req.sh"
cat > "$T/brief-late-req.md" <<'MD'
# SMKLATE — Late script requirement
Size: M · Owns: `app.txt`

## Acceptance
- Run `bash test/late-req.sh` and assert exit 0

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
PATH="$NO_AT_PATH" python3 - "$SOURCE/lib" "$T/brief-late-req.md" "$T/repo" <<'PY' && smk_late_ok=1 || smk_late_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
ok_smoke, reason = pipeline.tester_smoke(sys.argv[2], sys.argv[3], 'main', root=sys.argv[3])
assert not ok_smoke, (ok_smoke, reason)
assert reason.startswith('harness:') and ('late-stub' in reason or 'agent-task' in reason), reason
PY
ok "Tester smoke catches required stub/command appearing after line 30 in acceptance script" "$smk_late_ok"

# Commands in conditional branches are optional; only unconditional commands are mandatory
cat > test/conditional-accept.sh <<'SH'
#!/usr/bin/env bash
if command -v optional-harness-tool-does-not-exist >/dev/null 2>&1; then
    optional-harness-tool-does-not-exist --version
fi
case "${OPTIONAL_MODE:-none}" in
    opt) optional-case-tool-does-not-exist --run ;;
esac
exit 0
SH
chmod +x test/conditional-accept.sh
cat > "$T/brief-conditional.md" <<'MD'
# SMKCOND — Conditional harness dependency
Size: M · Owns: `app.txt`

## Acceptance
- Run `bash test/conditional-accept.sh` and assert exit 0

## Output
- Implement feature in app.txt

## Verify
```sh
true
```
MD
PATH="$NO_AT_PATH" python3 - "$SOURCE/lib" "$T/brief-conditional.md" "$T/repo" <<'PY' && smk_cond_ok=1 || smk_cond_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import pipeline
ok_smoke, reason = pipeline.tester_smoke(sys.argv[2], sys.argv[3], 'main', root=sys.argv[3])
assert ok_smoke, (ok_smoke, reason)
cmds, _ = pipeline._extract_shell_commands(
    "if command -v optional_tool; then optional_tool --version; fi\nunconditional-tool\n"
)
assert "optional_tool" not in cmds and "unconditional-tool" in cmds, cmds
PY
ok "Tester smoke ignores conditional-branch commands but still requires unconditional dependencies" "$smk_cond_ok"

# ==============================================================================
# 28. Tester smoke: --smoke flag on full chain launch + Tester: header script discovery
# ==============================================================================
reset_repo
cat > "$T/brief-tester-hdr.md" <<'MD'
# SMKTST — Tester header smoke
Size: M · Owns: `app.txt` · Tester: TST-SMKTST

## Acceptance
- Implement feature

## Output
- Implement feature

## Verify
```sh
true
```
MD
export FAKE_CODER_REPORT='- Implement feature — updated app.txt:1\n'
"$SOURCE/bin/agent-chain" SMKTST --brief "$T/brief-tester-hdr.md" --smoke --reviewer deepseek -- agent-agy SMKTST prompt >"$T/smktst1.out" 2>"$T/smktst1.err"
smktst1_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMKTST.pipeline.json" <<'PY' && smktst1_ok=1 || smktst1_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['fix_rounds'] == 0, p
assert s['test']['status'] == 'held', s['test']
assert (s['test'].get('question') or '').startswith('harness:'), s['test']
assert s['review']['status'] == 'pass', s['review']
PY
mkdir -p test
printf '#!/usr/bin/env bash\nexit 0\n' > test/SMKTST-acceptance.sh
chmod +x test/SMKTST-acceptance.sh
"$SOURCE/bin/agent-chain" SMKTST --brief "$T/brief-tester-hdr.md" --smoke --reviewer deepseek -- agent-agy SMKTST prompt >"$T/smktst2.out" 2>"$T/smktst2.err"
smktst2_rc=$?
python3 - "$AGENT_RUNS_DIR/chains/SMKTST.pipeline.json" <<'PY' && smktst2_ok=1 || smktst2_ok=0
import json, sys
p = json.load(open(sys.argv[1]))
s = {x['name']: x for x in p['stages']}
assert p['state'] == 'READY', p
assert s['test']['status'] == 'pass' and s['review']['status'] == 'pass', (s['test'], s['review'])
PY
ok "Full chain launch accepts --smoke and checks Tester: acceptance script (missing -> held, present -> READY)" "$([[ $smktst1_rc -eq 6 && $smktst1_ok -eq 1 && $smktst2_rc -eq 0 && $smktst2_ok -eq 1 ]] && echo 1 || echo 0)"


printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
