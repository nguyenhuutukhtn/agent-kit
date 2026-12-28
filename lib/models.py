#!/usr/bin/env python3
"""Load, validate, merge, and display the agent-kit model registry."""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import os
import re
import shlex
import sys
from pathlib import Path

KEYS = {
    "tool": ("enum", True, ("opencode", "codex", "deepseek", "glm", "qwen", "agy", "muse", "claude")),
    "id": ("str", True),
    "family": ("enum", True, ("gpt", "deepseek", "minimax", "glm", "gemini", "claude", "qwen", "muse")),
    "roles": ("list", True, {"coding", "review", "research", "qc"}),
    "cost_class": ("enum", True, ("subscription", "pay-per-use", "free-temp", "scarce")),
    "quota_pool": ("enum", True, ("deploy", "opencode-free", "opencode-go", "codex", "deepseek", "vercel", "luna-relay", "agy-gemini", "agy-claude", "glm", "muse", "claude")),
    "effort": ("str", True), "minutes_S": ("int", True, 1, 600), "minutes_M": ("int", True, 1, 600), "minutes_L": ("int", True, 1, 600),
    "launch": ("str", True), "prompt_addendum": ("str", True), "prompt_addendum_review": ("str", True),
    "constraints": ("list", True, {"verify_one_command_per_line", "no_shell_probe", "small_patches"}),
    "ask_first": ("bool", True), "status": ("enum", True, ("active", "paused", "removed")),
    "until": ("str", True), "note": ("str", True), "tool_default": ("bool", False),
    "providers": ("list", False), "accounts": ("list", False), "like": ("str", False), "peak_utc": ("list", False),
}
MODEL_KEYS = {key for key, spec in KEYS.items() if spec[1]}
ENUMS = {key: set(spec[2]) for key, spec in KEYS.items() if spec[0] == "enum"}
SECTIONS = ("routing", "quota_floor", "pool_limits")
PEAK_DAYS = {"mon": 0, "tue": 1, "wed": 2, "thu": 3, "fri": 4, "sat": 5, "sun": 6}
ROLES = KEYS["roles"][2]
HIGH_ROLES = {role + "_high" for role in ROLES}
SIZE_ROLES = {role + "_" + size for role in ROLES for size in ("S", "M", "L")}
CONSTRAINTS = KEYS["constraints"][2]

class RegistryError(Exception):
    pass

def fail(path: str, line: int, message: str) -> None:
    raise RegistryError(f"{path}:{line}: {message}")

WARNED: set[tuple[str, int]] = set()

def _unknown_file_line(path: str, number: int, kind: str, name: str, strict: bool, warn: bool = True) -> None:
    if strict:
        fail(path, number, f"unknown section [{name}]" if kind == "section" else f"unknown {kind} {name!r}")
    if not warn or (path, number) in WARNED:
        return
    WARNED.add((path, number))
    print(f"models: {path}:{number}: unknown {kind} {name} (ignored; newer agent-kit?)", file=sys.stderr)

def parse_file(path: Path, strict: bool = True, warn: bool = True):
    """Parse one models.toml file into data and line numbers."""
    from config import parse_value, strip_comment
    data = {"routing": {}, "quota_floor": {}, "pool_limits": {}}
    lines = {"routing": {}, "quota_floor": {}, "pool_limits": {}}
    section = None
    ignored = False
    declared_sections = set()
    try:
        source = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise RegistryError(f"{path}: {exc}") from exc
    for number, original in enumerate(source.splitlines(), 1):
        try:
            line = strip_comment(original)
        except Exception as exc:
            fail(str(path), number, str(exc))
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            raw = line[1:-1]
            if raw in SECTIONS:
                section = raw
                ignored = False
            elif raw.startswith("model.") and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,31}", raw[6:]):
                section = "model." + raw[6:]
                data.setdefault(section, {})
                lines.setdefault(section, {})
                ignored = False
            else:
                _unknown_file_line(str(path), number, "section", raw, strict, warn)
                section = None
                ignored = True
                continue
            if section in declared_sections:
                fail(str(path), number, f"duplicate section [{raw}]")
            declared_sections.add(section)
            if section in lines and isinstance(lines[section], dict):
                lines[section].setdefault("__section__", number)
            continue
        if ignored:
            continue
        if section is None:
            fail(str(path), number, "key outside a section")
        pattern = r"([a-z0-9][a-z0-9-]*)\s*=\s*(.*?)\s*" if section in ("quota_floor", "pool_limits") else r"([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*"
        match = re.fullmatch(pattern, line)
        if not match:
            fail(str(path), number, "expected key = value")
        key, raw = match.groups()
        allowed = (set(ROLES) | HIGH_ROLES | SIZE_ROLES if section == "routing" else ENUMS["quota_pool"] | {"default"} if section == "quota_floor" else ENUMS["quota_pool"] if section == "pool_limits" else set(KEYS))
        if key not in allowed:
            _unknown_file_line(str(path), number, "pool" if section == "pool_limits" else "key", key, strict, warn)
            continue
        try:
            value = int(raw) if re.fullmatch(r"-?[0-9]+", raw) else parse_value(raw)
        except Exception as exc:
            fail(str(path), number, str(exc))
        target = data[section]
        if key in target:
            fail(str(path), number, f"duplicate key {key!r}")
        target[key] = value
        lines[section][key] = number
    return data, lines

def shipped_path() -> Path:
    here = Path(__file__).resolve().parent
    candidates = [here.parent / "share/models.toml"]
    env_share = os.environ.get("AGENT_KIT_SHARE")
    if env_share:
        candidates.append(Path(env_share).expanduser() / "share/models.toml")
    candidates.append(Path.home() / ".local/share/agent-kit/share/models.toml")
    env_lib = os.environ.get("AGENT_KIT_LIB")
    if env_lib:
        candidates.append(Path(env_lib).expanduser().resolve().parent / "share/models.toml")
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise RegistryError("models.toml: shipped registry not found")

def parse_peak_window(entry):
    """Parse one UTC peak window into (weekday numbers, start minute, end minute), or None."""
    match = re.fullmatch(r"([a-z]{3}(?:-[a-z]{3}|(?:,[a-z]{3})*)?) ([0-2][0-9]:[0-5][0-9])-([0-2][0-9]:[0-5][0-9])", entry)
    if not match:
        return None
    day_spec, start, end = match.groups()
    if "-" in day_spec:
        first, last = day_spec.split("-")
        if first not in PEAK_DAYS or last not in PEAK_DAYS or PEAK_DAYS[first] > PEAK_DAYS[last]:
            return None
        days = set(range(PEAK_DAYS[first], PEAK_DAYS[last] + 1))
    else:
        named = day_spec.split(",")
        if any(day not in PEAK_DAYS for day in named) or len(set(named)) != len(named):
            return None
        days = {PEAK_DAYS[day] for day in named}
    start_min, end_min = int(start[:2]) * 60 + int(start[3:]), int(end[:2]) * 60 + int(end[3:])
    if not (start_min < 24 * 60 and end_min <= 24 * 60 and start_min < end_min):
        return None
    return days, start_min, end_min

def validate(data, lines, origins, section_origins):
    tool_defaults = {}
    for section, values in data.items():
        if section == "quota_floor":
            for key, value in values.items():
                if type(value) is not int or not 0 <= value <= 100:
                    fail(*origins[section][key], f"quota floor {key} must be an integer from 0 to 100")
            continue
        if section == "pool_limits":
            for key, value in values.items():
                if key not in ENUMS["quota_pool"]:
                    fail(*origins[section][key], f"unknown pool {key!r}")
                if type(value) is not int or value < 1:
                    fail(*origins[section][key], f"pool limit {key} must be an integer >= 1")
            continue
        if section == "routing":
            for role, names in values.items():
                base_role = role[:-5] if role.endswith("_high") else role[:-2] if role in SIZE_ROLES else role
                path, line = origins[section].get(role, section_origins[section])
                if not isinstance(names, list):
                    fail(path, line, f"routing {role} must be an array of model names")
                for name in names:
                    model_key = "model." + name
                    if model_key not in data:
                        fail(path, line, f"routing {role} names unknown model {name!r}")
                    if base_role not in data[model_key].get("roles", []):
                        fail(path, line, f"routing {role} model {name!r} lacks role {base_role}; add \"{base_role}\" to roles of [model.{name}]")
            continue
        missing = MODEL_KEYS - values.keys()
        path, line = section_origins[section]
        if missing:
            fail(path, line, "incomplete model; missing " + ", ".join(sorted(missing)))
        for key, spec in KEYS.items():
            if key not in values:
                continue
            value = values[key]
            where = origins[section].get(key, (path, line))
            kind = spec[0]
            if kind == "enum" and (not isinstance(value, str) or value not in spec[2]):
                fail(where[0], where[1], f"invalid {key} value {value!r}")
            elif kind == "list":
                allowed = spec[2] if len(spec) > 2 else None
                if not isinstance(value, list) or any(not isinstance(v, str) or (allowed is not None and v not in allowed) for v in value):
                    fail(where[0], where[1], f"invalid {key} list")
            elif kind == "int" and (type(value) is not int or not spec[2] <= value <= spec[3]):
                fail(where[0], where[1], f"{key} must be an integer from {spec[2]} to {spec[3]}")
            elif kind == "str" and not isinstance(value, str):
                fail(where[0], where[1], f"{key} must be a string")
            elif kind == "bool" and type(value) is not bool:
                fail(where[0], where[1], f"{key} must be true or false")
        if "providers" in values:
            if any(not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", name) for name in values["providers"]):
                fail(*origins[section].get("providers", (path, line)), "invalid providers list")
            if re.search(r"(?:^|\s)--provider(?:\s|$)", values["launch"]):
                fail(*origins[section].get("providers", (path, line)), "providers conflicts with launch --provider")
        if values.get("tool_default") is True:
            tool = values["tool"]
            if tool in tool_defaults:
                fail(*origins[section].get("tool_default", (path, line)), f"multiple tool_default rows for tool {tool!r}")
            tool_defaults[tool] = section
        if "accounts" in values:
            accounts = values["accounts"]
            if not accounts or any(not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,31}", name) for name in accounts):
                fail(*origins[section].get("accounts", (path, line)), "invalid accounts list")
            if values["tool"] != "agy":
                fail(*origins[section].get("accounts", (path, line)), "accounts allowed only on agy models")
        if "peak_utc" in values:
            for entry in values["peak_utc"]:
                if parse_peak_window(entry) is None:
                    fail(*origins[section].get("peak_utc", (path, line)), f"invalid peak_utc entry {entry!r}")
        # User rule 2026-11-14: every Claude-family launch (any tool or pool) needs the user's approval first.
        # User rule 2026-11-19: agy Claude is picked by the PM without asking; other tools stay ask-first.
        if values["family"] == "claude" and values["tool"] != "agy" and not values["ask_first"]:
            fail(*origins[section].get("ask_first", (path, line)), "family claude requires ask_first = true")
        until = values["until"]
        if until:
            try:
                if not re.match(r"^\d{4}-\d\d-\d\dT\d\d:\d\d", until) or not re.search(r"(?:Z|[+-]\d\d:\d\d)$", until):
                    raise ValueError("expected full date-time with offset")
                parsed = dt.datetime.fromisoformat(until.replace("Z", "+00:00"))
                if parsed.utcoffset() is None:
                    raise ValueError("missing offset")
            except ValueError:
                fail(*origins[section].get("until", (path, line)), "until must be empty or ISO 8601 with offset")
        if values["launch"] and "{ID}" not in values["launch"]:
            fail(*origins[section].get("launch", (path, line)), "launch must be empty or contain {ID}")

def load_registry(strict: bool = False, override=None, warn: bool = True, warn_missing: bool = False):
    """Load the shipped registry merged with repo routing and the override file."""
    from config import ConfigError, load_full, resolve_root
    base_path = shipped_path()
    base, base_lines = parse_file(base_path)
    override_name = os.environ.get("AGENT_KIT_MODELS")
    override_path = Path(override if override is not None else (override_name or str(Path.home() / ".config/agent-kit/models.toml"))).expanduser()
    origins = {section: {key: (str(base_path), line) for key, line in section_lines.items()} for section, section_lines in base_lines.items()}
    for section in origins:
        origins[section].pop("__section__", None)
    section_origins = {section: (str(base_path), lines.get("__section__", 1)) for section, lines in base_lines.items()}
    routing_sources = {key: "shipped" for key in base["routing"]}
    if override_path.is_file():
        over, over_lines = parse_file(override_path, strict=strict, warn=warn)
        for section, values in over.items():
            if section in SECTIONS:
                base[section].update(values)
                base_lines[section].update(over_lines[section])
                origins.setdefault(section, {}).update({key: (str(override_path), line) for key, line in over_lines[section].items() if key != "__section__"})
                if section == "routing":
                    for key in values:
                        routing_sources[key] = "user"
            else:
                is_new = section not in base
                base.setdefault(section, {})
                base[section].update(values)
                base_lines.setdefault(section, {}).update(over_lines[section])
                origins.setdefault(section, {}).update({key: (str(override_path), line) for key, line in over_lines[section].items() if key != "__section__"})
                if is_new:
                    base_lines[section]["__section__"] = over_lines[section].get("__section__", 1)
                    section_origins[section] = (str(override_path), over_lines[section].get("__section__", 1))
    elif warn_missing and override_name and (str(override_path), 0) not in WARNED:
        WARNED.add((str(override_path), 0))
        print(f"models: {override_path}: override file not found (ignored)", file=sys.stderr)
    allowed_tools = None
    try:
        repo_root, repo_mode = resolve_root()
    except ConfigError:
        repo_root = None
    if repo_root is not None:
        try:
            repo_values, repo_routing, repo_routing_lines, repo_path = load_full(repo_root, repo_mode)
        except (ConfigError, OSError, UnicodeError) as exc:
            raise RegistryError(str(exc)) from exc
        allowed_tools = list(repo_values["agents.allowed"])
        if repo_routing:
            base["routing"].update(repo_routing)
            base_lines["routing"].update(repo_routing_lines)
            origins.setdefault("routing", {}).update({key: (repo_path, line) for key, line in repo_routing_lines.items() if key != "__section__"})
            for key in repo_routing:
                routing_sources[key] = "repo"
    like_sections = [s for s in base if s.startswith("model.") and "like" in base[s]]
    for section in like_sections:
        values = base[section]
        path, line = origins[section].get("like", section_origins[section])
        target_name = values["like"]
        if not isinstance(target_name, str) or not target_name:
            fail(path, line, "like must be a string")
        if target_name == section[6:]:
            fail(path, line, f"like on itself: {target_name!r}")
        target_section = "model." + target_name
        if target_section not in base:
            fail(path, line, f"unknown target {target_name!r}")
        if "like" in base[target_section]:
            fail(path, line, f"chained like not allowed: target {target_name!r} itself has like")
        target = base[target_section]
        for k, v in target.items():
            if k not in values and k not in ("like", "accounts", "note", "until", "tool_default"):
                values[k] = list(v) if isinstance(v, list) else v
                origins[section][k] = origins[target_section].get(k, section_origins[target_section])
                base_lines[section][k] = base_lines[target_section].get(k, section_origins[target_section][1])
        for key in ("note", "until"):
            values.setdefault(key, "")
            if key not in origins[section]:
                origins[section][key] = section_origins[section]
                base_lines[section][key] = section_origins[section][1]
    validate(base, base_lines, origins, section_origins)
    base["routing_sources"] = routing_sources
    base["allowed_tools"] = allowed_tools
    base["quota_floor"].setdefault("default", 10)
    now_text = os.environ.get("AGENT_KIT_NOW")
    try:
        now = dt.datetime.fromisoformat(now_text.replace("Z", "+00:00")) if now_text else dt.datetime.now(dt.timezone.utc)
        if now.utcoffset() is None:
            raise ValueError("missing offset")
    except ValueError as exc:
        raise RegistryError(f"AGENT_KIT_NOW: invalid ISO time: {exc}") from exc
    peak_now = now.astimezone(dt.timezone.utc)
    for key, model in base.items():
        if not key.startswith("model."):
            continue
        model.setdefault("tool_default", False)
        until = model["until"]
        model["effective_status"] = "expired" if until and dt.datetime.fromisoformat(until.replace("Z", "+00:00")) < now else model["status"]
        peak = False
        minute = peak_now.hour * 60 + peak_now.minute
        for entry in model.get("peak_utc", []):
            window = parse_peak_window(entry)
            if window and peak_now.weekday() in window[0] and window[1] <= minute < window[2]:
                peak = True
                break
        model["in_peak"] = peak
    return base

EFFORT_RANK = {"": 0, "low": 1, "medium": 2, "high": 3, "max": 4}
PICK_USAGE = (
    "usage: agent-route pick --role coding|review|research|qc --size S|M|L [--risk low|high] "
    "[--not-family F]... [--min-quota PCT] [--id ID] [--include-ask] [--no-quota] [--json]"
)

def routing_key(data, role, size, risk):
    """Select high-risk, size-specific, then base routing order."""
    high = role + "_high"
    sized = role + "_" + size
    if risk == "high" and high in data["routing"]:
        return high
    return sized if sized in data["routing"] else role

def skip_reason(model, excluded, include_ask, allowed_tools=None):
    """A filter reason for a role member, or None when no filter removes it."""
    if model["effective_status"] != "active":
        return f"status={model['effective_status']}"
    if not model["launch"]:
        return "no-launcher"
    if allowed_tools is not None and model["tool"] not in allowed_tools:
        return "not-allowed"
    if model["family"] in excluded:
        return f"family={model['family']}"
    if model["ask_first"] and not include_ask:
        return "ask-first"
    if model.get("in_peak") and not include_ask:
        return "ask-first(peak)"
    return None

def provider_flags(model):
    providers = model.get("providers", [])
    if len(providers) >= 2:
        return "--providers " + ",".join(providers)
    if len(providers) == 1 and providers[0] != "default":
        return "--provider " + providers[0]
    return ""

def deepseek_review_row(data):
    rows = [(key[6:], row) for key, row in data.items() if key.startswith("model.") and row.get("tool") == "deepseek"]
    ordered = data["routing"].get("review", [])
    rows.sort(key=lambda pair: ordered.index(pair[0]) if pair[0] in ordered else len(ordered))
    return rows[0] if rows else None

def provider_flags_main(argv):
    parser = argparse.ArgumentParser(prog="models provider-flags")
    parser.add_argument("--tool", required=True, choices=("deepseek", "codex"))
    parser.add_argument("--model", default="")
    args = parser.parse_args(argv)
    try:
        data = load_registry()
    except RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    if args.tool == "deepseek":
        pair = deepseek_review_row(data)
        print(provider_flags(pair[1]) if pair else "")
    else:
        rows = [(key[6:], row) for key, row in data.items()
                if key.startswith("model.") and row.get("tool") == "codex"
                and row.get("id") == args.model and not re.search(r"(?:^|\s)--provider(?:\s|$)", row["launch"])]
        print(provider_flags(rows[0][1]) if rows else "")
    return 0

def peak_main(argv):
    parser = argparse.ArgumentParser(prog="models peak")
    parser.add_argument("--tool", required=True, choices=("deepseek",))
    parser.parse_args(argv)
    try:
        data = load_registry()
    except RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    pair = deepseek_review_row(data)
    if pair and pair[1].get("in_peak"):
        print(f"peak {pair[0]}")
        return 0
    return 1

def normalize_opencode_launch(launch, role, model_id):
    """Give an opencode launch the picked role and its built-in model when the row omitted them."""
    if not launch:
        return launch
    argv = shlex.split(launch)
    if "--role" in argv:
        index = argv.index("--role")
        if index + 1 < len(argv):
            argv[index + 1] = role
        else:
            argv.append(role)
    else:
        argv.extend(["--role", role])
    if (model_id.startswith("opencode/") or model_id.startswith("opencode-go/")) and "--model" not in argv:
        argv.extend(["--model", model_id])
    return " ".join(arg if arg == "<ID>" else shlex.quote(arg) for arg in argv)

def reviewer_spec(name, model):
    """The agent-chain --reviewer value for a row, or "" when agent-chain would reject the row."""
    if name == "minimax":
        return "minimax"
    if model["tool"] == "deepseek":
        return "deepseek"
    if model["tool"] == "opencode" and not model["id"].startswith(("opencode/", "opencode-go/")):
        return "opencode" if name == "opencode-deploy" else ""
    if model["tool"] in ("opencode", "codex", "agy", "claude") and "--provider" not in model["launch"]:
        return f"{model['tool']}:{name}"
    return ""

def rank(data, role, size, risk, not_families, include_ask, allowed_tools=None):
    """Pure ranking: candidates in routing order plus skipped rows; quota is the caller's job."""
    key = routing_key(data, role, size, risk)
    names = data["routing"].get(key, [])
    excluded = set(not_families or ())
    if allowed_tools is None:
        allowed_tools = data.get("allowed_tools")
    allowed_set = set(allowed_tools) if allowed_tools is not None else None
    candidates = []
    skipped = []
    seen = set()
    # Only models in the order list are candidates; report filters and omissions for other role members.
    order = list(names) + [k[6:] for k, v in data.items() if k.startswith("model.") and role in v["roles"]
                           and k[6:] not in names]
    for name in order:
        if name in seen:
            continue
        seen.add(name)
        model = data.get("model." + name)
        if model is None:
            skipped.append({"name": name, "reason": "unknown"})
            continue
        reason = skip_reason(model, excluded, include_ask, allowed_set)
        if reason is None and name not in names:
            if key != role:
                skipped.append({"name": name, "reason": "not-in-order"})
            continue
        if reason is not None:
            skipped.append({"name": name, "reason": reason})
            continue
        effort = model["effort"]
        if role == "review" and model["tool"] == "deepseek":
            effort = "low" if risk == "low" else "high"
        if model["tool"] == "codex" and model["effort"] and risk == "high":
            effort = "high"
        launch = model["launch"]
        flags = provider_flags(model)
        if flags:
            launch += " " + flags
        if "{effort}" in launch and not effort:
            skipped.append({"name": name, "reason": "no-effort"})
            continue
        minutes = model["minutes_" + size]
        ask = "yes" if model["ask_first"] or model.get("in_peak") or EFFORT_RANK.get(effort, 0) > EFFORT_RANK.get(model["effort"], 0) else "no"
        cand = {
            "name": name,
            "tool": model["tool"],
            "id": model["id"],
            "family": model["family"],
            "cost_class": model["cost_class"],
            "quota_pool": model["quota_pool"],
            "effort": effort,
            "minutes": minutes,
            "ask": ask,
            "quota": "skipped",
            "launch": normalize_opencode_launch(
                launch.replace("{ID}", "<ID>").replace("{effort}", effort).replace("{minutes}", str(minutes)).replace("{model}", model["id"]),
                role, model["id"]) if model["tool"] == "opencode" else
                launch.replace("{ID}", "<ID>").replace("{effort}", effort).replace("{minutes}", str(minutes)).replace("{model}", model["id"]),
            "note": model["note"],
            "reviewer": reviewer_spec(name, model),
        }
        if "accounts" in model:
            cand["accounts"] = model["accounts"]
        candidates.append(cand)
    return candidates, skipped

def load_quota_module():
    here = Path(__file__).resolve().parent
    spec = importlib.util.spec_from_file_location("agentkit_quota", here / "quota.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

def apply_quota(quota, candidates, min_quota, floors):
    """Drop candidates below the gate, label the rest, return quota skips (candidate order)."""
    pools = []
    for candidate in candidates:
        if candidate["quota_pool"] not in pools:
            pools.append(candidate["quota_pool"])
    rows, errors = quota.collect_rows(pools)
    kept = []
    skipped = []
    for candidate in candidates:
        pool = candidate["quota_pool"]
        cand_accounts = candidate.get("accounts")
        cand_rows = [r for r in rows if r["account"] in cand_accounts] if cand_accounts is not None else rows
        cand_minima = quota.account_minima(cand_rows, pool)
        if cand_accounts is not None and not cand_minima:
            skipped.append({"name": candidate["name"], "reason": f"quota {pool}: no row for accounts {', '.join(cand_accounts)}"})
            continue
        if pool in errors:
            candidate["quota"] = "error"
            kept.append(candidate)
            continue
        floor = min_quota if min_quota is not None else floors.get(pool, floors["default"])
        status, passing_account = quota.gate(cand_rows, pool, floor)
        minima = cand_minima
        balance = next((row["balance_usd"] for row in cand_rows if row["pool"] == pool and row["remaining"] == "balance"), None)
        if balance is not None:
            if status == 0:
                candidate["quota"] = f"${balance:.2f}"
                kept.append(candidate)
            else:
                skipped.append({"name": candidate["name"], "reason": f"quota {pool} ${balance:.2f} < ${quota.VERCEL_MIN_USD:.2f}"})
            continue
        if status == 0 and passing_account is None:
            candidate["quota"] = "n/a"
            kept.append(candidate)
            continue
        best = max((m for _, m in minima), default=0)
        if minima and best == 0:
            skipped.append({"name": candidate["name"], "reason": f"quota {pool} 0% exhausted"})
            continue
        if status == 0:
            best_account, best = max(((a, m) for a, m in minima if m >= floor), key=lambda item: item[1])
            candidate["quota"] = f"{best}%"
            if candidate["tool"] == "agy" and best_account != "-":
                candidate["launch"] += f" --account {best_account}"
            kept.append(candidate)
            continue
        skipped.append({"name": candidate["name"], "reason": f"quota {pool} {best}% < {floor}%"})
    # Source errors rank after every candidate whose quota passed; the sort is stable.
    kept.sort(key=lambda c: 1 if c["quota"] == "error" else 0)
    return kept, skipped

def pick_main(argv):
    role = None
    size = None
    risk = "low"
    not_families = []
    min_quota = None
    ident = "<ID>"
    include_ask = False
    use_quota = True
    as_json = False
    pending = list(argv)

    def bad_input():
        print(PICK_USAGE, file=sys.stderr)
        return 2

    while pending:
        arg = pending.pop(0)
        if arg in ("--role", "--size", "--risk", "--min-quota", "--id", "--not-family"):
            if not pending:
                return bad_input()
            value = pending.pop(0)
            if arg == "--role":
                if value not in ROLES:
                    return bad_input()
                role = value
            elif arg == "--size":
                if value not in ("S", "M", "L"):
                    return bad_input()
                size = value
            elif arg == "--risk":
                if value not in ("low", "high"):
                    return bad_input()
                risk = value
            elif arg == "--min-quota":
                if not re.fullmatch(r"[0-9]+", value) or not 0 <= int(value) <= 100:
                    return bad_input()
                min_quota = int(value)
            elif arg == "--id":
                if not re.fullmatch(r"[A-Za-z0-9._-]+", value):
                    return bad_input()
                ident = value
            else:
                if value not in ENUMS["family"]:
                    return bad_input()
                not_families.append(value)
        elif arg == "--include-ask":
            include_ask = True
        elif arg == "--no-quota":
            use_quota = False
        elif arg == "--json":
            as_json = True
        else:
            return bad_input()
    if role is None or size is None:
        return bad_input()
    try:
        data = load_registry()
    except RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    candidates, skipped = rank(data, role, size, risk, not_families, include_ask)
    if use_quota and candidates:
        try:
            quota_module = load_quota_module()
        except Exception:
            # A missing or broken quota.py must not hide the ranking: show the source as failed.
            quota_module = None
        if quota_module is None:
            for candidate in candidates:
                candidate["quota"] = "error"
        else:
            candidates, quota_skips = apply_quota(quota_module, candidates, min_quota, data["quota_floor"])
            skipped.extend(quota_skips)
    order_key = routing_key(data, role, size, risk)
    order_source = data.get("routing_sources", {}).get(order_key, "shipped")
    order_names = data["routing"].get(order_key, [])

    def order_of(row):
        try:
            return order_names.index(row["name"])
        except ValueError:
            return len(order_names)

    skipped.sort(key=order_of)
    for number, candidate in enumerate(candidates, 1):
        candidate["rank"] = number
        if ident != "<ID>":
            candidate["launch"] = candidate["launch"].replace("<ID>", ident, 1)
    if as_json:
        print(json.dumps({
            "role": role,
            "size": size,
            "risk": risk,
            "order": order_key,
            "order_source": order_source,
            "min_quota": min_quota,
            "quota_floor": data["quota_floor"],
            "candidates": [{key: c[key] for key in ("rank", "name", "tool", "id", "family", "cost_class",
                                                    "quota_pool", "quota", "effort", "minutes", "ask", "launch", "note", "reviewer")}
                           for c in candidates],
            "skipped": skipped,
        }, ensure_ascii=False))
    else:
        quota_header = ("off" if not use_quota else f"{min_quota}%" if min_quota is not None else
                        "floor(" + ",".join(f"{key}={value}%" for key, value in data["quota_floor"].items()) + ")")
        print(f"pick role={role} size={size} risk={risk} order={order_key} ({order_source}) min-quota={quota_header}")
        for candidate in candidates:
            print(f"{candidate['rank']} {candidate['name']} {candidate['family']} {candidate['cost_class']} "
                  f"quota={candidate['quota']} effort={candidate['effort'] or '-'} "
                  f"minutes={candidate['minutes']} ask={candidate['ask']}")
            print(f"  {candidate['launch']}")
            if role == "review" and candidate["reviewer"]:
                print(f"  --reviewer {candidate['reviewer']}")
        for row in skipped:
            print(f"skip {row['name']} {row['reason']}")
    return 0 if candidates else 4

def provider_matches(row, provider):
    providers = row.get("providers", [])
    if providers:
        return provider in providers if provider else True
    if row.get("tool") == "opencode" and row.get("id", "").startswith("opencode/"):
        return provider in ("", "opencode")
    match = re.search(r"(?:^|\s)--provider\s+(\S+)", row["launch"])
    if provider:
        return bool(match and match.group(1) == provider)
    return not re.search(r"(?:^|\s)--provider(?:\s|$)", row["launch"])

def addendum_main(argv):
    parser = argparse.ArgumentParser(prog="agent-route addendum")
    parser.add_argument("--tool", required=True)
    parser.add_argument("--model", default="")
    parser.add_argument("--provider", default="")
    parser.add_argument("--role", default="")
    args = parser.parse_args(argv)
    try:
        data = load_registry(warn=False)
        rows = [(key[6:], row) for key, row in data.items() if key.startswith("model.") and row["tool"] == args.tool]
        rows = [(name, row) for name, row in rows if provider_matches(row, args.provider)]
        if args.model:
            rows = [(name, row) for name, row in rows if row["id"] == args.model]
        elif len(rows) > 1:
            rows = [(name, row) for name, row in rows if row.get("tool_default")]
        if not rows:
            return 0
        name, row = rows[0]
        text = row["prompt_addendum"]
        review = row["prompt_addendum_review"] if args.role == "review" else ""
        if text and review:
            text += " " + review
        else:
            text += review
        print(f"addendum: {name}", file=sys.stderr)
        if text:
            print(text)
        return 0
    except RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 2

def pool_accounts(data, pool):
    """Distinct accounts across active models in the given quota pool."""
    accounts = set()
    for key, model in data.items():
        if not key.startswith("model.") or not isinstance(model, dict):
            continue
        if model.get("quota_pool") != pool:
            continue
        if model.get("effective_status", model.get("status")) != "active":
            continue
        for account in model.get("accounts", ()):
            accounts.add(account)
    return accounts

def pool_limit(data, pool):
    """Effective concurrency limit for a quota pool (explicit > distinct active accounts > 1)."""
    limits = data.get("pool_limits") or {}
    if pool in limits:
        return limits[pool]
    accounts = pool_accounts(data, pool)
    if accounts:
        return len(accounts)
    return 1

def pool_main(argv):
    parser = argparse.ArgumentParser(prog="models pool")
    parser.add_argument("--tool", required=True)
    parser.add_argument("--model", default="")
    parser.add_argument("--provider", default="")
    args = parser.parse_args(argv)
    try:
        rows = [row for key, row in load_registry().items() if key.startswith("model.") and row["tool"] == args.tool]
        rows = [row for row in rows if provider_matches(row, args.provider)]
        if args.model:
            rows = [row for row in rows if row["id"] == args.model]
        elif len(rows) > 1:
            rows = [row for row in rows if row.get("tool_default")]
        pools = {row["quota_pool"] for row in rows}
        if len(pools) != 1:
            return 1
        print(pools.pop())
        return 0
    except RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 1

def resolve_main(argv):
    parser = argparse.ArgumentParser(prog="models resolve")
    parser.add_argument("--tool", required=True)
    parser.add_argument("--name", required=True)
    args = parser.parse_args(argv)
    try:
        data = load_registry()
    except RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 2

    for key, model in data.items():
        if key.startswith("model.") and isinstance(model, dict):
            if model.get("tool") == args.tool and model.get("id") == args.name:
                print(args.name)
                return 0

    def check_key_model(model):
        if model.get("tool") != args.tool:
            print(f"models: {args.name} is a {model.get('tool')} model, not {args.tool}", file=sys.stderr)
            return 2
        if model.get("effective_status") != "active":
            print(f"models: {args.name} is {model.get('effective_status')}", file=sys.stderr)
            return 2
        if "--provider" in model.get("launch", ""):
            print(f"models: {args.name} needs its provider; use --reviewer minimax or a plain model id", file=sys.stderr)
            return 2
        print(model["id"])
        return 0

    key_b = f"model.{args.name}"
    if key_b in data and isinstance(data[key_b], dict):
        return check_key_model(data[key_b])

    key_c = f"model.{args.tool}-{args.name}"
    if key_c in data and isinstance(data[key_c], dict):
        return check_key_model(data[key_c])

    for key, model in data.items():
        if key.startswith("model.") and isinstance(model, dict):
            if model.get("id") == args.name:
                print(f"models: {args.name} is a {model.get('tool')} model, not {args.tool}", file=sys.stderr)
                return 2

    if args.tool == "opencode":
        keys = [key[6:] for key, model in data.items()
                if key.startswith("model.") and isinstance(model, dict) and model.get("tool") == "opencode"]
        print(f"models: unknown opencode key '{args.name}'; valid keys: {', '.join(keys)}", file=sys.stderr)
        return 2

    print(args.name)
    return 0

def check_main(path):
    """Strictly validate the shipped registry with an override file (or the given path)."""
    if path and not Path(path).expanduser().is_file():
        print(f"models: {path}: no such file", file=sys.stderr)
        return 2
    try:
        load_registry(strict=True, override=path, warn_missing=path is None)
    except RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    return 0

def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv[:1] == ["config"]:
        requested = argv[1] if len(argv) == 2 else ""
        if not requested.startswith("routing."):
            print("usage: agent-kit config <section.key> | --dump", file=sys.stderr)
            return 2
        subkey = requested[len("routing."):]
        if subkey not in set(ROLES) | HIGH_ROLES | SIZE_ROLES:
            print(f"agent-kit config: unknown key {requested}", file=sys.stderr)
            return 2
        try:
            registry = load_registry()
        except RegistryError as exc:
            print(f"agent-kit config: {exc}", file=sys.stderr)
            return 2
        for item in registry["routing"].get(subkey, []):
            print(item)
        return 0
    if argv[:1] == ["provider-flags"]:
        return provider_flags_main(argv[1:])
    if argv[:1] == ["peak"]:
        return peak_main(argv[1:])
    if argv[:1] == ["pool"]:
        return pool_main(argv[1:])
    if argv[:1] == ["pick"]:
        return pick_main(argv[1:])
    if argv[:1] == ["addendum"]:
        return addendum_main(argv[1:])
    if argv[:1] == ["resolve"]:
        return resolve_main(argv[1:])
    parser = argparse.ArgumentParser()
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--role", choices=sorted(ROLES))
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--check", nargs="?", const="", default=None)
    args = parser.parse_args(argv)
    if args.check is not None:
        return check_main(args.check or None)
    try:
        data = load_registry()
        if args.json:
            result = {"routing": data["routing"], "pool_limits": data["pool_limits"], "models": {k[6:]: v for k, v in data.items() if k.startswith("model.")}}
            print(json.dumps(result, ensure_ascii=False, sort_keys=True))
            return 0
        roles = [args.role] if args.role else ["coding", "review", "research", "qc"]
        order = []
        for role in roles:
            order.extend(data["routing"].get(role, []))
        if args.role is None:
            order.extend(k[6:] for k in data if k.startswith("model.") and k[6:] not in order)
        else:
            # Models with the role but outside its routing list come after the list, in file order.
            order.extend(k[6:] for k, v in data.items() if k.startswith("model.") and args.role in v["roles"] and k[6:] not in order)
        seen = set()
        for name in order:
            if name in seen:
                continue
            seen.add(name)
            model = data["model." + name]
            status = model["effective_status"]
            if not args.all and status != "active":
                continue
            peak_suffix = " peak=yes" if model.get("in_peak") else ""
            print(f"{name} {model['tool']} {model['id']} {model['family']} {model['cost_class']} {model['quota_pool']} minutes={model['minutes_S']}/{model['minutes_M']}/{model['minutes_L']} status={status}{peak_suffix}")
        return 0
    except RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 2

if __name__ == "__main__":
    sys.exit(main())
