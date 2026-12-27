#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Offline tests for `agent-kit static` using fake tool binaries on PATH.
export AGENT_KIT_JAIL=off
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/static-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok $1"; else echo "FAIL $1: got '$2', want '$3'"; FAIL=1; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then echo "ok $1"; else echo "FAIL $1: missing '$3' in: $2"; FAIL=1; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then echo "FAIL $1: unexpected '$3' in: $2"; FAIL=1; else echo "ok $1"; fi; }

# Fake tools log their args to $T/calls; FAKE_FAIL=<tool> makes it fail with findings.
mkdir -p "$T/fake"
for tool in shellcheck shfmt ruff basedpyright pyright lint-imports tsc eslint; do
    cat > "$T/fake/$tool" <<EOF
#!/usr/bin/env bash
echo "$tool \$*" >> "$T/calls"
if [[ ",\${FAKE_FAIL:-}," == *",$tool,"* ]]; then for i in \$(seq 1 60); do echo "$tool finding \$i"; done; exit 1; fi
exit 0
EOF
    chmod +x "$T/fake/$tool"
done
# PATH with only git/python/coreutils (no fake tools, no real linters) for the missing-tool cases.
mkdir -p "$T/bare"
for b in git python3 env bash cat dirname basename readlink mkdir date; do ln -s "$(command -v $b)" "$T/bare/$b"; done

R=$T/repo
mkdir -p "$R/sub"
git -C "$R" init -q -b main
git -C "$R" config user.email t@t; git -C "$R" config user.name t
echo 'echo a' > "$R/a.sh"; echo 'x = 1' > "$R/a.py"; echo 'let x' > "$R/a.ts"; echo 'doc' > "$R/README.md"
printf '#!/bin/bash\necho hi\n' > "$R/tool"; printf '#!/usr/bin/env python3\n' > "$R/pytool"
echo 'gone' > "$R/gone.sh"
git -C "$R" add -A; git -C "$R" commit -qm base
git -C "$R" checkout -qb work
echo 'echo b' >> "$R/a.sh"; echo 'y = 2' >> "$R/a.py"; echo 'let y' >> "$R/a.ts"; echo '# d' >> "$R/README.md"
echo 'echo new' > "$R/new.sh"; echo 'echo t' >> "$R/tool"; echo '# p' >> "$R/pytool"
git -C "$R" rm -q gone.sh; rm -f "$R/gone.sh"

run() { # run <path-prefix> args... ; sets OUT and RC
    local pp=$1; shift
    OUT=$(cd "$R" && PATH="$pp" AGENT_KIT_MODELS="$T/none" PYTHONPATH="$HERE" python3 -m agentkit.cli.static_check "$@" 2>&1); RC=$?
}
FP="$T/fake:$PATH"

: > "$T/calls"
run "$FP"
ok pass-rc "$RC" 0
has pass-shellcheck "$OUT" "static: shellcheck PASS (3 files"
has pass-ruff "$OUT" "static: ruff PASS (1 files"
has pass-basedpyright "$OUT" "static: basedpyright PASS (1 files"
has pass-shfmt "$OUT" "static: shfmt PASS (3 files"
has pass-ruff-format "$OUT" "static: ruff-format PASS (1 files"
hasnt pass-no-lint-imports "$OUT" "lint-imports"
hasnt no-ts-default "$OUT" "static: tsc"
calls=$(cat "$T/calls")
has route-sh "$calls" "a.sh"
has route-shebang "$calls" "tool"
has route-new "$calls" "new.sh"
hasnt deleted-skipped "$calls" "gone.sh"
hasnt md-ignored "$calls" "README.md"
hasnt py-not-in-shellcheck "$(grep '^shellcheck' "$T/calls")" "a.py"
hasnt sh-not-in-ruff "$(grep '^ruff' "$T/calls")" "a.sh"
has default-rcfile "$(grep '^shellcheck' "$T/calls")" "--rcfile"

FAKE_FAIL=ruff run "$FP"
ok fail-rc "$RC" 1
has fail-line "$OUT" "static: ruff FAIL"
has fail-findings "$OUT" "ruff finding 1"
hasnt fail-capped "$OUT" "ruff finding 50"
has fail-log "$OUT" "build/logs/static-ruff-"
log=$(sed -n 's/^static: full output: //p' <<<"$OUT" | head -1)
ok fail-log-full "$(grep -c finding "$log")" 60
has other-still-runs "$OUT" "static: basedpyright PASS"

run "$FP" --json
ok json-rc "$RC" 0
ok json-shape "$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(sorted(d[0]), [x["tool"] for x in d])' "$OUT")" "['files', 'findings_path', 'seconds', 'status', 'tool'] ['shellcheck', 'shfmt', 'ruff', 'ruff-format', 'basedpyright']"
FAKE_FAIL=basedpyright run "$FP" --json
ok json-fail-rc "$RC" 1
has json-fail-path "$OUT" "static-basedpyright-"

: > "$T/calls"
run "$FP" --files a.py
ok files-rc "$RC" 0
hasnt files-no-shell "$OUT" "shellcheck"
has files-ruff "$OUT" "static: ruff PASS (1 files"
run "$FP" --files nonexistent.py
ok files-missing-rc "$RC" 0
hasnt files-missing-none "$OUT" "static: ruff"

run "$FP" --full
has full-all "$OUT" "static: shellcheck PASS (3 files"

run "$T/bare"
ok missing-rc "$RC" 0
has missing-line "$OUT" "static: shellcheck skipped (not installed)"
has missing-ruff "$OUT" "static: ruff skipped (not installed)"
run "$T/bare" --require
ok require-flag-rc "$RC" 3
has require-flag-names "$OUT" "basedpyright, ruff, shellcheck, shfmt"
AGENT_STATIC_REQUIRE=1 run "$T/bare"
ok require-env-rc "$RC" 3
has require-env-names "$OUT" "basedpyright, ruff, shellcheck, shfmt"
printf '[static]\nrequire = true\n' > "$R/.agent-kit.toml"
run "$T/bare"
ok require-rc "$RC" 3
has require-names "$OUT" "basedpyright, ruff, shellcheck, shfmt"
printf '[repo]\nstatic = "none"\n' > "$R/.agent-kit.toml"
run "$FP"
ok disabled-rc "$RC" 0
ok disabled-out "$OUT" "static: disabled"
printf '[repo]\nstatic = "shell=shellcheck"\n' > "$R/.agent-kit.toml"
run "$FP"
hasnt custom-no-ruff "$OUT" "static: ruff"
has custom-shell "$OUT" "static: shellcheck PASS"
printf '[repo]\nstatic = "python=bogus"\n' > "$R/.agent-kit.toml"
run "$FP"
ok bad-tool-rc "$RC" 2
rm -f "$R/.agent-kit.toml"

# ts tools only when configured files exist
touch "$R/tsconfig.json"
run "$FP"
has ts-tsc "$OUT" "static: tsc PASS"
hasnt ts-no-eslint "$OUT" "static: eslint"
touch "$R/eslint.config.js"
run "$FP"
has ts-eslint "$OUT" "static: eslint PASS"

# repo config files win over shipped defaults
printf '[tool.ruff]\n' > "$R/pyproject.toml"
: > "$T/calls"; run "$FP"
hasnt repo-ruff-config "$(grep '^ruff' "$T/calls")" "--config"

# usage errors
run "$FP" --bogus
ok usage-rc "$RC" 2
run "$FP" --files
ok usage-files-rc "$RC" 2
run "$FP" --full --files a.py
ok usage-conflict-rc "$RC" 2
run "$FP" --base
ok usage-base-rc "$RC" 2

# unresolvable base: exit 2, never a silent pass; --files/--full need no base
run "$FP" --base nope-branch
ok bad-base-rc "$RC" 2
has bad-base-msg "$OUT" "static: cannot resolve base nope-branch"
run "$FP" --base nope-branch --files a.py
ok bad-base-files-rc "$RC" 0
has bad-base-files "$OUT" "static: ruff PASS (1 files"
run "$FP" --base nope-branch --full
ok bad-base-full-rc "$RC" 0

# workspace mode is not supported
W=$T/ws; mkdir -p "$W"; printf '[workspace]\nrepos = []\n' > "$W/.agent-kit.toml"
OUT=$(cd "$W" && PATH="$FP" AGENT_KIT_MODELS="$T/none" PYTHONPATH="$HERE" python3 -m agentkit.cli.static_check 2>&1); RC=$?
ok workspace-rc "$RC" 2
has workspace-msg "$OUT" "static: run inside a repository (workspace mode not supported yet)"

# CLI wiring + config key
ok cli "$(cd "$R" && PATH="$FP" AGENT_KIT_MODELS="$T/none" "$HERE/bin/agent-kit" static --files a.py | head -1 | cut -c1-26)" "static: ruff PASS (1 files"
ok config-key "$(cd "$R" && "$HERE/bin/agent-kit" config repo.static)" ""
ok config-require "$(cd "$R" && "$HERE/bin/agent-kit" config static.require)" "false"

# python=pyright runs pyright; python=basedpyright runs basedpyright (never mapped)
printf '[repo]\nstatic = "python=pyright"\n' > "$R/.agent-kit.toml"
: > "$T/calls"; run "$FP"
ok pyright-rc "$RC" 0
has pyright-runs "$OUT" "static: pyright PASS"
hasnt pyright-not-based "$OUT" "static: basedpyright"
has pyright-bin "$(cat "$T/calls")" "pyright "
printf '[repo]\nstatic = "python=basedpyright"\n' > "$R/.agent-kit.toml"
: > "$T/calls"; run "$FP"
ok basedpyright-rc "$RC" 0
has basedpyright-runs "$OUT" "static: basedpyright PASS"
hasnt basedpyright-not-pyright "$OUT" "static: pyright"
rm -f "$R/.agent-kit.toml"

# lint-imports only with import-linter config, or when explicitly requested
run "$FP"
hasnt lint-imports-no-config "$OUT" "lint-imports"
printf '[repo]\nstatic = "python=ruff,lint-imports"\n' > "$R/.agent-kit.toml"
run "$FP"
has lint-imports-explicit "$OUT" "static: lint-imports PASS"
rm -f "$R/.agent-kit.toml"
printf '[tool.ruff]\n[tool.importlinter]\n' > "$R/pyproject.toml"
run "$FP"
has lint-imports-config "$OUT" "static: lint-imports PASS"

# ruff format --check runs for changed files and --full, with force-exclude
: > "$T/calls"; run "$FP"
has ruff-format-changed "$(cat "$T/calls")" "ruff format --check --force-exclude a.py"
: > "$T/calls"; run "$FP" --full
has ruff-format-full "$(cat "$T/calls")" "ruff format --check --force-exclude"

# --full checks tracked non-legacy shell files even when unchanged since HEAD; legacy-shell skips listed files, not new bin/ or lib/ scripts
git -C "$R" add -A; git -C "$R" commit -qm work
: > "$T/calls"; run "$FP" --full
has full-unchanged-shell "$(grep '^shellcheck' "$T/calls")" "a.sh"
mkdir -p "$R/bin" "$R/lib"
printf '#!/usr/bin/env bash\necho newbin\n' > "$R/bin/new-tool"
echo 'echo newlib' > "$R/lib/new-helper.sh"
echo 'echo old' > "$R/old-legacy.sh"
printf '[tool.agent-kit.static]\nlegacy-shell = ["old-legacy.sh"]\n' >> "$R/pyproject.toml"
: > "$T/calls"; run "$FP" --full
calls=$(grep '^shellcheck' "$T/calls")
has full-keeps-shell "$calls" "new.sh"
has full-checks-new-bin "$calls" "bin/new-tool"
has full-checks-new-lib "$calls" "lib/new-helper.sh"
hasnt full-skips-legacy "$calls" "old-legacy.sh"

# Python 3.10 fallback: missing tomllib warns once and still checks files
OUT=$(cd "$R" && PATH="$FP" AGENT_KIT_MODELS="$T/none" PYTHONPATH="$HERE" python3 -c 'import sys; sys.modules["tomllib"] = None; from agentkit.cli import static_check; raise SystemExit(static_check.main(["--full"]))' 2>&1); RC=$?
ok py310-tomllib-rc "$RC" 0
has py310-tomllib-warn "$OUT" "static: warning: tomllib unavailable"
has py310-tomllib-runs "$OUT" "static: shellcheck PASS"

# .venv/bin tools win over PATH
mkdir -p "$R/.venv/bin"; sed 's/^echo "ruff /echo "venv-ruff /' "$T/fake/ruff" > "$R/.venv/bin/ruff"; chmod +x "$R/.venv/bin/ruff"
: > "$T/calls"; run "$FP"
has venv-preferred "$(cat "$T/calls")" "venv-ruff check"

# Readability gate fixture repository with untouched legacy violations in main.
RDIR=$T/readability
mkdir -p "$RDIR/lib"
git -C "$RDIR" init -q -b main
git -C "$RDIR" config user.email t@t; git -C "$RDIR" config user.name t
printf 'def legacy_function():\n    tmp = 1\n    return tmp\n' > "$RDIR/legacy.py"
printf '#!/usr/bin/env bash\nlegacy_function() {\n    cfg=1\n    echo "$cfg"\n}\n' > "$RDIR/lib/legacy.sh"
git -C "$RDIR" add -A; git -C "$RDIR" commit -qm base
git -C "$RDIR" checkout -qb work
ok readability-default-key "$(cd "$RDIR" && "$HERE/bin/agent-kit" config static.readability)" "false"
printf '[static]\nreadability = true\n' > "$RDIR/.agent-kit.toml"

# Run static inside the readability fixture repository; sets OUT and RC.
run_read() {
    OUT=$(cd "$RDIR" && PATH="$FP" AGENT_KIT_MODELS="$T/none" PYTHONPATH="$HERE" python3 -m agentkit.cli.static_check "$@" 2>&1); RC=$?
}

# 2a: new public Python function without a docstring fails; adding one passes.
printf '"""Fixture module."""\n\ndef added_function():\n    return 1\n' > "$RDIR/added.py"
run_read
ok readability-docstring-rc "$RC" 1
has readability-docstring-finding "$OUT" "added.py:3 D103"
printf '"""Fixture module."""\n\ndef added_function():\n    """Return one."""\n    return 1\n' > "$RDIR/added.py"
run_read
ok readability-docstring-fixed-rc "$RC" 0
has readability-docstring-fixed "$OUT" "static: readability PASS"

# 2b: new shell function without a comment line directly above fails; adding it passes.
printf '#!/usr/bin/env bash\nadded_function() {\n    echo hi\n}\n' > "$RDIR/lib/comments.sh"
run_read
ok readability-comment-rc "$RC" 1
has readability-comment-finding "$OUT" "lib/comments.sh:2 missing-function-comment"
printf '#!/usr/bin/env bash\n# Print greeting.\nadded_function() {\n    echo hi\n}\n' > "$RDIR/lib/comments.sh"
run_read
ok readability-comment-fixed-rc "$RC" 0
has readability-comment-fixed "$OUT" "static: readability PASS"

# 2c: abbreviated new identifiers fail in Python and shell; full words pass.
printf '"""Fixture module."""\n\ndef compute_value():\n    """Compute."""\n    cfg = 1\n    return cfg\n' > "$RDIR/abbreviated.py"
run_read
ok readability-abbrev-python-rc "$RC" 1
has readability-abbrev-python-finding "$OUT" "abbreviated.py:5 abbreviation"
printf '"""Fixture module."""\n\ndef compute_value():\n    """Compute."""\n    config_value = 1\n    return config_value\n' > "$RDIR/abbreviated.py"
run_read
ok readability-abbrev-python-fixed-rc "$RC" 0
has readability-abbrev-python-fixed "$OUT" "static: readability PASS"
printf '#!/usr/bin/env bash\n# Show message.\nshow_value() {\n    msg=hello\n    echo "$msg"\n}\n' > "$RDIR/lib/abbreviated.sh"
run_read
ok readability-abbrev-shell-rc "$RC" 1
has readability-abbrev-shell-finding "$OUT" "lib/abbreviated.sh:4 abbreviation"
printf '#!/usr/bin/env bash\n# Show message.\nshow_value() {\n    message=hello\n    echo "$message"\n}\n' > "$RDIR/lib/abbreviated.sh"
run_read
ok readability-abbrev-shell-fixed-rc "$RC" 0
has readability-abbrev-shell-fixed "$OUT" "static: readability PASS"

# Untouched legacy violations in a changed file stay ignored; only added lines are checked.
printf '\ndef new_documented_function():\n    """Return two."""\n    return 2\n' >> "$RDIR/legacy.py"
printf '\n# Print two.\nnew_function() {\n    local number=2\n    echo "$number"\n}\n' >> "$RDIR/lib/legacy.sh"
run_read
ok readability-legacy-rc "$RC" 0
has readability-legacy-pass "$OUT" "static: readability PASS"
run_read --full
ok readability-full-rc "$RC" 0
has readability-full-pass "$OUT" "static: readability PASS"

# Key false keeps old output and exit codes with no new findings.
printf '[static]\nreadability = false\n' > "$RDIR/.agent-kit.toml"
printf 'def undocumented():\n    return 1\n' > "$RDIR/off.py"
run_read
ok readability-off-rc "$RC" 0
hasnt readability-off-no-finding "$OUT" "off.py:"
hasnt readability-off-no-tool "$OUT" "static: readability"
rm -f "$RDIR/off.py" "$RDIR/.agent-kit.toml"
exit $FAIL
