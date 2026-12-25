"""CLI contract snapshots. argv: repo-root artifacts-dir. Env AGENT_CONTRACT_UPDATE=1 rewrites the snapshots."""
import difflib, glob, json, os, re, shutil, subprocess, sys, tempfile

ROOT, ART = sys.argv[1:3]
SNAP = os.path.join(ROOT, "test", "contract")
UPDATE = os.environ.get("AGENT_CONTRACT_UPDATE") == "1"
# Commands skipped with no arguments: they would stop runs, hit the network or launch a worker.
NO_ARGS_SKIP = {"agent-stop", "agent-quota", "agent-fake"}
# Commands skipped with --help / unknown flag: they treat the argument as an ID and wait or launch.
HELP_SKIP = set()
UNKNOWN_SKIP = {"agent-ask"}


def scrub(text, home, tmp):
    for val, tag in ((home, "<HOME>"), (ROOT, "<REPO>"), (tmp, "<TMP>")):
        text = text.replace(val, tag)
        text = text.replace(os.path.realpath(val), tag)
    text = re.sub(r"(<REPO>/)?bin/(agent-[\w-]+): line \d+:", r"bin/\2: line N:", text)
    text = re.sub(r"/tmp/[\w.-]+", "<TMP>", text)
    return text


def run(cmd, args, home):
    env = {"PATH": os.path.join(ROOT, "bin") + os.pathsep + os.environ["PATH"], "HOME": home, "TMPDIR": home, "LANG": "C.UTF-8", "AGENT_KIT_JAIL": "off",
           "AGENT_NOTIFY": "0", "AGENT_RUNS_DIR": os.path.join(home, "runs"), "AGENT_KIT_LIB": os.path.join(ROOT, "lib"),
           "AGENT_AGY_ACCOUNTS_DIR": os.path.join(home, "no-agy"), "XDG_CONFIG_HOME": os.path.join(home, "xdg")}
    try:
        r = subprocess.run(["bash", os.path.join(ROOT, "bin", cmd)] + args, env=env, cwd=home, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired:
        raise SystemExit("FAIL contract: %s %s timed out" % (cmd, " ".join(args)))
    out = scrub(r.stdout + r.stderr, home, home)
    return "exit %d\n%s" % (r.returncode, out)


def schema(v):
    if isinstance(v, dict):
        return {k: schema(v[k]) for k in sorted(v)}
    if isinstance(v, list):
        kinds = {json.dumps(schema(x), sort_keys=True) for x in v}
        return [json.loads(k) for k in sorted(kinds)]
    return {bool: "bool", int: "int", float: "float", str: "str", type(None): "null"}[type(v)]


def build(home):
    snaps = {}
    cmds = sorted(os.path.basename(p) for p in glob.glob(os.path.join(ROOT, "bin", "agent-*")))
    for c in cmds:
        parts = []
        for label, args, skip in (("--help", ["--help"], HELP_SKIP), ("no arguments", [], NO_ARGS_SKIP),
                                  ("unknown flag", ["--zzz-unknown"], UNKNOWN_SKIP)):
            parts.append("$ %s %s\n%s" % (c, label, "SKIPPED" if c in skip else run(c, args, home)))
        snaps["cli/%s.txt" % c] = "\n".join(parts)
    for p in sorted(glob.glob(os.path.join(ART, "*.json"))):
        name = os.path.basename(p)
        snaps["json/%s.txt" % name] = json.dumps(schema(json.load(open(p))), indent=1, sort_keys=True) + "\n"
    return snaps


def main():
    home = tempfile.mkdtemp(prefix="contract-home.")
    try:
        snaps = build(home)
    finally:
        shutil.rmtree(home, ignore_errors=True)
    if UPDATE:
        for sub in ("cli", "json"):
            for old in glob.glob(os.path.join(SNAP, sub, "*.txt")):
                os.remove(old)
        for rel, text in snaps.items():
            path = os.path.join(SNAP, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            open(path, "w").write(text if text.endswith("\n") else text + "\n")
        print("contract snapshots written: %d" % len(snaps))
        return 0
    bad = 0
    have = {os.path.relpath(p, SNAP) for p in glob.glob(os.path.join(SNAP, "*", "*.txt"))}
    for rel in sorted(set(snaps) | have):
        path = os.path.join(SNAP, rel)
        want = open(path).read() if rel in have else None
        got = snaps.get(rel)
        if got is not None and not got.endswith("\n"):
            got += "\n"
        if want != got:
            bad += 1
            print("FAIL contract: %s" % rel)
            a = (want or "<missing snapshot>\n").splitlines(True)
            b = (got or "<command or file gone>\n").splitlines(True)
            sys.stdout.writelines(difflib.unified_diff(a, b, "snapshot", "actual", n=1))
    if bad:
        print("%d contract mismatch(es); regenerate with AGENT_CONTRACT_UPDATE=1 bash test/contract.sh" % bad)
        return 1
    print("contract ok (%d snapshots)" % len(snaps))
    return 0


sys.exit(main())
