"""Fleet-wide ISR creation accounting for FaceTheory-style regeneration.

A per-runtime variant bound keeps one process under a limit; it cannot keep a
fleet under one, because every instance may admit the same number of fresh
entries. This module is the shared model a fleet agrees on: one budget row per
accounting scope and one counted entry row per ISR cache key, admitted only by a
strongly consistent conditional transaction that reads the budget.

There is deliberately no local counter: admission, refusal, commit, release and
expiry all resolve against DynamoDB's conditional write, so two independent
instances observably cannot jointly exceed the configured capacity.

The canonical semantics are specified in
``docs/facetheory/isr-creation-accounting.md`` and pinned for Go, TypeScript and
Python by ``contract-tests/isr-creation/accounting.yml``.
"""

from __future__ import annotations

import hashlib
import time
import uuid
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from typing import Any

from botocore.exceptions import ClientError

from .aws_errors import map_transaction_error as _map_transaction_error
from .errors import ConditionFailedError, TransactionConflictError
from .model import ModelDefinition, theorydb_field
from .query import FilterCondition, FilterGroup, SortKeyCondition
from .table import Table
from .transaction import UpdateAdd

ISR_CREATION_SCHEMA_VERSION = "1"
ISR_CREATION_STATE_LEASED = "LEASED"
ISR_CREATION_STATE_FRESH = "FRESH"

ISR_CREATION_CAPACITY_EXCEEDED = "isr_creation_capacity_exceeded"
ISR_CREATION_ALREADY_FRESH = "isr_creation_already_fresh"
ISR_CREATION_LEASE_HELD = "isr_creation_lease_held"
ISR_CREATION_LEASE_EXPIRED = "isr_creation_lease_expired"
ISR_CREATION_NOT_OWNER = "isr_creation_not_owner"
ISR_CREATION_CAPACITY_CONFIG_MISMATCH = "isr_creation_capacity_config_mismatch"
ISR_CREATION_SCHEMA_UNSUPPORTED = "isr_creation_schema_unsupported"
ISR_CREATION_CONTENDED = "isr_creation_contended"
ISR_CREATION_INVALID_REQUEST = "isr_creation_invalid_request"


def is_lost_attempt(err: BaseException) -> bool:
    """Report whether an accounting attempt was lost and should be retried.

    A lost conditional check (``ConditionFailedError``) and a transaction
    DynamoDB canceled for a transaction conflict (``TransactionConflictError``)
    mean the same thing to accounting: another writer moved the entry or the
    budget between the read and the write, so the attempt re-reads and
    re-classifies, and exhausting the attempt budget raises
    ``isr_creation_contended``.

    Every other failure propagates as itself. A throttled, malformed, or generic
    transaction failure is not contention, and reporting it as contention would
    hide a service problem behind a capacity story the consumer treats as an
    ordinary refusal. The conflict_classification rows in
    contract-tests/isr-creation/accounting.yml pin this classification and the
    Go, TypeScript and Python suites each assert their own column.
    """
    return isinstance(err, ConditionFailedError | TransactionConflictError)


#: The refusal vocabulary. Consumers branch on these identities.
ISR_CREATION_REFUSAL_CODES: tuple[str, ...] = (
    ISR_CREATION_CAPACITY_EXCEEDED,
    ISR_CREATION_ALREADY_FRESH,
    ISR_CREATION_LEASE_HELD,
    ISR_CREATION_LEASE_EXPIRED,
    ISR_CREATION_NOT_OWNER,
    ISR_CREATION_CAPACITY_CONFIG_MISMATCH,
    ISR_CREATION_SCHEMA_UNSUPPORTED,
    ISR_CREATION_CONTENDED,
    ISR_CREATION_INVALID_REQUEST,
)

DEFAULT_LEASE_DURATION_SECONDS = 30
DEFAULT_TTL_GRACE_SECONDS = 24 * 60 * 60
DEFAULT_MAX_ATTEMPTS = 3
DEFAULT_REAP_LIMIT = 25
MAX_REAP_LIMIT = 100

_BUDGET_SORT_KEY = "BUDGET"
_ENTRY_SORT_KEY_PREFIX = "ENTRY#"
_BUDGET_PARTITION_PREFIX = "ISRCREATE#"


class IsrCreationError(Exception):
    """The typed refusal every operation reports.

    ``code`` is one of :data:`ISR_CREATION_REFUSAL_CODES`; ``fresh`` carries the
    fresh entry an ``isr_creation_already_fresh`` refusal serves.
    """

    def __init__(
        self,
        code: str,
        message: str,
        *,
        fresh: IsrCreationEntryView | None = None,
    ) -> None:
        super().__init__(f"{code}: {message}")
        self.code = code
        self.message = message
        self.fresh = fresh


def isr_creation_error_code(err: BaseException) -> str:
    """Return the refusal code carried by ``err``, or ``""`` for anything else."""

    return err.code if isinstance(err, IsrCreationError) else ""


@dataclass(frozen=True)
class IsrCreationScope:
    """One accounting scope: the unit a fleet-wide capacity limit bounds."""

    tenant: str
    route: str
    policy: str


@dataclass(frozen=True)
class IsrCreationBudget:
    """The canonical budget row of one scope."""

    pk: str = theorydb_field(roles=["pk"], name="pk", default="")
    sk: str = theorydb_field(roles=["sk"], name="sk", default="")
    schema_version: str = theorydb_field(name="schemaVersion", omitempty=True, default="")
    capacity_limit: int = theorydb_field(name="capacityLimit", default=0)
    active_entries: int = theorydb_field(name="activeEntries", default=0)
    created_at: str | None = theorydb_field(
        roles=["created_at"], name="createdAt", omitempty=True, default=None
    )
    updated_at: str | None = theorydb_field(
        roles=["updated_at"], name="updatedAt", omitempty=True, default=None
    )


@dataclass(frozen=True)
class IsrCreationEntry:
    """The canonical row of one counted ISR cache entry.

    The same row carries the creation lease while a generation is in flight and
    the committed metadata once it lands, so a store never needs a second ISR
    side-channel row to answer "is this fresh?".
    """

    pk: str = theorydb_field(roles=["pk"], name="pk", default="")
    sk: str = theorydb_field(roles=["sk"], name="sk", default="")
    schema_version: str = theorydb_field(name="schemaVersion", omitempty=True, default="")
    creation_state: str = theorydb_field(name="creationState", default="")
    owner_id: str = theorydb_field(name="ownerId", omitempty=True, default="")
    lease_token: str = theorydb_field(name="leaseToken", omitempty=True, default="")
    lease_expires_at: int = theorydb_field(name="leaseExpiresAt", omitempty=True, default=0)
    fresh_until: int = theorydb_field(name="freshUntil", omitempty=True, default=0)
    generated_at: int = theorydb_field(name="generatedAt", omitempty=True, default=0)
    revalidate_seconds: int = theorydb_field(name="revalidateSeconds", omitempty=True, default=0)
    html_pointer: str = theorydb_field(name="htmlPointer", omitempty=True, default="")
    content_type: str = theorydb_field(name="contentType", omitempty=True, default="")
    status_code: int = theorydb_field(name="statusCode", omitempty=True, default=0)
    etag: str = theorydb_field(name="etag", omitempty=True, default="")
    ttl: int | None = theorydb_field(roles=["ttl"], name="ttl", omitempty=True, default=None)
    created_at: str | None = theorydb_field(
        roles=["created_at"], name="createdAt", omitempty=True, default=None
    )
    updated_at: str | None = theorydb_field(
        roles=["updated_at"], name="updatedAt", omitempty=True, default=None
    )


@dataclass(frozen=True)
class IsrCreationEntryView:
    """The runtime-neutral projection a consumer maps onto its own record.

    A committed entry exposes no lease, matching the consumer contract.
    """

    schema_version: str = ""
    creation_state: str = ""
    owner_id: str = ""
    lease_token: str = ""
    lease_expires_at: int = 0
    generated_at: int = 0
    revalidate_seconds: int = 0
    fresh_until: int = 0
    html_pointer: str = ""
    content_type: str = ""
    status_code: int = 0
    etag: str = ""


@dataclass(frozen=True)
class IsrCreationSnapshot:
    """The strongly consistent view an admission decision reads."""

    budget: IsrCreationBudget | None = None
    entry: IsrCreationEntry | None = None


@dataclass(frozen=True)
class IsrCreationAcquireRequest:
    """The runtime-neutral input of one acquire attempt."""

    owner_id: str
    now_unix: int
    lease_duration_seconds: int
    capacity_limit: int


@dataclass(frozen=True)
class IsrCreationDecision:
    """The classification of one acquire attempt."""

    kind: str
    code: str = ""
    token_source: str = "new"
    existing_token: str = ""
    fresh: IsrCreationEntryView | None = None
    create_budget: bool = False


@dataclass(frozen=True)
class IsrCreationAcquireResult:
    """The outcome of an admitted acquire."""

    admitted: bool
    kind: str
    lease_token: str
    lease_expires_at: int
    active_entries: int


@dataclass(frozen=True)
class IsrCreationReapResult:
    """What one bounded reap pass reclaimed."""

    reaped: int = 0
    skipped: int = 0


@dataclass(frozen=True)
class IsrCreationStoreConfig:
    """The accounting configuration of one scope's store."""

    table_name: str
    scope: IsrCreationScope
    capacity_limit: int
    lease_duration_seconds: int = DEFAULT_LEASE_DURATION_SECONDS
    ttl_grace_seconds: int = DEFAULT_TTL_GRACE_SECONDS
    max_attempts: int = DEFAULT_MAX_ATTEMPTS
    now: Callable[[], int] | None = None
    token: Callable[[], str] | None = None


def _invalid(message: str) -> IsrCreationError:
    return IsrCreationError(ISR_CREATION_INVALID_REQUEST, message)


def _validate_key_part(name: str, value: str) -> None:
    if value == "":
        raise _invalid(f"isr creation {name} is required")
    for character in value:
        if character in {"\n", "\r"}:
            raise _invalid(f"isr creation {name} must not contain a line break")
        if ord(character) < 0x20 or ord(character) == 0x7F:
            raise _invalid(f"isr creation {name} must not contain a control character")


def _digest(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def scope_canonical(scope: IsrCreationScope) -> str:
    """Return the language-neutral canonical scope string."""

    _validate_key_part("tenant", scope.tenant)
    _validate_key_part("route", scope.route)
    _validate_key_part("policy", scope.policy)
    return f"isr-creation-scope:v1\ntenant={scope.tenant}\nroute={scope.route}\npolicy={scope.policy}\n"


def scope_digest(scope: IsrCreationScope) -> str:
    """Return the lowercase hex SHA-256 of the canonical scope string."""

    return _digest(scope_canonical(scope))


def budget_key(scope: IsrCreationScope) -> tuple[str, str]:
    """Return the partition and sort key of a scope's budget row."""

    return (_BUDGET_PARTITION_PREFIX + scope_digest(scope), _BUDGET_SORT_KEY)


def variant_digest(cache_key: str) -> str:
    """Return the lowercase hex SHA-256 of one cache key's variant string."""

    _validate_key_part("cacheKey", cache_key)
    return _digest(f"isr-creation-variant:v1\ncache_key={cache_key}\n")


def entry_key(scope: IsrCreationScope, cache_key: str) -> tuple[str, str]:
    """Return the partition and sort key of one counted entry row."""

    partition, _ = budget_key(scope)
    return (partition, _ENTRY_SORT_KEY_PREFIX + variant_digest(cache_key))


def schema_supported(version: str | None) -> bool:
    """A row written before the schema attribute existed is read as v1."""

    return version in (None, "", ISR_CREATION_SCHEMA_VERSION)


def entry_view(row: IsrCreationEntry | None) -> IsrCreationEntryView:
    """Project an entry row onto the runtime-neutral view."""

    if row is None:
        return IsrCreationEntryView()
    committed = row.creation_state == ISR_CREATION_STATE_FRESH
    return IsrCreationEntryView(
        schema_version=row.schema_version,
        creation_state=row.creation_state,
        owner_id="" if committed else row.owner_id,
        lease_token="" if committed else row.lease_token,
        lease_expires_at=0 if committed else row.lease_expires_at,
        generated_at=row.generated_at,
        revalidate_seconds=row.revalidate_seconds,
        fresh_until=row.fresh_until,
        html_pointer=row.html_pointer,
        content_type=row.content_type,
        status_code=row.status_code,
        etag=row.etag,
    )


def is_fresh(view: IsrCreationEntryView, now_unix: int) -> bool:
    """Freshness is decided by generated_at+revalidate_seconds, never by TTL."""

    return view.creation_state == ISR_CREATION_STATE_FRESH and view.fresh_until > now_unix


def is_reapable(row: IsrCreationEntry | None, now_unix: int) -> bool:
    """Report whether an entry row may be reclaimed at ``now_unix``.

    A row is reclaimable only when it is past its own boundary: a fresh entry
    that is no longer fresh, or a lease whose window closed. A row that was
    re-leased or re-committed after the caller read it is not reclaimable, which
    is what keeps reaping from deleting fresh content.
    """

    if row is None:
        return False
    if row.creation_state == ISR_CREATION_STATE_FRESH:
        return row.fresh_until > 0 and row.fresh_until <= now_unix
    if row.creation_state == ISR_CREATION_STATE_LEASED:
        return row.lease_expires_at <= now_unix
    return False


def _validate_request(request: IsrCreationAcquireRequest) -> None:
    if request.owner_id == "":
        raise _invalid("isr creation owner is required")
    if request.now_unix <= 0:
        raise _invalid("isr creation now must be > 0")
    if request.lease_duration_seconds <= 0:
        raise _invalid("isr creation lease duration must be > 0")
    if request.capacity_limit <= 0:
        raise _invalid("isr creation capacity limit must be > 0")


def decide(
    request: IsrCreationAcquireRequest,
    snapshot: IsrCreationSnapshot,
) -> IsrCreationDecision:
    """Classify one acquire attempt against a strongly consistent snapshot.

    The order of the rules is the contract: schema, then capacity configuration,
    then fresh content, then lease ownership, then expiry, then capacity.
    """

    _validate_request(request)

    budget = snapshot.budget
    if budget is not None:
        if not schema_supported(budget.schema_version):
            raise IsrCreationError(
                ISR_CREATION_SCHEMA_UNSUPPORTED,
                f"budget carries unsupported schema version {budget.schema_version!r}",
            )
        if budget.capacity_limit != request.capacity_limit:
            raise IsrCreationError(
                ISR_CREATION_CAPACITY_CONFIG_MISMATCH,
                f"stored capacity {budget.capacity_limit} differs from configured "
                f"capacity {request.capacity_limit}",
            )

    entry = snapshot.entry
    if entry is not None:
        if not schema_supported(entry.schema_version):
            raise IsrCreationError(
                ISR_CREATION_SCHEMA_UNSUPPORTED,
                f"entry carries unsupported schema version {entry.schema_version!r}",
            )
        if entry.creation_state == ISR_CREATION_STATE_FRESH and entry.fresh_until > request.now_unix:
            return IsrCreationDecision(
                kind="refuse",
                code=ISR_CREATION_ALREADY_FRESH,
                fresh=entry_view(entry),
            )
        if entry.creation_state == ISR_CREATION_STATE_LEASED and entry.lease_expires_at > request.now_unix:
            if entry.owner_id == request.owner_id:
                return IsrCreationDecision(
                    kind="renew",
                    token_source="existing",
                    existing_token=entry.lease_token,
                )
            return IsrCreationDecision(kind="refuse", code=ISR_CREATION_LEASE_HELD)
        return IsrCreationDecision(kind="admit_takeover")

    if budget is not None and budget.active_entries >= request.capacity_limit:
        return IsrCreationDecision(kind="refuse", code=ISR_CREATION_CAPACITY_EXCEEDED)

    return IsrCreationDecision(kind="admit_new", create_budget=budget is None)


class IsrCreationStore:
    """The fleet-wide ISR creation accounting store of one scope."""

    def __init__(
        self,
        *,
        client: Any,
        config: IsrCreationStoreConfig,
    ) -> None:
        if client is None:
            raise _invalid("isr creation store requires a DynamoDB client")
        if not config.table_name:
            raise _invalid("isr creation table name is required")
        if config.capacity_limit <= 0:
            raise _invalid("isr creation capacity limit must be > 0")
        if config.lease_duration_seconds <= 0:
            raise _invalid("isr creation lease duration must be > 0")
        if config.max_attempts <= 0:
            raise _invalid("isr creation attempts must be > 0")
        if config.ttl_grace_seconds < 0:
            raise _invalid("isr creation ttl grace must be >= 0")

        scope_canonical(config.scope)

        self._client = client
        self._config = config
        self._now: Callable[[], int] = config.now or (lambda: int(time.time()))
        self._token: Callable[[], str] = config.token or (lambda: uuid.uuid4().hex)
        self._budget_pk, self._budget_sk = budget_key(config.scope)

        budget_definition = ModelDefinition.from_dataclass(
            IsrCreationBudget,
            table_name=config.table_name,
        )
        entry_definition = ModelDefinition.from_dataclass(
            IsrCreationEntry,
            table_name=config.table_name,
        )
        lifecycle_clock = lambda: time.strftime(  # noqa: E731
            "%Y-%m-%dT%H:%M:%SZ", time.gmtime(self._now())
        )
        self._budget_table: Table[IsrCreationBudget] = Table(
            budget_definition,
            client=client,
            table_name=config.table_name,
            now=lifecycle_clock,
        )
        self._entry_table: Table[IsrCreationEntry] = Table(
            entry_definition,
            client=client,
            table_name=config.table_name,
            now=lifecycle_clock,
        )

    @property
    def scope(self) -> IsrCreationScope:
        return self._config.scope

    @property
    def capacity_limit(self) -> int:
        return self._config.capacity_limit

    def acquire(
        self,
        cache_key: str,
        owner_id: str,
        *,
        now_unix: int | None = None,
        lease_duration_seconds: int | None = None,
    ) -> IsrCreationAcquireResult:
        """Admit or refuse one creation against the scope's fleet-wide budget.

        Every attempt reads the entry and budget rows strongly consistently,
        classifies the snapshot with :func:`decide`, and then makes the admission
        one conditional transaction. The transaction, not the read, is the
        authority: a lost condition means another instance moved the budget, so
        the attempt re-reads and re-classifies. A refusal writes nothing.
        """

        entry_pk, entry_sk = entry_key(self._config.scope, cache_key)
        now = self._now() if now_unix is None else now_unix
        duration = (
            self._config.lease_duration_seconds if lease_duration_seconds is None else lease_duration_seconds
        )
        request = IsrCreationAcquireRequest(
            owner_id=owner_id,
            now_unix=now,
            lease_duration_seconds=duration,
            capacity_limit=self._config.capacity_limit,
        )

        for _ in range(self._config.max_attempts):
            snapshot = IsrCreationSnapshot(
                budget=self._read_budget(),
                entry=self._read_entry(entry_pk, entry_sk),
            )
            decision = decide(request, snapshot)
            if decision.kind == "refuse":
                raise IsrCreationError(
                    decision.code or ISR_CREATION_CONTENDED,
                    "isr creation was refused",
                    fresh=decision.fresh,
                )
            token = decision.existing_token if decision.token_source == "existing" else self._token()
            if decision.create_budget:
                self._ensure_budget()
            if not self._apply_acquire(entry_pk, entry_sk, decision, request, token, now):
                continue
            counted = (snapshot.budget.active_entries if snapshot.budget else 0) + (
                1 if decision.kind == "admit_new" else 0
            )
            return IsrCreationAcquireResult(
                admitted=True,
                kind=decision.kind,
                lease_token=token,
                lease_expires_at=now + duration,
                active_entries=counted,
            )

        raise IsrCreationError(
            ISR_CREATION_CONTENDED,
            "isr creation accounting stayed contended for the configured attempts",
        )

    def commit(
        self,
        cache_key: str,
        *,
        owner_id: str,
        lease_token: str,
        html_pointer: str,
        generated_at_unix: int,
        revalidate_seconds: int,
        content_type: str | None = None,
        status_code: int | None = None,
        etag: str | None = None,
        now_unix: int | None = None,
    ) -> None:
        """Publish a generation under the lease that produced it.

        Commit never touches the budget: the slot was counted when the lease was
        admitted, so a commit - including a retried one - can never double count.
        """

        entry_pk, entry_sk = entry_key(self._config.scope, cache_key)
        if lease_token == "":
            raise _invalid("isr creation lease token is required")
        if html_pointer == "":
            raise _invalid("isr creation html pointer is required")
        if generated_at_unix <= 0:
            raise _invalid("isr creation generated at must be > 0")
        if revalidate_seconds <= 0:
            raise _invalid("isr creation revalidate seconds must be > 0")

        now = self._now() if now_unix is None else now_unix
        fresh_until = generated_at_unix + revalidate_seconds

        updates: dict[str, Any] = {
            "schema_version": ISR_CREATION_SCHEMA_VERSION,
            "creation_state": ISR_CREATION_STATE_FRESH,
            "fresh_until": fresh_until,
            "generated_at": generated_at_unix,
            "revalidate_seconds": revalidate_seconds,
            "html_pointer": html_pointer,
            "content_type": content_type or "",
            "status_code": status_code or 0,
            "etag": etag or "",
            "ttl": fresh_until + self._config.ttl_grace_seconds,
        }
        condition = (
            "((creationState = :isr_leased) AND (ownerId = :isr_owner) "
            "AND (leaseToken = :isr_token) AND (leaseExpiresAt > :isr_now)) OR "
            "((creationState = :isr_fresh) AND (ownerId = :isr_owner) "
            "AND (leaseToken = :isr_token) AND (generatedAt = :isr_gen) "
            "AND (htmlPointer = :isr_pointer))"
        )
        values: dict[str, Any] = {
            ":isr_leased": ISR_CREATION_STATE_LEASED,
            ":isr_fresh": ISR_CREATION_STATE_FRESH,
            ":isr_owner": owner_id,
            ":isr_token": lease_token,
            ":isr_now": now,
            ":isr_gen": generated_at_unix,
            ":isr_pointer": html_pointer,
        }
        applied = self._apply_update(entry_pk, entry_sk, updates, condition, values)
        if applied:
            return
        self._classify_commit(
            entry_pk,
            entry_sk,
            owner_id=owner_id,
            lease_token=lease_token,
            html_pointer=html_pointer,
            generated_at_unix=generated_at_unix,
            now_unix=now,
        )

    def release(self, cache_key: str, *, owner_id: str, lease_token: str) -> None:
        """Free a held creation slot after a failed or abandoned regeneration."""

        if owner_id == "":
            raise _invalid("isr creation owner is required")
        if lease_token == "":
            raise _invalid("isr creation lease token is required")
        entry_pk, entry_sk = entry_key(self._config.scope, cache_key)
        self._delete_entry(entry_pk, entry_sk, owner_id=owner_id, lease_token=lease_token)

    def invalidate(self, cache_key: str) -> None:
        """Purge one counted entry and free its slot in one transaction."""

        entry_pk, entry_sk = entry_key(self._config.scope, cache_key)
        self._delete_entry(entry_pk, entry_sk, owner_id="", lease_token="")

    def get(self, cache_key: str, *, now_unix: int | None = None) -> tuple[IsrCreationEntryView | None, bool]:
        """Read one entry strongly consistently and report whether it is fresh."""

        entry_pk, entry_sk = entry_key(self._config.scope, cache_key)
        row = self._read_entry(entry_pk, entry_sk)
        if row is None:
            return (None, False)
        if not schema_supported(row.schema_version):
            raise IsrCreationError(
                ISR_CREATION_SCHEMA_UNSUPPORTED,
                f"entry carries unsupported schema version {row.schema_version!r}",
            )
        view = entry_view(row)
        now = self._now() if now_unix is None else now_unix
        return (view, is_fresh(view, now))

    def budget(self) -> IsrCreationBudget | None:
        """Read the scope's budget row. ``None`` means the scope is unused."""

        return self._read_budget()

    def ensure_scope(self) -> None:
        """Create or converge the scope's budget row.

        A scope with no live entries converges to the configured capacity, which
        is the migration step for changing a cap. A scope with live entries
        refuses a different capacity rather than reinterpreting a budget other
        instances are already enforcing; the supported change is a new policy
        version, which is a new scope.
        """

        self._ensure_budget()

    def reap_expired(
        self,
        *,
        now_unix: int | None = None,
        limit: int | None = None,
    ) -> IsrCreationReapResult:
        """Reclaim at most ``limit`` expired entries of this scope.

        Reaping is bounded and cannot delete fresh content: each delete is
        conditional on the row still being past its own boundary, so a row that
        was re-leased or re-committed after the query is skipped.
        """

        now = self._now() if now_unix is None else now_unix
        batch = DEFAULT_REAP_LIMIT if limit is None else limit
        if batch <= 0 or batch > MAX_REAP_LIMIT:
            raise _invalid(f"isr creation reap limit must be within 1..{MAX_REAP_LIMIT}")

        candidates = self._query_expired(
            creation_state=ISR_CREATION_STATE_LEASED,
            boundary_field="lease_expires_at",
            now=now,
            limit=batch,
        ) + self._query_expired(
            creation_state=ISR_CREATION_STATE_FRESH,
            boundary_field="fresh_until",
            now=now,
            limit=batch,
        )

        reaped = 0
        skipped = 0
        for row in candidates:
            if not is_reapable(row, now):
                skipped += 1
                continue
            if self._reap_one(row, now):
                reaped += 1
            else:
                skipped += 1
        return IsrCreationReapResult(reaped=reaped, skipped=skipped)

    def _read_entry(self, pk: str, sk: str) -> IsrCreationEntry | None:
        return self._entry_table.get_or_none(pk, sk, consistent_read=True)

    def _read_budget(self) -> IsrCreationBudget | None:
        return self._budget_table.get_or_none(self._budget_pk, self._budget_sk, consistent_read=True)

    def _transact(self, items: list[dict[str, Any]]) -> None:
        try:
            self._client.transact_write_items(TransactItems=items)
        except ClientError as err:
            raise _map_transaction_error(err) from err

    def _apply_acquire(
        self,
        pk: str,
        sk: str,
        decision: IsrCreationDecision,
        request: IsrCreationAcquireRequest,
        token: str,
        now: int,
    ) -> bool:
        lease_expires_at = now + request.lease_duration_seconds
        ttl = lease_expires_at + self._config.ttl_grace_seconds

        if decision.kind == "admit_new":
            item = self._entry_table._to_item(  # noqa: SLF001 - same-package serialization
                IsrCreationEntry(
                    pk=pk,
                    sk=sk,
                    schema_version=ISR_CREATION_SCHEMA_VERSION,
                    creation_state=ISR_CREATION_STATE_LEASED,
                    owner_id=request.owner_id,
                    lease_token=token,
                    lease_expires_at=lease_expires_at,
                    ttl=ttl,
                )
            )
            put: dict[str, Any] = {"TableName": self._config.table_name, "Item": item}
            put["ConditionExpression"] = "attribute_not_exists(pk)"
            budget_update = self._budget_table._build_update_request(  # noqa: SLF001
                self._budget_pk,
                self._budget_sk,
                {"active_entries": UpdateAdd(1)},
                condition_expression="(activeEntries < :isr_cap) AND (capacityLimit = :isr_cap)",
                expression_attribute_values={":isr_cap": self._config.capacity_limit},
            )
            try:
                self._transact([{"Put": put}, {"Update": budget_update}])
                return True
            except ClientError:
                raise
            except Exception as err:  # noqa: BLE001 - classified below
                if is_lost_attempt(err):
                    return False
                raise

        if decision.kind == "admit_takeover":
            updates: dict[str, Any] = {
                "schema_version": ISR_CREATION_SCHEMA_VERSION,
                "creation_state": ISR_CREATION_STATE_LEASED,
                "owner_id": request.owner_id,
                "lease_token": token,
                "lease_expires_at": lease_expires_at,
                "ttl": ttl,
                "fresh_until": None,
                "generated_at": None,
                "revalidate_seconds": None,
                "html_pointer": None,
                "content_type": None,
                "status_code": None,
                "etag": None,
            }
            condition = (
                "((creationState = :isr_leased) AND (leaseExpiresAt <= :isr_now)) OR "
                "((creationState = :isr_fresh) AND (freshUntil <= :isr_now))"
            )
            values = {
                ":isr_leased": ISR_CREATION_STATE_LEASED,
                ":isr_fresh": ISR_CREATION_STATE_FRESH,
                ":isr_now": now,
            }
            return self._apply_update(pk, sk, updates, condition, values)

        if decision.kind == "renew":
            updates = {"lease_expires_at": lease_expires_at, "ttl": ttl}
            condition = (
                "(creationState = :isr_leased) AND (ownerId = :isr_owner) "
                "AND (leaseToken = :isr_token) AND (leaseExpiresAt > :isr_now)"
            )
            values = {
                ":isr_leased": ISR_CREATION_STATE_LEASED,
                ":isr_owner": request.owner_id,
                ":isr_token": token,
                ":isr_now": now,
            }
            return self._apply_update(pk, sk, updates, condition, values)

        raise _invalid(f"unsupported admission kind {decision.kind}")

    def _apply_update(
        self,
        pk: str,
        sk: str,
        updates: Mapping[str, Any],
        condition: str,
        values: Mapping[str, Any],
    ) -> bool:
        request = self._entry_table._build_update_request(  # noqa: SLF001
            pk,
            sk,
            updates,
            condition_expression=condition,
            expression_attribute_values=values,
        )
        try:
            self._transact([{"Update": request}])
            return True
        except Exception as err:  # noqa: BLE001 - classified below
            if is_lost_attempt(err):
                return False
            raise

    def _classify_commit(
        self,
        pk: str,
        sk: str,
        *,
        owner_id: str,
        lease_token: str,
        html_pointer: str,
        generated_at_unix: int,
        now_unix: int,
    ) -> None:
        row = self._read_entry(pk, sk)
        if row is None:
            raise IsrCreationError(ISR_CREATION_NOT_OWNER, "entry is absent")
        if (
            row.creation_state == ISR_CREATION_STATE_FRESH
            and row.owner_id == owner_id
            and row.lease_token == lease_token
            and row.html_pointer == html_pointer
            and row.generated_at == generated_at_unix
        ):
            return
        if row.owner_id != owner_id or row.lease_token != lease_token:
            raise IsrCreationError(ISR_CREATION_NOT_OWNER, "lease token is not owned")
        if row.creation_state == ISR_CREATION_STATE_LEASED and row.lease_expires_at <= now_unix:
            raise IsrCreationError(ISR_CREATION_LEASE_EXPIRED, "lease expired before commit")
        raise IsrCreationError(ISR_CREATION_NOT_OWNER, "lease token is not owned")

    def _delete_entry(self, pk: str, sk: str, *, owner_id: str, lease_token: str) -> None:
        release = lease_token != ""
        delete: dict[str, Any] = {
            "TableName": self._config.table_name,
            "Key": self._entry_table._to_key(pk, sk),  # noqa: SLF001
        }
        if release:
            delete["ConditionExpression"] = (
                "(creationState = :isr_leased) AND (ownerId = :isr_owner) AND (leaseToken = :isr_token)"
            )
            delete["ExpressionAttributeValues"] = self._entry_table._serialize_values(  # noqa: SLF001
                {
                    ":isr_leased": ISR_CREATION_STATE_LEASED,
                    ":isr_owner": owner_id,
                    ":isr_token": lease_token,
                }
            )
        else:
            delete["ConditionExpression"] = "attribute_exists(pk)"

        budget_update = self._budget_table._build_update_request(  # noqa: SLF001
            self._budget_pk,
            self._budget_sk,
            {"active_entries": UpdateAdd(-1)},
            condition_expression="activeEntries > :isr_zero",
            expression_attribute_values={":isr_zero": 0},
        )
        applied = True
        try:
            self._transact([{"Delete": delete}, {"Update": budget_update}])
        except Exception as err:  # noqa: BLE001 - classified below
            if not is_lost_attempt(err):
                raise
            applied = False

        if applied:
            return

        row = self._read_entry(pk, sk)
        if row is None or row.creation_state == ISR_CREATION_STATE_FRESH:
            return
        if release and (row.owner_id != owner_id or row.lease_token != lease_token):
            raise IsrCreationError(ISR_CREATION_NOT_OWNER, "lease token is not owned")
        raise IsrCreationError(ISR_CREATION_CONTENDED, "isr creation accounting was contended")

    def _query_expired(
        self,
        *,
        creation_state: str,
        boundary_field: str,
        now: int,
        limit: int,
    ) -> list[IsrCreationEntry]:
        page = self._entry_table.query(
            self._budget_pk,
            sort=SortKeyCondition.begins_with(_ENTRY_SORT_KEY_PREFIX),
            limit=limit,
            consistent_read=True,
            filter=FilterGroup.and_(
                FilterCondition.eq("creation_state", creation_state),
                FilterCondition.lte(boundary_field, now),
            ),
        )
        return list(page.items)

    def _reap_one(self, row: IsrCreationEntry, now: int) -> bool:
        delete: dict[str, Any] = {
            "TableName": self._config.table_name,
            "Key": self._entry_table._to_key(row.pk, row.sk),  # noqa: SLF001
            "ConditionExpression": (
                "((creationState = :isr_leased) AND (leaseExpiresAt <= :isr_now)) OR "
                "((creationState = :isr_fresh) AND (freshUntil <= :isr_now))"
            ),
            "ExpressionAttributeValues": self._entry_table._serialize_values(  # noqa: SLF001
                {
                    ":isr_leased": ISR_CREATION_STATE_LEASED,
                    ":isr_fresh": ISR_CREATION_STATE_FRESH,
                    ":isr_now": now,
                }
            ),
        }
        budget_update = self._budget_table._build_update_request(  # noqa: SLF001
            self._budget_pk,
            self._budget_sk,
            {"active_entries": UpdateAdd(-1)},
            condition_expression="activeEntries > :isr_zero",
            expression_attribute_values={":isr_zero": 0},
        )
        try:
            self._transact([{"Delete": delete}, {"Update": budget_update}])
            return True
        except Exception as err:  # noqa: BLE001 - classified below
            if is_lost_attempt(err):
                return False
            raise

    def _ensure_budget(self) -> None:
        item = self._budget_table._to_item(  # noqa: SLF001
            IsrCreationBudget(
                pk=self._budget_pk,
                sk=self._budget_sk,
                schema_version=ISR_CREATION_SCHEMA_VERSION,
                capacity_limit=self._config.capacity_limit,
                active_entries=0,
            )
        )
        put: dict[str, Any] = {"TableName": self._config.table_name, "Item": item}
        put["ConditionExpression"] = "attribute_not_exists(pk)"
        try:
            self._transact([{"Put": put}])
            return
        except Exception as err:  # noqa: BLE001 - classified below
            if not is_lost_attempt(err):
                raise

        stored = self._read_budget()
        if stored is None:
            raise IsrCreationError(ISR_CREATION_CONTENDED, "budget row is absent after a conflict")
        if not schema_supported(stored.schema_version):
            raise IsrCreationError(
                ISR_CREATION_SCHEMA_UNSUPPORTED,
                f"budget carries unsupported schema version {stored.schema_version!r}",
            )
        if stored.capacity_limit == self._config.capacity_limit:
            return
        if stored.active_entries != 0:
            raise IsrCreationError(
                ISR_CREATION_CAPACITY_CONFIG_MISMATCH,
                f"stored capacity {stored.capacity_limit} differs from configured "
                f"capacity {self._config.capacity_limit}",
            )

        converge = self._budget_table._build_update_request(  # noqa: SLF001
            self._budget_pk,
            self._budget_sk,
            {"capacity_limit": self._config.capacity_limit},
            condition_expression="(activeEntries = :isr_zero) AND (capacityLimit = :isr_prev)",
            expression_attribute_values={":isr_zero": 0, ":isr_prev": stored.capacity_limit},
        )
        try:
            self._transact([{"Update": converge}])
        except Exception as err:  # noqa: BLE001 - classified below
            if is_lost_attempt(err):
                raise IsrCreationError(
                    ISR_CREATION_CAPACITY_CONFIG_MISMATCH,
                    "the budget changed while the capacity was being converged",
                ) from err
            raise


def create_isr_creation_store(
    *,
    client: Any,
    table_name: str,
    scope: IsrCreationScope,
    capacity_limit: int,
    lease_duration_seconds: int = DEFAULT_LEASE_DURATION_SECONDS,
    ttl_grace_seconds: int = DEFAULT_TTL_GRACE_SECONDS,
    max_attempts: int = DEFAULT_MAX_ATTEMPTS,
    now: Callable[[], int] | None = None,
    token: Callable[[], str] | None = None,
) -> IsrCreationStore:
    """Create the fleet-wide ISR creation accounting store of one scope."""

    return IsrCreationStore(
        client=client,
        config=IsrCreationStoreConfig(
            table_name=table_name,
            scope=scope,
            capacity_limit=capacity_limit,
            lease_duration_seconds=lease_duration_seconds,
            ttl_grace_seconds=ttl_grace_seconds,
            max_attempts=max_attempts,
            now=now,
            token=token,
        ),
    )
