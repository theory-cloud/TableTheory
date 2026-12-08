from __future__ import annotations

from pathlib import Path
from typing import Any

import pytest
import yaml

from tabletheory_py.errors import (
    ConditionFailedError,
    NotFoundError,
    ThrottledError,
    TransactionCanceledError,
    TransactionConflictError,
)
from tabletheory_py.fakedb import StatefulDynamoDBClient
from tabletheory_py.isr_creation import (
    ISR_CREATION_REFUSAL_CODES,
    ISR_CREATION_SCHEMA_VERSION,
    IsrCreationAcquireRequest,
    IsrCreationBudget,
    IsrCreationEntry,
    IsrCreationError,
    IsrCreationScope,
    IsrCreationSnapshot,
    budget_key,
    create_isr_creation_store,
    decide,
    entry_key,
    is_lost_attempt,
    is_reapable,
    isr_creation_error_code,
    scope_canonical,
    scope_digest,
)

# The shared, language-neutral statement of the accounting contract that the Go,
# TypeScript and Python suites all consume.
FIXTURE = Path(__file__).resolve().parents[3] / "contract-tests" / "isr-creation" / "accounting.yml"


def _load() -> dict[str, Any]:
    assert FIXTURE.is_file(), f"the shared ISR creation accounting fixture must exist at {FIXTURE}"
    with FIXTURE.open(encoding="utf-8") as handle:
        fixture = yaml.safe_load(handle)
    assert fixture["schema"] == "isr_creation_accounting.v1"
    return fixture


FIXTURE_DATA = _load()

ISR_READ_OPS = ("get_item", "query")


def read_consistency_violations(rows: list[dict[str, Any]]) -> list[str]:
    """Problems with the fixture's read-discipline rows, checked per row.

    The check is per row and never per op. Folding the declarations of one op
    together lets a single true row mask a sibling row that pins an eventually
    consistent read: the op still looks covered, so the very regression the
    section exists to forbid would pass. Each row states one request a runtime
    compiles, and each has to hold on its own.
    """
    declared: set[str] = set()
    problems: list[str] = []
    for row in rows:
        name = row.get("name") or "<unnamed>"
        if row.get("op") not in ISR_READ_OPS:
            problems.append(f"{name}: op {row.get('op')!r} is not one of {' '.join(ISR_READ_OPS)}")
            continue
        if row.get("consistent_read") is not True:
            problems.append(f"{name}: consistent_read must be true")
        declared.add(row["op"])
    for op in ISR_READ_OPS:
        if op not in declared:
            problems.append(f"the fixture must declare a {op} read")
    return problems


def _scope(value: dict[str, Any]) -> IsrCreationScope:
    return IsrCreationScope(tenant=value["tenant"], route=value["route"], policy=value["policy"])


SCOPE = _scope(FIXTURE_DATA["scope"])


def _budget(row: dict[str, Any]) -> IsrCreationBudget | None:
    if row.get("present") is False:
        return None
    return IsrCreationBudget(
        pk="pk",
        sk="sk",
        schema_version=row.get("schema_version", ISR_CREATION_SCHEMA_VERSION),
        capacity_limit=int(row.get("capacity_limit", 0)),
        active_entries=int(row.get("active_entries", 0)),
    )


def _entry(row: dict[str, Any]) -> IsrCreationEntry | None:
    if row.get("present") is False or not row.get("creation_state"):
        return None
    return IsrCreationEntry(
        pk="pk",
        sk="sk",
        schema_version=row.get("schema_version", ISR_CREATION_SCHEMA_VERSION),
        creation_state=row["creation_state"],
        owner_id=row.get("owner_id", ""),
        lease_token=row.get("lease_token", ""),
        lease_expires_at=int(row.get("lease_expires_at", 0)),
        fresh_until=int(row.get("fresh_until", 0)),
        generated_at=int(row.get("generated_at", 0)),
        revalidate_seconds=int(row.get("revalidate_seconds", 0)),
        html_pointer=row.get("html_pointer", ""),
    )


@pytest.mark.parametrize(
    "vector",
    FIXTURE_DATA["key_vectors"],
    ids=[vector["name"] for vector in FIXTURE_DATA["key_vectors"]],
)
def test_key_vectors(vector: dict[str, Any]) -> None:
    scope = _scope(vector["scope"]) if vector.get("scope") else SCOPE
    op = vector["op"]
    if op == "scope_canonical":
        assert scope_canonical(scope) == vector["expect"]
    elif op == "scope_digest":
        assert scope_digest(scope) == vector["expect"]
    elif op == "budget_key":
        partition, sort = budget_key(scope)
        if vector.get("expect_partition_not"):
            assert partition != vector["expect_partition_not"]
        if vector.get("expect_partition"):
            assert partition == vector["expect_partition"]
        if vector.get("expect_sort"):
            assert sort == vector["expect_sort"]
    elif op == "entry_key":
        partition, sort = entry_key(scope, vector["cache_key"])
        assert partition == vector["expect_partition"]
        assert sort == vector["expect_sort"]
    else:
        pytest.fail(f"unknown fixture op {op}")


def test_refusal_codes() -> None:
    assert list(ISR_CREATION_REFUSAL_CODES) == FIXTURE_DATA["refusal_codes"]


@pytest.mark.parametrize(
    "case",
    FIXTURE_DATA["decision_cases"],
    ids=[case["name"] for case in FIXTURE_DATA["decision_cases"]],
)
def test_decision_cases(case: dict[str, Any]) -> None:
    request = IsrCreationAcquireRequest(
        owner_id=case.get("owner_id", "worker-a"),
        now_unix=int(case["now"]),
        lease_duration_seconds=int(case.get("lease_duration_seconds", 30)),
        capacity_limit=int(case["capacity_limit"]),
    )
    snapshot = IsrCreationSnapshot(budget=_budget(case["budget"]), entry=_entry(case["entry"]))
    expect = case["expect"]

    if expect["kind"] == "error":
        with pytest.raises(IsrCreationError) as raised:
            decide(request, snapshot)
        assert isr_creation_error_code(raised.value) == expect["code"]
        return

    decision = decide(request, snapshot)
    assert decision.kind == expect["kind"]
    assert decision.code == expect.get("code", "")
    if expect.get("token_source"):
        assert decision.token_source == expect["token_source"]
    if expect.get("existing_token"):
        assert decision.existing_token == expect["existing_token"]
    assert decision.create_budget is bool(expect.get("create_budget", False))
    if expect.get("serves_fresh"):
        assert decision.fresh is not None
        assert decision.fresh.html_pointer == expect["fresh_html_pointer"]
    if "fresh_exposes_lease" in expect:
        assert decision.fresh is not None
        assert (decision.fresh.lease_token != "") is expect["fresh_exposes_lease"]


@pytest.mark.parametrize(
    "case",
    FIXTURE_DATA["reap_cases"],
    ids=[case["name"] for case in FIXTURE_DATA["reap_cases"]],
)
def test_reap_cases(case: dict[str, Any]) -> None:
    assert is_reapable(_entry(case["row"]), int(case["now"])) is case["expect_reapable"]


def test_read_consistency() -> None:
    """The fixture declares the read discipline; the store must issue it.

    The stateful fake records the reads it served, so a read left at DynamoDB's
    eventually consistent default is visible here instead of passing silently.
    """
    rows = FIXTURE_DATA["read_consistency"]
    assert rows, "the fixture must declare the read discipline"
    assert read_consistency_violations(rows) == [], (
        "every read_consistency row must pin a strongly consistent read"
    )

    client = StatefulDynamoDBClient()
    table = "isr_creation_accounting_conformance"
    client.create_table(
        TableName=table,
        KeySchema=[
            {"AttributeName": "pk", "KeyType": "HASH"},
            {"AttributeName": "sk", "KeyType": "RANGE"},
        ],
        AttributeDefinitions=[
            {"AttributeName": "pk", "AttributeType": "S"},
            {"AttributeName": "sk", "AttributeType": "S"},
        ],
        BillingMode="PAY_PER_REQUEST",
    )
    store = create_isr_creation_store(
        client=client,
        table_name=table,
        scope=SCOPE,
        capacity_limit=2,
        ttl_grace_seconds=3_600,
        now=lambda: 1_000,
        token=lambda: "token-fixed",
    )
    store.budget()
    store.get("/products/red?color=red")
    store.acquire("/products/red?color=red", owner_id="worker-a")
    store.reap_expired(now_unix=11_000, limit=5)

    reads = [(method, kwargs) for method, kwargs in client.calls if method in {"get_item", "query"}]
    gets = [kwargs for method, kwargs in reads if method == "get_item"]
    queries = [kwargs for method, kwargs in reads if method == "query"]
    assert len(gets) >= 2, "the store must read the entry and the budget"
    assert queries, "reaping must read the expired rows"
    for kwargs in gets:
        assert kwargs.get("ConsistentRead") is True, "every store GetItem must be strongly consistent"
    for kwargs in queries:
        assert kwargs.get("ConsistentRead") is True, "the reap Query must be strongly consistent"


def test_conflict_classification() -> None:
    """The neutral fixture classes map onto exactly the retry set and nothing else."""
    classification = FIXTURE_DATA["conflict_classification"]
    classes: dict[str, BaseException] = {
        "condition_failed": ConditionFailedError("condition failed"),
        "transaction_conflict": TransactionConflictError(
            message="conflict", reason_codes=("TransactionConflict",)
        ),
        "throttled": ThrottledError(message="throttled", reason_codes=("ThrottlingException",)),
        "transaction_failed": TransactionCanceledError(message="failed", reason_codes=("ValidationError",)),
        "item_not_found": NotFoundError("missing"),
        "unknown_error": ValueError("transport closed"),
    }
    retry_classes = classification["retry_classes"]
    propagate_classes = classification["propagate_classes"]
    assert retry_classes
    assert propagate_classes
    for name in retry_classes:
        assert is_lost_attempt(classes[name]) is True, f"{name} must be retried"
    for name in propagate_classes:
        assert is_lost_attempt(classes[name]) is False, f"{name} must propagate"
    exhaustion = classification["exhaustion"]
    assert exhaustion["attempts"] > 0
    assert exhaustion["expect_code"] in ISR_CREATION_REFUSAL_CODES


# The fixture section is only a control if a false row fails it. This is the
# failing-first peer of the Go and TypeScript checks: it takes the shipped
# read_consistency rows, adds one eventually consistent row beside the true rows
# for the same op, and requires the checker to name it. Under a per-op OR that
# row is invisible, because the sibling true row already covers the op.
def test_read_consistency_rejects_a_false_row_masked_by_a_true_row() -> None:
    rows = FIXTURE_DATA["read_consistency"]
    assert read_consistency_violations(rows) == [], (
        "the shipped fixture rows must all pin a strongly consistent read"
    )

    masked = [
        *rows,
        {
            "name": "a masked eventually consistent entry read",
            "op": "get_item",
            "consistent_read": False,
        },
    ]
    violations = read_consistency_violations(masked)
    assert violations, "a false row must fail even when a true row covers the same op"
    assert "a masked eventually consistent entry read: consistent_read must be true" in violations

    # A flipped shipped row is the same defect without an invented name.
    flipped = [dict(row) for row in rows]
    flipped[0]["consistent_read"] = False
    flipped_violations = read_consistency_violations(flipped)
    assert flipped_violations
    assert f"{rows[0]['name']}: consistent_read must be true" in flipped_violations

    # Coverage is still required: dropping an op is a missing statement, not a
    # vacuously satisfied one.
    only_gets = [row for row in rows if row["op"] != "query"]
    assert read_consistency_violations(only_gets)

    unknown = read_consistency_violations(
        [{"name": "an unknown op", "op": "scan", "consistent_read": True}]
    )
    assert "an unknown op: op 'scan' is not one of get_item query" in unknown
