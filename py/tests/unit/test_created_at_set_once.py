"""Managed created_at is set exactly once per item, on every Python write path.

The rule belongs to the write, not to the model value the caller holds: a value
that carries no creation time stores the one the item already stores. That is
what makes it hold for a frozen dataclass — which the runtime must never mutate —
and for the journeys that used to lose it: an unhashable model (a dict payload),
a ``dataclasses.replace`` copy written with no read in between, a batch put and a
transactional put.

The three reproductions named by the round-one review are covered here by name,
plus the journey a caller actually walks through all four put paths.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any

import yaml

from tabletheory_py import (
    ModelDefinition,
    StatefulDynamoDBClient,
    Table,
    TransactPut,
    theorydb_field,
)

_TABLE_NAME = "created_at_set_once"
_TIMESTAMPS_TABLE_PATH = (
    Path(__file__).resolve().parents[3] / "contract-tests" / "serialization" / "lifecycle-timestamps.yml"
)


@dataclass(frozen=True)
class FrozenEvent:
    """A frozen managed model, the shipped shape for Python consumers."""

    pk: str = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    nickname: str = theorydb_field(name="nickname", omitempty=True, default="")
    payload: dict[str, Any] | None = theorydb_field(name="payload", json=True, default=None)
    created_at: str = theorydb_field(name="createdAt", roles=["created_at"], default="")
    updated_at: str = theorydb_field(name="updatedAt", roles=["updated_at"], default="")


def _fixture() -> dict[str, Any]:
    assert _TIMESTAMPS_TABLE_PATH.is_file(), (
        f"the shared managed-timestamp table must exist at {_TIMESTAMPS_TABLE_PATH}"
    )
    fixture = yaml.safe_load(_TIMESTAMPS_TABLE_PATH.read_text(encoding="utf-8"))
    assert isinstance(fixture, dict)
    return fixture


def _clock(stamps: dict[str, str], extra: tuple[str, ...] = ()) -> Callable[[], str]:
    """An advancing clock that does not clamp, so a still update time fails."""
    sequence = [stamps["advancing_first"], stamps["advancing_second"], stamps["advancing_third"], *extra]
    calls = 0

    def advancing() -> str:
        nonlocal calls
        value = sequence[min(calls, len(sequence) - 1)]
        calls += 1
        return value

    return advancing


def _table(clock: Callable[[], str]) -> tuple[Table[FrozenEvent], StatefulDynamoDBClient]:
    client = StatefulDynamoDBClient()
    table: Table[FrozenEvent] = Table(
        ModelDefinition.from_dataclass(FrozenEvent, table_name=_TABLE_NAME),
        client=client,
        now=clock,
    )
    return table, client


def _stored(client: StatefulDynamoDBClient) -> dict[str, Any]:
    items = client.items(_TABLE_NAME)
    assert len(items) == 1, "the fake must have stored exactly one item"
    return items[0]


def _uncreated(nickname: str, payload: dict[str, Any] | None = None) -> FrozenEvent:
    """A value for the same item that carries no creation time."""
    return FrozenEvent(pk="SET#ONCE", sk="STATE", nickname=nickname, payload=payload)


def test_frozen_model_with_a_dict_payload_keeps_its_creation_time() -> None:
    """SAN-TTG1-02: an unhashable model was invisible to the value-keyed record.

    A dict payload makes the frozen dataclass unhashable, so the earlier
    identity-keyed bookkeeping silently lost it and the second put restamped the
    item's creation time.
    """
    fixture = _fixture()
    table, client = _table(_clock(fixture["stamps"]))

    event = _uncreated("v0", payload={"evidence": {"kind": "note"}})
    table.put(event)
    created_at = _stored(client)["createdAt"]["S"]

    # The same object, put again.
    table.put(event)
    assert _stored(client)["createdAt"]["S"] == created_at, (
        "a repeated put of an unhashable frozen model must keep its creation time"
    )

    # And a copy of it with a changed payload, with no read in between.
    table.put(replace(event, payload={"evidence": {"kind": "note", "rev": 2}}))
    assert _stored(client)["createdAt"]["S"] == created_at, (
        "a modified copy of an unhashable frozen model must keep its creation time"
    )


def test_frozen_model_replaced_between_puts_keeps_its_creation_time() -> None:
    """ADV-TTG1-R1-01: a dataclasses.replace copy with no read in between.

    The value the caller holds never carries the creation time the runtime
    stored — a frozen model cannot hold it — so the copy carries nothing either.
    Only the write can know the stored value.
    """
    fixture = _fixture()
    table, client = _table(_clock(fixture["stamps"]))

    event = _uncreated("v0")
    table.put(event)
    created_at = _stored(client)["createdAt"]["S"]

    modified = replace(event, nickname="v1")
    assert modified.created_at == "", "the caller's copy carries no creation time"
    table.put(modified)

    assert _stored(client)["createdAt"]["S"] == created_at, (
        "a replace copy put with no read in between must keep the creation time"
    )


def test_every_put_path_keeps_the_creation_time() -> None:
    """The journey: put, a modified copy, a batch put, then a transactional put."""
    fixture = _fixture()
    # Four writes, so the sequence carries four distinct instants: an update time
    # that never moved must fail rather than pass because the clock ran out.
    table, client = _table(
        _clock(fixture["stamps"], extra=("2026-01-02T03:04:08.000000004Z", "2026-01-02T03:04:09.000000005Z"))
    )

    table.put(_uncreated("v0"))
    created_at = _stored(client)["createdAt"]["S"]
    updated_at = _stored(client)["updatedAt"]["S"]

    table.put(_uncreated("v1"))
    assert _stored(client)["createdAt"]["S"] == created_at, "a modified copy put"
    assert _stored(client)["updatedAt"]["S"] != updated_at, "a put advances the update time"
    updated_at = _stored(client)["updatedAt"]["S"]

    table.batch_write(puts=[_uncreated("v2")])
    assert _stored(client)["createdAt"]["S"] == created_at, "a batch put"
    assert _stored(client)["updatedAt"]["S"] != updated_at, "a batch put advances the update time"
    updated_at = _stored(client)["updatedAt"]["S"]

    table.transact_write([TransactPut(item=_uncreated("v3"))])
    assert _stored(client)["createdAt"]["S"] == created_at, "a transactional put"
    assert _stored(client)["updatedAt"]["S"] != updated_at, "a transactional put advances the update time"


def test_shared_table_python_column_for_uncreated_copies() -> None:
    """The Python column of the shared facts that pin this rule."""
    fixture = _fixture()
    facts = fixture["facts"]

    def want(fact: str) -> str:
        assert fact in facts, f"the shared table must declare fact {fact!r}"
        column = facts[fact]
        assert "py" in column, f"fact {fact!r} declares no py expectation"
        return column["py"]

    table, client = _table(_clock(fixture["stamps"]))
    stamps = fixture["stamps"]

    table.put(_uncreated("v0"))
    assert _stored(client)["createdAt"]["S"] == stamps["advancing_first"]
    assert want("created_at_after_uncreated_copy_put") == "stamp_first"

    table.put(_uncreated("v1"))
    assert _stored(client)["createdAt"]["S"] == stamps["advancing_first"], (
        "a modified copy keeps the stored creation time"
    )

    table.batch_write(puts=[_uncreated("v2")])
    assert _stored(client)["createdAt"]["S"] == stamps["advancing_first"], (
        "a batch put keeps the stored creation time"
    )

    table.transact_write([TransactPut(item=_uncreated("v3"))])
    assert _stored(client)["createdAt"]["S"] == stamps["advancing_first"], (
        "a transactional put keeps the stored creation time"
    )
