"""Which key a creation-time read answers for, and how many times it asks.

The batched creation-time read matches each response item back to the put that
asked for it. That match is a match on the *key value*, not on the text the caller
happened to render: DynamoDB stores Number attribute values in a canonical form
and answers in that form, so a transaction whose partition key is
``Decimal('3.0')`` names the item stored as ``3``. Matching the raw text instead
let the response item answer nothing, and the write then stamped the clock over an
existing creation time.

Two puts on one key are two writes of one item, which ``transact_write_items``
rejects on its own. ``batch_get_item`` refuses duplicate keys too, so the read must
ask once and let the write own that rejection.

The client below reproduces the service half of both rules: it stores and answers
Number attribute values in DynamoDB's canonical text, and it refuses two
operations on one item. Without that, an in-memory fake would answer in whatever
spelling the request used and neither rule could be tested.
"""

from __future__ import annotations

from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from decimal import Decimal
from typing import Any

import pytest
from botocore.exceptions import ClientError

from tabletheory_py import (
    ModelDefinition,
    StatefulDynamoDBClient,
    Table,
    TransactPut,
    ValidationError,
    theorydb_field,
)

_HELD_TABLE = "held_claims"
_TOKEN_TABLE = "claimed_tokens"
_FIXED_NOW = "2026-01-02T03:04:05.000006Z"
_SEEDED = "2019-05-06T07:08:09.000000001Z"
_DUPLICATE_ITEM_MESSAGE = "Transaction request cannot include multiple operations on one item"


@dataclass(frozen=True)
class NumericClaim:
    """A claim whose partition key is a number the caller spells itself."""

    pk: Decimal = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    value: str = theorydb_field(name="value", default="")
    created_at: str = theorydb_field(name="createdAt", roles=["created_at"], default="")
    updated_at: str = theorydb_field(name="updatedAt", roles=["updated_at"], default="")


def _dynamo_number_text(text: str) -> str:
    """The text DynamoDB stores for a Number attribute value.

    Canonical: no exponent, no leading zeros, no trailing fraction zeros. That is
    what the service answers with, whatever spelling the request used.
    """
    rendered = format(Decimal(text).normalize(), "f")
    return "0" if rendered in {"-0", "0"} else rendered


def _normalized(value: Any) -> Any:
    """Rewrite every Number attribute value in a request the way DynamoDB stores it."""
    if isinstance(value, Mapping):
        if set(value) == {"N"} and isinstance(value["N"], str):
            return {"N": _dynamo_number_text(value["N"])}
        return {key: _normalized(entry) for key, entry in value.items()}
    if isinstance(value, list):
        return [_normalized(entry) for entry in value]
    return value


class NormalizedNumberClient:
    """A client that behaves like DynamoDB about numbers and duplicate items.

    Everything the tests do not care about is delegated to the stateful fake.
    """

    def __init__(self, inner: StatefulDynamoDBClient) -> None:
        self._inner = inner
        self.write_attempts: list[dict[str, Any]] = []

    @property
    def calls(self) -> list[tuple[str, dict[str, Any]]]:
        return self._inner.calls

    def items(self, table_name: str) -> list[dict[str, Any]]:
        return self._inner.items(table_name)

    def seed(self, table_name: str, *items: dict[str, Any]) -> None:
        self._inner.seed(table_name, *items)

    def batch_get_item(self, **kwargs: Any) -> dict[str, Any]:
        return self._inner.batch_get_item(**_normalized(kwargs))

    def get_item(self, **kwargs: Any) -> dict[str, Any]:
        return self._inner.get_item(**_normalized(kwargs))

    def put_item(self, **kwargs: Any) -> dict[str, Any]:
        return self._inner.put_item(**_normalized(kwargs))

    def transact_write_items(self, **kwargs: Any) -> dict[str, Any]:
        normalized = _normalized(kwargs)
        self.write_attempts.append(normalized)
        _reject_duplicate_items(normalized.get("TransactItems") or [])
        return self._inner.transact_write_items(**normalized)


def _reject_duplicate_items(transact_items: Sequence[Mapping[str, Any]]) -> None:
    """Refuse two operations on one item, exactly as ``transact_write_items`` does."""
    seen: set[str] = set()
    for entry in transact_items:
        op = (
            entry.get("Put")
            or entry.get("Delete")
            or entry.get("Update")
            or entry.get("ConditionCheck")
            or {}
        )
        # DynamoDB rejects two operations on one *item*, so the identity is the
        # table and the key attributes — not the payload the write carries.
        item = op.get("Item") or op.get("Key") or {}
        key = {name: item[name] for name in ("PK", "SK") if name in item}
        identity = f"{op.get('TableName')}\x00{key!r}"
        if identity in seen:
            raise ClientError(
                {"Error": {"Code": "ValidationException", "Message": _DUPLICATE_ITEM_MESSAGE}},
                "TransactWriteItems",
            )
        seen.add(identity)


def _table(client: Any, table_name: str = _HELD_TABLE) -> Table[NumericClaim]:
    model = ModelDefinition.from_dataclass(NumericClaim, table_name=table_name)
    return Table(model, client=client, now=lambda: _FIXED_NOW)


def _seed(client: NormalizedNumberClient, table_name: str, pk: str, created_at: str) -> None:
    client.seed(
        table_name,
        {"PK": {"N": pk}, "SK": {"S": "STATE"}, "createdAt": {"S": created_at}},
    )


def _stored_created_at(client: NormalizedNumberClient, table_name: str, pk: str) -> str:
    for item in client.items(table_name):
        if item["PK"]["N"] == pk and item["SK"]["S"] == "STATE":
            return str(item["createdAt"]["S"])
    raise AssertionError(f"the fake must have stored {pk} in {table_name}")


def _read_requests(client: NormalizedNumberClient) -> list[dict[str, Any]]:
    return [kwargs for name, kwargs in client.calls if name == "batch_get_item"]


@pytest.mark.parametrize(
    ("spelling", "stored"),
    [
        (Decimal("3.0"), "3"),
        (Decimal("0.50"), "0.5"),
        (Decimal("1E5"), "100000"),
    ],
)
def test_a_non_canonical_number_key_keeps_the_stored_creation_time(spelling: Decimal, stored: str) -> None:
    """A key DynamoDB normalizes must still answer for the item it names."""
    client = NormalizedNumberClient(StatefulDynamoDBClient())
    _seed(client, _HELD_TABLE, stored, _SEEDED)

    table = _table(client)
    table.transact_write([TransactPut(NumericClaim(pk=spelling, sk="STATE", value="re-held"))])

    assert _stored_created_at(client, _HELD_TABLE, stored) == _SEEDED, (
        "a transaction whose key DynamoDB normalizes must keep the stored creation time"
    )


def test_a_canonical_number_key_keeps_the_stored_creation_time() -> None:
    """The control: the spelling that already matched keeps matching."""
    client = NormalizedNumberClient(StatefulDynamoDBClient())
    _seed(client, _HELD_TABLE, "1", _SEEDED)

    table = _table(client)
    table.transact_write([TransactPut(NumericClaim(pk=Decimal("1"), sk="STATE", value="re-held"))])

    assert _stored_created_at(client, _HELD_TABLE, "1") == _SEEDED


def test_a_plain_put_with_a_non_canonical_number_key_keeps_the_stored_creation_time() -> None:
    """The single-put path reads its own item, and keeps the same rule."""
    client = NormalizedNumberClient(StatefulDynamoDBClient())
    _seed(client, _HELD_TABLE, "2", _SEEDED)

    table = _table(client)
    table.put(NumericClaim(pk=Decimal("2.0"), sk="STATE", value="written"))

    assert _stored_created_at(client, _HELD_TABLE, "2") == _SEEDED


def test_two_puts_on_one_key_read_the_key_once() -> None:
    """One read serves both puts, and the write owns the duplicate rejection."""
    client = NormalizedNumberClient(StatefulDynamoDBClient())
    _seed(client, _HELD_TABLE, "7", _SEEDED)

    table = _table(client)
    client.calls.clear()
    client.write_attempts.clear()
    with pytest.raises(ValidationError) as caught:
        table.transact_write(
            [
                TransactPut(NumericClaim(pk=Decimal("7"), sk="STATE", value="first")),
                TransactPut(NumericClaim(pk=Decimal("7"), sk="STATE", value="second")),
            ]
        )

    assert _DUPLICATE_ITEM_MESSAGE in str(caught.value), (
        "the transaction must reach transact_write_items' own duplicate-item rejection"
    )
    assert "creation time" not in str(caught.value), (
        "the creation-time read must not brand a duplicate-item transaction"
    )

    reads = _read_requests(client)
    assert len(reads) == 1, "both puts share one read request"
    assert len(reads[0]["RequestItems"][_HELD_TABLE]["Keys"]) == 1, "one read asks for the key once"
    assert len(client.write_attempts) == 1, "the transaction's own write is attempted"
    assert len(client.write_attempts[0]["TransactItems"]) == 2, "both puts reach the write, unchanged"


def test_creation_time_reads_are_grouped_per_table() -> None:
    """Every table's keys are read in that table's own request.

    Python's public transaction API is per table — ``Table.transact_write`` holds
    the actions of the table it belongs to — so a two-table transaction cannot be
    expressed here. What can be asserted is the grouping the batched read does:
    a table's request names that table and only that table's keys, and the items
    of both tables keep their own creation times.
    """
    client = NormalizedNumberClient(StatefulDynamoDBClient())
    _seed(client, _HELD_TABLE, "8", _SEEDED)
    _seed(client, _TOKEN_TABLE, "9", "2020-06-07T08:09:10.000000002Z")

    client.calls.clear()
    _table(client).transact_write([TransactPut(NumericClaim(pk=Decimal("8"), sk="STATE", value="re-held"))])
    _table(client, _TOKEN_TABLE).transact_write([TransactPut(NumericClaim(pk=Decimal("9"), sk="STATE"))])

    reads = _read_requests(client)
    assert len(reads) == 2, "each table's puts are read in their own request"
    assert [list(read["RequestItems"]) for read in reads] == [[_HELD_TABLE], [_TOKEN_TABLE]], (
        "a table's read names that table alone"
    )
    assert [
        len(read["RequestItems"][table]["Keys"])
        for read, table in zip(reads, (_HELD_TABLE, _TOKEN_TABLE), strict=True)
    ] == [
        1,
        1,
    ], "each read carries its own table's key"

    assert _stored_created_at(client, _HELD_TABLE, "8") == _SEEDED
    assert _stored_created_at(client, _TOKEN_TABLE, "9") == "2020-06-07T08:09:10.000000002Z"


def test_repro_row09_key_framing_inside_a_value_is_a_different_key() -> None:
    """A key *value* holding the identity framing must not merge two items.

    Scan row 09: the identity used to be ``name=value`` components joined by NUL,
    so a value holding the separator plus the next component's framing rendered
    the identity of a genuinely different key. Only one of the two keys was read
    and the other item was written with that item's stored creation time.
    """
    from tabletheory_py.lifecycle import _key_identity

    first = {"PK": {"S": "x\x00SK=S:y"}, "SK": {"S": "z"}}
    second = {"PK": {"S": "x"}, "SK": {"S": "y\x00SK=S:z"}}

    first_identity = _key_identity(first, ("PK", "SK"))
    second_identity = _key_identity(second, ("PK", "SK"))
    assert first_identity is not None and second_identity is not None
    assert first_identity != second_identity, "two distinct items must not share an identity"

    # The same key renders one identity, whatever order the names arrive in.
    reordered = {"SK": {"S": "z"}, "PK": {"S": "x\x00SK=S:y"}}
    assert _key_identity(reordered, ("PK", "SK")) == first_identity
