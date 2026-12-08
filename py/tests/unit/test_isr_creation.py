from __future__ import annotations

from typing import Any

import pytest

from tabletheory_py.errors import (
    ConditionFailedError,
    NotFoundError,
    ThrottledError,
    TransactionCanceledError,
    TransactionConflictError,
)
from tabletheory_py.fakedb import StatefulDynamoDBClient
from tabletheory_py.isr_creation import (
    DEFAULT_MAX_ATTEMPTS,
    ISR_CREATION_CAPACITY_EXCEEDED,
    ISR_CREATION_CONTENDED,
    ISR_CREATION_REFUSAL_CODES,
    ISR_CREATION_SCHEMA_VERSION,
    ISR_CREATION_STATE_FRESH,
    ISR_CREATION_STATE_LEASED,
    IsrCreationAcquireRequest,
    IsrCreationBudget,
    IsrCreationEntry,
    IsrCreationError,
    IsrCreationScope,
    IsrCreationSnapshot,
    IsrCreationStore,
    budget_key,
    create_isr_creation_store,
    decide,
    entry_key,
    entry_view,
    is_fresh,
    is_lost_attempt,
    is_reapable,
    isr_creation_error_code,
    schema_supported,
    scope_canonical,
    scope_digest,
    variant_digest,
)

TABLE = "isr_creation_accounting_unit"
SCOPE = IsrCreationScope(tenant="acme", route="/products/{slug}", policy="isr-policy-v1")


def _create_table(client: StatefulDynamoDBClient) -> None:
    client.create_table(
        TableName=TABLE,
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


class Harness:
    def __init__(self, capacity_limit: int, *, max_attempts: int = DEFAULT_MAX_ATTEMPTS) -> None:
        self.client = StatefulDynamoDBClient()
        _create_table(self.client)
        self.clock = 1_000
        self._sequence = 0
        self.capacity_limit = capacity_limit
        self.max_attempts = max_attempts
        self.store = self.open(capacity_limit)

    def open(self, capacity_limit: int) -> IsrCreationStore:
        return create_isr_creation_store(
            client=self.client,
            table_name=TABLE,
            scope=SCOPE,
            capacity_limit=capacity_limit,
            lease_duration_seconds=30,
            ttl_grace_seconds=3_600,
            max_attempts=self.max_attempts,
            now=lambda: self.clock,
            token=self._token,
        )

    def _token(self) -> str:
        self._sequence += 1
        return f"token-{self._sequence}"

    def advance(self, seconds: int) -> None:
        self.clock += seconds

    def items(self) -> list[dict[str, Any]]:
        return self.client.items(TABLE)

    def active_entries(self) -> int:
        for item in self.items():
            if item.get("sk", {}).get("S") == "BUDGET":
                return int(item["activeEntries"]["N"])
        return 0

    def seed(self, item: dict[str, Any]) -> None:
        self.client.seed(TABLE, item)


def test_key_derivation_is_the_shared_contract() -> None:
    assert (
        scope_canonical(SCOPE)
        == "isr-creation-scope:v1\ntenant=acme\nroute=/products/{slug}\npolicy=isr-policy-v1\n"
    )
    assert scope_digest(SCOPE) == "39bd2d9b61cf7daf1d85b5599bf97a7decd032bb6fa52de81d7d464ed51a9564"
    assert budget_key(SCOPE) == (
        "ISRCREATE#39bd2d9b61cf7daf1d85b5599bf97a7decd032bb6fa52de81d7d464ed51a9564",
        "BUDGET",
    )
    assert variant_digest("/products/red-shoes?color=red") == (
        "4304f95873637eb70fb5d4835fd170f1f28f09d1357432ee8410f14216cf7fbb"
    )
    assert entry_key(SCOPE, "/products/red-shoes?color=red")[1] == (
        "ENTRY#4304f95873637eb70fb5d4835fd170f1f28f09d1357432ee8410f14216cf7fbb"
    )


def test_a_forged_identity_is_refused() -> None:
    with pytest.raises(IsrCreationError) as bad_scope:
        scope_canonical(IsrCreationScope(tenant="a\nb", route="/r", policy="p"))
    assert bad_scope.value.code == "isr_creation_invalid_request"

    with pytest.raises(IsrCreationError):
        variant_digest("")


def _request(capacity_limit: int = 3) -> IsrCreationAcquireRequest:
    return IsrCreationAcquireRequest(
        owner_id="worker-a",
        now_unix=2_000,
        lease_duration_seconds=30,
        capacity_limit=capacity_limit,
    )


def _budget(active: int, capacity: int = 3) -> IsrCreationBudget:
    return IsrCreationBudget(
        pk="pk",
        sk="sk",
        schema_version=ISR_CREATION_SCHEMA_VERSION,
        capacity_limit=capacity,
        active_entries=active,
    )


def _leased(owner: str, expires_at: int) -> IsrCreationEntry:
    return IsrCreationEntry(
        pk="pk",
        sk="sk",
        schema_version=ISR_CREATION_SCHEMA_VERSION,
        creation_state=ISR_CREATION_STATE_LEASED,
        owner_id=owner,
        lease_token=f"token-{owner}",
        lease_expires_at=expires_at,
    )


def _fresh(fresh_until: int) -> IsrCreationEntry:
    return IsrCreationEntry(
        pk="pk",
        sk="sk",
        schema_version=ISR_CREATION_SCHEMA_VERSION,
        creation_state=ISR_CREATION_STATE_FRESH,
        owner_id="worker-a",
        lease_token="token-worker-a",
        lease_expires_at=1_500,
        fresh_until=fresh_until,
        generated_at=1_400,
        html_pointer="s3://bucket/fresh.html",
    )


def test_decisions_follow_the_contract_order() -> None:
    request = _request()

    cold = decide(request, IsrCreationSnapshot())
    assert cold.kind == "admit_new"
    assert cold.create_budget is True

    below = decide(request, IsrCreationSnapshot(budget=_budget(1)))
    assert below.kind == "admit_new"
    assert below.create_budget is False

    full = decide(request, IsrCreationSnapshot(budget=_budget(3)))
    assert full.kind == "refuse"
    assert full.code == "isr_creation_capacity_exceeded"

    served = decide(request, IsrCreationSnapshot(budget=_budget(3), entry=_fresh(2_100)))
    assert served.code == "isr_creation_already_fresh"
    assert served.fresh is not None
    assert served.fresh.html_pointer == "s3://bucket/fresh.html"
    assert served.fresh.lease_token == ""

    stale = decide(request, IsrCreationSnapshot(budget=_budget(3), entry=_fresh(1_900)))
    assert stale.kind == "admit_takeover"

    held = decide(request, IsrCreationSnapshot(budget=_budget(1), entry=_leased("worker-b", 2_100)))
    assert held.code == "isr_creation_lease_held"

    renewed = decide(request, IsrCreationSnapshot(budget=_budget(1), entry=_leased("worker-a", 2_100)))
    assert renewed.kind == "renew"
    assert renewed.token_source == "existing"
    assert renewed.existing_token == "token-worker-a"

    expired = decide(request, IsrCreationSnapshot(budget=_budget(3), entry=_leased("worker-b", 2_000)))
    assert expired.kind == "admit_takeover"


def test_foreign_capacity_and_unknown_schema_fail_closed() -> None:
    with pytest.raises(IsrCreationError) as mismatch:
        decide(_request(capacity_limit=5), IsrCreationSnapshot(budget=_budget(1)))
    assert mismatch.value.code == "isr_creation_capacity_config_mismatch"

    unsupported = IsrCreationBudget(pk="pk", sk="sk", schema_version="2", capacity_limit=3)
    with pytest.raises(IsrCreationError) as schema:
        decide(_request(), IsrCreationSnapshot(budget=unsupported))
    assert schema.value.code == "isr_creation_schema_unsupported"

    legacy = IsrCreationBudget(pk="pk", sk="sk", schema_version="", capacity_limit=3, active_entries=1)
    assert decide(_request(), IsrCreationSnapshot(budget=legacy)).kind == "admit_new"


def test_malformed_requests_are_invalid() -> None:
    for request in (
        IsrCreationAcquireRequest("", 2_000, 30, 3),
        IsrCreationAcquireRequest("worker-a", 0, 30, 3),
        IsrCreationAcquireRequest("worker-a", 2_000, 0, 3),
        IsrCreationAcquireRequest("worker-a", 2_000, 30, 0),
    ):
        with pytest.raises(IsrCreationError) as invalid:
            decide(request, IsrCreationSnapshot())
        assert invalid.value.code == "isr_creation_invalid_request"


def test_freshness_and_reapability_follow_the_row_boundary() -> None:
    view = entry_view(_fresh(2_000))
    assert is_fresh(view, 1_999) is True
    assert is_fresh(view, 2_000) is False
    assert view.lease_token == ""

    assert is_reapable(_fresh(2_000), 2_000) is True
    assert is_reapable(_fresh(2_001), 2_000) is False
    assert is_reapable(_leased("w", 2_000), 2_000) is True
    assert is_reapable(_leased("w", 2_001), 2_000) is False
    assert is_reapable(None, 2_000) is False
    assert (
        is_reapable(IsrCreationEntry(pk="p", sk="s", creation_state="UNKNOWN", lease_expires_at=0), 2_000)
        is False
    )
    assert entry_view(None).creation_state == ""


def test_schema_support_and_refusal_codes_are_stable() -> None:
    assert schema_supported(None) is True
    assert schema_supported("") is True
    assert schema_supported(ISR_CREATION_SCHEMA_VERSION) is True
    assert schema_supported("2") is False
    assert ISR_CREATION_REFUSAL_CODES == (
        "isr_creation_capacity_exceeded",
        "isr_creation_already_fresh",
        "isr_creation_lease_held",
        "isr_creation_lease_expired",
        "isr_creation_not_owner",
        "isr_creation_capacity_config_mismatch",
        "isr_creation_schema_unsupported",
        "isr_creation_contended",
        "isr_creation_invalid_request",
    )


# repro_TT_ISR_CREATION/per_instance_cap_bypass: two independent stores over one
# table share one budget, so a third creation is refused.
def test_repro_TT_ISR_CREATION_per_instance_cap_bypass() -> None:
    harness = Harness(2)
    second = harness.open(2)

    assert harness.store.acquire("/a", "worker-a").kind == "admit_new"
    assert second.acquire("/b", "worker-b").kind == "admit_new"

    with pytest.raises(IsrCreationError) as refused:
        second.acquire("/c", "worker-b")
    assert refused.value.code == "isr_creation_capacity_exceeded"
    assert harness.active_entries() == 2
    assert len(harness.items()) == 3


# repro_TT_ISR_CREATION/duplicate_acquire: a retried acquire renews the same lease
# and never consumes a second slot.
def test_repro_TT_ISR_CREATION_duplicate_acquire() -> None:
    harness = Harness(2)
    first = harness.store.acquire("/a", "worker-a")
    assert first.kind == "admit_new"
    assert first.active_entries == 1

    harness.advance(10)
    again = harness.store.acquire("/a", "worker-a")
    assert again.kind == "renew"
    assert again.lease_token == first.lease_token
    assert again.active_entries == 1
    assert again.lease_expires_at > first.lease_expires_at
    assert harness.active_entries() == 1


# repro_TT_ISR_CREATION/owner_mismatch: another owner can neither steal a live
# lease nor commit or release one it does not own.
def test_repro_TT_ISR_CREATION_owner_mismatch() -> None:
    harness = Harness(2)
    lease = harness.store.acquire("/a", "worker-a")

    with pytest.raises(IsrCreationError) as held:
        harness.store.acquire("/a", "worker-b")
    assert held.value.code == "isr_creation_lease_held"

    with pytest.raises(IsrCreationError) as commit_refused:
        harness.store.commit(
            "/a",
            owner_id="worker-b",
            lease_token=lease.lease_token,
            html_pointer="s3://bucket/a.html",
            generated_at_unix=harness.clock,
            revalidate_seconds=60,
        )
    assert commit_refused.value.code == "isr_creation_not_owner"

    with pytest.raises(IsrCreationError) as release_refused:
        harness.store.release("/a", owner_id="worker-b", lease_token=lease.lease_token)
    assert release_refused.value.code == "isr_creation_not_owner"
    assert harness.active_entries() == 1


# repro_TT_ISR_CREATION/missing_fresh_entry_refusal: a miss with the budget full is
# the typed capacity refusal and writes nothing.
def test_repro_TT_ISR_CREATION_missing_fresh_entry_refusal() -> None:
    harness = Harness(1)
    lease = harness.store.acquire("/a", "worker-a")
    harness.store.commit(
        "/a",
        owner_id="worker-a",
        lease_token=lease.lease_token,
        html_pointer="s3://bucket/a.html",
        generated_at_unix=harness.clock,
        revalidate_seconds=60,
    )
    before = len(harness.items())

    with pytest.raises(IsrCreationError) as refused:
        harness.store.acquire("/b", "worker-b")
    assert refused.value.code == "isr_creation_capacity_exceeded"
    assert len(harness.items()) == before
    assert harness.active_entries() == 1


# repro_TT_ISR_CREATION/fresh_shared_hit: a fresh entry is served through the
# refusal that carries it, with no lease and no write.
def test_repro_TT_ISR_CREATION_fresh_shared_hit() -> None:
    harness = Harness(2)
    lease = harness.store.acquire("/a", "worker-a")
    harness.store.commit(
        "/a",
        owner_id="worker-a",
        lease_token=lease.lease_token,
        html_pointer="s3://bucket/a.html",
        generated_at_unix=harness.clock,
        revalidate_seconds=60,
        etag='"etag-1"',
        content_type="text/html",
        status_code=200,
    )
    before = len(harness.items())

    with pytest.raises(IsrCreationError) as served:
        harness.store.acquire("/a", "worker-b")
    assert served.value.code == "isr_creation_already_fresh"
    assert served.value.fresh is not None
    assert served.value.fresh.html_pointer == "s3://bucket/a.html"
    assert served.value.fresh.etag == '"etag-1"'
    assert served.value.fresh.lease_token == ""
    assert len(harness.items()) == before

    view, fresh = harness.store.get("/a")
    assert fresh is True
    assert view is not None
    assert view.html_pointer == "s3://bucket/a.html"


# repro_TT_ISR_CREATION/duplicate_commit_release: retries never double count and
# never delete fresh content.
def test_repro_TT_ISR_CREATION_duplicate_commit_and_release() -> None:
    harness = Harness(2)
    lease = harness.store.acquire("/a", "worker-a")
    commit = {
        "owner_id": "worker-a",
        "lease_token": lease.lease_token,
        "html_pointer": "s3://bucket/a.html",
        "generated_at_unix": harness.clock,
        "revalidate_seconds": 60,
    }
    harness.store.commit("/a", **commit)  # type: ignore[arg-type]
    harness.store.commit("/a", **commit)  # type: ignore[arg-type]
    assert harness.active_entries() == 1

    harness.store.release("/a", owner_id="worker-a", lease_token=lease.lease_token)
    assert harness.active_entries() == 1
    assert harness.store.get("/a")[1] is True

    abandoned = harness.store.acquire("/b", "worker-a")
    harness.store.release("/b", owner_id="worker-a", lease_token=abandoned.lease_token)
    harness.store.release("/b", owner_id="worker-a", lease_token=abandoned.lease_token)
    assert harness.active_entries() == 1


# repro_TT_ISR_CREATION/expiry: an expired lease is taken over and an expired entry
# is reaped, while fresh content is never deleted.
def test_repro_TT_ISR_CREATION_expiry_and_reap() -> None:
    harness = Harness(2)
    lease = harness.store.acquire("/a", "worker-a")
    empty = harness.store.reap_expired()
    assert (empty.reaped, empty.skipped) == (0, 0)

    harness.clock = lease.lease_expires_at + 1
    takeover = harness.store.acquire("/a", "worker-b")
    assert takeover.kind == "admit_takeover"
    assert takeover.lease_token != lease.lease_token
    assert harness.active_entries() == 1

    harness.store.commit(
        "/a",
        owner_id="worker-b",
        lease_token=takeover.lease_token,
        html_pointer="s3://bucket/a.html",
        generated_at_unix=harness.clock,
        revalidate_seconds=30,
    )
    assert harness.store.reap_expired().reaped == 0

    harness.advance(31)
    assert harness.store.reap_expired().reaped == 1
    assert harness.active_entries() == 0
    view, fresh = harness.store.get("/a")
    assert fresh is False
    assert view is None


# repro_TT_ISR_CREATION/migration: legacy rows keep working, unknown schemas fail
# closed, and the capacity converges only on an idle scope.
def test_repro_TT_ISR_CREATION_migration() -> None:
    harness = Harness(2)
    pk, sk = budget_key(SCOPE)
    entry_pk, entry_sk = entry_key(SCOPE, "/legacy")
    harness.seed(
        {
            "pk": {"S": pk},
            "sk": {"S": sk},
            "capacityLimit": {"N": "2"},
            "activeEntries": {"N": "1"},
        }
    )
    harness.seed(
        {
            "pk": {"S": entry_pk},
            "sk": {"S": entry_sk},
            "creationState": {"S": ISR_CREATION_STATE_FRESH},
            "freshUntil": {"N": "900"},
            "generatedAt": {"N": "800"},
            "htmlPointer": {"S": "s3://bucket/legacy.html"},
        }
    )

    view, fresh = harness.store.get("/legacy")
    assert fresh is False
    assert view is not None
    assert view.html_pointer == "s3://bucket/legacy.html"

    takeover = harness.store.acquire("/legacy", "worker-a")
    assert takeover.kind == "admit_takeover"
    assert harness.active_entries() == 1

    with pytest.raises(IsrCreationError) as mismatch:
        harness.open(5).ensure_scope()
    assert mismatch.value.code == "isr_creation_capacity_config_mismatch"

    harness.store.release("/legacy", owner_id="worker-a", lease_token=takeover.lease_token)
    harness.open(5).ensure_scope()
    assert harness.active_entries() == 0


def test_unknown_schema_fails_closed() -> None:
    harness = Harness(2)
    pk, sk = budget_key(SCOPE)
    harness.seed(
        {
            "pk": {"S": pk},
            "sk": {"S": sk},
            "schemaVersion": {"S": "77"},
            "capacityLimit": {"N": "2"},
            "activeEntries": {"N": "0"},
        }
    )
    with pytest.raises(IsrCreationError) as unsupported:
        harness.store.acquire("/a", "worker-a")
    assert unsupported.value.code == "isr_creation_schema_unsupported"


def test_reap_limit_is_bounded() -> None:
    harness = Harness(2)
    for limit in (0, 1_000):
        with pytest.raises(IsrCreationError) as invalid:
            harness.store.reap_expired(limit=limit)
        assert invalid.value.code == "isr_creation_invalid_request"


def test_store_configuration_is_validated() -> None:
    client = StatefulDynamoDBClient()
    _create_table(client)
    for kwargs in (
        {"table_name": "", "capacity_limit": 1},
        {"table_name": TABLE, "capacity_limit": 0},
    ):
        with pytest.raises(IsrCreationError) as invalid:
            create_isr_creation_store(client=client, scope=SCOPE, **kwargs)  # type: ignore[arg-type]
        assert invalid.value.code == "isr_creation_invalid_request"

    with pytest.raises(IsrCreationError):
        create_isr_creation_store(
            client=client,
            table_name=TABLE,
            scope=IsrCreationScope(tenant="", route="/r", policy="p"),
            capacity_limit=1,
        )


def test_invalidate_purges_and_frees_the_slot() -> None:
    harness = Harness(2)
    harness.store.acquire("/a", "worker-a")
    harness.store.invalidate("/a")
    assert harness.active_entries() == 0
    harness.store.invalidate("/a")
    assert harness.active_entries() == 0


def is_creation_error_code_safe(err: BaseException) -> str | None:
    code = isr_creation_error_code(err)
    return code or None


def test_unused_scope_reports_no_budget_and_no_entry() -> None:
    harness = Harness(2)
    assert harness.store.budget() is None
    assert harness.store.get("/absent") == (None, False)
    assert (
        isr_creation_error_code(IsrCreationError("isr_creation_contended", "x")) == "isr_creation_contended"
    )
    assert isr_creation_error_code(ValueError("plain")) == ""


# repro_TT_ISR_CREATION/conflict_exhaustion: a sustained transaction conflict is
# re-read and re-classified, and its exhaustion is the typed contended refusal -
# not a leaked framework error.
def test_repro_TT_ISR_CREATION_conflict_exhaustion() -> None:
    harness = Harness(3, max_attempts=2)
    harness.client.queue_transaction_cancellation(
        [{"Code": "TransactionConflict", "Message": "transaction conflict"}]
    )

    with pytest.raises(IsrCreationError) as raised:
        harness.store.acquire("/a", "worker-a")
    assert raised.value.code == ISR_CREATION_CONTENDED

    harness.client.queue_transaction_cancellation(None)


# repro_TT_ISR_CREATION/conflict_escalation_guard: a cancellation that does not
# mean contention propagates as itself, so a stuck service is never reported as a
# normal capacity refusal.
def test_repro_TT_ISR_CREATION_conflict_escalation_guard() -> None:
    harness = Harness(3, max_attempts=2)
    harness.client.queue_transaction_cancellation(
        [{"Code": "ValidationError", "Message": "malformed update expression"}]
    )

    with pytest.raises(TransactionCanceledError) as raised:
        harness.store.acquire("/a", "worker-a")
    assert not isinstance(raised.value, TransactionConflictError)
    assert is_creation_error_code_safe(raised.value) is None

    harness.client.queue_transaction_cancellation(None)


# repro_TT_ISR_CREATION/typed_refusal_needs_no_write: an ordinary typed refusal is
# decided from the read, so a queued conflict can never re-classify it.
def test_repro_TT_ISR_CREATION_typed_refusal_needs_no_write() -> None:
    harness = Harness(1)
    harness.store.acquire("/a", "worker-a")
    harness.client.queue_transaction_cancellation(
        [{"Code": "TransactionConflict", "Message": "transaction conflict"}]
    )
    items_before = len(harness.items())

    with pytest.raises(IsrCreationError) as raised:
        harness.store.acquire("/b", "worker-b")
    assert raised.value.code == ISR_CREATION_CAPACITY_EXCEEDED
    assert len(harness.items()) == items_before

    harness.client.queue_transaction_cancellation(None)


# repro_TT_ISR_CREATION/conflict_classification: the neutral classes map onto
# exactly the retry set and nothing else.
def test_repro_TT_ISR_CREATION_conflict_classification() -> None:
    classes = {
        "condition_failed": ConditionFailedError("condition failed"),
        "transaction_conflict": TransactionConflictError(
            message="conflict", reason_codes=("TransactionConflict",)
        ),
        "throttled": ThrottledError(message="throttled", reason_codes=("ThrottlingException",)),
        "transaction_failed": TransactionCanceledError(message="failed", reason_codes=("ValidationError",)),
        "item_not_found": NotFoundError("missing"),
        "unknown_error": ValueError("transport closed"),
    }
    retry = {"condition_failed", "transaction_conflict"}
    for name, err in classes.items():
        assert is_lost_attempt(err) is (name in retry), name
