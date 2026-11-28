"""Resolving the creation time a managed write must store.

The managed ``created_at`` role is written once per item: a later write of the
item keeps the creation time the item already stores, whatever value the caller
holds. Go and TypeScript realize that by writing the stored value back into the
caller's value, which they can mutate; a Python model is frequently a frozen
dataclass the runtime must never mutate, so the rule cannot live in the value.
It lives in the write instead — every put path asks the item what creation time
it stores, and a value that carries none stores that one.

That is also why there is no ledger here any more: remembering values by
identity, equality or hash made the guarantee depend on the object the caller
passed (an unhashable dataclass was silently untracked, a ``dataclasses.replace``
copy was a different value), which is exactly what set-once must not depend on.

Everything language-neutral about this rule lives in
``contract-tests/serialization/lifecycle-timestamps.yml``; this module is the
Python side of it.
"""

from __future__ import annotations

from collections.abc import Callable, Mapping
from typing import Any

from .model import AttributeDefinition


class WriteClock:
    """One write's clock: the first read is taken, every later read repeats it.

    The creating write stamps ``created_at`` and ``updated_at`` from the same
    instant, so a write that consults the clock has to consult it once.
    """

    __slots__ = ("_read", "_value")

    def __init__(self, read_clock: Callable[[], str]) -> None:
        self._read = read_clock
        self._value: str | None = None

    def __call__(self) -> str:
        if self._value is None:
            self._value = self._read()
        return self._value


def resolve_stored_created_at(
    client: Any,
    table_name: str,
    key: Mapping[str, Any],
    attribute: AttributeDefinition,
) -> str | None:
    """The creation time ``key`` already stores, or ``None`` if it stores none.

    Read consistently, because the write that follows must see the value the
    previous write stored: an eventually consistent read could miss a creation
    time written a moment ago and stamp a new one. Only the creation-time
    attribute is projected, so the read costs one small consistent request.

    A table the read cannot see answers ``None``: no item exists yet, and a
    missing table is reported by the write that needs it rather than here.
    """
    try:
        response = client.get_item(
            TableName=table_name,
            Key=dict(key),
            ConsistentRead=True,
            ProjectionExpression="#created_at",
            ExpressionAttributeNames={"#created_at": attribute.attribute_name},
        )
    except Exception as err:  # noqa: BLE001 - narrowed below
        if _is_missing_table(err):
            return None
        raise

    item = response.get("Item") or {}
    stored = item.get(attribute.attribute_name)
    if not isinstance(stored, Mapping):
        return None
    created_at = stored.get("S")
    if not isinstance(created_at, str) or created_at == "":
        return None
    return created_at


def stored_lifecycle_values(
    item: Any,
    dynamodb_item: Mapping[str, Any],
    attributes: Mapping[str, AttributeDefinition],
) -> dict[str, Any]:
    """The lifecycle values a write stored, keyed by model field name.

    A frozen model cannot hold what the write stored, so ``put`` returns a value
    that does: the caller keeps using the returned model instead of the one it
    passed.
    """
    stored: dict[str, Any] = {}
    for field_name, attr_def in attributes.items():
        if "created_at" not in attr_def.roles and "updated_at" not in attr_def.roles:
            continue
        value = dynamodb_item.get(attr_def.attribute_name)
        if isinstance(value, Mapping) and isinstance(value.get("S"), str):
            stored[field_name] = value["S"]
    return stored


def _is_missing_table(err: Exception) -> bool:
    response = getattr(err, "response", None)
    if not isinstance(response, Mapping):
        return False
    error = response.get("Error")
    if not isinstance(error, Mapping):
        return False
    return error.get("Code") == "ResourceNotFoundException"
