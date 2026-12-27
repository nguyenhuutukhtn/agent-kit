#!/usr/bin/env bash
# Warnings and launch denials only; all failures are silent.
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
LIB="$SCRIPT_DIR/../lib"
[[ -f "$LIB/chain_registry.py" ]] || LIB="${AGENT_KIT_LIB:-$HOME/.local/share/agent-kit/lib}"
. "$LIB/python.sh"; { AGENT_KIT_LIB_DIR="$LIB" "$AGENT_KIT_PYTHON" -c '
import json, os, re, select, shlex, sys, tempfile, time

WORKERS = ("agent-opencode", "agent-agy", "agent-codex", "agent-deepseek", "agent-glm", "agent-qwen", "agent-claude")
ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")
ENV_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", re.DOTALL)

def is_redir(tok):
    return bool(tok) and all(c in "<>&" for c in tok)

def strip_redirs(words):
    out = []
    i = 0
    while i < len(words):
        tok = words[i]
        if re.fullmatch(r"\d+", tok) and i + 1 < len(words) and is_redir(words[i + 1]):
            i += 1
            tok = words[i]
        if is_redir(tok):
            i += 2
            continue
        out.append(tok)
        i += 1
    return out

def command_info(words):
    words = strip_redirs(words)
    assign = {}
    wrappers = set()
    i = 0
    while i < len(words):
        tok = words[i]
        match = ENV_RE.match(tok)
        if match:
            assign[match.group(1)] = match.group(2)
            i += 1
            continue
        base = os.path.basename(tok)
        if base == "env":
            i += 1
            while i < len(words):
                match = ENV_RE.match(words[i])
                if match:
                    assign[match.group(1)] = match.group(2)
                    i += 1
                    continue
                if words[i].startswith("-"):
                    i += 1
                    continue
                break
            continue
        if base == "setsid":
            wrappers.add("setsid")
            i += 1
            while i < len(words) and words[i].startswith("-"):
                i += 1
            continue
        if base == "nohup":
            wrappers.add("nohup")
            i += 1
            continue
        break
    detached = "setsid" in wrappers and "nohup" in wrappers
    if i >= len(words): return (None, [], assign, detached)
    return (os.path.basename(words[i]), words[i + 1:], assign, detached)

def shell_segments(cmd):
    out = []
    quote = None
    i = 0
    while i < len(cmd):
        ch = cmd[i]
        if quote is not None:
            out.append(ch)
            if ch == chr(92) and quote == "\"" and i + 1 < len(cmd):
                out.append(cmd[i + 1]); i += 2; continue
            if ch == quote: quote = None
            i += 1; continue
        if ch == "\"" or ch == chr(39):
            quote = ch; out.append(ch); i += 1; continue
        if ch == chr(92) and i + 1 < len(cmd):
            out.append(ch); out.append(cmd[i + 1]); i += 2; continue
        if ch == "\n":
            out.append(" ; "); i += 1; continue
        out.append(ch); i += 1
    lex = shlex.shlex("".join(out), posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    tokens = list(lex)
    controls = {"&&", "||", "|&", "|", ";", "&", "(", ")"}
    segments = []
    words = []
    for tok in tokens:
        if tok in controls:
            if words: segments.append((words, tok == "&"))
            words = []
        else:
            words.append(tok)
    if words: segments.append((words, False))
    return segments

def tool_response_text(payload):
    response = payload.get("tool_response")
    if isinstance(response, str):
        return response
    if isinstance(response, dict):
        parts = []
        for key in ("stdout", "stderr", "output", "text", "content"):
            value = response.get(key)
            if isinstance(value, str):
                parts.append(value)
        return "\n".join(parts)
    return ""

def detached_launch_ok(payload, ident):
    text = tool_response_text(payload)
    if not text:
        return False
    return re.search(r"(?m)^agent-chain: %s detached pid \d+ log " % re.escape(ident), text) is not None

def is_poll_command(name, args):
    if name in ("agent-status", "agent-asking"): return True
    if name == "agent-chain" and ("--status" in args or "--wait" in args): return True
    if name in ("tail", "cat", "grep", "sed") and any("build/logs/" in arg for arg in args): return True
    if name == "sleep" and args: return True
    return False

def read_stdin():
    chunks = []
    hard = time.monotonic() + 10
    idle = time.monotonic() + 2
    while True:
        remaining = min(hard, idle) - time.monotonic()
        if remaining <= 0 or not select.select([sys.stdin], [], [], remaining)[0]: raise TimeoutError()
        chunk = os.read(sys.stdin.fileno(), 65536)
        if not chunk: return b"".join(chunks).decode("utf-8")
        chunks.append(chunk)
        idle = time.monotonic() + 2

def setting(name, default):
    try:
        value = int(os.environ.get(name, default))
        return value if value >= 1 else default
    except ValueError: return default

try:
    p = json.loads(read_stdin())
    if os.environ.get("AGENT_KIT_PM_GUARD") == "0" or "agent_id" in p: sys.exit(0)
    cwd = os.path.realpath(p["cwd"])
    if not os.path.isdir(cwd): sys.exit(0)
    while not os.path.isfile(os.path.join(cwd, ".agent-kit.toml")):
        parent = os.path.dirname(cwd)
        if parent == cwd: sys.exit(0)
        cwd = parent
    sid = str(p.get("session_id") or "")[:8]
    if not re.match(r"^[A-Za-z0-9_-]{1,8}$", sid): sys.exit(0)
    directory = os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs")
    os.makedirs(directory, exist_ok=True)
    path = os.path.join(directory, "pm-%s.guard.json" % sid)
    try:
        with open(path) as f: state = json.load(f)
        if not isinstance(state, dict): state = {}
    except (OSError, ValueError): state = {}
    if "last_warned" in state:
        try: state["last_warned"] = int(state["last_warned"])
        except (TypeError, ValueError, OverflowError): state.pop("last_warned")
    warnings = []
    pre = p.get("hook_event_name") == "PreToolUse"
    deny = None
    if not pre:
        try:
            with open(p["transcript_path"], "rb") as f:
                f.seek(0, 2); length = f.tell(); f.seek(max(0, length - 512 * 1024))
                lines = f.read().splitlines()
            for line in reversed(lines):
                try: entry = json.loads(line)
                except (ValueError, UnicodeDecodeError): continue
                if entry.get("type") == "assistant" and isinstance(entry.get("message", {}).get("usage"), dict):
                    usage = entry["message"]["usage"]
                    size = sum(usage.get(k, 0) for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
                    if size < state.get("last_warned", 0): state.pop("last_warned")
                    if size >= setting("AGENT_KIT_CONTEXT_WARN", 150000) and ("last_warned" not in state or size >= state["last_warned"] + setting("AGENT_KIT_CONTEXT_STEP", 50000)):
                        warnings.append("agent-kit context guard: PM context is about %dk tokens. Finish the current step, then reset at the next quiet point (pm-core reset.md); do not start a new task in this session." % (size // 1000))
                        state["last_warned"] = size
                    break
        except (OSError, KeyError, TypeError, ValueError, AttributeError): pass
    if p.get("tool_name") == "Bash":
        inp = p.get("tool_input")
        if not isinstance(inp, dict): sys.exit(0)
        cmd = inp.get("command", "")
        if not isinstance(cmd, str): sys.exit(0)
        segments = shell_segments(cmd)
        parsed = [command_info(words) + (background,) for words, background in segments]
        chain_wait = any(name == "agent-chain" and "--wait" in args for name, args, assign, detached, background in parsed)
        has_wait = chain_wait or any(name == "agent-wait" for name, args, assign, detached, background in parsed)
        direct = []
        detached_ids = []
        if not has_wait:
            allowed_env = os.environ.get("AGENT_KIT_NO_WAIT_GUARD") == "1"
            for name, args, assign, prefix_detached, background in parsed:
                exempt = any(flag in args for flag in ("--help", "--dry-run"))
                if name == "agent-chain" and "--detach" in args and not exempt:
                    ident = next((t for t in args if not t.startswith("-")), "")
                    if ident and ID_RE.fullmatch(ident) and ident not in detached_ids: detached_ids.append(ident)
                if name in WORKERS and args and not exempt:
                    ident = args[0]
                    if ID_RE.fullmatch(ident) and (background or prefix_detached):
                        if not (allowed_env or assign.get("AGENT_KIT_NO_WAIT_GUARD") == "1"):
                            if ident not in direct: direct.append(ident)
            if pre:
                if direct:
                    ids = " ".join(direct)
                    deny = "agent-kit launch guard: launch the worker, then run agent-wait %s with run_in_background (agent-wait %s in the background). Set AGENT_KIT_NO_WAIT_GUARD=1 to allow." % (ids, ids)
            else:
                for ident in detached_ids:
                    if not detached_launch_ok(p, ident):
                        continue
                    warnings.append("launched %s: register a background wait now (agent-chain --wait --all --new with run_in_background)" % ident)
        if not pre:
            wait = chain_wait
            now = time.time()
            if now - state.get("wait_reminded", 0) >= 600:
                try:
                    sys.path[:0] = [os.environ["AGENT_KIT_LIB_DIR"], os.path.dirname(os.environ["AGENT_KIT_LIB_DIR"].rstrip("/"))]
                    from agentkit.shared.unwatched import unwatched_message
                    msg = unwatched_message(cwd)
                    if msg: warnings.append(msg); state["wait_reminded"] = now
                except Exception: pass
            poll = any(name is not None and is_poll_command(name, args) for name, args, assign, detached, background in parsed)
            if wait and inp.get("run_in_background") is not True:
                warnings.append("agent-kit polling guard: run agent-chain --wait --all --new with run_in_background; it wakes you on NEEDS-PM, a worker question or READY.")
            elif poll:
                now = time.time(); polls = [t for t in state.get("polls", []) if isinstance(t, (int, float)) and now - 600 <= t <= now]
                polls.append(now)
                if len(polls) >= 3:
                    warnings.append("agent-kit polling guard: %d status polls in 10 min. A background agent-chain --wait wakes you; stop polling and end the turn or do other work." % len(polls)); polls = []
                state["polls"] = polls
    fd, tmp = tempfile.mkstemp(prefix=".pm-guard.", dir=directory)
    try:
        with os.fdopen(fd, "w") as f: json.dump(state, f)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
    if deny:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": deny}}))
    elif warnings: print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": " ".join(warnings)}}))
except Exception: pass
' ; } 2>/dev/null
exit 0
