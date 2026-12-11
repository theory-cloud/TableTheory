# TableTheory Contract Tests (Seed Fixtures)

This folder contains **seed** DMS + scenario fixtures meant to bootstrap the shared contract test suite described in:

- `docs/development/planning/theorydb-contract-tests-suite-outline.md`

This folder is structured to be extracted into its own repo (suggested name: `theorydb-contract-tests`).

## Layout

```text
contract-tests/
  dms/v0.2/models/*.yml
  scenarios/p0/*.yml
  serialization/*.yml
  isr-creation/*.yml
  golden/cursor/*
  runners/go
  runners/ts
```

## Fixture conventions

- Scenario values are “logical” (strings/numbers/bools/arrays/objects). The contract runner encodes them based on DMS
  attribute `type`.
- Set attributes (`SS`/`NS`/`BS`) must be compared **order-insensitively**.
- Cursor fixtures must be compared **byte-for-byte** (`.cursor` string).
- Assertion collection keys must be omitted when unused. Present-but-empty maps/lists such as `item_equals: {}`,
  `raw_item_contains: {}`, or `items_contains: []` are invalid fixtures; use scalar assertions such as `ok: true`,
  `error: <ErrorCode>`, `item_count: 0`, or omit the assertion key instead.
- Item/raw-item/read assertions cannot be combined with `error`/`errors` expectations. Assertion keys that inspect
  returned data imply a successful operation/read even when `ok: true` is omitted.
- P0 scenarios that describe newly specified behavior before every runtime has shipped support MUST declare
  `requires_capabilities`. Runners skip capability-gated scenarios until their runtime advertises that capability; the
  follow-up runtime milestone removes the skip by adding the advertised capability and making the scenario pass.

## Shared serialization conformance table

`serialization/nil-empty-collections.yml` is a language-neutral table of
(input class -> DynamoDB representation) for nil, empty and `omitempty`
collections, per writer path and per runtime. It is the single source of truth
for those semantics: the Go, TypeScript and Python unit suites each load this
one file and assert their own column against payloads captured from their real
writers.

Each writer path's stored representation is a fixed compatibility contract,
frozen by the operator's policy that TableTheory supports its consumers rather
than changing stored data; no writer's output may change. A nil collection
written without `omitempty` is stored as DynamoDB `NULL` by Go's put family, as
an empty `L`/`M` by Go's `TransactWrite`, as nothing at all by TypeScript, and as
`NULL` by Python. The rows record that frozen representation, and each runtime
asserts every row and every writer-path cell, which fails the build if a writer's
output changes or a row is dropped or renamed.

## Dedicated cross-runtime contract gate

Each runtime asserts the shared fixtures above inside its own suite, but those
assertions were only reached through the per-runtime unit suites and the
Docker-gated integration path, so the shared surface itself had no dedicated,
always-on gate. `bash scripts/verify-cross-runtime-contracts.sh` is that gate: it
runs as part of the rubric (CON-3) on every PR targeting `staging`, and it is
deliberately independent of `SKIP_INTEGRATION` so it cannot be silently skipped.

- Serialization table: Go (`pkg/marshal`), TypeScript
  (`ts/test/unit/preflight-conformance.test.ts`), Python
  (`py/tests/unit/test_preflight_conformance.py`).
- Transaction-cancellation fixture: `runners/go`, `runners/ts`, `runners/py`.
- ISR creation-accounting fixture: Go (`pkg/isrcreation/fixture_test.go`),
  TypeScript (`ts/test/unit/isr-creation-conformance.test.ts`), Python
  (`py/tests/unit/test_isr_creation_conformance.py`).
- Fixture integrity (`scripts/verify-cross-runtime-fixtures.py`): the declared
  runtimes, writer paths and representation vocabulary, the exact row and case
  sets, and that every runtime still references its fixture.

It needs no Docker and no DynamoDB Local, so it is cheap enough to run on every
PR, and a divergence in any one runtime fails it directly.

## Fleet-wide ISR creation accounting fixture

`isr-creation/accounting.yml` is the language-neutral statement of the accounting
model that bounds ISR creation across a *fleet* rather than per process: the key
derivation that scopes a budget to tenant + route pattern + policy version, the
refusal vocabulary consumers branch on, the admission decision for one strongly
consistent snapshot (11 cases), and the expiry rule that keeps reaping away from
fresh content (7 cases). Its prose form is
[`docs/facetheory/isr-creation-accounting.md`](../docs/facetheory/isr-creation-accounting.md),
and the DMS description of the two rows is `dms/v0.2/models/isr-creation.yml`,
which `pkg/isrcreation/dms_test.go` pins against the Go runtime's registered
metadata.

The fixture is asserted column-by-column by all three runtimes, and the integrity
pin (`scripts/verify-cross-runtime-fixtures.py`) rejects a dropped key vector,
decision case, reap case, refusal code, or a runtime that stops referencing its
fixture. The counters themselves are only ever moved by a conditional transaction;
`tests/integration/isr_creation_accounting_test.go`,
`ts/test/integration/isr-creation.test.ts` and
`py/tests/integration/test_isr_creation.py` exercise the cross-instance contention
claim against DynamoDB Local with independent client handles.

## Documented coverage exclusion: Go legacy implicit transaction update

The `transactWrite` `kind: update` action asserts the **explicit field-selection** transaction update, which every
runtime ships:

- Go routes it through `core.TransactionBuilder.Update(model, fields, conditions...)` (see
  `runners/go/internal/driver/driver.go`), which requires the caller to name the fields.
- TypeScript requires either `TransactModelUpdate.fields`, `TransactUpdateRaw.updateExpression`, or
  `TransactUpdateWithBuilder.updateFn`.
- Python requires `TransactUpdate.updates`.

Go additionally exposes a **legacy implicit whole-model** transaction update,
`transaction.Transaction.Update(model)`, which derives the field set from the model itself and writes every
caller-owned field. TypeScript and Python have no equivalent: their transaction update actions always take an explicit
field selection or an explicit expression. The legacy implicit surface is therefore Go-only.

It is **excluded from the shared contract suite by decision**, not left uncovered:

- No portable scenario can exercise it, because expressing "update the whole model implicitly" would require a new
  Go-only action kind in the runner protocol, and the other runtimes could not run that scenario. The contract suite only
  asserts behavior that all three runtimes can produce.
- The exclusion is covered on the Go side instead, by `pkg/transaction` unit tests and
  `tests/integration/transaction_legacy_update_test.go`, which pin the implicit selection rules, the managed-field
  exclusions, and the empty-update rejection.

Revisit this exclusion only if TypeScript or Python adopts an implicit whole-model transaction update; at that point the
behavior becomes portable and belongs in the shared suite.

## Run (local)

Start DynamoDB Local:

```bash
docker compose -f contract-tests/docker-compose.yml up -d
```

Run the Go runner:

```bash
cd contract-tests/runners/go
go test ./... -count=1 -v
```

Run the TypeScript runner:

```bash
npm --prefix contract-tests/runners/ts ci
npm --prefix contract-tests/runners/ts test
```

Run the Python runner:

```bash
uv --directory py sync --frozen --all-extras
uv --directory py run pytest -q ../contract-tests/runners/py
```
