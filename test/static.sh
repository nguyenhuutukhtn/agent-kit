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
for tool in shellcheck ruff pyright tsc eslint; do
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
has pass-pyright "$OUT" "static: pyright PASS (1 files"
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
log=$(sed -n 's/^static: full output: //p' <<<"$OUT")
ok fail-log-full "$(grep -c finding "$log")" 60
has other-still-runs "$OUT" "static: pyright PASS"

run "$FP" --json
ok json-rc "$RC" 0
ok json-shape "$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(sorted(d[0]), [x["tool"] for x in d])' "$OUT")" "['files', 'findings_path', 'seconds', 'status', 'tool'] ['shellcheck', 'ruff', 'pyright']"
FAKE_FAIL=pyright run "$FP" --json
ok json-fail-rc "$RC" 1
has json-fail-path "$OUT" "static-pyright-"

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
printf '[static]\nrequire = true\n' > "$R/.agent-kit.toml"
run "$T/bare"
ok require-rc "$RC" 3
has require-names "$OUT" "pyright, ruff, shellcheck"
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
exit $FAIL
