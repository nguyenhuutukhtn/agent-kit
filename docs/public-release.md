# Public release cutover checklist

One-time migration from the private repository to a clean rewritten public `agent-kit` repository carrying full history. No recurring sync is used after cutover.

## Pre-cutover

1. **Finish or record open work**: list open task branches, PRs, and active worktrees (`git branch`, `git worktree list`); merge anything that belongs in the initial public history and note anything staying behind.
2. **Sync `main`**: pull `origin/main` so local `main` is up to date (`build` refuses to run if `main` is behind `origin/main`).
3. **Prepare tools**: confirm `uv sync --dev` installed `git-filter-repo` and `gitleaks v8.24.3` is available via `AGENT_KIT_GITLEAKS` or `build/public-sync/gitleaks`.
4. **Build the rewritten copy** into a fresh empty directory:
   ```sh
   agent-kit public-sync build /tmp/agent-kit-public
   ```
5. **Scan and test the rewritten copy** (from the source checkout so its `.venv` and `gitleaks` are on hand, or run `uv sync --dev` and copy `gitleaks` into `/tmp/agent-kit-public/build/public-sync/gitleaks`):
   ```sh
   agent-kit public-sync scan /tmp/agent-kit-public
   SRC="$PWD"; (cd /tmp/agent-kit-public && PATH="$SRC/.venv/bin:$PATH" AGENT_KIT_GITLEAKS="$SRC/build/public-sync/gitleaks" bash test/unit.sh && bash test/brief-lint.sh)
   ```
6. **Review and approve**: inspect the build/scan summary and git log in `/tmp/agent-kit-public`; wait for explicit user approval before touching GitHub.

## GitHub cutover

7. **Rename the private repository**: rename the existing GitHub repo to `agent-kit-private` and repoint the old local checkout's `origin` remote to `agent-kit-private`.
8. **Create the new `agent-kit` repo as private** (empty, no README/license) and push the rewritten `main` from `/tmp/agent-kit-public`:
   ```sh
   git -C /tmp/agent-kit-public push <new-repo-url> main:main
   ```
9. **Rescan a fresh clone** from GitHub using `--clone` (allows `origin`, `origin/main`, and clone reflogs) and a saved copy of the private config directory:
   ```sh
   git clone <new-repo-url> /tmp/agent-kit-verify
   agent-kit public-sync scan /tmp/agent-kit-verify --clone --config <saved-private-dir>
   ```
10. **Switch local environment**: move the main local checkout to the fresh `agent-kit` clone, recreate any needed worktrees from it, and run `bash install.sh` to point `~/.local/share/agent-kit` at the new repo.
11. **Recreate open issues by hand**: GitHub does not transfer issues from a private repository to a public repository; copy open issues manually if still relevant.
12. **Make `agent-kit` public** in GitHub Settings after the fresh-clone scan passes.
13. **Archive or back up `agent-kit-private`**: keep it private as a backup (including `private/public-sync/` so `agent-kit public-sync scan <dir> --clone --config <saved-dir>` or `agent-kit public-sync scan <dir> --clone --patterns <file> --identity <identity.json> [--mailmap <mailmap> --dropped-paths <file>]` remains usable on any future checkout; sibling `identity.json`/`mailmap`/`dropped-paths.txt` beside `<file>` are auto-loaded) or export a local archive before deleting it.
