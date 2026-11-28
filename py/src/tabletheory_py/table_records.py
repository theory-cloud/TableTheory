"""The item writer: one model value to one DynamoDB item.

It lives beside ``table.py`` because the writer is the part of the table that
every write path — put, save, batch put, transactional put — shares and the part
the maintainability budget keeps out of the table module itself. ``Table`` keeps
``_to_item`` as the entry point its consumers already call.
"""

from __future__ import annotations

from collections.abc import Mapping
from dataclasses import fields, is_dataclass, replace
from datetime import datetime
from typing import TYPE_CHECKING, Any, cast

from .encryption_support import record_binding_from_item
from .errors import ValidationError
from .lifecycle import WriteClock, resolve_stored_created_at, stored_lifecycle_values

if TYPE_CHECKING:  # pragma: no cover - typing only
    from .table import Table


def is_empty(value: Any) -> bool:
    if value is None:
        return True
    if isinstance(value, datetime):
        return (
            value.year == datetime.min.year
            and value.month == datetime.min.month
            and value.day == datetime.min.day
            and value.hour == 0
            and value.minute == 0
            and value.second == 0
            and value.microsecond == 0
        )
    if value is False:
        return True
    if value == 0:
        return True
    if isinstance(value, (str, bytes, bytearray)) and len(value) == 0:
        return True
    if is_dataclass(value) and not isinstance(value, type):
        return len(fields(value)) == 0
    if isinstance(value, Mapping):
        return len(value) == 0
    if isinstance(value, (list, set, tuple)):
        return len(value) == 0
    return False


def to_item(
    table: Table[Any],
    item: Any,
    *,
    stored_created_at: str | None = None,
) -> dict[str, Any]:
    """Serialize one model value to one DynamoDB item, stamping lifecycle roles.

    ``created_at`` is written once per item: a value that carries one keeps it,
    a value that carries none stores the creation time the item already stores
    (resolved by the caller, whose write is what the rule belongs to), and only a
    value the item does not answer for takes this write's clock. ``updated_at``
    takes this write's clock. A role the model did not opt into is never touched.
    """
    if not is_dataclass(item):
        raise ValidationError("item must be a dataclass instance")

    binding = record_binding_from_item(table, item)
    clock = WriteClock(table._now)

    out: dict[str, Any] = {}
    for field_name, attr_def in table._model.attributes.items():
        value = getattr(item, field_name)
        is_created_at = "created_at" in attr_def.roles
        if is_created_at or "updated_at" in attr_def.roles:
            if not is_created_at:
                value = clock()
            elif is_empty(value):
                value = stored_created_at if stored_created_at is not None else clock()
        elif "version" in attr_def.roles and is_empty(value):
            value = 0
        if attr_def.omitempty and is_empty(value):
            continue
        out[attr_def.attribute_name] = table._serialize_attr_value(
            attr_def,
            value,
            binding=binding,
        )

    if table._model.pk.attribute_name not in out:
        raise ValidationError("missing pk")
    if table._model.sk is not None and table._model.sk.attribute_name not in out:
        raise ValidationError("missing sk")

    return out


def stored_created_at_for(table: Table[Any], item: Any) -> str | None:
    """The creation time this write must keep, asked of the item it targets.

    Set-once belongs to the write, not to the value the caller holds: a value that
    carries a creation time stores it, and a value that carries none stores what
    the item already stores. Nothing here depends on the object's identity,
    equality or hash, so a copy, a reload, a literal and a value this runtime
    never saw all behave the same way.
    """
    created_at = table._attribute_by_role("created_at")
    if created_at is None:
        return None
    if not is_empty(getattr(item, created_at.python_name)):
        return None

    pk = getattr(item, table._model.pk.python_name)
    sk = getattr(item, table._model.sk.python_name) if table._model.sk is not None else None
    key = table._to_key(pk, sk)
    return resolve_stored_created_at(table._client, table._table_name, key, created_at)


def stored_model(table: Table[Any], item: Any, dynamodb_item: Mapping[str, Any]) -> Any:
    """The value that carries what this write stored.

    A mutable model is updated in place and returned; a frozen model cannot be
    mutated, so an updated copy is returned instead. Callers that keep writing a
    frozen model keep the returned value — the documented pattern for ``put``.
    """
    stored = stored_lifecycle_values(item, dynamodb_item, table._model.attributes)
    if not stored:
        return item

    changed = False
    for field_name, value in stored.items():
        try:
            setattr(item, field_name, value)
        except (AttributeError, TypeError):
            changed = True

    if not changed:
        return item
    if not is_dataclass(item) or isinstance(item, type):
        return item
    return cast(Any, replace(item, **stored))
