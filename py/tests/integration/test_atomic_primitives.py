from __future__ import annotations

import os
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass

import boto3
import pytest
from botocore.exceptions import ClientError

from tabletheory_py import ModelDefinition, Table, theorydb_field

_TABLE_NAME = "atomic_primitives_integration"


def _dynamodb_endpoint() -> str:
    return os.environ.get("DYNAMODB_ENDPOINT", "http://localhost:8000")


@pytest.fixture()
def client():
    return boto3.client(
        "dynamodb",
        region_name=os.environ.get("AWS_REGION", "us-east-1"),
        endpoint_url=_dynamodb_endpoint(),
        aws_access_key_id=os.environ.get("AWS_ACCESS_KEY_ID", "dummy"),
        aws_secret_access_key=os.environ.get("AWS_SECRET_ACCESS_KEY", "dummy"),
    )


@dataclass(frozen=True)
class AtomicPrimitivesItem:
    pk: str = theorydb_field(name="PK", roles=["pk"])
    sk: str = theorydb_field(name="SK", roles=["sk"])
    counter: int = theorydb_field(name="counter", default=0)
    floor: int = theorydb_field(name="floor", default=0)


@pytest.fixture()
def table(client):
    return Table(
        ModelDefinition.from_dataclass(AtomicPrimitivesItem, table_name=_TABLE_NAME),
        client=client,
    )


def _partition(prefix: str) -> str:
    """One test run's partition, so a rerun never starts from a warm counter."""
    return f"{prefix}#{time.time_ns()}"


def _ensure_table(client) -> None:
    try:
        client.describe_table(TableName=_TABLE_NAME)
        return
    except ClientError:
        pass

    try:
        client.create_table(
            TableName=_TABLE_NAME,
            AttributeDefinitions=[
                {"AttributeName": "PK", "AttributeType": "S"},
                {"AttributeName": "SK", "AttributeType": "S"},
            ],
            KeySchema=[
                {"AttributeName": "PK", "KeyType": "HASH"},
                {"AttributeName": "SK", "KeyType": "RANGE"},
            ],
            BillingMode="PAY_PER_REQUEST",
        )
    except ClientError as err:
        if err.response.get("Error", {}).get("Code") != "ResourceInUseException":
            raise


def test_concurrent_increments_are_distinct_and_ordered(client, table) -> None:
    """N concurrent increments of one attribute produce N distinct values covering 1..N."""
    _ensure_table(client)

    workers = 25
    pk = _partition("INCREMENT#CONCURRENT")

    def bump(_: int) -> int:
        return table.increment(pk, "STATE", "counter")

    with ThreadPoolExecutor(max_workers=workers) as pool:
        values = list(pool.map(bump, range(workers)))

    assert len(set(values)) == workers, "two concurrent increments returned the same value"
    assert set(values) == set(range(1, workers + 1))

    stored = table.get(pk, "STATE")
    assert stored.counter == workers


def test_advance_never_moves_backwards_under_concurrency(client, table) -> None:
    """Writers proposing values in arbitrary order converge on the highest proposal."""
    _ensure_table(client)

    pk = _partition("ADVANCE#CONCURRENT")
    proposals = [40, 10, 70, 70, 30, 100, 20, 100, 5, 60, 50, 90, 80, 65]
    highest = max(proposals)

    def push(value: int):
        return table.advance(pk, "STATE", "floor", value)

    with ThreadPoolExecutor(max_workers=len(proposals)) as pool:
        results = list(pool.map(push, proposals))

    for result in results:
        assert result.value in proposals, f"advance reported {result.value}, which no writer proposed"

    stored = table.get(pk, "STATE")
    assert stored.floor == highest, "the floor must converge on the highest proposal and never move backwards"

    no_op = table.advance(pk, "STATE", "floor", highest - 1)
    assert no_op.advanced is False, "advancing backwards must be a no-op"
    assert no_op.value == highest

    advanced = table.advance(pk, "STATE", "floor", highest + 1)
    assert advanced.advanced is True
    assert advanced.value == highest + 1
