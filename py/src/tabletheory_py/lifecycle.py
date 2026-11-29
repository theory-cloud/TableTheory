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

import time
from collections.abc import Callable, Mapping, Sequence
from typing import Any

from .errors import BatchRetryExceededError
from .model import AttributeDefinition

# DynamoDB's limits and the retry budget for one batched creation-time read.
_BATCH_GET_MAX_KEYS = 100
_BATCH_GET_MAX_ATTEMPTS = 4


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


def resolve_stored_created_at_batch(
    client: Any,
    table_name: str,
    attribute: AttributeDefinition,
    keys: Sequence[Mapping[str, Any]],
) -> list[str | None]:
    """The creation times ``keys`` already store, read together.

    A transactional put that carries no creation time keeps the one the item
    stores, which is a read per put, and a transaction can hold 100 puts. The
    questions are therefore collected and asked in batched, consistent requests —
    100 keys each, with unprocessed keys retried — so a 54-put transaction costs
    one round trip before ``transact_write_items``, not 54.

    A key the read does not answer for is a write that creates its item, and its
    result is ``None``: the caller stamps the write clock. A table the read cannot
    see answers ``None`` for every key, and the write reports it.
    """
    stored: list[str | None] = [None] * len(keys)
    for start in range(0, len(keys), _BATCH_GET_MAX_KEYS):
        chunk = list(keys[start : start + _BATCH_GET_MAX_KEYS])
        _read_creation_time_chunk(client, table_name, attribute, chunk, start, stored)
    return stored


def _read_creation_time_chunk(
    client: Any,
    table_name: str,
    attribute: AttributeDefinition,
    keys: Sequence[Mapping[str, Any]],
    offset: int,
    stored: list[str | None],
) -> None:
    """Read one chunk of keys and record what it found, retrying unprocessed ones."""
    key_names = sorted(keys[0]) if keys else []
    attribute_names = {"#created_at": attribute.attribute_name}
    for index, name in enumerate(key_names):
        attribute_names[f"#key{index}"] = name
    projection = ", ".join(["#created_at", *(f"#key{index}" for index in range(len(key_names)))])

    positions = {
        identity: index
        for index, identity in enumerate(_key_identities(keys, key_names))
        if identity is not None
    }

    pending = list(keys)
    attempt = 0
    while True:
        try:
            response = client.batch_get_item(
                RequestItems={
                    table_name: {
                        "Keys": pending,
                        # A transactional put must see the creation time the
                        # previous write stored: an eventually consistent read
                        # could miss a value written a moment ago.
                        "ConsistentRead": True,
                        "ProjectionExpression": projection,
                        "ExpressionAttributeNames": attribute_names,
                    }
                }
            )
        except Exception as err:  # noqa: BLE001 - narrowed below
            if _is_missing_table(err):
                return
            raise

        responses = (response.get("Responses") or {}).get(table_name) or []
        for item in responses:
            identity = _key_identity(item, key_names)
            position = positions.get(identity) if identity is not None else None
            if position is None:
                continue
            value = item.get(attribute.attribute_name)
            if isinstance(value, Mapping) and isinstance(value.get("S"), str) and value["S"]:
                stored[offset + position] = value["S"]

        unprocessed = ((response.get("UnprocessedKeys") or {}).get(table_name) or {}).get("Keys") or []
        if not unprocessed:
            return
        if attempt >= _BATCH_GET_MAX_ATTEMPTS:
            raise BatchRetryExceededError(operation="batch_get", unprocessed_count=len(unprocessed))
        attempt += 1
        time.sleep(0.1 * (2.0 ** (attempt - 1)))
        pending = list(unprocessed)


def _key_identities(keys: Sequence[Mapping[str, Any]], key_names: Sequence[str]) -> list[str | None]:
    return [_key_identity(key, key_names) for key in keys]


def _key_identity(item: Mapping[str, Any], key_names: Sequence[str]) -> str | None:
    """Identify an item by its key values, so a response item matches its request.

    Two equal keys render the same identity and two different keys do not; a key
    whose value this runtime cannot render has no identity, and its write keeps
    the clock value it prepared.
    """
    if not key_names:
        return None
    parts: list[str] = []
    for name in key_names:
        value = item.get(name)
        if not isinstance(value, Mapping):
            return None
        if isinstance(value.get("S"), str):
            parts.append(f"{name}=S:{value['S']}")
        elif isinstance(value.get("N"), str):
            parts.append(f"{name}=N:{value['N']}")
        elif isinstance(value.get("B"), (bytes, bytearray)):
            parts.append(f"{name}=B:{bytes(value['B'])!r}")
        else:
            return None
    return "\x00".join(parts)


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
