from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import yaml

from tabletheory_py import (
    ModelDefinition,
    StatefulDynamoDBClient,
    Table,
    theorydb_field,
)

_TABLE_NAME = "lifecycle_timestamps"
_OWNED_TABLE_NAME = "lifecycle_timestamps_owned"
_REPEATED_TABLE_NAME = "lifecycle_timestamps_repeated"

# The shared managed-timestamp table the Go, TypeScript and Python suites all
# consume. Repo root is three levels up from py/tests/unit.
_TIMESTAMPS_TABLE_PATH = (
    Path(__file__).resolve().parents[3] / "contract-tests" / "serialization" / "lifecycle-timestamps.yml"
)


@dataclass(frozen=True)
class ManagedTimestampsItem:
    """A model that opts in with the explicit roles. Nothing is name-inferred."""

    pk: str = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    nickname: str = theorydb_field(name="nickname", omitempty=True, default="")
    created_at: str = theorydb_field(name="createdAt", roles=["created_at"], default="")
    updated_at: str = theorydb_field(name="updatedAt", roles=["updated_at"], default="")


@dataclass(frozen=True)
class RepeatedManagedTimestampsItem:
    """The same opted-in shape on a table of its own, for the same-value journey."""

    pk: str = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    nickname: str = theorydb_field(name="nickname", omitempty=True, default="")
    created_at: str = theorydb_field(name="createdAt", roles=["created_at"], default="")
    updated_at: str = theorydb_field(name="updatedAt", roles=["updated_at"], default="")


@dataclass(frozen=True)
class OwnedCreatedAtItem:
    """A model that owns a column *named* like a managed timestamp."""

    pk: str = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    created_at: str = theorydb_field(name="createdAt", default="")


def _load_fixture() -> dict[str, Any]:
    assert _TIMESTAMPS_TABLE_PATH.is_file(), (
        f"the shared managed-timestamp table must exist at {_TIMESTAMPS_TABLE_PATH}"
    )
    fixture = yaml.safe_load(_TIMESTAMPS_TABLE_PATH.read_text(encoding="utf-8"))
    assert isinstance(fixture, dict)
    assert fixture.get("version") == 1
    assert isinstance(fixture.get("facts"), dict) and fixture["facts"]
    return fixture


def _scenario_clock(stamps: dict[str, str]) -> Callable[[], str]:
    """Hand out the fixture stamps in order, one read per write."""
    sequence = [stamps["advancing_first"], stamps["advancing_second"], stamps["advancing_third"]]
    calls = 0

    def advancing() -> str:
        nonlocal calls
        value = sequence[min(calls, len(sequence) - 1)]
        calls += 1
        return value

    return advancing


def _table(
    client: StatefulDynamoDBClient,
    clock: Callable[[], str],
) -> tuple[Table[ManagedTimestampsItem], Table[OwnedCreatedAtItem]]:
    managed = Table(
        ModelDefinition.from_dataclass(ManagedTimestampsItem, table_name=_TABLE_NAME),
        client=client,
        now=clock,
    )
    owned = Table(
        ModelDefinition.from_dataclass(OwnedCreatedAtItem, table_name=_OWNED_TABLE_NAME),
        client=client,
    )
    return managed, owned


def _timestamp_token(value: Any, previous: str | None, stamps: dict[str, str]) -> str:
    # The fake stores DynamoDB-shaped attribute values, so a stamp arrives as
    # {"S": <rfc3339>}.
    if not isinstance(value, dict):
        return "absent"
    value = value.get("S")
    if not isinstance(value, str) or value == "":
        return "absent"
    if value == stamps["advancing_first"]:
        return "stamp_first"
    if value == stamps["advancing_second"]:
        return "stamp_second"
    if value == stamps["caller_supplied"]:
        return "caller_supplied"
    if previous is not None and value != previous:
        return "moved_on"
    return "unrecognised"


def _want(fixture: dict[str, Any], fact: str) -> str:
    column = fixture["facts"].get(fact)
    assert column is not None, f"the shared table must declare fact {fact}"
    value = column.get("py")
    assert value is not None, f"fact {fact} declares no py expectation"
    return str(value)


def test_shared_managed_timestamp_table_python_column() -> None:
    fixture = _load_fixture()
    stamps = fixture["stamps"]
    assert "py" in fixture["runtimes"]
    for expectation in ("stamp_first", "stamp_second", "caller_supplied", "moved_on"):
        assert expectation in fixture["expectations"]

    client = StatefulDynamoDBClient()
    managed, owned = _table(client, _scenario_clock(stamps))

    def stored(table_name: str) -> dict[str, Any]:
        items = client.items(table_name)
        assert len(items) == 1, f"the fake must have stored exactly one item in {table_name}"
        return items[0]

    # The first write of a fresh item is its creation: both managed attributes
    # come from the one clock read this write makes.
    managed.put(ManagedTimestampsItem(pk="TIMESTAMP#1", sk="STATE", nickname="v0"))
    assert _timestamp_token(stored(_TABLE_NAME).get("createdAt"), None, stamps) == _want(
        fixture, "created_at_after_first_put"
    ), "createdAt stored by the creating write"
    assert _timestamp_token(stored(_TABLE_NAME).get("updatedAt"), None, stamps) == _want(
        fixture, "updated_at_after_first_put"
    ), "updatedAt stored by the creating write"

    # Read the item back — this is the value a caller holds before writing again.
    loaded = managed.get("TIMESTAMP#1", "STATE")
    assert loaded.created_at != "", "the read must return the stored creation time"

    # The second write carries that creation time. It must survive.
    managed.put(
        ManagedTimestampsItem(
            pk=loaded.pk,
            sk=loaded.sk,
            nickname="v1",
            created_at=loaded.created_at,
            updated_at=loaded.updated_at,
        )
    )
    assert _timestamp_token(stored(_TABLE_NAME).get("createdAt"), None, stamps) == _want(
        fixture, "created_at_after_second_put"
    ), "createdAt after the second write must still be the creation time"
    assert _timestamp_token(stored(_TABLE_NAME).get("updatedAt"), None, stamps) == _want(
        fixture, "updated_at_after_second_put"
    ), "updatedAt must advance on the second write"

    # An update advances the update time and leaves the creation time alone.
    before_update = stored(_TABLE_NAME).get("updatedAt")
    managed.update(loaded.pk, loaded.sk, {"nickname": "v2"})
    assert _timestamp_token(stored(_TABLE_NAME).get("createdAt"), None, stamps) == _want(
        fixture, "created_at_after_update"
    ), "the update must not touch createdAt"
    assert _timestamp_token(stored(_TABLE_NAME).get("updatedAt"), before_update, stamps) == _want(
        fixture, "updated_at_after_update"
    ), "the update must advance updatedAt"

    # A column that was not opted in belongs to the model.
    owned.put(OwnedCreatedAtItem(pk="TIMESTAMP#2", sk="STATE", created_at=stamps["caller_supplied"]))
    assert _timestamp_token(stored(_OWNED_TABLE_NAME).get("createdAt"), None, stamps) == _want(
        fixture, "not_opted_in_created_at_after_put"
    ), "a column that was not opted in must store exactly what the model holds"

    reloaded = owned.get("TIMESTAMP#2", "STATE")
    assert reloaded.created_at == stamps["caller_supplied"], (
        "the owning model reads its own value back unchanged"
    )


def test_shared_managed_timestamp_table_python_same_value_column() -> None:
    """The half of the contract a read-back round trip cannot see.

    A frozen model cannot hold the creation time the runtime stored, so a
    read-modify-write journey passes even when the runtime restamps: the caller
    hands the stored value back. This is the journey that catches a restamp —
    build a value, put it, put the *same value* again with no read in between,
    then update it. The creation time must not move, and the model stays frozen.
    """
    fixture = _load_fixture()
    stamps = fixture["stamps"]

    client = StatefulDynamoDBClient()
    table: Table[RepeatedManagedTimestampsItem] = Table(
        ModelDefinition.from_dataclass(RepeatedManagedTimestampsItem, table_name=_REPEATED_TABLE_NAME),
        client=client,
        now=_scenario_clock(stamps),
    )

    def stored() -> dict[str, Any]:
        items = client.items(_REPEATED_TABLE_NAME)
        assert len(items) == 1, "the fake must have stored exactly one item"
        return items[0]

    value = RepeatedManagedTimestampsItem(pk="TIMESTAMP#SAME", sk="STATE", nickname="v0")
    table.put(value)
    assert _timestamp_token(stored().get("createdAt"), None, stamps) == _want(
        fixture, "created_at_after_same_value_second_put"
    ), "the creating write must store the creation time"

    # Replay the documented frozen model: no read, no re-supplied creation time.
    table.put(value)
    assert value.created_at == "", "the runtime must not mutate a frozen model"
    assert _timestamp_token(stored().get("createdAt"), None, stamps) == _want(
        fixture, "created_at_after_same_value_second_put"
    ), "writing the same value twice must keep the creation time"
    assert _timestamp_token(stored().get("updatedAt"), None, stamps) == _want(
        fixture, "updated_at_after_same_value_second_put"
    ), "updatedAt must advance on the second write of the same value"

    # The update that follows leaves the creation time alone.
    table.update(value.pk, value.sk, {"nickname": "v2"})
    assert _timestamp_token(stored().get("createdAt"), None, stamps) == _want(
        fixture, "created_at_after_same_value_update"
    ), "the update must not touch createdAt"
    assert _timestamp_token(stored().get("updatedAt"), stamps["advancing_second"], stamps) == _want(
        fixture, "updated_at_after_update"
    ), "the update must advance updatedAt"
