"""Typed run, chain and check record models (stdlib only; JSON Schema via the test extra).

Models keep field order, preserve unknown extra fields on read-modify-write, omit unset fields on dump, and never
coerce values. Readers parse through ``parse``/``from_data`` and writers dump with ``dump``/``to_dict``.
"""

from __future__ import annotations

import json
from collections.abc import Callable, Mapping
from dataclasses import MISSING, field, fields, make_dataclass
from typing import Any, ClassVar, Self, cast


class RecordModel:
    """Base mixin for ordered JSON record dataclasses with extras and unset-field tracking."""

    field_order: ClassVar[tuple[str, ...]] = ()
    field_names: ClassVar[frozenset[str]] = frozenset()
    nested_lists: ClassVar[dict[str, type[RecordModel]]] = {}

    def __setattr__(self, name: str, value: Any) -> None:
        object.__setattr__(self, name, value)
        if name.startswith("_") or self.__dict__.get("_initializing"):
            return
        cls = type(self)
        if name in cls.field_names:
            present = cast(set[str], self.__dict__.setdefault("_present", set()))
            present.add(name)
            order = cast(list[str], self.__dict__.setdefault("_order", []))
            if name not in order:
                order.append(name)

    @classmethod
    def from_data(cls, data: Any) -> Self:
        """Build a model from a mapping, preserving key order, extras and raw values."""
        if not isinstance(data, Mapping):
            raise TypeError("record must be a mapping")
        mapping = cast(Mapping[str, Any], data)
        model = cls.__new__(cls)
        object.__setattr__(model, "_initializing", True)
        for definition in fields(cast(Any, cls)):
            if definition.default is not MISSING:
                default: Any = definition.default
            elif definition.default_factory is not MISSING:
                default = definition.default_factory()
            else:
                default = None
            object.__setattr__(model, definition.name, default)
        present: set[str] = set()
        order: list[str] = []
        extra: dict[str, Any] = {}
        converted: dict[str, Any] = {}
        for key, value in mapping.items():
            if key in cls.field_names:
                nested = cls.nested_lists.get(key)
                if nested is not None and isinstance(value, list):
                    value = [
                        nested.from_data(cast(dict[str, Any], item)) if isinstance(item, dict) else item
                        for item in cast(list[Any], value)
                    ]
                converted[key] = value
                present.add(key)
            else:
                extra[key] = value
            order.append(key)
        for key, value in converted.items():
            object.__setattr__(model, key, value)
        object.__setattr__(model, "_present", present)
        object.__setattr__(model, "_order", order)
        object.__setattr__(model, "_extra", extra)
        object.__setattr__(model, "_initializing", False)
        return model

    @classmethod
    def parse(cls, text: str) -> Self | None:
        """Parse JSON record text; return None for invalid JSON or a non-object."""
        try:
            data = json.loads(text)
        except (ValueError, TypeError):
            return None
        if not isinstance(data, dict):
            return None
        return cls.from_data(cast(dict[str, Any], data))

    def _plain(self, value: Any) -> Any:
        if isinstance(value, RecordModel):
            return value.dump()
        if isinstance(value, list):
            return [self._plain(item) for item in cast(list[Any], value)]
        if isinstance(value, dict):
            return {key: self._plain(item) for key, item in cast(dict[str, Any], value).items()}
        return value

    def dump(self) -> dict[str, Any]:
        """Return the ordered mapping excluding unset fields and keeping extras in place."""
        result: dict[str, Any] = {}
        extra = cast(dict[str, Any], self.__dict__.get("_extra", {}))
        present = cast(set[str], self.__dict__.get("_present", set()))
        order = list(cast(list[str], self.__dict__.get("_order", [])))
        for key in self.field_order:
            if key in present and key not in order:
                order.append(key)
        for key in order:
            if key in self.field_names:
                if key in present:
                    result[key] = self._plain(getattr(self, key))
            elif key in extra:
                result[key] = self._plain(extra[key])
        return result

    def to_dict(self) -> dict[str, Any]:
        """Alias for dump()."""
        return self.dump()

    @property
    def data(self) -> dict[str, Any]:
        """Mapping view of the set fields and extras."""
        return self.dump()


def parse_data(model: type[RecordModel], text: str) -> dict[str, Any] | None:
    """Parse record text with the model; return its ordered mapping or None."""
    parsed = model.parse(text)
    return parsed.dump() if parsed is not None else None


def _wrap_init(cls: type[RecordModel], order: tuple[str, ...]) -> None:
    original_init = cast(Callable[..., None], cls.__init__)

    def _init(self: RecordModel, *args: Any, **kwargs: Any) -> None:
        provided: list[str] = []
        for name in order[: len(args)]:
            provided.append(name)
        for name in kwargs:
            if name in cls.field_names and name not in provided:
                provided.append(name)
        object.__setattr__(self, "_initializing", True)
        original_init(self, *args, **kwargs)
        object.__setattr__(self, "_present", set(provided))
        object.__setattr__(self, "_order", provided)
        object.__setattr__(self, "_extra", {})
        object.__setattr__(self, "_initializing", False)

    cls.__init__ = _init  # type: ignore[method-assign]


def _make_record(
    name: str,
    docstring: str,
    specs: tuple[tuple[Any, ...], ...],
    nested: dict[str, type[RecordModel]] | None = None,
) -> type[RecordModel]:
    definitions: list[Any] = []
    for spec in specs:
        if len(spec) == 2:
            definitions.append((str(spec[0]), spec[1]))
        else:
            definitions.append((str(spec[0]), spec[1], field(default=spec[2])))
    namespace = {"__doc__": docstring, "__module__": __name__}
    cls = cast(
        type[RecordModel],
        make_dataclass(name, cast(Any, definitions), bases=(RecordModel,), namespace=namespace),
    )
    order = tuple(str(spec[0]) for spec in specs)
    cls.field_order = order
    cls.field_names = frozenset(order)
    cls.nested_lists = nested or {}
    _wrap_init(cls, order)
    return cls


RUN_FIELDS: tuple[tuple[Any, ...], ...] = (
    ("id", str),
    ("agent", str),
    ("pid", int),
    ("cwd", str),
    ("started", str),
    ("log", str),
    ("status", str),
    ("runner", int | None, None),
    ("capMinutes", int | None, None),
    ("ended", str | None, None),
    ("brief", str | None, None),
    ("role", str | None, None),
    ("model", str | None, None),
    ("effort", str | None, None),
    ("sandbox", str | None, None),
    ("flags", str | None, None),
    ("provider", str | None, None),
    ("launcher", str | None, None),
    ("release", str | None, None),
    ("holder", int | None, None),
    ("sub_status", str | None, None),
    ("jail", bool | None, None),
    ("jailReason", str | None, None),
    ("readonly", bool | None, None),
    ("agentId", str | None, None),
    ("sessionId", str | None, None),
    ("account", str | None, None),
    ("edit_only", bool | None, None),
    ("pnpm", bool | None, None),
    ("preset", str | None, None),
    ("session", str | None, None),
    ("session_id", str | None, None),
    ("attached", bool | None, None),
    ("usage", dict[str, Any] | None, None),
    ("closed", str | None, None),
)

ATTEMPT_FIELDS: tuple[tuple[Any, ...], ...] = (
    ("reviewer", str),
    ("effort", str | None),
    ("start", str),
    ("end", str | None),
    ("elapsed", int | None),
    ("end_reason", str | None),
    ("verdict", str | None),
    ("archive", str | None),
)

CHAIN_FIELDS: tuple[tuple[Any, ...], ...] = (
    ("id", str),
    ("repo", str),
    ("root", str),
    ("roots", list[str]),
    ("logs_root", str),
    ("pid", int),
    ("pid_start", str),
    ("pool", str),
    ("owns", list[str]),
    ("owns_raw", list[str]),
    ("brief", str),
    ("started", str),
    ("state", str),
    ("phase", str),
    ("release", str | None, None),
    ("account", str | None, None),
    ("reviewer", str | None, None),
    ("review_attempts", list[Any] | None, None),
    ("review_started", str | None, None),
    ("review_target", int | None, None),
    ("review_cap", int | None, None),
    ("review_effort", str | None, None),
    ("review_over_target", bool | None, None),
    ("review_activity", str | None, None),
    ("phase_detail", str | None, None),
    ("phase_started", str | None, None),
    ("ended", str | None, None),
    ("timings", list[Any] | None, None),
)

CHECK_FIELDS: tuple[tuple[Any, ...], ...] = (
    ("id", str),
    ("repo", str),
    ("state", str),
    ("pid", int),
    ("started", str),
    ("finished", str | None),
    ("log", str),
    ("pr_url", str | None),
)

ReviewAttempt = _make_record(
    "ReviewAttempt", "One reviewer attempt nested in ChainRecord.review_attempts.", ATTEMPT_FIELDS
)
CHAIN_FIELDS_WITH_ATTEMPTS = tuple(
    (name, list[ReviewAttempt] | None, None) if name == "review_attempts" else (name, kind, *rest)
    for name, kind, *rest in CHAIN_FIELDS
)
RunRecord = _make_record(
    "RunRecord",
    "~/.agent-runs/<ID>.run.json written by bin/agent-run and hooks/claude-subagent.sh.",
    RUN_FIELDS,
)
ChainRecord = _make_record(
    "ChainRecord",
    "~/.agent-runs/chains/<ID>.json written by lib/chain_registry.py and lib/chain-flow.sh.",
    CHAIN_FIELDS_WITH_ATTEMPTS,
    nested={"review_attempts": ReviewAttempt},
)
CheckRecord = _make_record(
    "CheckRecord",
    "<runs>/checks/<ID>.json written by agentkit/cli/check_detach.py.",
    CHECK_FIELDS,
)
