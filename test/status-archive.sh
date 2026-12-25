#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
set -eu
export AGENT_KIT_JAIL=off
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export TEST_DIR="$tmp" TEST_ARCHIVE="$root/lib/status_archive.py"
python3 - <<'PY'
import os, stat, subprocess
from pathlib import Path
p=Path(os.environ['TEST_DIR']); script=os.environ['TEST_ARCHIVE']
status=p/'STATUS.md'; history=p/'HISTORY.md'
status.write_text('# Status\n\n## Now\n- Old (2026-01-01, closed): yes\n  wrapped detail\n    nested detail\n- Invalid (2026-11-31, closed): retain\n  invalid detail\n- **Bold (2026-01-02, closed): yes\n- Recent (2026-01-05, closed): yes\n- Backlog: todo\n## Later\n- Other (2025-01-01, closed): no\n')
history.write_text('# History\n\n## Earlier\ncontent\n')
os.chmod(status, 0o640); os.chmod(history, 0o664)
def run(): return subprocess.run(['python3',script,'--pm-dir',str(p),'--today','2026-01-10'],capture_output=True,text=True,check=True).stdout
assert 'moved 2' in run()
s=status.read_text(); h=history.read_text()
assert 'Old' not in s and 'Bold' not in s and all(x in s for x in ['Recent','Backlog','Other','Invalid','invalid detail'])
assert 'wrapped detail' not in s and '- Old (2026-01-01, closed): yes\n  wrapped detail\n    nested detail\n' in h
assert stat.S_IMODE(status.stat().st_mode) == 0o640 and stat.S_IMODE(history.stat().st_mode) == 0o664
assert '## 2026-01-01 to 2026-01-02 — STATUS entries moved by agent-task done on 2026-01-10' in h and h.index('Old') < h.index('Bold') < h.index('## Earlier')
assert not run() and status.read_text()==s and history.read_text()==h
history.unlink(); status.write_text('## Now\n- Old (2026-01-01, closed): yes\n'); assert 'moved 1' in run(); assert history.read_text().startswith('# History\n\n## '); assert stat.S_IMODE(history.stat().st_mode) == 0o644
PY

# Exercise the real single-repo done path against a local remote.
repo="$tmp/repo"; remote="$tmp/remote.git"
git init -q --bare "$remote"
git init -q -b main "$repo"
git -C "$repo" config user.name Test
git -C "$repo" config user.email test@example.com
printf 'fixture\n' >"$repo/file"
git -C "$repo" add file
git -C "$repo" commit -qm fixture
git -C "$repo" remote add origin "$remote"
git -C "$repo" push -qu origin main
mkdir -p "$repo/docs"
printf '## Now\n- Old (2000-01-01, closed): done\n' >"$repo/docs/STATUS.md"
git -C "$repo" branch task/ARCHIVE
(cd "$repo" && "$root/bin/agent-task" done ARCHIVE >"$tmp/done.out" 2>"$tmp/done.err")
grep -q 'status archive: moved 1 entries' "$tmp/done.out"
! grep -q 'Old' "$repo/docs/STATUS.md"
grep -q 'Old (2000-01-01, closed)' "$repo/docs/HISTORY.md"
rm "$repo/docs/HISTORY.md"
mkdir "$repo/docs/HISTORY.md"
printf '## Now\n- Old (2000-01-01, closed): done\n' >"$repo/docs/STATUS.md"
git -C "$repo" branch task/FAIL
(cd "$repo" && "$root/bin/agent-task" done FAIL >"$tmp/fail.out" 2>"$tmp/fail.err")
[ "$(grep -c '^warning: status archive failed$' "$tmp/fail.err")" -eq 1 ]
grep -q 'Old' "$repo/docs/STATUS.md"
