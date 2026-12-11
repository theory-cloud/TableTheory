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

    # Every position a key names, and one request key per distinct identity:
    # two puts on one key are two writes of one item, which transact_write_items
    # rejects on its own, and batch_get_item refuses duplicate keys. Asking once
    # lets the write own that rejection, and the one answer serves both puts.
    positions: dict[str, list[int]] = {}
    unique: list[Mapping[str, Any]] = []
    for index, key in enumerate(keys):
        identity = _key_identity(key, key_names)
        if identity is None:
            unique.append(key)
            continue
        known = positions.get(identity)
        if known is None:
            positions[identity] = [index]
            unique.append(key)
            continue
        known.append(index)

    pending = unique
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
            targets = positions.get(identity) if identity is not None else None
            if not targets:
                continue
            value = item.get(attribute.attribute_name)
            if not isinstance(value, Mapping):
                continue
            if not isinstance(value.get("S"), str) or not value["S"]:
                continue
            for position in targets:
                stored[offset + position] = value["S"]

        unprocessed = ((response.get("UnprocessedKeys") or {}).get(table_name) or {}).get("Keys") or []
        if not unprocessed:
            return
        if attempt >= _BATCH_GET_MAX_ATTEMPTS:
            raise BatchRetryExceededError(operation="batch_get", unprocessed_count=len(unprocessed))
        attempt += 1
        time.sleep(0.1 * (2.0 ** (attempt - 1)))
        pending = list(unprocessed)


def _key_identity(item: Mapping[str, Any], key_names: Sequence[str]) -> str | None:
    """Identify an item by its key values, so a response item matches its request.

    The identity is the value, not the spelling of it: DynamoDB stores Number
    attribute values in a canonical form and echoes that form back, so a key the
    caller spelled ``Decimal('3.0')`` answers for the item stored as ``3``.
    Comparing the raw text would let a response item match nothing, and the
    creation time the item does store would be silently replaced by the write
    clock. Strings and binary values are compared exactly.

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
            parts.append(_identity_part(name, f"S:{value['S']}"))
        elif isinstance(value.get("N"), str):
            canonical = _canonical_number_text(value["N"])
            # A number this runtime cannot read is matched by its exact text: it
            # can only answer for a response that spells it the same way.
            parts.append(_identity_part(name, f"N:{canonical if canonical is not None else value['N']}"))
        elif isinstance(value.get("B"), (bytes, bytearray)):
            parts.append(_identity_part(name, f"B:{bytes(value['B'])!r}"))
        else:
            return None
    return "\x00".join(parts)


def _identity_part(name: str, part: str) -> str:
    """Render one key component so two different keys cannot share an identity.

    The value is length-prefixed, so a separator that occurs inside a key
    *value* cannot make two distinct items render one identity. Without the
    prefix, a string key holding the separator and the next component's framing
    renders another key's identity, and the second item is written with the first
    item's stored creation time instead of its own.
    """
    return f"{name}={len(part)}:{part}"


def _canonical_number_text(text: str) -> str | None:
    """Render a Number attribute value in the one form every spelling of it shares.

    ``3``, ``3.0`` and ``03.00`` render alike, ``0.50`` and ``5E-1`` render alike,
    and ``1e+21`` renders like ``1000000000000000000000``. The form is the digits
    of the number without leading or trailing zeros, followed by the decimal
    exponent, so it is exact — no float rounding and no ``Decimal`` context — and
    it admits no two spellings of one value.

    ``None`` means the text is not a number this runtime can read.
    """
    trimmed = text.strip()
    if not trimmed:
        return None

    negative = False
    if trimmed[0] in "+-":
        negative = trimmed[0] == "-"
        trimmed = trimmed[1:]

    mantissa = trimmed
    exponent = 0
    for marker in ("e", "E"):
        index = mantissa.find(marker)
        if index >= 0:
            exponent_text = mantissa[index + 1 :]
            if not _is_signed_digits(exponent_text):
                return None
            exponent = int(exponent_text)
            mantissa = mantissa[:index]
            break

    integer_part, _dot, fraction_part = mantissa.partition(".")
    if not integer_part and not fraction_part:
        return None
    digits = integer_part + fraction_part
    if not digits.isascii() or not digits.isdigit():
        return None
    exponent -= len(fraction_part)

    digits = digits.lstrip("0")
    if not digits:
        # Every spelling of zero is the same number, signed or not.
        return "0"
    without_trailing_zeros = digits.rstrip("0")
    exponent += len(digits) - len(without_trailing_zeros)
    return f"{'-' if negative else ''}{without_trailing_zeros}e{exponent}"


def _is_signed_digits(text: str) -> bool:
    if text[:1] in "+-":
        text = text[1:]
    return bool(text) and text.isascii() and text.isdigit()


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
