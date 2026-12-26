#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Pipeline quality gate growth, errors and strict verdicts
export AGENT_KIT_JAIL=off
set -uo pipefail
source "$(cd "$(dirname "$0")" && pwd)/pipeline-lib.sh"

# Q11. Tier 1 judges growth: pre-existing long files/functions/duplicates do not BLOCK; added ones do
qg_dir="$T/qg"; rm -rf "$qg_dir"; mkdir -p "$qg_dir"
python3 - "$SOURCE/lib" "$qg_dir" <<'PYQ11' && q11_ok=1 || q11_ok=0
import os, subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
wt = sys.argv[2]
def git(*a): subprocess.run(["git", "-C", wt, *a], check=True, capture_output=True)
def put(path, text):
    with open(os.path.join(wt, path), "w") as f: f.write(text)
git("init", "-q", "-b", "main"); git("config", "user.email", "t@t"); git("config", "user.name", "t")
put(".agent-kit.toml", '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nmax_file_lines = 20\nmax_function_lines = 10\nduplicate_lines = 4\nliteral_count = 100\n')
put("big.py", "".join(f"x{i} = {i}\n" for i in range(30)))
put("fn.py", "def long_one():\n" + "".join(f"    a{i} = {i}\n" for i in range(14)))
dup = "".join(f"dup line {i}\n" for i in range(4))
put("d.py", dup + "pad = 1\n" + dup)
git("add", "-A"); git("commit", "-qm", "base")
# touch pre-existing offenders without crossing a limit newly
put("big.py", "".join(f"x{i} = {i}\n" for i in range(30)) + "extra = 1\n")
put("fn.py", "def long_one():\n" + "".join(f"    a{i} = {i}\n" for i in range(14)) + "    tail = 1\n")
put("d.py", dup + "pad = 1\n" + dup + "more = 1\n")
res = quality.tier1_findings(wt, wt)["findings"]
blocks = [f for f in res if f["level"] == "BLOCK"]
assert not blocks, blocks
shoulds = {(f["path"]) for f in res if f["level"] == "SHOULD"}
assert {"big.py", "fn.py"} <= shoulds, res
# new offenders still BLOCK: new long file, new long function, newly added duplicate block
put("new.py", "".join(f"y{i} = {i}\n" for i in range(25)))
put("d2.py", "pad = 1\n" + dup + "other = 2\n" + dup)
res = quality.tier1_findings(wt, wt)["findings"]
blocks = {(f["path"]) for f in res if f["level"] == "BLOCK"}
assert {"new.py", "d2.py"} <= blocks and "d.py" not in blocks and "big.py" not in blocks, res
PYQ11
ok "tier 1 judges growth: pre-existing long file/function/duplicate not BLOCK, new ones BLOCK" "$q11_ok"

# Q12. One shared finding-line parser: bullets/backticks stripped, level filter, CLI used by the PR body
python3 - "$SOURCE/lib" <<'PYQ12' && q12_ok=1 || q12_ok=0
import subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
text = "- `a/b.py:3` — SHOULD: x\n1. c.py:4 — BLOCK: y\nnoise\nd.py:5 — NOTE: z\n"
assert quality.finding_lines(text, "SHOULD") == ["a/b.py:3 — SHOULD: x"], quality.finding_lines(text, "SHOULD")
assert len(quality.finding_lines(text)) == 3
out = subprocess.run([sys.executable, sys.argv[1] + "/quality.py", "findings", "BLOCK"], input=text, capture_output=True, text=True).stdout
assert out == "c.py:4 — BLOCK: y\n", out
PYQ12
ok "shared quality finding-line parser (finding_lines + findings subcommand)" "$q12_ok"
unset q11_ok q12_ok

# Q13. Growth allowance for already-over-limit files/functions: within = SHOULD, beyond = BLOCK, same-named functions kept apart
qa_dir="$T/qa"; rm -rf "$qa_dir"; mkdir -p "$qa_dir"
python3 - "$SOURCE/lib" "$qa_dir" <<'PYQ13' && q13_ok=1 || q13_ok=0
import os, subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
wt = sys.argv[2]
def git(*a): subprocess.run(["git", "-C", wt, *a], check=True, capture_output=True)
def put(path, text):
    with open(os.path.join(wt, path), "w") as f: f.write(text)
def fn(name, n): return f"def {name}():\n" + "".join(f"    a{i} = {i}\n" for i in range(n - 1))
git("init", "-q", "-b", "main"); git("config", "user.email", "t@t"); git("config", "user.name", "t")
put(".agent-kit.toml", '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nmax_file_lines = 20\nmax_function_lines = 10\nmax_growth_lines = 5\nmax_growth_percent = 10\nduplicate_lines = 50\nliteral_count = 100\n')
put("big.py", "".join(f"x{i} = {i}\n" for i in range(100)))
put("fn.py", fn("long_one", 50))
put("same.py", fn("dup", 50) + fn("dup", 5))
git("add", "-A"); git("commit", "-qm", "base")
def levels():
    out = {}
    for f in quality.tier1_findings(wt, wt)["findings"]: out.setdefault(f["path"], set()).add(f["level"])
    return out
# allowance = max(5, 10%) = 10 for 100-line file, 5 for 50-line function
put("big.py", "".join(f"x{i} = {i}\n" for i in range(110)))
put("fn.py", fn("long_one", 55))
assert levels() == {"big.py": {"SHOULD"}, "fn.py": {"SHOULD"}}, levels()
put("big.py", "".join(f"x{i} = {i}\n" for i in range(111)))
put("fn.py", fn("long_one", 56))
assert levels() == {"big.py": {"BLOCK"}, "fn.py": {"BLOCK"}}, levels()
# no growth is ignored
put("big.py", "".join(f"x{i} = {i}\n" for i in range(100)))
put("fn.py", fn("long_one", 50))
assert levels() == {}, levels()
# same-named functions: growing the short one past the limit is a BLOCK (new offender), not judged against the long one
put("same.py", fn("dup", 50) + fn("dup", 30))
assert levels() == {"same.py": {"BLOCK"}}, levels()
PYQ13
ok "tier 1 growth allowance: within max(lines, percent) SHOULD, beyond BLOCK (file and function), same-named functions kept apart" "$q13_ok"
unset q13_ok

qb_dir="$T/qb"; rm -rf "$qb_dir"; mkdir -p "$qb_dir"
python3 - "$SOURCE/lib" "$qb_dir" <<'PYQ14' && q14_ok=1 || q14_ok=0
import os, subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
wt = sys.argv[2]
def git(*a): subprocess.run(["git", "-C", wt, *a], check=True, capture_output=True)
def put(path, text):
    with open(os.path.join(wt, path), "w") as f: f.write(text)
def lines(n): return "".join(f"x{i} = {i}\n" for i in range(n))
def fn(name, n): return f"def {name}():\n" + "".join(f"    a{i} = {i}\n" for i in range(n - 1))
def levels():
    out = {}
    for f in quality.tier1_findings(wt, wt)["findings"]: out.setdefault(f["path"], set()).add(f["level"])
    return out
git("init", "-q", "-b", "main"); git("config", "user.email", "t@t"); git("config", "user.name", "t")
cfg = '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nmax_file_lines = 20\nmax_function_lines = 10\nmax_growth_lines = 0\nmax_growth_percent = 5\nduplicate_lines = 50\nliteral_count = 100\n'
put(".agent-kit.toml", cfg)
put("big.py", lines(100))
git("add", "-A"); git("commit", "-qm", "base")
# new file over the limit with no base copy is BLOCK
put("new.py", lines(30))
assert levels() == {"new.py": {"BLOCK"}}, levels()
os.remove(os.path.join(wt, "new.py"))
# percent branch wins and is non-integer: 5% of 101 = 5.05 -> 106 grows by 5 (SHOULD), 107 by 6 (BLOCK)
git("rm", "-q", "big.py"); put("big.py", lines(101)); git("add", "-A"); git("commit", "-qm", "b101")
put("big.py", lines(106))
assert levels() == {"big.py": {"SHOULD"}}, levels()
put("big.py", lines(107))
assert levels() == {"big.py": {"BLOCK"}}, levels()
# 0/0 means no growth allowed: any growth is BLOCK
put(".agent-kit.toml", cfg.replace("max_growth_percent = 5", "max_growth_percent = 0"))
put("big.py", lines(102))
assert levels() == {"big.py": {"BLOCK"}}, levels()
# missing base commit is an error, never size 0 (the gate must not fail open)
orig = quality.base_commit
quality.base_commit = lambda wt, b: None
try:
    put("untracked.py", lines(30))
    try:
        quality.tier1_findings(wt, wt)
        raise AssertionError("missing base must raise")
    except ValueError:
        pass
finally:
    quality.base_commit = orig
PYQ14
ok "tier 1: new file over limit BLOCK, percent branch non-integer (5% of 101), 0/0 growth, missing base errors" "$q14_ok"
unset q14_ok
cfgd="$T/cfgzero"; rm -rf "$cfgd"; mkdir -p "$cfgd/ok" "$cfgd/bad" "$cfgd/neg"
printf '[quality]\nmax_growth_lines = 0\nmax_growth_percent = 0\n' > "$cfgd/ok/.agent-kit.toml"
printf '[quality]\nmax_file_lines = 0\n' > "$cfgd/bad/.agent-kit.toml"
printf '[quality]\nmax_growth_lines = -1\n' > "$cfgd/neg/.agent-kit.toml"
python3 - "$SOURCE/lib" "$cfgd" <<'PYQ15' && q15_ok=1 || q15_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import config
d = sys.argv[2]
v = config.load(d + "/ok", "repo")
assert v["quality.max_growth_lines"] == 0 and v["quality.max_growth_percent"] == 0, v
for name in ("bad", "neg"):
    try: config.load(d + "/" + name, "repo")
    except config.ConfigError: pass
    else: raise AssertionError(name)
PYQ15
ok "quality.max_growth_lines/percent accept 0; other quality ints and negatives rejected" "$q15_ok"
unset q15_ok

# Q16-Q19. Quality gate must not fail open: base, errors, strict verdict, duplicates from unchanged files
qg_repo() { # builds $T/qg: main (base.txt) and dev (+30 lines) with HEAD on dev plus an uncommitted change
    rm -rf "$T/qg"; mkdir -p "$T/qg"
    git -C "$T/qg" init -q -b main
    git -C "$T/qg" config user.email t@t; git -C "$T/qg" config user.name t
    printf 'a\nb\n' > "$T/qg/base.txt"
    printf 'l1 = 1\nl2 = 2\nl3 = 3\nl4 = 4\nl5 = 5\n' > "$T/qg/old.py"
    printf '[repo]\nbase_branch = "main"\n\n[quality]\nenabled = true\nduplicate_lines = 4\n' > "$T/qg/.agent-kit.toml"
    git -C "$T/qg" add -A; git -C "$T/qg" commit -qm base
    git -C "$T/qg" checkout -qb dev
    seq 1 30 > "$T/qg/dev.txt"
    git -C "$T/qg" add -A; git -C "$T/qg" commit -qm dev
    printf 'x\ny\nz\n' > "$T/qg/new.txt"
}
reset_repo
qg_repo
q16_main=$(python3 "$SOURCE/lib/quality.py" diff-lines "$T/qg" "$T/qg" main 2>/dev/null)
q16_dev=$(python3 "$SOURCE/lib/quality.py" diff-lines "$T/qg" "$T/qg" dev 2>/dev/null)
q16_t1=$(python3 "$SOURCE/lib/quality.py" tier1 "$T/qg" "$T/qg" dev 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["changed_lines"])')
ok "quality gate: diff-lines and tier1 measure against the passed chain base, not repo.base_branch" "$([[ $q16_main == 33 && $q16_dev == 3 && $q16_t1 == 3 ]] && echo 1 || echo 0)"

q17_ok=1
for sub in diff-lines tier1; do
    out=$(python3 "$SOURCE/lib/quality.py" "$sub" "$T/qg" "$T/qg" no-such-base 2>"$T/q17.err"); rc=$?
    [[ $rc -ne 0 && -z $out ]] && grep -q 'no-such-base' "$T/q17.err" || q17_ok=0
done
ok "quality gate: unresolvable base errors out naming the cause instead of reporting 0 changed lines" "$q17_ok"
python3 - "$SOURCE/lib" "$T/qg" <<'PYQ17B' && q17b_ok=1 || q17b_ok=0
import subprocess, sys
sys.path.insert(0, sys.argv[1])
import quality
real = quality.git
def failing(wt, *args):
    if args and args[0] == "diff":
        return subprocess.CompletedProcess(args, 128, "", "fatal: bad diff")
    return real(wt, *args)
quality.git = failing
for call in (lambda: quality.changed_line_count(sys.argv[2], "main", []), lambda: quality.tier1_findings(sys.argv[2], sys.argv[2], "main")):
    try:
        call()
        raise AssertionError("failed git diff must raise")
    except ValueError as exc:
        assert "git diff failed" in str(exc), exc
PYQ17B
ok "quality gate: failed git diff raises with the cause instead of counting 0" "$q17b_ok"

# Chain behaviour: a bad base on rerun and an incomplete reviewer answer both end in NEEDS-PM, never PASS
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=NOIMPACT
"$SOURCE/bin/agent-chain" Q20 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q20 prompt >"$T/q20.out" 2>"$T/q20.err"
q20_sum=$(cat build/logs/Q20.chain.md 2>/dev/null || true)
q20_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q20.pipeline.json")
unset FAKE_QUALITY_VERDICT
"$SOURCE/bin/agent-chain" --rerun Q20 --from join >"$T/q20b.out" 2>&1
q20b_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q20.pipeline.json")
ok "quality review without Impact ends NEEDS-PM, and --rerun --from join keeps it NEEDS-PM" "$([[ $q20_state == NEEDS-PM* && $q20b_state == NEEDS-PM* ]] && echo 1 || echo 0)"

q_low_threshold_repo
"$SOURCE/bin/agent-chain" Q21 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q21 prompt >"$T/q21.out" 2>&1
python3 - "$AGENT_RUNS_DIR/chains/Q21.entry" <<'PYQ21E' 2>/dev/null || true
import json, sys
d = json.load(open(sys.argv[1])); d["base_branch"] = "no-such-base"; json.dump(d, open(sys.argv[1], "w"))
PYQ21E
"$SOURCE/bin/agent-chain" --rerun Q21 --from quality >"$T/q21b.out" 2>&1
q21_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q21.pipeline.json")
q21_edge=$(python3 -c 'import json,sys; print({x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}["quality"].get("edge"))' "$AGENT_RUNS_DIR/chains/Q21.pipeline.json")
[[ -n ${DEBUG_Q21:-} ]] && { echo "STATE=$q21_state EDGE=$q21_edge"; tail -5 "$T/q21b.out"; ls "$AGENT_RUNS_DIR/chains" | grep Q21; }
ok "rerun with an unresolvable base ends NEEDS-PM at quality (edge quality-error), not skipped" "$([[ $q21_state == NEEDS-PM* && $q21_edge == quality-error ]] && echo 1 || echo 0)"

# A valid VERDICT: FIX without BLOCK findings is FIX, never PASS (ends NEEDS-PM: FIX without precise findings)
q_low_threshold_repo
export FAKE_QUALITY_VERDICT=FIXONLY
"$SOURCE/bin/agent-chain" Q22 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q22 prompt >"$T/q22.out" 2>&1
unset FAKE_QUALITY_VERDICT
q22_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q22.pipeline.json")
q22_quality=$(python3 -c 'import json,sys; print({x["name"]:x for x in json.load(open(sys.argv[1]))["stages"]}["quality"]["status"])' "$AGENT_RUNS_DIR/chains/Q22.pipeline.json")
ok "quality VERDICT: FIX with zero BLOCK findings is FIX (not PASS, chain not READY)" "$([[ $q22_state == NEEDS-PM* && $q22_quality == fail ]] && echo 1 || echo 0)"

# Rerun from join with a required quality review whose output is gone is an error, never skipped
q_low_threshold_repo
"$SOURCE/bin/agent-chain" Q23 --brief "$T/brief-s.md" --reviewer deepseek -- agent-agy Q23 prompt >"$T/q23.out" 2>&1
q23_first=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q23.pipeline.json")
rm -f build/logs/Q23-quality.out
"$SOURCE/bin/agent-chain" --rerun Q23 --from join >"$T/q23b.out" 2>&1
q23_state=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$AGENT_RUNS_DIR/chains/Q23.pipeline.json")
ok "rerun from join with missing quality output after a passed quality stage ends NEEDS-PM, not skipped" "$([[ $q23_first == READY && $q23_state == NEEDS-PM* ]] && echo 1 || echo 0)"

python3 - "$SOURCE/lib" <<'PYQ18' && q18_ok=1 || q18_ok=0
import sys
sys.path.insert(0, sys.argv[1])
import quality
full = "src/a.py:1 — NOTE: fine\nImpact: none\nVERDICT: PASS\n"
assert quality.parse_quality_output(full)['verdict'] == 'PASS'
assert quality.parse_quality_output("Impact: none\nVERDICT: FIX\n")['verdict'] == 'FIX'
for bad in ("Impact: none\n", "VERDICT: PASS\n", "Impact: none\nVERDICT: PASS\ntrailing words\n",
            "src/a.py:1 — NOTE: only a finding\n", ""):
    assert quality.parse_quality_output(bad)['verdict'] == 'MISSING', bad
assert quality.parse_quality_output("a.py:1 — BLOCK: bad\n")['verdict'] == 'MISSING'
assert quality.parse_quality_output("a.py:1 — BLOCK: bad\nImpact: none\nVERDICT: FIX\n")['verdict'] == 'FIX'
usage = "usage: model=deepseek provider=deepseek requests=1 prompt=10 cached=0 hit=0.0% miss=10 output=5 reasoning=0\n"
assert quality.parse_quality_output("Impact: none\nVERDICT: PASS\n" + usage)['verdict'] == 'PASS'
assert quality.parse_quality_output("Impact: none\nVERDICT: FIX\n\n" + usage + "\n")['verdict'] == 'FIX'
assert quality.parse_quality_output("Impact: none\nVERDICT: PASS\n" + usage + "prose after verdict\n")['verdict'] == 'MISSING'
assert quality.parse_quality_output("Impact: none\n**VERDICT: PASS**\n")['verdict'] == 'PASS'
assert quality.parse_quality_output("Impact: none\n`VERDICT: FIX`\n")['verdict'] == 'FIX'
parsed = quality.parse_quality_output("Impact: none\na.py:1 — LEVEL: SHOULD: tidy\nVERDICT: PASS\n")
assert parsed['SHOULD'] == ['a.py:1 — SHOULD: tidy'] and not parsed['BLOCK'], parsed
PYQ18
ok "quality review: verdict before trailing usage line; PASS needs VERDICT and Impact, otherwise MISSING" "$q18_ok"

qg_repo
printf 'pre = 0\nl1 = 1\nl2 = 2\nl3 = 3\nl4 = 4\n' > "$T/qg/copy.py"
q19=$(python3 "$SOURCE/lib/quality.py" tier1 "$T/qg" "$T/qg" main 2>/dev/null | python3 -c 'import json,sys; print(" ".join(f["text"] for f in json.load(sys.stdin)["findings"]))')
ok "quality tier 1: block copied from an unchanged repo file is flagged" "$([[ $q19 == *"copy.py:2 — BLOCK: duplicated block"*"old.py:1"* ]] && echo 1 || echo 0)"

qg_repo
python3 -c "print('pre = 0'); print('\n'.join(f'l{i} = {i}' for i in range(1, 5))); print('#' * 1100000)" > "$T/qg/big.py"
git -C "$T/qg" add -A; git -C "$T/qg" commit -qm big
printf 'pre = 0\nl1 = 1\nl2 = 2\nl3 = 3\nl4 = 4\n' > "$T/qg/copy2.py"
q19b=$(python3 "$SOURCE/lib/quality.py" tier1 "$T/qg" "$T/qg" main 2>/dev/null | python3 -c 'import json,sys; print(" ".join(f["text"] for f in json.load(sys.stdin)["findings"]))')
ok "quality tier 1: block copied from an unchanged file over 1 MB is flagged" "$([[ $q19b == *"copy2.py"*"BLOCK: duplicated block"* ]] && echo 1 || echo 0)"



printf 'wall time: %ss\n' "$((SECONDS - SUITE_START))"
exit "$FAIL"
