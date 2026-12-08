---
title: Fleet-wide ISR Creation Accounting (Shared Fleet Cap)
---

# Fleet-wide ISR creation accounting

FaceTheory bounds request variants per process. That bound is real, but it is not
a fleet-wide bound: every instance of an application may admit its own allowed
number of fresh ISR entries, so a scope configured for N admits up to
`N x instances`. Bounding the *fleet* needs a counter that every instance writes
under the same conditional expression — which is a data model, not a runtime
option.

This page is the consumer contract for that model. It is the statement
`contract-tests/isr-creation/accounting.yml` makes executably, and it is what
`pkg/isrcreation` (Go), `ts/src/isr-creation.ts` (TypeScript) and
`py/src/tabletheory_py/isr_creation.py` (Python) implement.

**Status.** Source candidate, lab-validated. The contention evidence below is
local model evidence against DynamoDB Local with independent client instances; no
fleet, deployment or production proof is claimed or implied. FaceTheory is not
changed by this model: this page describes what a later FaceTheory integration PR
should consume.

## The model in one paragraph

One accounting *scope* — tenant, route pattern, ISR policy version — has one
budget row (`pk = ISRCREATE#<scope digest>`, `sk = BUDGET`). Every counted ISR
cache key is one entry row in the *same partition*
(`sk = ENTRY#<variant digest>`). Admission is a single conditional transaction
that reads the budget and writes exactly one entry row with
`activeEntries = activeEntries + 1` under a condition that the counter is below
the cap and the entry row is still admissible. The transaction, not the read, is
the authority. There is no process-local counter, no second side-channel row and
no hidden aggregate.

Both rows are ordinary TableTheory models with canonical tags
(`theorydb:"pk"`, `theorydb:"sk"`, `theorydb:"ttl"`, `theorydb:"created_at"`,
`theorydb:"updated_at"`, `theorydb:"omitempty"`, plus `attr:` overrides for the
attribute names). The language-neutral description is
[`contract-tests/dms/v0.2/models/isr-creation.yml`](https://github.com/theory-cloud/TableTheory/blob/staging/contract-tests/dms/v0.2/models/isr-creation.yml),
and `pkg/isrcreation/dms_test.go` fails if the Go runtime's registered metadata
and that DMS document ever disagree.

## Key derivation

Both derivations are byte-for-byte specified and asserted identically by the three
runtimes against the shared fixture.

```text
scope canonical  = "isr-creation-scope:v1\n"  "tenant=" <tenant> "\n"
                      "route=" <route> "\n"   "policy=" <policy> "\n"
scope digest     = lower-case hex sha256(scope canonical)

budget partition = "ISRCREATE#" + scope digest
budget sort key  = "BUDGET"

variant canonical = "isr-creation-variant:v1\ncache_key=" <cache key> "\n"
variant digest    = lower-case hex sha256(variant canonical)
entry sort key    = "ENTRY#" + variant digest
entry partition   = budget partition      (same partition, atomic admission)
```

Worked vectors from the fixture:

| Input | Output |
| --- | --- |
| `acme` / `/products/{slug}` / `isr-policy-v1` | scope digest `39bd2d9b61cf7daf1d85b5599bf97a7decd032bb6fa52de81d7d464ed51a9564` |
| … same scope, budget row | `ISRCREATE#39bd2d9b…` / `BUDGET` |
| … `/products/red-shoes?color=red` | `ENTRY#4304f95873637eb70fb5d4835fd170f1f28f09d1357432ee8410f14216cf7fbb` |
| … `/products/red-shoes?color=blue` | `ENTRY#cf087ddedf8dae453db408f64f7f2b0b3776992079ecf87f4eea38e35ae3bf92` |
| `globex` (any other tenant) | different budget partition |
| `/products/{slug}/reviews` (other route) | different budget partition |
| `isr-policy-v2` (other policy) | different budget partition |

Entry identity is the ISR cache key itself, so the param and query variant
identity that FaceTheory already puts in the cache key is what the count is
per-variant. Two query variants of one route are two counted entries; they are
*not* two budgets.

Derivation is versioned by the string prefix, not by the schema attribute: a
change to the canonical string is a contract change, because rows written under
the old derivation stop being counted. Treat a prefix bump as a new model, not an
in-place edit.

## Rows

`IsrCreationBudget` — one per scope, the only counter:

| Attribute | Type | Notes |
| --- | --- | --- |
| `pk` / `sk` | S | `ISRCREATE#<scope digest>` / `BUDGET` |
| `schemaVersion` | S | `"1"`; absent is read as v1, unknown fails closed |
| `capacityLimit` | N | the fleet-wide cap this scope is enforced at |
| `activeEntries` | N | counted LEASED + FRESH entries |
| `createdAt` / `updatedAt` | S | managed by the runtime |

`IsrCreationEntry` — one per counted cache key, lease row *and* metadata row:

| Attribute | Type | Notes |
| --- | --- | --- |
| `pk` / `sk` | S | budget partition / `ENTRY#<variant digest>` |
| `schemaVersion`, `creationState` | S | `creationState` is `LEASED` or `FRESH` |
| `ownerId`, `leaseToken`, `leaseExpiresAt` | S/S/N | set while `LEASED`; kept as provenance after commit, never consulted for a `FRESH` row |
| `generatedAt`, `revalidateSeconds`, `freshUntil` | N | freshness is `generatedAt + revalidateSeconds`; never TTL |
| `htmlPointer`, `contentType`, `statusCode`, `etag` | S/S/N/S | the commit payload |
| `ttl` | N | GC only — see [expiry](#expiry-and-reaping) |
| `createdAt` / `updatedAt` | S | managed by the runtime |

The entry row *is* the freshness metadata. A consumer that already stores ISR
metadata keeps one row per cache key; accounting adds the budget row and three
lease attributes, not a parallel table.

## Store contract

Go exposes `isrcreation.Store` from `isrcreation.Open(db, models, cfg)`;
TypeScript exposes `IsrCreationStore` from `createIsrCreationStore(...)`; Python
exposes `IsrCreationStore` from `create_isr_creation_store(...)`. The operations,
their inputs and their observables are the same in all three:

| Operation | Semantics |
| --- | --- |
| `Acquire(cacheKey, ownerId)` | One conditional attempt loop over a strongly consistent read of (entry, budget). Admits a new entry (`admit_new`), takes over an expired lease (`admit_takeover`), or renews the caller's own live lease (`renew`). Returns the lease token, expiry and the post-admission `activeEntries`. Never writes on refusal. |
| `Commit(...)` | Publishes the generated body under the lease that produced it, conditional on `ownerId` + `leaseToken` + a live lease. **Never touches the budget**: the slot was counted at admission, so a commit — including a retried commit — cannot double count. |
| `Release(cacheKey, ownerId, token)` | Frees a held slot: the entry delete and `activeEntries - 1` are one transaction. Already-gone and already-committed entries are no-op successes; a release never deletes fresh content. |
| `Invalidate(cacheKey)` | Purge one counted entry and free its slot in one transaction, regardless of owner. This is the `IsrMetaStore.invalidate` purge. |
| `Get(cacheKey, now)` | Strongly consistent read; returns the entry view and whether it is fresh at `now`. Never writes. |
| `Budget()` | Reads the scope's budget row; `nil` means the scope never admitted anything. |
| `EnsureScope(now)` | Creates the budget row, or converges a scope whose `activeEntries` is `0` to the configured cap. A scope with live entries keeps its stored cap. |
| `ReapExpired(now, limit)` | Reclaims at most `limit` (max 100) rows that are past their *own* boundary, each delete conditional on the same boundary. Bounded, and unable to delete fresh content. |

`Store` configuration is code-level (`Scope`, `CapacityLimit`,
`LeaseDurationSeconds`, `TTLGraceSeconds`, `MaxAttempts`), with defaults 30s
lease, 24h TTL grace, 3 attempts, 25-row reap limit. It is deliberately **not** an
environment variable: every instance in a fleet must enforce the same cap and the
same migration semantics, and a per-instance knob would reintroduce exactly the
per-instance bound this model replaces.

### Read discipline

Every read the store issues is **strongly consistent** (`ConsistentRead: true`),
on both the entry row and the budget row, and on the reap query. This is part of
the contract, not an optimization:

- The conditional write is the authority for what is *written*; the read is the
  authority for what is *decided*. The decision is re-classified from whatever the
  read returned, so an eventually consistent read can classify an absent budget
  that another instance has just created, or miss the lease this attempt already
  lost, and the conditional write then has to absorb a wrong decision.
- DynamoDB's default for `GetItem` is eventually consistent, so a store that
  leaves the flag unset is not "slightly stale" — it is deciding against a
  different snapshot than the one it writes under.

DynamoDB Local does **not** emulate replication lag, so the local contention
evidence cannot show a stale read. That is exactly why the discipline is asserted
as a *request property* in every runtime: the Go, TypeScript and Python suites
each record the reads their store compiles and fail if `ConsistentRead` is unset
or false, and `contract-tests/isr-creation/accounting.yml` pins the same three
rows for all three runtimes.

### Retry classification

An attempt is *lost* when the conditional check did not hold
(`ErrConditionFailed` in Go, `ErrConditionFailed` in TypeScript,
`ConditionFailedError` in Python) or when DynamoDB canceled the transaction for a
transaction conflict (`ErrTransactionConflict` / `TransactionConflictError`). Both
mean the same thing to accounting — another writer moved the entry or the budget
between the read and the write — so both re-read and re-classify, and exhausting
`MaxAttempts` reports `isr_creation_contended`.

Nothing else is contention. A throttled transaction, a generic transaction
failure, a validation failure and a transport error all propagate as themselves:
reporting them as `isr_creation_contended` would hide a service problem behind a
capacity story the caller treats as an ordinary refusal. The classification is
exported (`isrcreation.LostAttempt`, `isLostAttempt`,
`is_lost_attempt`) so a consumer can assert it, and the fixture's
`conflict_classification` row pins the retry set and the propagate set for all
three runtimes.

## Refusal vocabulary

Consumers branch on identity, never on message text. Go:
`isrcreation.ErrorCode(err)` / `errors.Is(err, isrcreation.ErrX)`. TypeScript:
`isrCreationErrorCode(err)` / `err.code`. Python: `isr_creation_error_code(err)` /
`err.code`.

| Code | Meaning | Caller action |
| --- | --- | --- |
| `isr_creation_capacity_exceeded` | Budget is at its cap and this variant has no fresh entry. Returned with no lease, no commit and **no write**. | Serve the typed capacity refusal. |
| `isr_creation_already_fresh` | A fresh shared entry exists; the refusal carries it as `EntryView`. | Serve the fresh entry; write nothing. |
| `isr_creation_lease_held` | Another owner holds a live creation lease. | Wait/retry, or serve stale-if-allowed by policy; do not steal. |
| `isr_creation_lease_expired` | A commit/release arrived after its lease expired. | Discard the work; re-acquire. |
| `isr_creation_not_owner` | The caller's token does not own the row it is mutating. | Treat as programming error; do not retry blindly. |
| `isr_creation_capacity_config_mismatch` | The configured cap differs from the cap stored on a scope with live entries. | Fail closed; change capacity through a new policy version. |
| `isr_creation_schema_unsupported` | The row carries an unknown `schemaVersion`. | Fail closed; upgrade the runtime. |
| `isr_creation_contended` | Bounded conditional attempts were all lost to concurrent writers. | Retry above this layer, or refuse; nothing was written. |
| `isr_creation_invalid_request` | Malformed input (empty key, owner, token, pointer). | Programming error. |

### Budget refusal reads through, and never serves stale

A capacity refusal is only produced after a strongly consistent read of *this*
variant's entry row. If a fresh shared entry exists, `Acquire` refuses with
`isr_creation_already_fresh` and hands back the entry; if the entry is stale but
renewable, it renews in place **even at the cap** (a renewal reuses its existing
slot). `isr_creation_capacity_exceeded` therefore means "no fresh entry, and no
free slot". A stale entry is never served merely because the row exists:
freshness is `freshUntil > now`, and an expired row is a miss.

## Idempotence and ownership

- One owner and one token per active creation lease. `Acquire` writes `ownerId`,
  `leaseToken` and `leaseExpiresAt` in the same conditional transaction that
  increments the counter.
- A retried `Acquire` by the same owner renews the existing lease (`renew`) with
  its own token; it does not consume a second slot. A retried `Acquire` by a
  different owner against a live lease is refused with `isr_creation_lease_held`.
- `Commit` is conditional on owner + token + live lease, so:
  - a retried commit is a no-op re-publication of the same slot (idempotent, no
    double count),
  - a commit from an owner whose lease expired fails with
    `isr_creation_lease_expired` instead of publishing over a takeover.
- `Release` and `Invalidate` delete the row and decrement the counter in one
  transaction, so a slot is never freed twice. Retries are no-op successes.

## Expiry and reaping

Two boundaries, deliberately separate:

- **Freshness** — `freshUntil = generatedAt + revalidateSeconds`. Decided on read
  from the row, never from DynamoDB TTL.
- **Lease expiry** — `leaseExpiresAt`. A `LEASED` row past its expiry is
  takeover-able by the next acquirer without a second slot.

DynamoDB `ttl` is garbage collection only, set past the row's own boundary
(`DefaultTTLGraceSeconds`). TTL deletion has unbounded lag and can never be the
thing that frees a slot: the reaper is. If TTL deletes a row before the reaper
does, the budget can only be left **over-counted** (a slot that is not reused),
never over-admitted. That asymmetry is why the failure mode is safe.

`ReapExpired` is bounded (`limit`, max 100) and each delete is conditional on the
same past-boundary expression the query selected, so a row that was re-leased or
re-committed in between fails its condition and is skipped. Reaping frees
accounting slots; retiring generated bodies stays the consumer's object-lifecycle
job.

## Migration and rollback

The model is additive and versioned.

- **Schema.** `schemaVersion` is `"1"`. A row with no `schemaVersion` — anything
  written before this model existed, or by an older runtime — is read as v1 and
  keeps working. An unknown version fails closed with
  `isr_creation_schema_unsupported` rather than being reinterpreted.
- **No-lease, no-delete stores keep working.** Accounting adds the budget row and
  the lease attributes. A consumer that only reads metadata rows reads the same
  entry rows it reads today (`Get` is a plain strongly consistent read), and a
  consumer that never acquires a lease never touches the budget.
- **Existing entries are outside the count.** Rows written before the budget row
  existed are not counted by `activeEntries`. Because of that, enabling
  accounting on a table that already has ISR entries under an existing policy
  version must be done by **starting a new policy version** (a new scope) and
  letting the new scope fill from empty; a scope that appears to be at cap while
  its rows are uncounted would otherwise refuse admissions fleet-wide. This is
  the one migration step that is a decision, not a default.
- **Changing the cap.** A scope with `activeEntries = 0` converges to the newly
  configured cap on `EnsureScope`. A scope with live entries refuses a different
  cap with `isr_creation_capacity_config_mismatch`; the supported change is a new
  policy version, which is a new scope with a fresh budget. Raising a cap is a
  policy change, not an operator edit of a counter.
- **Rollback.** Rolling back the *runtime* is safe: entry rows are additive, an
  older reader ignores the lease attributes, and uncounted legacy behavior is
  exactly what the old runtime did. Rolling back the *data* is not part of the
  contract — do not reset `activeEntries` by hand, do not delete the budget row to
  "start clean" while entries are live, and do not reuse a policy version whose
  rows are still present. Those are the operations this model exists to make
  unnecessary.

## FaceTheory consumer mapping

Read-only reference: FaceTheory `ts/src/isr.ts` (`IsrMetaStore`, `IsrMetaRecord`,
`TryAcquireIsrLeaseInput`, `CommitIsrGenerationInput`). The mapping a later
integration PR should follow:

| FaceTheory | TableTheory accounting |
| --- | --- |
| `IsrMetaStore.get(cacheKey)` | `Get(cacheKey, now)` — strongly consistent, no write. |
| `TryAcquireIsrLeaseInput` (`cacheKey`, `ownerId`, …) | `Acquire({ cacheKey, ownerId })`; token and expiry come back on the result, and `isr_creation_lease_held` / `isr_creation_already_fresh` / `isr_creation_capacity_exceeded` map one-to-one onto the store's existing refusal branches. |
| `CommitIsrGenerationInput` (`htmlPointer`, `revalidateSeconds`, `contentType`, `statusCode`, `etag`, …) | `Commit(...)` with the same fields; `freshUntil` is derived, not supplied. |
| `IsrMetaRecord` | `EntryView` — the projection exposes exactly the fields a record needs (`htmlPointer`, `contentType`, `statusCode`, `etag`, `generatedAt`, `revalidateSeconds`, `freshUntil`), with owner/token/expiry zeroed for a committed entry. |
| `invalidate(cacheKey)` | `Invalidate(cacheKey)`. |
| scope/lease sweep | `ReapExpired(now, limit)` on a schedule bounded by `MaxReapLimit`. |

Two rules for that integration:

1. **Do not add a second counter.** All admission goes through `Acquire`; a
   consumer-side tally alongside it reintroduces the drift this model removes.
2. **Derive the scope from deployment configuration, not from the request.** The
   scope triple is tenant + route pattern + policy version. A per-request tenant
   is fine; a per-request route *instance* (a concrete path instead of the
   pattern) is not, or every page gets its own budget.

## Verification

- **Shared contract fixture** —
  `contract-tests/isr-creation/accounting.yml` pins key vectors, the refusal
  vocabulary, 11 admission decisions, 7 reaping decisions, the 3 read-consistency
  rows (every store read is strongly consistent) and the conflict classification
  (which failures are retried and which propagate). Go, TypeScript and Python
  each assert every case in their own suite, and
  `scripts/verify-cross-runtime-contracts.sh` runs all three columns without
  Docker. `scripts/verify-cross-runtime-fixtures.py` fails if a row is dropped or
  a runtime stops reading its column.
- **DMS** — `contract-tests/dms/v0.2/models/isr-creation.yml` is validated by
  `tabletheory validate` and pinned against the Go runtime's registered metadata
  by `pkg/isrcreation/dms_test.go`.
- **Named repro controls** — `repro_TT_ISR_CREATION/*`: per-instance cap bypass,
  cross-instance contention (12 contenders, cap 4, exactly 4 admitted), duplicate
  acquire, duplicate commit/release, owner mismatch, expiry, missing-fresh-entry
  refusal, migration/legacy rows, strongly-consistent reads (compiled request and
  real DynamoDB Local request), conflict exhaustion into
  `isr_creation_contended`, a non-conflict cancellation propagating as itself, a
  typed refusal needing no transaction, and sequential test isolation. They exist
  in Go, TypeScript and Python, and again in the DynamoDB Local integration
  suites (`tests/integration/isr_creation_accounting_test.go`,
  `ts/test/integration/isr-creation.test.ts`,
  `py/tests/integration/test_isr_creation.py`) with independent client handles.
- **Integration isolation** — each ISR integration test owns its own table
  (`isr_creation_accounting_it_<test>`), created by the test and dropped by it, so
  a sequential test can neither read nor delete another test's accounting state.
  The shared harness adopts an already-correct table instead of deleting and
  recreating it, and refuses to drop a table the context does not own.
- **What this does not prove** — no fleet-wide or cross-region proof, no
  production contention data. The contention evidence is two or more independent
  clients against DynamoDB Local, which is what a lab-bound candidate can claim.

## See also

- [ISR Cache Schema](isr-cache-schema.md) — the metadata and lease rows
  this model extends.
- [ISR Transaction Recipes](isr-transaction-recipes.md) — the
  conditional-write patterns admission is built from.
- [ISR Idempotency](isr-idempotency.md) — retry/idempotency rules for
  the surrounding generation flow.
