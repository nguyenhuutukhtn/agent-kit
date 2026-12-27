"""`agent-deepseek --providers a,b,...`: try each provider in plan order, re-running the wrapper once per attempt.

Deepseek-only (adapter-declared). Each attempt is the ordinary launcher with `--provider <name>`; attempts after the
first append to <ID>.out (AGENT_KIT_FAILOVER_APPEND=1). Exit 75 when no provider is usable.
"""

from __future__ import annotations

import json
import os
import re

from agentkit.ports.worker import CAPTURE

LABEL = "agent-deepseek"
OUTPUT_ZERO = re.compile(r"(^|\s)output=0(\s|$)")
HTTP_5XX = re.compile(r"Execution failed: HTTP 5[0-9][0-9]")
TIMEOUT = "Execution failed: Request timed out"


def failure_kind(text):
    """'http 5xx' / 'timeout' / '' from the lines of one attempt's output."""
    lines = text.split("\n")
    if any(HTTP_5XX.match(line) for line in lines):
        return "http 5xx"
    if any(line.startswith(TIMEOUT) for line in lines):
        return "timeout"
    return ""


def drop_providers(args):
    """args without any `--providers <value>` pair."""
    kept, index = [args[0]], 1
    while index < len(args):
        if args[index] == "--providers":
            index += 2
            continue
        kept.append(args[index])
        index += 1
    return kept


def last_usage_line(text):
    line = ""
    for candidate in text.split("\n"):
        if candidate.startswith("usage: "):
            line = candidate
    return line or "usage: unavailable"


def no_output(usage_line):
    """True when the attempt produced nothing: a zero-output or unavailable usage line."""
    return bool(OUTPUT_ZERO.search(usage_line)) or usage_line.startswith("usage: unavailable")


def probe_reason(probe_error):
    reason = probe_error.rsplit("down (", 1)[-1]
    return reason[:-1] if reason.endswith(")") else reason


def health_reason(env, name):
    """Reason recorded in provider-health.json for a provider marked down."""
    cache = env.get("AGENT_KIT_CACHE") or os.path.join(
        env.get("XDG_CACHE_HOME") or os.path.join(env.get("HOME", ""), ".cache"), "agent-kit")
    try:
        with open(os.path.join(cache, "provider-health.json")) as handle:
            return str(json.load(handle).get(name, {}).get("reason", "provider failure repeated"))
    except (OSError, ValueError, AttributeError):
        return "provider failure repeated"


def _relaunch_path(p):
    if not p.row.relaunch:
        return p.ctx.self_path
    for directory in p.env.get("PATH", "").split(os.pathsep):
        candidate = os.path.join(directory or ".", p.row.relaunch)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return p.row.relaunch


def _out(p, o):
    return p.logs.read(o.id + ".out", quiet=True) or b""


def _append(p, o, text):
    return p.logs.append(o.id + ".out", (text + "\n").encode("utf-8", "surrogateescape"))


def _attempt(p, o, name, launch, state):
    """Run one provider until it succeeds, fails for good, or is down. Returns an exit code or None (next one)."""
    retried = False
    while True:
        offset = len(_out(p, o)) if state["attempted"] else 0
        env = dict(p.env, AGENT_KIT_FAILOVER_APPEND="1" if state["attempted"] else "0")
        status = p.ctx.runner.run([_relaunch_path(p)] + launch, env=env).code
        if status == 75:
            return 75
        state["attempted"] = True
        attempt = _out(p, o)[offset:].decode("utf-8", "surrogateescape")
        if status == 0 or not no_output(last_usage_line(attempt)):
            return status
        if p.provider_helper("status", "--name", name).code == 3:
            state["pending"] = "%s down (%s)" % (name, health_reason(p.env, name))
            return None
        failure = failure_kind(attempt)
        if not retried and failure:
            if not _append(p, o, "provider %s: %s; retrying once" % (name, failure)):
                return 3
            retried = True
            continue
        code, probe_error = p.probe(name)
        if code == 3:
            if probe_error:
                p.err(probe_error)
            state["pending"] = "%s down (%s)" % (name, probe_reason(probe_error))
            return None
        return status


def failover(p, o):
    filtered = drop_providers(o.original)
    plan = p.provider_helper("plan", "--kind", "deepseek", "--providers", o.providers, "--label", LABEL,
                             stdout=CAPTURE)
    if plan.code == 2:
        return 2
    state = {"attempted": False, "pending": ""}
    for name in plan.text.rstrip("\n").split("\n"):
        if not name:
            continue
        code, probe_error = p.probe(name)
        if code != 0:
            if probe_error:
                p.err(probe_error)
            if code == 3:
                continue
            return code
        if state["pending"]:
            if not _append(p, o, "provider %s; retrying on %s" % (state["pending"], name)):
                return 3
            state["pending"] = ""
        launch = filtered[:1] + (["--provider", name] if name != "default" else []) + filtered[1:]
        code = _attempt(p, o, name, launch, state)
        if code is not None:
            return code
    message = "%s: no usable provider (%s)" % (LABEL, o.providers)
    p.err(message)
    if state["pending"]:
        _append(p, o, "provider %s" % state["pending"])
    _append(p, o, message)
    return 75
