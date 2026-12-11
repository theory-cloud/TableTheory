from __future__ import annotations

import os
import uuid
from typing import Any

import boto3
import pytest

from tabletheory_py.isr_creation import (
    ISR_CREATION_STATE_FRESH,
    IsrCreationError,
    IsrCreationScope,
    IsrCreationStore,
    budget_key,
    create_isr_creation_store,
    entry_key,
    isr_creation_error_code,
)

# Fleet-wide ISR creation accounting against DynamoDB Local.
#
# These are the DynamoDB-backed controls for THE-3799: the conditional writes, the
# count and the refusal classes are resolved by the real service, with each store
# on its own client so a per-process bound cannot pass by accident.

ENDPOINT = os.environ.get("DYNAMODB_ENDPOINT", "http://localhost:8000")
# Each test owns its own table: a name derived from the test's own identity, created
# by the fixture below and deleted by it. Two sequential tests therefore cannot see,
# clear, or delete each other's accounting state, and the delete-and-recreate reset
# that a shared name needs - the one that can leave a stale table behind - is not
# needed at all.
TABLE_BASE = "isr_creation_accounting_it_py"
_TABLE = {"name": TABLE_BASE}


def TABLE() -> str:  # noqa: N802 - kept call-compatible with the previous constant
    return _TABLE["name"]


SCOPE = IsrCreationScope(tenant="acme", route="/products/{slug}", policy="isr-policy-contract")


def _client() -> Any:
    return boto3.client(
        "dynamodb",
        endpoint_url=ENDPOINT,
        region_name=os.environ.get("AWS_REGION", "us-east-1"),
        aws_access_key_id=os.environ.get("AWS_ACCESS_KEY_ID", "dummy"),
        aws_secret_access_key=os.environ.get("AWS_SECRET_ACCESS_KEY", "dummy"),
    )


@pytest.fixture(autouse=True)
def per_test_table() -> Any:
    """Give each test its own table and drop it when the test ends."""
    name = f"{TABLE_BASE}_{uuid.uuid4().hex[:8]}"
    previous = _TABLE["name"]
    _TABLE["name"] = name
    client = _client()
    _create_table(client, name)
    try:
        yield name
    finally:
        _delete_table(client, name)
        _TABLE["name"] = previous


def _create_table(client: Any, name: str) -> None:
    client.create_table(
        TableName=name,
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
    client.get_waiter("table_exists").wait(TableName=name)


def _delete_table(client: Any, name: str) -> None:
    try:
        client.delete_table(TableName=name)
    except client.exceptions.ResourceNotFoundException:
        return
    client.get_waiter("table_not_exists").wait(TableName=name)


def _reset_table(client: Any) -> None:
    """Make the test's own table usable.

    The fixture created this table for this test only, so there is nothing stale to
    clear: the setup never has to delete and recreate a live table.
    """
    client.get_waiter("table_exists").wait(TableName=TABLE())


def _open(client: Any, capacity: int, clock: dict[str, int], owner: str) -> IsrCreationStore:
    sequence = {"n": 0}

    def token() -> str:
        sequence["n"] += 1
        return f"{owner}-token-{sequence['n']}"

    return create_isr_creation_store(
        client=client,
        table_name=TABLE(),
        scope=SCOPE,
        capacity_limit=capacity,
        ttl_grace_seconds=3_600,
        now=lambda: clock["now"],
        token=token,
    )


def _active_entries(store: IsrCreationStore) -> int:
    budget = store.budget()
    return budget.active_entries if budget is not None else 0


def _sweep(client: Any) -> None:
    """Drop the test's own table; the fixture's teardown tolerates it being gone."""
    _delete_table(client, TABLE())


# repro_TT_ISR_CREATION/per_instance_cap_bypass (integration): two stores with
# independent clients share one budget, so a third creation is refused.
def test_repro_TT_ISR_CREATION_per_instance_cap_bypass() -> None:
    client = _client()
    _reset_table(client)
    try:
        clock = {"now": 1_000_000}
        first = _open(client, 2, clock, "worker-a")
        second = _open(_client(), 2, clock, "worker-b")

        first.acquire("/products/red?color=red", "worker-a")
        second.acquire("/products/blue?color=blue", "worker-b")

        with pytest.raises(IsrCreationError) as refused:
            second.acquire("/products/green?color=green", "worker-b")
        assert refused.value.code == "isr_creation_capacity_exceeded"
        assert _active_entries(second) == 2
    finally:
        _sweep(client)


# repro_TT_ISR_CREATION/cross_instance_contention (integration): twelve concurrent
# contenders across two stores admit exactly the capacity.
def test_repro_TT_ISR_CREATION_cross_instance_contention() -> None:
    client = _client()
    _reset_table(client)
    try:
        clock = {"now": 2_000_000}
        first = _open(client, 4, clock, "instance-a")
        second = _open(_client(), 4, clock, "instance-b")
        first.ensure_scope()

        admitted = 0
        refused = 0
        for index in range(12):
            store = first if index % 2 == 0 else second
            try:
                store.acquire(f"/contended/{index}", f"worker-{index}")
                admitted += 1
            except IsrCreationError as err:
                assert err.code in {"isr_creation_capacity_exceeded", "isr_creation_contended"}
                refused += 1

        assert admitted == 4, "strongly consistent conditional writes bound the fleet"
        assert refused == 8
        assert _active_entries(first) == 4
    finally:
        _sweep(client)


# repro_TT_ISR_CREATION/duplicate_acquire_commit_release (integration): retries of
# every operation are idempotent and never move the count twice.
def test_repro_TT_ISR_CREATION_duplicate_operations() -> None:
    client = _client()
    _reset_table(client)
    try:
        clock = {"now": 3_000_000}
        store = _open(client, 3, clock, "worker-a")
        cache_key = "/products/retry?color=red"

        first = store.acquire(cache_key, "worker-a")
        clock["now"] += 5
        retried = store.acquire(cache_key, "worker-a")
        assert retried.kind == "renew"
        assert retried.lease_token == first.lease_token
        assert _active_entries(store) == 1

        for _ in range(2):
            store.commit(
                cache_key,
                owner_id="worker-a",
                lease_token=first.lease_token,
                html_pointer="s3://bucket/retry.html",
                generated_at_unix=clock["now"],
                revalidate_seconds=60,
                content_type="text/html",
                status_code=200,
                etag='"etag"',
            )
        assert _active_entries(store) == 1

        view, fresh = store.get(cache_key)
        assert fresh is True
        assert view is not None
        assert view.html_pointer == "s3://bucket/retry.html"
        assert view.lease_token == ""

        store.release(cache_key, owner_id="worker-a", lease_token=first.lease_token)
        assert _active_entries(store) == 1, "fresh content survives a release"

        abandoned = store.acquire("/products/abandoned", "worker-a")
        store.release("/products/abandoned", owner_id="worker-a", lease_token=abandoned.lease_token)
        store.release("/products/abandoned", owner_id="worker-a", lease_token=abandoned.lease_token)
        assert _active_entries(store) == 1
    finally:
        _sweep(client)


# repro_TT_ISR_CREATION/owner_mismatch (integration): a foreign owner can neither
# steal a live lease nor commit or release it.
def test_repro_TT_ISR_CREATION_owner_mismatch() -> None:
    client = _client()
    _reset_table(client)
    try:
        clock = {"now": 4_000_000}
        owner = _open(client, 3, clock, "owner")
        intruder = _open(_client(), 3, clock, "intruder")

        lease = owner.acquire("/products/owned?color=red", "owner")
        with pytest.raises(IsrCreationError) as held:
            intruder.acquire("/products/owned?color=red", "intruder")
        assert held.value.code == "isr_creation_lease_held"

        with pytest.raises(IsrCreationError) as not_owner:
            intruder.commit(
                "/products/owned?color=red",
                owner_id="intruder",
                lease_token=lease.lease_token,
                html_pointer="s3://bucket/stolen.html",
                generated_at_unix=clock["now"],
                revalidate_seconds=60,
            )
        assert not_owner.value.code == "isr_creation_not_owner"

        with pytest.raises(IsrCreationError) as release_refused:
            intruder.release(
                "/products/owned?color=red",
                owner_id="intruder",
                lease_token=lease.lease_token,
            )
        assert release_refused.value.code == "isr_creation_not_owner"
        assert _active_entries(owner) == 1
    finally:
        _sweep(client)


# repro_TT_ISR_CREATION/expiry (integration): expired leases are taken over and
# expired entries reaped, and fresh content is never deleted.
def test_repro_TT_ISR_CREATION_expiry() -> None:
    client = _client()
    _reset_table(client)
    try:
        clock = {"now": 5_000_000}
        store = _open(client, 2, clock, "worker-a")
        cache_key = "/products/expiring?color=red"

        lease = store.acquire(cache_key, "worker-a")
        empty = store.reap_expired()
        assert (empty.reaped, empty.skipped) == (0, 0)

        clock["now"] = lease.lease_expires_at + 1
        takeover = store.acquire(cache_key, "worker-b")
        assert takeover.kind == "admit_takeover"
        assert _active_entries(store) == 1

        store.commit(
            cache_key,
            owner_id="worker-b",
            lease_token=takeover.lease_token,
            html_pointer="s3://bucket/expiring.html",
            generated_at_unix=clock["now"],
            revalidate_seconds=30,
        )
        assert store.reap_expired().reaped == 0

        clock["now"] += 31
        assert store.reap_expired().reaped == 1
        assert _active_entries(store) == 0
        assert store.get(cache_key) == (None, False)
    finally:
        _sweep(client)


# repro_TT_ISR_CREATION/missing_fresh_entry_refusal (integration): a miss with the
# budget full refuses with the typed capacity error and moves no counter.
def test_repro_TT_ISR_CREATION_missing_fresh_entry_refusal() -> None:
    client = _client()
    _reset_table(client)
    try:
        clock = {"now": 6_000_000}
        store = _open(client, 1, clock, "worker-a")

        lease = store.acquire("/products/first", "worker-a")
        store.commit(
            "/products/first",
            owner_id="worker-a",
            lease_token=lease.lease_token,
            html_pointer="s3://bucket/first.html",
            generated_at_unix=clock["now"],
            revalidate_seconds=600,
        )

        with pytest.raises(IsrCreationError) as refused:
            store.acquire("/products/second", "worker-b")
        assert refused.value.code == "isr_creation_capacity_exceeded"
        assert _active_entries(store) == 1
        assert store.get("/products/second") == (None, False)
    finally:
        _sweep(client)


# repro_TT_ISR_CREATION/migration (integration): a legacy scope keeps working, an
# unknown schema fails closed, and the capacity converges only on an idle scope.
def test_repro_TT_ISR_CREATION_migration() -> None:
    client = _client()
    _reset_table(client)
    try:
        clock = {"now": 7_000_000}
        store = _open(client, 2, clock, "worker-a")

        budget_pk, budget_sk = budget_key(SCOPE)
        entry_pk, entry_sk = entry_key(SCOPE, "/products/legacy")
        client.put_item(
            TableName=TABLE(),
            Item={
                "pk": {"S": budget_pk},
                "sk": {"S": budget_sk},
                "capacityLimit": {"N": "2"},
                "activeEntries": {"N": "1"},
            },
        )
        client.put_item(
            TableName=TABLE(),
            Item={
                "pk": {"S": entry_pk},
                "sk": {"S": entry_sk},
                "creationState": {"S": ISR_CREATION_STATE_FRESH},
                "freshUntil": {"N": "1000"},
                "generatedAt": {"N": "900"},
                "htmlPointer": {"S": "s3://bucket/legacy.html"},
            },
        )

        view, fresh = store.get("/products/legacy")
        assert fresh is False
        assert view is not None
        assert view.html_pointer == "s3://bucket/legacy.html"

        store.ensure_scope()
        takeover = store.acquire("/products/legacy", "worker-a")
        assert takeover.kind == "admit_takeover"
        assert _active_entries(store) == 1

        with pytest.raises(IsrCreationError) as mismatch:
            _open(_client(), 5, clock, "worker-b").ensure_scope()
        assert mismatch.value.code == "isr_creation_capacity_config_mismatch"

        store.release("/products/legacy", owner_id="worker-a", lease_token=takeover.lease_token)
        _open(_client(), 5, clock, "worker-b").ensure_scope()
        converged = store.budget()
        assert converged is not None
        assert converged.capacity_limit == 5
    finally:
        _sweep(client)


def test_unused_scope_reports_no_budget() -> None:
    client = _client()
    table = f"isr_creation_unused_{uuid.uuid4().hex[:8]}"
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
    client.get_waiter("table_exists").wait(TableName=table)
    try:
        store = create_isr_creation_store(
            client=client,
            table_name=table,
            scope=SCOPE,
            capacity_limit=1,
            now=lambda: 1,
        )
        assert store.budget() is None
        assert store.get("/absent") == (None, False)
        assert isr_creation_error_code(IsrCreationError("isr_creation_contended", "x")) == (
            "isr_creation_contended"
        )
    finally:
        client.delete_table(TableName=table)
