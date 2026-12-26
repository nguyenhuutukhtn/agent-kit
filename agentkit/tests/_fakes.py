"""Fake services and small pure helpers for agentkit unit tests."""
from __future__ import annotations

import fnmatch
import os
import re
from types import SimpleNamespace


def unfenced(text: str) -> str:
    kept = []
    fence = ""
    for line in text.splitlines():
        marker = line.lstrip()[:3]
        if marker in ("```", "~~~"):
            if not fence:
                fence = marker
            elif fence == marker:
                fence = ""
            continue
        if not fence:
            kept.append(line)
    return "\n".join(kept)


def header_text(text: str) -> str:
    return text.split("\n## ", 1)[0]


def section_text(text: str, name: str) -> str | None:
    match = re.search(r"^## " + re.escape(name) + r"[ \t\r]*$", text, re.M)
    if not match:
        return None
    return re.split(r"^## ", text[match.end():], maxsplit=1, flags=re.M)[0]


def unwrap_backticks(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value.startswith("`") and value.endswith("`") and value.count("`") == 2:
        value = value[1:-1].strip()
    return value


def header_segment_with_line(text: str, key: str) -> tuple[str | None, int | None]:
    for line_no, line in enumerate(header_text(text).splitlines(), 1):
        if line.startswith("<!--"):
            continue
        for segment in line.rstrip("\r\n").split(" · "):
            name, sep, value = segment.partition(": ")
            if sep and name.strip() == key:
                return value.strip(), line_no
            if not sep and segment.strip() == key + ":":
                return "", line_no
    return None, None


def header_segment(text: str, key: str) -> str | None:
    return header_segment_with_line(text, key)[0]


ALLOWED_STAGES = {"code", "verify", "test", "review", "quality", "join", "check", "fix", "rebase", "pr"}


def parse_stages(text: str) -> tuple[list[str] | None, list[tuple[int, str]]]:
    raw, line_no = header_segment_with_line(text, "Stages")
    if raw is None:
        return None, []
    if not raw.strip():
        return [], [(line_no, "must list at least one stage")]
    stages: list[str] = []
    errors: list[tuple[int, str]] = []
    for part in raw.split(","):
        item = unwrap_backticks(part.strip())
        if not item:
            errors.append((line_no, "empty stage name"))
            continue
        if item not in ALLOWED_STAGES:
            errors.append((line_no, f"unknown stage {item}"))
            continue
        if item not in stages:
            stages.append(item)
    return stages, errors


def owns_tokens(value: str) -> list[str]:
    depth = 0
    ordered: list[str] = []
    for match in re.finditer(r"`([^`\n]+)`|([()])", value):
        if match.group(1) is not None:
            if depth == 0:
                ordered.append(match.group(1))
            continue
        depth += 1 if match.group(2) == "(" else -1
        depth = max(depth, 0)
    return ordered


def owns_paths(value: str) -> list[str]:
    paths: list[str] = []
    for token in owns_tokens(value):
        token = token.strip()
        if not token or any(c in token for c in " \t"):
            continue
        for suffix in ("/**", "/*", "/"):
            if token.endswith(suffix):
                token = token[: -len(suffix)]
                break
        if token and token not in paths:
            paths.append(token)
    return paths


def owns_covers_path(owns: list[str], path: str) -> bool:
    for own in owns:
        if path == own or path.startswith(own.rstrip("/") + "/"):
            return True
        if fnmatch.fnmatchcase(path, own):
            return True
    return False


BRIEF = SimpleNamespace(
    header_segment=header_segment,
    header_text=header_text,
    owns_covers_path=owns_covers_path,
    owns_paths=owns_paths,
    parse_stages=parse_stages,
    section_text=section_text,
    unfenced=unfenced,
    unwrap_backticks=unwrap_backticks,
)


class FakeConfig:
    def __init__(self, pm_dir="docs", shipped=None, workspace=False):
        self.pm_dir = pm_dir
        self.shipped = shipped
        self.workspace = workspace

    def workspace_header(self, cfg_path):
        return self.workspace

    def load_full(self, root, mode):
        values = {}
        if self.pm_dir is not None:
            values["pm.pm_dir"] = self.pm_dir
        return values, {}, "", ""

    def shipped_share_file(self, rel):
        return self.shipped


class FakeSafefile:
    def logs_fd(self, root):
        path = os.path.join(root, "build", "logs")
        os.makedirs(path, exist_ok=True)
        return os.open(path, os.O_RDONLY)

    def open_file(self, directory, name, flags):
        return os.open(name, flags | getattr(os, "O_NOFOLLOW", 0), dir_fd=directory)


class FakeRegistryError(Exception):
    pass


class FakeModels:
    RegistryError = FakeRegistryError

    def __init__(self, data=None):
        self.data = data if data is not None else {}

    def load_registry(self):
        if self.data is None:
            raise FakeRegistryError("no registry")
        return self.data

    def provider_matches(self, row, provider):
        if not provider:
            return True
        return row.get("provider") == provider

    def skip_reason(self, cand, excluded=(), include_ask=False, allowed_tools=None):
        if cand.get("status") not in (None, "active"):
            return "inactive"
        if cand.get("ask_first") and not include_ask:
            return "ask"
        if allowed_tools is not None and cand.get("tool") not in allowed_tools:
            return "tool"
        return None

    def provider_flags(self, cand):
        return cand.get("provider_flags", "")


def model_data():
    return {
        "routing": {"coding_high": ["codex-sol", "codex-terra", "deepseek-flash", "luna-relay"]},
        "model.codex-sol": {"tool": "codex", "id": "gpt-6.1-sol", "cost_class": "scarce", "ask_first": False, "family": "gpt", "roles": ["coding"], "launch": "agent-codex {ID} --model {model}", "quota_pool": "codex"},
        "model.codex-terra": {"tool": "codex", "id": "gpt-6.1-terra", "cost_class": "subscription", "ask_first": False, "family": "gpt", "roles": ["coding"], "launch": "agent-codex {ID} --model {model}", "quota_pool": "codex"},
        "model.deepseek-flash": {"tool": "deepseek", "id": "deepseek-v4.1-flash", "cost_class": "pay-per-use", "ask_first": False, "family": "deepseek", "roles": ["coding"], "launch": "agent-deepseek {ID} --effort {effort}", "quota_pool": "deepseek"},
        "model.luna-relay": {"tool": "codex", "id": "gpt-6-luna", "cost_class": "free-temp", "ask_first": False, "family": "gpt", "roles": ["coding"], "launch": "agent-codex {ID} --model {model}", "quota_pool": "codex"},
        "model.agy-hydrogen-high": {"tool": "agy", "id": "gemini-4-hydrogen-high", "cost_class": "subscription", "ask_first": False, "family": "gemini", "roles": ["coding"], "launch": "agent-agy {ID} --model {model}", "quota_pool": "agy"},
        "model.codex-astra": {"tool": "codex", "id": "gpt-6-astra", "cost_class": "scarce", "ask_first": True, "family": "gpt", "roles": ["coding"], "launch": "agent-codex {ID} --model {model}", "quota_pool": "codex"},
    }
