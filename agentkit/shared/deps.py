"""Runtime bindings for legacy lib services, registered by the lib/pipeline.py shim."""
from __future__ import annotations

_NAMES = ("brief", "config", "models", "safefile")

brief = None
config = None
models = None
safefile = None


def configure(**services) -> None:
    unknown = sorted(set(services) - set(_NAMES))
    if unknown:
        raise ValueError("unknown service: " + ", ".join(unknown))
    for name, value in services.items():
        globals()[name] = value


def resolve_coder_model_key(data: dict, tool: str, model: str = "", provider: str = "") -> str | None:
    rows = [
        (key[6:], row)
        for key, row in data.items()
        if key.startswith("model.") and isinstance(row, dict) and row.get("tool") == tool
    ]
    matched = [(name, row) for name, row in rows if models.provider_matches(row, provider)]
    if model:
        by_id = [
            (name, row)
            for name, row in matched
            if row.get("id") == model or name == model or name == f"{tool}-{model}"
        ]
        if by_id:
            return by_id[0][0]
        by_any = [
            (name, row)
            for name, row in rows
            if row.get("id") == model or name == model or name == f"{tool}-{model}"
        ]
        if by_any:
            return by_any[0][0]
        return None
    defaults = [(name, row) for name, row in matched if row.get("tool_default")]
    if defaults:
        return defaults[0][0]
    if len(matched) == 1:
        return matched[0][0]
    return None
