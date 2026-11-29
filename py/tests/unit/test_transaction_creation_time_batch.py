"""The batched, non-serial half of the transaction creation-time rule.

A transactional put that carries no creation time keeps the creation time the item
it targets already stores. That is a read per put, and a transaction can hold 100
puts, so the Python runtime collects the questions and asks them in batched,
consistent requests — 100 keys each — instead of one ``get_item`` per put.

Context note: the Python public API is synchronous and carries no execute context,
so the deadline half of this rule has no Python counterpart to honour — there is no
caller context to thread into the reads. The batching half applies in full, and it
is what this suite pins. Go and TypeScript carry both halves.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from tabletheory_py import (
    ModelDefinition,
    StatefulDynamoDBClient,
    Table,
    TransactPut,
    theorydb_field,
)

_TABLE_NAME = "held_claims"
_FIXED_NOW = "2026-01-02T03:04:05.000006Z"


@dataclass(frozen=True)
class HeldClaim:
    pk: str = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    value: str = theorydb_field(name="value", default="")
    created_at: str = theorydb_field(name="createdAt", roles=["created_at"], default="")
    updated_at: str = theorydb_field(name="updatedAt", roles=["updated_at"], default="")


def _table(client: StatefulDynamoDBClient) -> Table[HeldClaim]:
    model = ModelDefinition.from_dataclass(HeldClaim, table_name=_TABLE_NAME)
    return Table(model, client=client, now=lambda: _FIXED_NOW)


def _claim_key(index: int) -> tuple[str, str]:
    return (f"CLAIM#{index:03d}", "STATE")


def _seed(client: StatefulDynamoDBClient, pk: str, created_at: str) -> None:
    client.put_item(
        TableName=_TABLE_NAME,
        Item={"PK": {"S": pk}, "SK": {"S": "STATE"}, "createdAt": {"S": created_at}},
    )


def _stored_created_at(client: StatefulDynamoDBClient, pk: str) -> str:
    for item in client.items(_TABLE_NAME):
        if item["PK"]["S"] == pk and item["SK"]["S"] == "STATE":
            return str(item["createdAt"]["S"])
    raise AssertionError(f"the fake must have stored {pk}")


def _call_names(client: StatefulDynamoDBClient) -> list[str]:
    return [name for name, _kwargs in client.calls]


def test_a_54_put_transaction_reads_the_creation_times_in_one_request() -> None:
    client = StatefulDynamoDBClient()
    seeded: list[str] = []
    for index in range(54):
        pk, _sk = _claim_key(index)
        stored_at = f"2019-05-06T07:08:{index:02d}.00000000{index % 10}Z"
        seeded.append(stored_at)
        _seed(client, pk, stored_at)

    table = _table(client)
    actions: list[Any] = [
        TransactPut(HeldClaim(pk=_claim_key(index)[0], sk=_claim_key(index)[1], value="re-held"))
        for index in range(54)
    ]
    client.calls.clear()
    table.transact_write(actions)

    names = _call_names(client)
    assert names.count("batch_get_item") == 1, "54 puts must cost one read request"
    assert names.count("get_item") == 0, "no put may cost its own read request"
    assert names.count("transact_write_items") == 1, "the transaction is still one write"

    request = next(kwargs for name, kwargs in client.calls if name == "batch_get_item")
    keys = request["RequestItems"][_TABLE_NAME]["Keys"]
    assert len(keys) == 54, "one request carries every key"
    assert request["RequestItems"][_TABLE_NAME]["ConsistentRead"] is True, (
        "the read must see what the previous write stored"
    )

    for index in range(54):
        assert _stored_created_at(client, _claim_key(index)[0]) == seeded[index], (
            "re-holding a claim must keep the creation time it already stored"
        )


def test_a_put_the_read_does_not_answer_for_is_the_creation() -> None:
    client = StatefulDynamoDBClient()
    pk, sk = _claim_key(0)
    _seed(client, pk, "2019-05-06T07:08:09.000000001Z")

    table = _table(client)
    client.calls.clear()
    table.transact_write(
        [
            TransactPut(HeldClaim(pk=pk, sk=sk)),
            TransactPut(HeldClaim(pk="CLAIM#NEW", sk="STATE")),
        ]
    )

    assert _call_names(client).count("batch_get_item") == 1, "both puts share one read request"
    assert _stored_created_at(client, pk) == "2019-05-06T07:08:09.000000001Z", (
        "an existing item keeps its creation time"
    )
    assert _stored_created_at(client, "CLAIM#NEW") == _FIXED_NOW, "a new item takes the clock"


def test_the_reader_chunks_at_the_batch_limit() -> None:
    """DynamoDB accepts 100 keys per ``batch_get_item``; a transaction holds at most 100, so the
    chunk boundary is asserted on the reader itself rather than through a transaction."""
    from tabletheory_py.lifecycle import resolve_stored_created_at_batch

    client = StatefulDynamoDBClient()
    table = _table(client)
    created_at = table._attribute_by_role("created_at")
    keys = [{"PK": {"S": f"CLAIM#{index:03d}"}, "SK": {"S": "STATE"}} for index in range(150)]

    client.calls.clear()
    stored = resolve_stored_created_at_batch(client, _TABLE_NAME, created_at, keys)

    sizes = [
        len(kwargs["RequestItems"][_TABLE_NAME]["Keys"])
        for name, kwargs in client.calls
        if name == "batch_get_item"
    ]
    assert sizes == [100, 50], "150 keys are two requests"
    assert stored == [None] * 150, "an item that does not exist yet answers nothing"
