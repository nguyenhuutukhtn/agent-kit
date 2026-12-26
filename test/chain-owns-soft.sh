#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Owns is a planning hint: outside edits need no question, the report lists them, the gate and reviewer prompt check them.
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
failed=0
ok() { if [[ $2 == "$3" ]]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: got %q want %q\n' "$1" "$2" "$3"; failed=$((failed+1)); fi; }
R="$T/repo"; mkdir -p "$R/docs/tasks" "$R/docs/reports" "$R/lib" "$R/build/logs"
git -C "$R" init -q; git -C "$R" config user.email t@t; git -C "$R" config user.name t
printf 'a\n' >"$R/lib/a.py"; printf 'b\n' >"$R/lib/b.py"
printf '# T1\nOwns: `lib/a.py`\n\n## Output\n\n1. Change a.\n' >"$R/docs/tasks/T1.md"
git -C "$R" add -A; git -C "$R" commit -qm base
gate() { python3 "$HERE/lib/pipeline.py" acceptance-gate "$R/docs/tasks/T1.md" "$R" T1 "$R" 2>&1; }

printf 'a2\n' >>"$R/lib/a.py"; printf 'b2\n' >>"$R/lib/b.py"
printf '1. Change a: lib/a.py done.\n' >"$R/docs/reports/T1.md"
out=$(gate); rc=$?; [[ -n ${DEBUG:-} ]] && echo "$out"
ok "missing Outside Owns line with an outside edit fails the gate with a named reason" "$rc|$(grep -c 'Outside Owns:.*lib/b.py' <<<"$out")" "1|1"
printf '1. Change a: lib/a.py done.\nOutside Owns: lib/b.py\n' >"$R/docs/reports/T1.md"
out=$(gate); ok "report listing outside files passes the gate" "$?" "0"
git -C "$R" checkout -q lib/b.py
printf '1. Change a: lib/a.py done.\n' >"$R/docs/reports/T1.md"
out=$(gate); ok "no outside edit needs no Outside Owns line" "$?" "0"

printf 'b3\n' >>"$R/lib/b.py"
ok "outside-owns lists the outside file for the reviewer" "$(python3 "$HERE/lib/pipeline.py" outside-owns "$R/docs/tasks/T1.md" "$R" T1)" "lib/b.py"
# A brief-named report path is not an outside-Owns change.
mkdir -p "$R/notes"; printf '# T2\nOwns: `lib/a.py`\nReport: `notes/T2-report.md`\n\n## Output\n\n1. Change a.\n' >"$R/docs/tasks/T2.md"
git -C "$R" checkout -q lib/b.py; git -C "$R" add -A; git -C "$R" commit -qm t2
printf '1. Change a: lib/a.py done.\n' >"$R/notes/T2-report.md"
ok "named report path is not listed as outside Owns" "$(python3 "$HERE/lib/pipeline.py" outside-owns "$R/docs/tasks/T2.md" "$R" T2)" ""
python3 - "$HERE/lib" <<'PY' >"$T/ctx.json"
import json
print(json.dumps({'id': 'T1', 'brief': 'b', 'base': 'main', 'worktree': 'w', 'review_source': 's', 'review_target': '5', 'decisions': '', 'outside_owns': 'Files changed outside Owns: lib/b.py. Check each one.'}))
PY
python3 "$HERE/lib/pipeline.py" render-prompt review "$HERE" "$T/review.prompt" "$T/ctx.json"
ok "reviewer prompt names the outside files" "$(grep -c 'outside Owns: lib/b.py' "$T/review.prompt")" "1"
ok "coder prompt: edit outside Owns without asking, report line" "$(grep -c 'outside Owns too, without asking.*Outside Owns:' "$HERE/share/prompts/code")" "1"
ok "claude coder rules: no question for outside edits" "$(grep -c "Treat Owns as a planning hint (edit outside it without asking" "$HERE/agentkit/adapters/workers/claude.py")" "1"
exit "$failed"
