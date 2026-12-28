#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Verify output: failing tests named with a log path, timeouts labelled, capped workers judged by Verify, parallel lines in one hostlock hold.
. "$(dirname "$0")/chain-lib.sh"
vbrief() { { printf '## Verify\n\n'; [[ -z ${1:-} ]] || printf '%s\n\n' "$1"; printf '```sh\n'; cat; printf '```\n'; } > brief.md; }
nogrep() { ! grep "$@"; }
if case_wanted 'verify fail names the failing test and log path'; then
reset_case; export VERIFY_RETRY_MIN=0
vbrief <<'B'
for i in $(seq 1 30); do echo "ok $i"; done; echo "not ok 31 - sample test"; echo "not ok 32 - second"; echo "not ok 33 - third"; echo "not ok 34 - fourth"; echo "not ok 35 - fifth"; for i in $(seq 1 30); do echo "ok more $i"; done; exit 1
B
run_chain
name='Verify FAIL: chain.md names the failing test line and the log path; the log keeps the full output'
check grep -q 'Failing tests' build/logs/task.chain.md; check grep -q 'not ok 31 - sample test' build/logs/task.chain.md; check grep -q 'NEEDS-PM: verify failed: .*not ok 31 - sample test.*build/logs/task.verify.log' build/logs/task.chain.md
check grep -q 'NEEDS-PM: verify failed: .*not ok 35 - fifth.*build/logs/task.verify.log' build/logs/task.chain.md
check grep -q '^ok 1$' build/logs/task.verify.log; check grep -q 'ok more 30' build/logs/task.verify.log
fi
if case_wanted 'verify timeout labelled'; then
reset_case; export AGENT_CHAIN_VERIFY_SECONDS=1 VERIFY_RETRY_MIN=0
vbrief <<'B'
sleep 30
B
run_chain
name='Verify timeout: "Verify TIMEOUT <cmd> after N min", state verify timeout, not a test failure'
check grep -q 'Verify TIMEOUT sleep 30 after' build/logs/task.chain.md; check grep -q 'State: NEEDS-PM: verify timeout' build/logs/task.chain.md; check nogrep -q 'Verify FAIL' build/logs/task.chain.md
reset_case; vbrief <<'B'
no_such_command_xyz
B
run_chain
name='Verify env failure: command not found is labelled, state verify env'
check grep -q 'Verify ENV: no_such_command_xyz' build/logs/task.chain.md; check grep -q 'State: NEEDS-PM: verify env' build/logs/task.chain.md
fi
if case_wanted 'cap exit with edits goes to verify'; then
reset_case; printf 'echo edited >> tracked\n' > "$T/hook.sh"; export CODER_FAIL=124 CODER_HOOK="$T/hook.sh"
vbrief <<'B'
cat tracked >/dev/null
B
run_chain
name='worker cap exit (124): a changed tree continues to Verify, an unchanged tree stays a failure'
check grep -q 'Verify PASS: cat tracked' build/logs/task.chain.md; check nogrep -q 'State: NEEDS-PM: coder exit' build/logs/task.chain.md
unset CODER_HOOK
reset_case; export CODER_FAIL=124
vbrief <<'B'
cat tracked >/dev/null
B
run_chain
name='worker cap exit (124): a changed tree continues to Verify, an unchanged tree stays a failure'
check grep -q 'State: NEEDS-PM: coder exit 124' build/logs/task.chain.md; check nogrep -q 'Verify PASS' build/logs/task.chain.md
fi
if case_wanted 'fix worker cap exit goes to verify'; then
reset_case; export VERIFY_RETRY_MIN=0 REVIEW_VERDICT=FIX FIX_PATH=tracked ROUTE_EXIT=124 STATUS_EXIT=1
vbrief <<'B'
cat tracked >/dev/null
B
run_chain; unset REVIEW_VERDICT FIX_PATH ROUTE_EXIT STATUS_EXIT
name='fix worker cap exit (124) with a changed tree goes to Verify, not fix failed'
check nogrep -q 'State: NEEDS-PM: fix failed' build/logs/task.chain.md; check nogrep -q 'State: NEEDS-PM: route failed' build/logs/task.chain.md
check grep -q 'Worker hit its cap (exit 124) with a changed tree' build/logs/task.chain.log; check test "$(grep -c '^Verify PASS: cat tracked' build/logs/task.chain.log)" -ge 2
fi
par_lines() { vbrief "${1:-}" <<'B'
touch "$T/a.start"; for i in $(seq 100); do test -e "$T/c.start" && break; sleep 0.1; done; test -e "$T/c.start"; echo A
echo "FAIL: line b"; exit 1
touch "$T/c.start"; for i in $(seq 100); do test -e "$T/a.start" && break; sleep 0.1; done; test -e "$T/a.start"; echo C
echo D >> "$T/ranD"
B
}
if case_wanted 'parallel verify reports in brief order'; then
reset_case; export VERIFY_RETRY_MIN=0; rm -f "$T/a.start" "$T/c.start" "$T/ranD"; par_lines; run_chain
name='parallel Verify: lines overlap, results in brief order, the failing line stops later starts only after running lines finish'
check grep -qF 'Verify PASS: touch "$T/a.start"' build/logs/task.chain.md
check grep -qF 'Verify PASS: touch "$T/c.start"' build/logs/task.chain.md
l=build/logs/task.chain.log; a=$(grep -nF 'Verify PASS: touch "$T/a.start"' $l | cut -d: -f1); b=$(grep -n '^Verify FAIL: echo' $l | cut -d: -f1); c=$(grep -nF 'Verify PASS: touch "$T/c.start"' $l | cut -d: -f1)
check test "$a" -lt "$b" -a "$b" -lt "$c"
check test ! -e "$T/ranD"; check grep -q 'State: NEEDS-PM: verify failed: echo "FAIL: line b"' build/logs/task.chain.md
fi
if case_wanted 'verify-serial yes honoured'; then
reset_case; export VERIFY_RETRY_MIN=0; rm -f "$T/s1" "$T/s2"
vbrief 'Verify-serial: yes' <<'B'
touch "$T/s1"; for i in $(seq 20); do test -e "$T/s2" && break; sleep 0.1; done; rm "$T/s1"
for i in $(seq 20); do test -e "$T/s1" && break; sleep 0.1; done; s=$(test -e "$T/s1" && echo y); touch "$T/s2"; test -z "$s"
B
run_chain
name='Verify-serial: yes keeps brief order, one line at a time; without it the lines overlap'
check test "$code" -eq 0; check grep -qF 'Verify PASS: for i in $(seq 20); do test -e "$T/s1"' build/logs/task.chain.md
reset_case; export VERIFY_RETRY_MIN=0; rm -f "$T/s1" "$T/s2"
vbrief <<'B'
touch "$T/s1"; for i in $(seq 20); do test -e "$T/s2" && break; sleep 0.1; done; rm "$T/s1"
for i in $(seq 20); do test -e "$T/s1" && break; sleep 0.1; done; s=$(test -e "$T/s1" && echo y); touch "$T/s2"; test -z "$s"
B
run_chain
check test "$code" -ne 0
rm -f "$T/s1" "$T/s2"
fi
if case_wanted 'verify retry only for short failing lines'; then
reset_case; rm -f "$T/ranR"; export VERIFY_RETRY_MIN=0
vbrief <<'B'
echo run >> "$T/ranR"; exit 1
B
run_chain
name='a failing line over verify.retry_max_minutes is not retried; a short failing line is retried once'
check test "$(wc -l < "$T/ranR")" -eq 1
reset_case; rm -f "$T/ranR"
vbrief <<'B'
echo run >> "$T/ranR"; exit 1
B
run_chain
check test "$(wc -l < "$T/ranR")" -eq 2
fi
if case_wanted 'fix prompt carries the failing verify lines'; then
reset_case; export VERIFY_RETRY_MIN=0 REVIEW_VERDICT=FIX FIX_PATH=tracked
printf 'not ok 7 - earlier failure\n' > build/logs/task.verify-fail.txt
vbrief <<'B'
cat tracked >/dev/null
B
run_chain; unset REVIEW_VERDICT FIX_PATH
name='fix-round prompt names the failing test lines of the earlier Verify failure and the log path'
check grep -q 'not ok 7 - earlier failure' build/logs/task.fix.prompt; check grep -q 'build/logs/task.verify.log' build/logs/task.fix.prompt
rm -f build/logs/task.verify-fail.txt
fi
if case_wanted 'verify-fail file keeps every failing line'; then
reset_case; export VERIFY_RETRY_MIN=0
vbrief <<'B'
echo "not ok 1 - first"; printf 'FAIL: second'; exit 1
echo "not ok 3 - third"; exit 1
B
run_chain
name='verify-fail.txt keeps the failing lines of every failing parallel line, also without a trailing newline'
check grep -q 'not ok 1 - first' build/logs/task.verify-fail.txt; check grep -q 'FAIL: second' build/logs/task.verify-fail.txt; check grep -q 'not ok 3 - third' build/logs/task.verify-fail.txt
rm -f build/logs/task.verify-fail.txt
fi
if case_wanted 'verify logs refuse symlinks'; then
reset_case; export VERIFY_RETRY_MIN=0; rm -f "$T/sym-ran"
vbrief <<'B'
echo ran > "$T/sym-ran"; echo "not ok 1 - sym"; exit 1
B
echo keep > "$T/victim"; rm -f build/logs/task.verify.log build/logs/task.verify-fail.txt
ln -s "$T/victim" build/logs/task.verify.log; ln -s "$T/victim" build/logs/task.verify-fail.txt
run_chain
name='verify logs refuse symlinks: planted log and verify-fail symlinks and symlinked build/logs are not followed; targets untouched'
check test "$(cat "$T/victim")" = keep; check test ! -e "$T/sym-ran"
rm -f build/logs/task.verify.log build/logs/task.verify-fail.txt
reset_case; rm -f "$T/sym-ran"; mv build/logs "$T/reallogs"; mkdir "$T/logsdir"; ln -s "$T/logsdir" build/logs
run_chain
check test -z "$(ls "$T/logsdir" | grep verify)"; check test ! -e "$T/sym-ran"
rm -f build/logs; mv "$T/reallogs" build/logs
fi
if case_wanted 'verify uses worktree agent-kit and installed agent-kit keeps one tree'; then
reset_case
mkdir -p bin lib agentkit/cli agentkit/gate
cp "$SOURCE/bin/agent-kit" bin/agent-kit
cp "$SOURCE/lib/python.sh" lib/python.sh
cp "$SOURCE/agentkit/__init__.py" agentkit/__init__.py
cp "$SOURCE/agentkit/cli/__init__.py" agentkit/cli/__init__.py
cp "$SOURCE/agentkit/gate/__init__.py" agentkit/gate/__init__.py
cp "$SOURCE/agentkit/gate/readability.py" agentkit/gate/readability.py
chmod +x bin/agent-kit
python3 - "$SOURCE" <<'PYWORKTREE'
import pathlib, sys
source = pathlib.Path(sys.argv[1])
config = (source / "lib" / "config.py").read_text()
for name in ("load_full", "load"):
    old = f"def {name}(root: str, mode: str, strict: bool = False)"
    new = f"def {name}(root: str, mode: str, strict: bool = False, probe: bool = False)"
    assert old in config, old
    config = config.replace(old, new, 1)
pathlib.Path("lib/config.py").write_text(config)
static = (source / "agentkit" / "cli" / "static_check.py").read_text()
old = 'values = cfg.load(root, mode, strict=opts["full"])'
new = 'values = cfg.load(root, mode, strict=opts["full"], probe=True)'
assert old in static, old
pathlib.Path("agentkit/cli/static_check.py").write_text(static.replace(old, new, 1))
PYWORKTREE
printf '[repo]\nstatic = "none"\n' > .agent-kit.toml
"$OLD_BIN/agent-kit" static --full >"$T/installed-kit.out" 2>&1; installed_status=$?
name='installed agent-kit imports agentkit and lib from its own release, not the worktree in cwd'
check test "$installed_status" -eq 0
check grep -q '^static: disabled' "$T/installed-kit.out"
vbrief <<'B'
test "$(command -v agent-kit)" = "$T/repo/bin/agent-kit"
agent-kit static --full
B
run_chain
name='Verify puts the agent-kit checkout worktree bin first on PATH and uses its lib and agentkit together'
check test "$code" -eq 0
check grep -q '^Verify PASS: test "$(command -v agent-kit)" =' build/logs/task.chain.md
check grep -q '^Verify PASS: agent-kit static --full' build/logs/task.chain.md
rm -rf bin lib agentkit .agent-kit.toml
fi
suite_done
