#!/usr/bin/env python3
"""Load, validate, merge, and display the agent-kit model registry."""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
from pathlib import Path

from config import parse_string, split_array, strip_comment

MODEL_KEYS = {
    "tool", "id", "family", "roles", "cost_class", "quota_pool", "effort",
    "minutes_S", "minutes_M", "minutes_L", "launch", "prompt_addendum",
    "prompt_addendum_review", "constraints", "ask_first", "status", "until", "note",
}
ROLES = {"coding", "review", "research", "qc"}
CONSTRAINTS = {"verify_one_command_per_line", "no_localhost", "no_shell_probe", "small_patches"}
ENUMS = {
    "tool": {"codex", "deepseek", "glm", "qwen", "agy", "muse"},
    "family": {"gpt", "deepseek", "minimax", "glm", "gemini", "claude", "qwen", "muse"},
    "cost_class": {"subscription", "pay-per-use", "free-temp", "scarce"},
    "quota_pool": {"codex", "deepseek", "vercel", "luna-relay", "agy-gemini", "agy-claude", "glm", "muse"},
    "status": {"active", "paused", "removed"},
}


class RegistryError(Exception):
    pass


def fail(path: str, line: int, message: str) -> None:
    raise RegistryError(f"{path}:{line}: {message}")


def parse_file(path: Path):
    data = {"routing": {}}
    lines = {"routing": {}}
    section = None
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
            if raw == "routing":
                section = "routing"
            elif raw.startswith("model.") and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,31}", raw[6:]):
                section = "model." + raw[6:]
                data.setdefault(section, {})
                lines.setdefault(section, {})
            else:
                fail(str(path), number, f"unknown section [{raw}]")
            if section in declared_sections:
                fail(str(path), number, f"duplicate section [{raw}]")
            declared_sections.add(section)
            if section in lines and isinstance(lines[section], dict):
                lines[section].setdefault("__section__", number)
            continue
        if section is None:
            fail(str(path), number, "key outside a section")
        match = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*", line)
        if not match:
            fail(str(path), number, "expected key = value")
        key, raw = match.groups()
        allowed = set(ROLES) if section == "routing" else MODEL_KEYS
        if key not in allowed:
            fail(str(path), number, f"unknown key {key!r}")
        try:
            if raw.startswith("[") and raw.endswith("]"):
                value = split_array(raw)
            elif raw in ("true", "false"):
                value = raw == "true"
            elif re.fullmatch(r"[0-9]+", raw):
                value = int(raw)
            else:
                value = parse_string(raw)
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


def validate(data, lines, origins, section_origins):
    for section, values in data.items():
        if section == "routing":
            for role, names in values.items():
                path, line = origins[section].get(role, section_origins[section])
                if not isinstance(names, list):
                    fail(path, line, f"routing {role} must be an array of model names")
                for name in names:
                    model_key = "model." + name
                    if model_key not in data:
                        fail(path, line, f"routing {role} names unknown model {name!r}")
                    if role not in data[model_key].get("roles", []):
                        fail(path, line, f"routing {role} model {name!r} lacks role {role}")
            continue
        missing = MODEL_KEYS - values.keys()
        path, line = section_origins[section]
        if missing:
            fail(path, line, "incomplete model; missing " + ", ".join(sorted(missing)))
        for key, allowed in ENUMS.items():
            value = values[key]
            if not isinstance(value, str) or value not in allowed:
                fail(*origins[section].get(key, (path, line)), f"invalid {key} value {value!r}")
        for key, allowed in (("roles", ROLES), ("constraints", CONSTRAINTS)):
            value = values[key]
            if not isinstance(value, list) or any(not isinstance(v, str) or v not in allowed for v in value):
                fail(*origins[section].get(key, (path, line)), f"invalid {key} list")
        for key in ("minutes_S", "minutes_M", "minutes_L"):
            value = values[key]
            if type(value) is not int or not 1 <= value <= 600:
                fail(*origins[section].get(key, (path, line)), f"{key} must be an integer from 1 to 600")
        for key in MODEL_KEYS - set(ENUMS) - {"roles", "constraints", "minutes_S", "minutes_M", "minutes_L", "ask_first"}:
            if not isinstance(values[key], str):
                fail(*origins[section].get(key, (path, line)), f"{key} must be a string")
        if type(values["ask_first"]) is not bool:
            fail(*origins[section].get("ask_first", (path, line)), "ask_first must be true or false")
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


def load_registry():
    base_path = shipped_path()
    base, base_lines = parse_file(base_path)
    override_name = os.environ.get("AGENT_KIT_MODELS") or str(Path.home() / ".config/agent-kit/models.toml")
    override_path = Path(override_name).expanduser()
    origins = {section: {key: (str(base_path), line) for key, line in section_lines.items()}
               for section, section_lines in base_lines.items()}
    for section in origins:
        origins[section].pop("__section__", None)
    section_origins = {section: (str(base_path), lines.get("__section__", 1))
                       for section, lines in base_lines.items()}
    if override_path.is_file():
        over, over_lines = parse_file(override_path)
        for section, values in over.items():
            if section == "routing":
                base[section].update(values)
                base_lines[section].update(over_lines[section])
                origins.setdefault(section, {}).update({key: (str(override_path), line)
                                                        for key, line in over_lines[section].items() if key != "__section__"})
            else:
                is_new = section not in base
                base.setdefault(section, {})
                base[section].update(values)
                base_lines.setdefault(section, {}).update(over_lines[section])
                origins.setdefault(section, {}).update({key: (str(override_path), line)
                                                        for key, line in over_lines[section].items() if key != "__section__"})
                if is_new:
                    base_lines[section]["__section__"] = over_lines[section].get("__section__", 1)
                    section_origins[section] = (str(override_path), over_lines[section].get("__section__", 1))
    validate(base, base_lines, origins, section_origins)
    now_text = os.environ.get("AGENT_KIT_NOW")
    try:
        now = dt.datetime.fromisoformat(now_text.replace("Z", "+00:00")) if now_text else dt.datetime.now(dt.timezone.utc)
        if now.utcoffset() is None:
            raise ValueError("missing offset")
    except ValueError as exc:
        raise RegistryError(f"AGENT_KIT_NOW: invalid ISO time: {exc}") from exc
    for key, model in base.items():
        if not key.startswith("model."):
            continue
        until = model["until"]
        model["effective_status"] = "expired" if until and dt.datetime.fromisoformat(until.replace("Z", "+00:00")) < now else model["status"]
    return base


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--role", choices=sorted(ROLES))
    parser.add_argument("--all", action="store_true")
    args = parser.parse_args(argv)
    try:
        data = load_registry()
        if args.json:
            result = {"routing": data["routing"], "models": {k[6:]: v for k, v in data.items() if k.startswith("model.")}}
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
            print(f"{name} {model['tool']} {model['id']} {model['family']} {model['cost_class']} {model['quota_pool']} minutes={model['minutes_S']}/{model['minutes_M']}/{model['minutes_L']} status={status}")
        return 0
    except RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
