"""Detect open agent-chain runs that no `agent-chain --wait` watches (used by PM hooks)."""
import os, subprocess, time

RECENT_SECONDS = 24 * 3600


def _git(path, *args):
    try:
        return subprocess.check_output(["git", "-C", path, *args], stderr=subprocess.DEVNULL, text=True).strip()
    except Exception:
        return None


def unwatched_message(cwd):
    """Reminder text when chains are open and no waiter is alive for this repo, else None. Lib dir must be on sys.path."""
    top = _git(cwd, "rev-parse", "--show-toplevel")
    cwd = os.path.realpath(top or cwd)
    os.chdir(cwd)
    import chain_registry, claude_procs
    def recent(r):  # started or changed in the last 24 h (record file mtime = last change)
        try: return time.time() - os.path.getmtime(os.path.join(chain_registry.DIRECTORY, r["id"] + ".json")) < RECENT_SECONDS
        except OSError: return False
    open_chains = [r for r in chain_registry.repo_chains() if (r["state"] == "running" or r["state"].startswith(("NEEDS-PM", "HELD"))) and recent(r)]
    if not open_chains: return None
    procs = claude_procs._processes()
    if procs is None: return None
    common = lambda path: (lambda c: os.path.realpath(c) if c else None)(_git(path, "rev-parse", "--path-format=absolute", "--git-common-dir"))
    mine = common(cwd)
    for pid, proc in procs.items():
        argv = claude_procs._argv(proc["command"])
        if not any(os.path.basename(a) == "agent-chain" for a in argv[:3]) or "--wait" not in argv: continue
        wd = claude_procs._cwd(pid)
        if not wd: continue
        if wd == cwd or wd.startswith(cwd + os.sep) or cwd.startswith(wd + os.sep) or (mine and common(wd) == mine): return None
    names = ", ".join("%s (%s)" % (r["id"], r["state"]) for r in open_chains)
    return "agent-kit: no agent-chain --wait is alive but these chains need one: %s. Run agent-chain --wait --all --new in the background." % names
