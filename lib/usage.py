#!/usr/bin/env python3
"""One usage line per worker run: deepcode session index or codex --json log.

Every subcommand prints exactly one line to stdout and exits 0, even on errors
(`usage: unavailable (<short reason>)`). With --registry, it also merges a
"usage" object into that JSON file atomically (temp file in the same directory
plus os.replace). Never reads or prints any ~/.deepcode/settings.json value
except the BASE_URL hostname.
"""
import argparse
import hashlib
import json
import os
import sys
import tempfile
import time
from urllib.parse import urlparse


def unavailable(reason):
    print("usage: unavailable (%s)" % reason)
    return 0


def short_reason(exc):
    """One short, path-free phrase for the unavailable line."""
    if isinstance(exc, OSError) and exc.strerror:
        return exc.strerror
    text = str(exc).strip()
    return text if text and len(text) <= 60 else exc.__class__.__name__


def load_json(path):
    with open(path, encoding="utf-8") as handle:
        value = json.load(handle)
    if not isinstance(value, dict):
        raise ValueError("not a JSON object")
    return value


def int_of(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return 0
    return int(value)


def fmt_hit(prompt, cached):
    if prompt <= 0:
        return "0.0"
    return "%.1f" % round(100.0 * cached / prompt, 1)


def line_of(model, provider, requests, prompt, cached, output, reasoning):
    miss = max(0, prompt - cached)
    hit = fmt_hit(prompt, cached)
    return ("usage: model=%s provider=%s requests=%d prompt=%d cached=%d hit=%s%% "
            "miss=%d output=%d reasoning=%d" % (model, provider, requests, prompt,
                                                cached, hit, miss, output, reasoning))


def registry_usage(model, provider, requests, prompt, cached, output, reasoning):
    return {"model": model, "provider": provider, "requests": requests,
            "prompt": prompt, "cached": cached,
            "hit": round(100.0 * cached / prompt, 1) if prompt > 0 else 0.0,
            "miss": max(0, prompt - cached), "output": output,
            "reasoning": reasoning}


def merge_registry(path, usage):
    """Merge the usage object into a registry JSON atomically; silent on problems."""
    try:
        with open(path, encoding="utf-8") as handle:
            record = json.load(handle)
        if not isinstance(record, dict):
            raise ValueError("not a JSON object")
        record["usage"] = usage
        directory = os.path.dirname(os.path.abspath(path))
        descriptor, temporary = tempfile.mkstemp(prefix=".usage-", dir=directory)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                json.dump(record, handle)
                handle.write("\n")
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temporary, path)
        except BaseException:
            try:
                os.unlink(temporary)
            except OSError:
                pass
            raise
    except (OSError, ValueError):
        pass


# ---- deepcode -----------------------------------------------------------

def deepcode_roots(root):
    key = os.path.realpath(os.path.abspath(root))
    return [key.replace("/", "-"),
            os.path.basename(key) + "-" + hashlib.sha256(key.encode()).hexdigest()[:16]]


def find_entry(root, session):
    projects = os.path.join(os.path.expanduser("~"), ".deepcode", "projects")
    for name in deepcode_roots(root):
        index_path = os.path.join(projects, name, "sessions-index.json")
        # deepcode rewrites the index while a session runs; a short read window can
        # hand us an empty file, so retry once before treating the root as absent.
        index = None
        for attempt in (0, 1):
            try:
                index = load_json(index_path)
                break
            except FileNotFoundError:
                break
            except ValueError:
                # deepcode rewrites the index while a session runs; a short read
                # window can hand us an empty file, so retry once.
                if attempt == 0:
                    time.sleep(0.2)
        if index is None:
            continue
        entries = index.get("entries")
        if not isinstance(entries, list):
            continue
        for entry in entries:
            if isinstance(entry, dict) and entry.get("id") == session:
                return entry
    return None


def base_url_provider():
    # Read only env.BASE_URL from the deepcode settings; nothing else is ever
    # touched, so no credential can leak into a log or the registry.
    try:
        with open(os.path.join(os.path.expanduser("~"), ".deepcode", "settings.json"),
                  encoding="utf-8") as handle:
            settings = json.load(handle)
    except (OSError, ValueError):
        return ""
    if not isinstance(settings, dict):
        return ""
    env = settings.get("env")
    base = env.get("BASE_URL") if isinstance(env, dict) else None
    if not isinstance(base, str) or not base:
        return ""
    return urlparse(base).hostname or ""


def numbers_from_entry(entry):
    usage = entry.get("usage") if isinstance(entry, dict) else None
    if not isinstance(usage, dict):
        raise ValueError("no usage object")
    prompt = int_of(usage.get("prompt_tokens"))
    # Direct DeepSeek reports prompt_cache_hit_tokens; deploy.com only has
    # prompt_tokens_details.cached_tokens. Presence decides, not the value.
    if "prompt_cache_hit_tokens" in usage:
        cached = int_of(usage.get("prompt_cache_hit_tokens"))
    else:
        details = usage.get("prompt_tokens_details")
        cached = int_of(details.get("cached_tokens")) if isinstance(details, dict) else 0
    output = int_of(usage.get("completion_tokens"))
    details = usage.get("completion_tokens_details")
    reasoning = int_of(details.get("reasoning_tokens")) if isinstance(details, dict) else 0
    requests = 0
    models = []
    per_model = entry.get("usagePerModel")
    if not isinstance(per_model, dict):
        per_model = usage.get("usagePerModel")
    if isinstance(per_model, dict):
        for name, values in per_model.items():
            models.append(str(name))
            if isinstance(values, dict):
                requests += int_of(values.get("total_reqs"))
    if not models:
        raise ValueError("no usagePerModel")
    return prompt, cached, output, reasoning, requests, "+".join(models)


def cmd_deepcode(args):
    try:
        entry = find_entry(args.root, args.session)
        if entry is None:
            raise ValueError("session not found")
        prompt, cached, output, reasoning, requests, model = numbers_from_entry(entry)
        # A provider profile names the endpoint, so it wins over the deepcode settings host.
        provider = args.provider or base_url_provider()
        if args.before:
            try:
                before = load_json(args.before)
            except (OSError, ValueError):
                raise ValueError("unreadable --before snapshot")
            prompt = max(0, prompt - int_of(before.get("prompt")))
            cached = max(0, cached - int_of(before.get("cached")))
            output = max(0, output - int_of(before.get("output")))
            reasoning = max(0, reasoning - int_of(before.get("reasoning")))
            requests = max(0, requests - int_of(before.get("requests")))
    except Exception as exc:  # noqa: BLE001 - contract is one line, exit 0
        return unavailable(short_reason(exc))
    print(line_of(model, provider, requests, prompt, cached, output, reasoning))
    if args.registry:
        merge_registry(args.registry, registry_usage(model, provider, requests, prompt,
                                                     cached, output, reasoning))
    return 0


# ---- snapshot -----------------------------------------------------------

def cmd_snapshot(args):
    try:
        entry = find_entry(args.root, args.session)
        if entry is None:
            payload = {}
        else:
            prompt, cached, output, reasoning, requests, _model = numbers_from_entry(entry)
            payload = {"prompt": prompt, "cached": cached, "output": output,
                       "reasoning": reasoning, "requests": requests}
        with open(args.out, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
    except Exception:  # noqa: BLE001 - snapshot stays silent and exits 0
        pass
    return 0


# ---- codex --------------------------------------------------------------

def cmd_codex(args):
    prompt = cached = output = reasoning = requests = 0
    try:
        if args.log == "-":
            data = sys.stdin.buffer.read()
        else:
            with open(args.log, "rb") as handle:
                data = handle.read()
        # Only the segment this run wrote counts: everything after the last
        # resume marker line (a whole resume run when there is none).
        marker = b"--- agent-run resume "
        segment = data.splitlines()
        for position in range(len(segment) - 1, -1, -1):
            if segment[position].lstrip().startswith(marker):
                segment = segment[position + 1:]
                break
        for raw in segment:
            raw = raw.strip()
            if not raw.startswith(b"{"):
                continue
            try:
                event = json.loads(raw.decode("utf-8", "replace"))
            except ValueError:
                continue
            if not isinstance(event, dict) or event.get("type") != "turn.completed":
                continue
            usage = event.get("usage")
            if not isinstance(usage, dict):
                continue
            prompt += int_of(usage.get("input_tokens"))
            cached += int_of(usage.get("cached_input_tokens"))
            output += int_of(usage.get("output_tokens"))
            reasoning += int_of(usage.get("reasoning_output_tokens"))
            requests += 1
        if not requests:
            return unavailable("no completed turn")
        provider = args.provider or "openai"
        print(line_of(args.model, provider, requests, prompt, cached, output, reasoning))
    except Exception as exc:  # noqa: BLE001
        return unavailable(short_reason(exc))
    if args.registry:
        merge_registry(args.registry, registry_usage(args.model, provider, requests,
                                                     prompt, cached, output, reasoning))
    return 0



def cmd_opencode(args):
    prompt = cached = output = reasoning = requests = 0
    try:
        data = sys.stdin.buffer.read() if args.log == "-" else open(args.log, "rb").read()
        lines = data.splitlines()
        for i in range(len(lines) - 1, -1, -1):
            if lines[i].lstrip().startswith(b"--- agent-run resume "):
                lines = lines[i + 1:]
                break
        for raw in lines:
            try:
                event = json.loads(raw)
            except (ValueError, UnicodeDecodeError):
                continue
            if not isinstance(event, dict) or event.get("type") != "step_finish":
                continue
            part = event.get("part", {})
            tokens = part.get("tokens", {}) if isinstance(part, dict) else {}
            if not isinstance(tokens, dict):
                continue
            cache = tokens.get("cache", {})
            cache = cache if isinstance(cache, dict) else {}
            prompt += int_of(tokens.get("input")) + int_of(cache.get("read"))
            cached += int_of(cache.get("read"))
            output += int_of(tokens.get("output"))
            reasoning += int_of(tokens.get("reasoning"))
            requests += 1
        if not requests:
            return unavailable("no completed step")
        print(line_of(args.model, args.provider, requests, prompt, cached, output, reasoning))
        if args.registry:
            merge_registry(args.registry, registry_usage(args.model, args.provider, requests, prompt, cached, output, reasoning))
    except Exception as exc:
        return unavailable(short_reason(exc))
    return 0

class Parser(argparse.ArgumentParser):
    """Argparse that keeps the one-line contract: bad arguments are just unavailable."""

    def error(self, message):
        unavailable("bad arguments")
        raise SystemExit(0)


def main():
    parser = Parser(prog="usage.py")
    sub = parser.add_subparsers(dest="command", required=True, parser_class=Parser)

    deep = sub.add_parser("deepcode")
    deep.add_argument("--root", required=True)
    deep.add_argument("--session", required=True)
    deep.add_argument("--before")
    deep.add_argument("--registry")
    deep.add_argument("--provider", default="")
    deep.set_defaults(func=cmd_deepcode)

    snap = sub.add_parser("snapshot")
    snap.add_argument("--root", required=True)
    snap.add_argument("--session", required=True)
    snap.add_argument("--out", required=True)
    snap.set_defaults(func=cmd_snapshot)

    code = sub.add_parser("codex")
    code.add_argument("--log", required=True)
    code.add_argument("--model", default="")
    code.add_argument("--registry")
    code.add_argument("--provider", default="")
    code.set_defaults(func=cmd_codex)

    oc = sub.add_parser("opencode")
    oc.add_argument("--log", required=True)
    oc.add_argument("--model", required=True)
    oc.add_argument("--provider", required=True)
    oc.add_argument("--registry")
    oc.set_defaults(func=cmd_opencode)

    args = parser.parse_args()
    sys.exit(args.func(args))


if __name__ == "__main__":
    main()
