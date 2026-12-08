from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from typing import Any

import pytest
import yaml

from tabletheory_py import (
    AdvanceResult,
    ModelDefinition,
    StatefulDynamoDBClient,
    Table,
    ValidationError,
    theorydb_field,
)

_TABLE_NAME = "atomic_primitives"
_VALIDATION_TABLE_NAME = "atomic_validation"

# The shared atomic-primitives table the Go, TypeScript and Python suites all
# consume. Repo root is three levels up from py/tests/unit.
_PRIMITIVES_TABLE_PATH = (
    Path(__file__).resolve().parents[3] / "contract-tests" / "serialization" / "atomic-primitives.yml"
)


@dataclass(frozen=True)
class AtomicPrimitivesItem:
    pk: str = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    counter: int = theorydb_field(name="counter", default=0)
    floor: int = theorydb_field(name="floor", default=0)


@dataclass(frozen=True)
class NonNumericItem:
    pk: str = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    label: str = theorydb_field(name="label", default="")


def _load_fixture() -> dict[str, Any]:
    assert _PRIMITIVES_TABLE_PATH.is_file(), (
        f"the shared atomic-primitives table must exist at {_PRIMITIVES_TABLE_PATH}"
    )
    fixture = yaml.safe_load(_PRIMITIVES_TABLE_PATH.read_text(encoding="utf-8"))
    assert isinstance(fixture, dict)
    assert fixture.get("version") == 1
    assert isinstance(fixture.get("facts"), dict) and fixture["facts"]
    return fixture


def _table(model_type: type[Any], table_name: str) -> Table[Any]:
    client = StatefulDynamoDBClient()
    return Table(ModelDefinition.from_dataclass(model_type, table_name=table_name), client=client)


def _observe() -> dict[str, bool]:
    """Run every behaviour the shared table names and report, per fact, whether this runtime satisfied it."""
    observed: dict[str, bool] = {}

    # --- increment ---------------------------------------------------------
    counter = _table(AtomicPrimitivesItem, _TABLE_NAME)
    first = counter.increment("INCREMENT#FRESH", "STATE", "counter")
    observed["increment_fresh_item_reports_operand"] = first == 1
    observed["increment_reports_the_written_value"] = first == 1

    second = counter.increment("INCREMENT#FRESH", "STATE", "counter")
    observed["increment_accumulates"] = second == 2

    # A negative operand decrements: the same ADD operator, not a second path.
    back = counter.increment("INCREMENT#FRESH", "STATE", "counter", by=-2)
    observed["increment_accepts_a_negative_operand"] = back == 0

    # An increment against an item that does not exist yet creates it with the
    # counter alone.
    absent = _table(AtomicPrimitivesItem, _TABLE_NAME)
    value = absent.increment("INCREMENT#ABSENT", "STATE", "counter", by=7)
    observed["increment_fresh_item_reports_operand"] = (
        observed["increment_fresh_item_reports_operand"] and value == 7
    )

    # --- advance -----------------------------------------------------------
    floor = _table(AtomicPrimitivesItem, _TABLE_NAME)
    from_absent = floor.advance("ADVANCE#FLOOR", "STATE", "floor", 10)
    observed["advance_from_absent_reports_advanced"] = from_absent.advanced and from_absent.value == 10

    forward = floor.advance("ADVANCE#FLOOR", "STATE", "floor", 20)
    observed["advance_forward_reports_advanced"] = forward.advanced and forward.value == 20

    backwards = floor.advance("ADVANCE#FLOOR", "STATE", "floor", 5)
    observed["advance_backwards_reports_not_advanced"] = not backwards.advanced
    observed["advance_backwards_keeps_the_higher_value"] = backwards.value == 20

    equal = floor.advance("ADVANCE#FLOOR", "STATE", "floor", 20)
    observed["advance_equal_reports_not_advanced"] = not equal.advanced and equal.value == 20

    # The no-ops must not have written anything: a later forward advance still
    # starts from 20.
    still_forward = floor.advance("ADVANCE#FLOOR", "STATE", "floor", 21)
    observed["advance_backwards_keeps_the_higher_value"] = (
        observed["advance_backwards_keeps_the_higher_value"]
        and still_forward.advanced
        and still_forward.value == 21
    )

    return observed


def test_shared_atomic_primitives_table_python_column() -> None:
    fixture = _load_fixture()
    assert "py" in fixture["runtimes"]
    assert sorted(fixture["primitives"]) == ["advance", "increment"]

    observed = _observe()

    for fact, column in fixture["facts"].items():
        want = column.get("py")
        assert want is not None, f"fact {fact} declares no py expectation"

        got = observed.get(fact)
        assert got is not None, f"the py suite does not observe fact {fact}"
        assert got is (str(want) == "true"), f"py column of fact {fact}"

    for fact in observed:
        assert fact in fixture["facts"], (
            f"the py suite observes {fact}, which the shared table does not declare"
        )


def test_atomic_primitives_refuse_attributes_they_must_not_rewrite() -> None:
    table = _table(AtomicPrimitivesItem, _TABLE_NAME)

    for attribute in ("PK", "SK", "no_such_attribute"):
        with pytest.raises(ValidationError):
            table.increment("VALIDATION", "STATE", attribute)
        with pytest.raises(ValidationError):
            table.advance("VALIDATION", "STATE", attribute, 1)

    non_numeric = _table(NonNumericItem, _VALIDATION_TABLE_NAME)
    with pytest.raises(ValidationError):
        non_numeric.increment("VALIDATION", "STATE", "label")


def test_advance_result_is_the_reported_shape() -> None:
    assert AdvanceResult(advanced=True, value=3).value == 3


@dataclass(frozen=True)
class WriteOnceItem:
    pk: str = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    counter: int = theorydb_field(name="counter", default=0)
    pinned_floor: int = theorydb_field(name="pinnedFloor", default=0)


def test_repro_row10_atomic_primitives_honour_the_model_write_policy() -> None:
    """Scan row 10 (commit:dc672aff): the atomic primitives are generic writes.

    A model that declares ``write_once`` may be created but not mutated, and a
    declared protected attribute never changes through a generic mutation. The
    primitives were the only generic write path that never read the policy.
    """
    from tabletheory_py import ImmutableModelMutationError, ProtectedFieldMutationError, WritePolicy

    client = StatefulDynamoDBClient()
    model = ModelDefinition.from_dataclass(
        WriteOnceItem,
        table_name="atomic_write_policy",
        write_policy=WritePolicy(mode="write_once"),
    )
    table = Table(model, client=client)

    with pytest.raises(ImmutableModelMutationError):
        table.increment("WO", "STATE", "counter")
    with pytest.raises(ImmutableModelMutationError):
        table.advance("WO", "STATE", "counter", 5)

    protected_model = ModelDefinition.from_dataclass(
        WriteOnceItem,
        table_name="atomic_protected_policy",
        write_policy=WritePolicy(mode="mutable", protected_attributes=("pinnedFloor",)),
    )
    protected = Table(protected_model, client=client)

    with pytest.raises(ProtectedFieldMutationError):
        protected.increment("PROTECTED", "STATE", "pinnedFloor")
    with pytest.raises(ProtectedFieldMutationError):
        protected.advance("PROTECTED", "STATE", "pinnedFloor", 5)

    # The ordinary control: the unprotected counter on the same model still
    # increments, so the refusal is scoped to the declared policy.
    assert protected.increment("PROTECTED", "STATE", "counter") == 1
