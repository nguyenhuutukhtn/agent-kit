#!/usr/bin/env python3
"""agent-kit install-hooks [--sample | --remove-sample] [--settings PATH]  (run by the USER, never by an agent)

Merges agent-kit hook entries into Claude's settings.json idempotently, keeping every other key and hook.
Backs up to <settings>.bak-agent-kit once, before the first change, and prints a diff.
"""
import difflib, json, os, shlex, shutil, sys

HERE = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
settings = os.path.expanduser("~/.claude/settings.json")
if "--settings" in args:
    i = args.index("--settings")
    if i + 1 >= len(args) or args[i + 1].startswith("--"):
        sys.stderr.write("usage: agent-kit install-hooks [--sample | --remove-sample] [--settings PATH]  (--settings needs a path)\n")
        sys.exit(2)
    settings = args[i + 1]
mode = "sample" if "--sample" in args else "remove-sample" if "--remove-sample" in args else "real"

def entry(script, event):
    return {"type": "command", "command": f"bash {shlex.quote(os.path.join(HERE, script))} {event}"}

# (event, matcher or None, script)
SAMPLE = [("PostToolUse", "Agent|Task", "dump-sample.sh"), ("SubagentStop", None, "dump-sample.sh")]
REAL = [("PreToolUse", "Read", "claude-read-guard.sh"), ("PostToolUse", "Agent|Task", "claude-subagent.sh"), ("SubagentStop", None, "claude-subagent.sh"), ("UserPromptSubmit", None, "claude-pm.sh"), ("Stop", None, "claude-pm.sh"), ("SessionEnd", None, "claude-pm.sh")]

if mode == "real":
    for required in ("claude-subagent.sh", "claude-pm.sh", "claude-read-guard.sh", "claude-statusline.sh"):
        if not os.path.exists(os.path.join(HERE, required)):
            sys.exit("hooks/%s does not exist yet (run --sample first)" % required)

data = {}
if os.path.exists(settings):
    with open(settings) as f:
        data = json.load(f)
before = json.dumps(data, indent=2, sort_keys=True).splitlines()

hooks = data.setdefault("hooks", {})
def has(groups, cmd):
    return any(h.get("command") == cmd for g in groups for h in g.get("hooks", []))

if mode == "remove-sample":
    for ev in list(hooks):
        for g in hooks[ev]:
            g["hooks"] = [h for h in g.get("hooks", []) if "dump-sample.sh" not in h.get("command", "")]
        hooks[ev] = [g for g in hooks[ev] if g.get("hooks")]
        if not hooks[ev]:
            del hooks[ev]
else:
    for ev, matcher, script in (SAMPLE if mode == "sample" else REAL):
        h = entry(script, ev)
        groups = hooks.setdefault(ev, [])
        if has(groups, h["command"]):
            continue
        g = {"hooks": [h]}
        if matcher:
            g["matcher"] = matcher
        groups.append(g)
if not hooks:
    data.pop("hooks", None)

if mode == "real":
    statusline = {"type": "command", "command": "bash " + shlex.quote(os.path.join(HERE, "claude-statusline.sh"))}
    if "statusLine" not in data:
        data["statusLine"] = statusline
    elif not isinstance(data["statusLine"], dict) or data["statusLine"].get("command") != statusline["command"]:
        print("statusLine kept (not agent-kit): add hooks/claude-statusline.sh yourself to feed agent-quota", file=sys.stderr)

after = json.dumps(data, indent=2, sort_keys=True).splitlines()
if before == after:
    print("settings.json: no change")
    sys.exit(0)
bak = settings + ".bak-agent-kit"
backed_up = False
if os.path.exists(settings) and not os.path.exists(bak):
    shutil.copy2(settings, bak)
    backed_up = True
with open(settings + ".tmp", "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(settings + ".tmp", settings)
print("\n".join(difflib.unified_diff(before, after, "before", "after", lineterm="", n=2)))
print(f"updated {settings}" + (f" (backup: {bak})" if backed_up else ""))
