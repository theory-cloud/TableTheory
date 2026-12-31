# Changelog

## Unreleased

### Breaking Changes

* **go:** the Go module path moves to `github.com/theory-cloud/tabletheory/v5` with this major release. Go consumers must
  change their module requirement and every TableTheory import from `github.com/theory-cloud/tabletheory/v4` to
  `github.com/theory-cloud/tabletheory/v5`, then run `go get github.com/theory-cloud/tabletheory/v5@v5.0.0` and
  `go mod tidy`. TypeScript and Python consumers are unaffected by this path move; see `docs/migration/v5.md`.
* **ts:** on the default `TheorydbClient` (`numberUnmarshalMode` `'string'`), typed items now declare DynamoDB `N` fields
  as `string` and `NS` fields as `string[]` instead of `number`/`number[]`. Runtime behavior is unchanged — the
  documented default was already exact-string — so this is a compile-time-only break: consumer code that relied on the
  previous incorrect `number` declaration must handle the decimal strings directly, or construct the client/repository
  in `'number'` mode (`TheorydbClient<'number'>`) to obtain numbers. Semver decision: this public type correction is
  release-major material and must not ship as a patch/minor.
* **contract:** advance the shared model contract to DMS v0.2. High-level updates now distinguish field selection:
  unselected zero-valued `omitempty` fields remain unchanged, while explicitly selected empty `omitempty` fields remove
  the persisted DynamoDB attribute. TypeScript already had this behavior; Go and Python previously stored empty values.
  Existing items remain readable, but consumers relying on empty attributes remaining present must remove `omitempty` or
  use an explicit low-level `SET`. The Go module path is now `github.com/theory-cloud/tabletheory/v4`; the path move and
  its consumer migration are recorded below and in `docs/migration/v4.md`. DMS `M` values use carrier-size emptiness, so
  non-empty maps, objects, Go
  structs, and Python dataclasses remain present even when every contained value is empty. Arrays/lists use length
  semantics, including fixed-length Go arrays, which serialize as `L` on both Create and Update. Go's no-argument
  `Update()` retains sparse zero-value selection so unselected structs and arrays cannot overwrite persisted data.
  Fixed arrays round-trip through stream decoding, batch and transaction reads, and update-builder return values.
  Tagged record fields without `omitempty` remain present in non-JSON `M` carriers, while untagged zero-valued fields
  inside nested struct maps are now omitted; add explicit matching tags when a nested zero must remain present. Go
  transaction writes now use the same top-level `omitempty` predicate, and transactional explicit-empty updates emit
  `REMOVE`. Legacy `gsi:Name:pk` / `gsi:Name:sk` tags remain excluded from updates under exact token parsing. See
  `docs/migration/v3.md`.
* **go:** the Go module path moves to `github.com/theory-cloud/tabletheory/v4` with this major release. Go consumers must
  change their module requirement and every TableTheory import from `github.com/theory-cloud/tabletheory/v3` to
  `github.com/theory-cloud/tabletheory/v4`, then run `go get github.com/theory-cloud/tabletheory/v4@v4.0.0` and
  `go mod tidy`; see `docs/migration/v4.md`.
* **go:** align `ConsistentRead()` on GSI queries with the cross-runtime contract by returning
  `ErrInvalidOperator` instead of silently dropping the flag, including when the Go query optimizer auto-selects a GSI
  from key conditions. Semver decision: this parity repair is release-major material and must not ship as a patch/minor.
* **go:** align newly written DynamoDB shapes for binary and set-tagged fields with TypeScript, Python, and the DMS type
  matrix: `[]byte` writes as `B`, numeric `theorydb:"set"` slices write as `NS`, binary set slices write as `BS`, empty
  set-tagged slices write as `NULL`, and unsupported set element types fail at write time. Legacy shape-driven reads
  remain supported, but filters/conditions over mixed old/new data may need migration. Semver decision: this persisted
  shape convergence is release-major material and must not ship as a patch/minor.
* **go:** replace the ticker-driven memory monitor with on-demand sampling. `MemoryMonitor.Start`,
  `MemoryMonitor.Stop`, `ResourceProtector.StartMemoryMonitoring`, `ResourceProtector.StopMemoryMonitoring`, and
  `ResourceLimits.MemoryCheckInterval` are removed, and `MemoryMonitor.Sample`,
  `ResourceProtector.SampleMemory`, and `ResourceProtector.SetMemoryAlertCallback` replace them. A caller samples
  inside the request whose memory it wants recorded; no goroutine or timer is started, so nothing a sample starts can
  outlive the invocation that asked for it. The removed API had no consumers in this repository, and TypeScript and
  Python never had a counterpart. Semver decision: this removed-API change is release-major material and must not ship
  as a patch/minor.

### Breaking Changes (v7)

* **go:** managed lifecycle timestamps are now explicit opt-in. The Go runtime no longer infers `created_at` /
  `updated_at` from a field *name*: a `time.Time` field called `CreatedAt` or `UpdatedAt` is an ordinary attribute
  unless it carries `theorydb:"created_at"` / `theorydb:"updated_at"`. Previously every such field was stamped with the
  write clock on every create/save, silently rewriting columns the application owned — which is why downstream products
  renamed `CreatedAt` to `RowCreatedAt` to keep their data. Models that want managed timestamps add the tag; models that
  own the column change nothing and may drop the rename. TypeScript (`roles: ['created_at']`) and Python
  (`roles=[Role.CREATED_AT]`) never inferred from a name, so nothing changes there. Model registration now reports the
  exact field and the tag that restores the old behaviour on `Metadata.Warnings`. See `docs/migration/v7.md`.
  Semver decision: this is release-major material and must not ship as a patch/minor.

### Behavior Changes

* **all runtimes:** managed `created_at` is written once *per item*, on every write path. The rule belongs to the
  write, not to the value the caller holds: a write of an item that already stores a creation time keeps the stored
  value for the original model, a modified copy, a reload, a rebuild from a literal, and a value that carries no
  creation time at all. `put`, `create`/`save`, batch create, batch write and the transactional put all resolve the
  stored creation time before they write (one small consistent read, projected to that attribute), so a repeated put,
  a retried batch flush and a retried transaction no longer move an item's creation time; `updated_at` still advances
  on every write. The resolved value is also recorded back into the caller's model where the runtime can mutate it (Go
  structs, TypeScript objects). A managed write whose stored creation time cannot be read fails rather than inventing
  one. See `docs/features/lifecycle-timestamps.md`.
* **py:** `Table.put` and `Table.save` now return the model that carries what the write stored, so a frozen dataclass —
  which the runtime must never mutate — has a way to hold the managed `created_at`/`updated_at` values. The return value
  is additive: existing code that ignores it keeps working, and passing a value that carries no creation time is still
  safe because the write resolves the stored one. This replaces the internal record that keyed managed values by
  identity/equality, which silently lost unhashable frozen models (a dataclass with a dict field) and treated a
  `dataclasses.replace` copy as a different value. See `docs/features/lifecycle-timestamps.md`.
* **go:** the transactional put (`Transact().Put` / `Transact().Create` / `DB.TransactWrite`) now stamps the managed
  lifecycle attributes, matching TypeScript and Python. Previously that path wrote the model's zero timestamps, so a
  transactional put of an opted-in model stored `0001-01-01T00:00:00Z` as both `created_at` and `updated_at` — moving an
  item's creation time to zero, and zeroing its update time. It now sets the creation time once (kept from the value the
  model carries, otherwise resolved from the item) and advances `updated_at`. The delete/update/condition-check shapes,
  and the type representation of the transactional writer (nil collections), are unchanged. The item preflight
  (`MarshalItemForWriterPath`) follows: the transactional path now needs the writer's clock for a lifecycle model, and an
  exact-equality claim between the two writer paths is a fixed-clock claim for every runtime. See
  `docs/features/lifecycle-timestamps.md` and `contract-tests/serialization/lifecycle-clocks.yml`.
* **ts, py:** `ensureTable` / `ensure_table` no longer enables TTL on a table that already exists. This matches Go's
  `DB.EnsureTable`, which is the reference: an existing table is left exactly as it is, with no `UpdateTimeToLive` or
  `DescribeTimeToLive` call. New tables are still created with TTL, and `createTable` / `create_table` still converges
  TTL on an existing table. Callers that relied on `ensureTable` / `ensure_table` to enable TTL for an existing table
  should call `createTable` / `create_table`, `updateTimeToLive` / `update_time_to_live`, or manage TTL in
  infrastructure as code. TypeScript/Python auto-migration inherits this through `ensureTable` / `ensure_table`, so
  an existing migration target keeps its current TTL state, matching Go. The different-attribute conflict is now
  `TTLAttributeMismatchError` (still an
  `ErrInvalidModel` `TheorydbError` / `ValidationError`), matching Go's `errors.Is(err, schema.ErrTTLAttributeMismatch)`.
  No new IAM permissions are required and Go behavior is unchanged.

### Features

* add the two single-item atomic primitives in Go, TypeScript and Python, so a product never hand-writes them again:
  `increment(key, attribute, by)` returns the value the write produced from one `UpdateItem` with `ADD` and
  `ReturnValues UPDATED_NEW` (no read-modify-write; an absent attribute is a counter at zero), and
  `advance(key, attribute, value)` moves an attribute only forward through a conditional `SET` guarded by
  `attribute_not_exists(x) OR x < value`, reporting `Advanced=false` instead of failing when a concurrent writer already
  moved it further. Both validate the attribute against the model and refuse keys, the version lock, managed lifecycle
  timestamps, the TTL attribute, encrypted fields and non-numeric attributes. Go: `tabletheory.Increment` /
  `tabletheory.Advance` over the additive `core.AtomicCounter` extension interface; TypeScript:
  `TheorydbClient.increment` / `.advance` and the same on `db.model(...)`; Python: `Table.increment` / `Table.advance`
  returning `AdvanceResult`. See `docs/features/atomic-primitives.md` and `examples/atomic-primitives`.
* **contract:** pin the managed-timestamp rules and the atomic primitives in two new shared cross-runtime conformance
  tables (`contract-tests/serialization/lifecycle-timestamps.yml` and `atomic-primitives.yml`), asserted for Go,
  TypeScript and Python in the always-on cross-runtime gate and integrity-pinned by
  `scripts/verify-cross-runtime-fixtures.py`.
* add fleet-wide ISR creation accounting in Go, TypeScript and Python, so a creation cap bounds a whole fleet instead of
  one process. One budget row per accounting scope (tenant + route pattern + policy version) counts the scope's
  `LEASED` and `FRESH` entry rows, and admission is a single conditional transaction whose authority is the condition,
  not the read: a lost condition is re-read and re-classified, and a refusal writes nothing. The entry row carries the
  creation lease and the committed metadata, so no side-channel counter exists. Refusals are typed and shared across the
  runtimes (`isr_creation_capacity_exceeded`, `_already_fresh`, `_lease_held`, `_lease_expired`, `_not_owner`,
  `_capacity_config_mismatch`, `_schema_unsupported`, `_contended`, `_invalid_request`); a capacity refusal only follows a
  strongly consistent read of the variant's fresh entry, so a fresh shared hit is served instead of refused and a stale
  row is never served. Commit never touches the budget (a retried commit cannot double count), release/invalidate free a
  slot in one transaction, and reaping is bounded and conditional so it cannot delete fresh content. The model is
  additive and schema-versioned (absent version reads as v1, unknown fails closed); the cap is code-level configuration,
  a cap change on an idle scope converges, and a live scope refuses a foreign cap in favour of a new policy version. Go:
  `pkg/isrcreation`; TypeScript: `@theory-cloud/tabletheory-ts/isr-creation`; Python: `tabletheory_py.isr_creation` (lazy
  root re-exports). See `docs/facetheory/isr-creation-accounting.md` and
  `contract-tests/dms/v0.2/models/isr-creation.yml`.
* **contract:** pin the ISR creation accounting model in a new shared cross-runtime fixture
  (`contract-tests/isr-creation/accounting.yml`: key vectors, refusal vocabulary, 11 admission decisions, 7 reaping
  decisions), asserted for Go, TypeScript and Python in the always-on cross-runtime gate, integrity-pinned by
  `scripts/verify-cross-runtime-fixtures.py`, and DMS-pinned against the Go runtime metadata by
  `pkg/isrcreation/dms_test.go`.
* **go:** add `NewWithClient` and a state-backed `pkg/testing/fakedb` consumer test fake
* **contract:** validate the Go state-backed fake against the P0 contract corpus
* **ts:** add a stateful DynamoDB `send()` fake to the public testkit
* **ts:** add model-based transactional updates with explicit field selection; selected empty `omit_empty` attributes
  emit `REMOVE`, while other selected attributes emit `SET`
* **py:** add a stateful DynamoDB testkit fake and top-level re-exports
* add TTL-aware schema provisioning across Go, TypeScript, and Python helpers
* add CDK archival construct for DynamoDB TTL expirations to S3 Glacier lifecycle storage
* **go:** generate `encoding/json.Number` for DMS `decimal_string` attributes so generated decimal fields round-trip
  DynamoDB `N` through the default marshal paths, with no registered converter
* **ts:** add `AutoMigrateOptions.encryption` so `autoMigrate` can encrypt attributes a target model declares
  encrypted, and add the `ErrMigrationEncryptionRequired` and `ErrNumberPrecisionLoss` error codes
* **py:** add `kms_key_arn`, `kms_client`, and `rand_bytes` to `auto_migrate` and export `MigrationEncryptionError`

### Bug Fixes

* **all runtimes:** a managed `created_at` is no longer restamped by every put, and a Go field named `CreatedAt` /
  `UpdatedAt` without the timestamp tag is no longer overwritten by the runtime
* **go:** record the exact lifecycle values a write stored back into the model, instead of a second clock sample taken
  after the write, so a reused model reproduces the stored `created_at` byte-for-byte
* **go:** refuse data-copying `AutoMigrateWithOptions` migrations that would write plaintext into a target
  `theorydb:"encrypted"` field, before any table is created or any row is copied, and encrypt plaintext through the
  configured session KMS key when one is present
* **py:** bound derived-key numeric coercion to DynamoDB's exponent range before fixed-point expansion, so a tiny
  input such as `1e100000000` can no longer expand toward an unbounded allocation
* **ts:** aggregate exact-decimal-string `N` values numerically: `sum`/`average`/`min`/`max`/`group by`/`having` no
  longer silently return `0` or order lexicographically. DynamoDB decimal strings are the exact domain: `min`/`max`/
  `group by` order by exact decimal text, and `sum`/`average`/`having` return a number only when every value and the
  result is exactly representable as an IEEE-754 double, otherwise raising `ErrNumberPrecisionLoss`; exponent notation
  outside DynamoDB's `[-130, 125]` adjusted-exponent range is rejected before any fixed-point expansion. Already
  materialized JavaScript numbers (`numberUnmarshalMode: 'number'`) are the lossy domain and keep the historical
  JavaScript-number arithmetic and comparison instead of being re-parsed as exact decimal strings; inputs that mix
  exact decimal strings with JavaScript numbers raise `ErrNumberPrecisionLoss` rather than coercing the string through
  `Number`. Decimal parsing strips mantissa zeros with linear index scans so a long attacker-controlled mantissa cannot
  drive quadratic regular-expression work
* **ts:** retain and compare DMS attribute `format` in normalization, equivalence, and model-to-DMS so format-only
  drift is no longer reported equivalent
* **go:** remove the detached cold-start pre-warm and the multi-account credential-refresh ticker, so no TableTheory
  init path leaves work running after it returns. Lambda freezes the execution environment as soon as the handler
  returns, so a pre-warm started in a goroutine could be frozen mid-flight and resume against an invocation that had
  already completed. `OptimizeForColdStart` keeps its signature and now performs only synchronous, local
  model-metadata work: the removed pre-warm issued `ListTables`, which needed IAM permissions beyond item access and
  was therefore pure waste for consumers that grant only item operations. `MultiAccountDB` refreshes expired partner
  sessions synchronously on the `Partner()` path instead of from a five-minute background ticker.
* **go:** join every worker of a parallel fan-out before returning. `Query.ScanAllSegments` returned on the first
  segment error while the other segment goroutines were still running, and `pkg/protection.SecureBodyReader` returned a
  timeout while its request-body reader was still blocked. Both now stop the remaining work and wait for it on every
  path, so nothing outlives the call that started it.
* **ts:** `mapConcurrent` — the helper behind `Query.scanAllSegments` — now waits for every worker to settle before it
  rejects, aborts the remaining segment scans, and re-throws the original failure instead of one of the abort-induced
  ones.
* **examples:** the payment Lambda webhook and the blog comment notifications are delivered synchronously inside the
  invocation (bounded by a timeout) instead of from a detached goroutine that Lambda could freeze mid-flight.
* **transaction:** refresh library-owned `updated_at` values on Go and TypeScript model-shaped transactional updates,
  matching Python and each runtime's non-transactional update behavior
* **ts:** reject `createdAt` and version fields from model-shaped transactional update selections, and validate
  `updateFn` keys before invoking caller callbacks
* **go:** normalize `theorydb:"json"` values identically in query and explicit transaction updates
* **ci:** mechanically classify every Go `IsEmpty` / `IsSparseUpdateEmpty` call site so predicate drift fails the rubric
* **transaction:** preserve non-nil empty collections in nested Go structs unless `omitempty` is explicit
* **ci:** select direct-PR verifier scripts while a promotion base still contains the retired queue-era policy
* **ci:** retire merge queues and restore direct protected-PR merges with strict live-ref provenance
* **security:** document the expiring AWS CDK bundled `brace-expansion` exception and fail its policy check once AWS
  publishes a fixed bundle
* **deps:** make the CDK Python Lambda a locked `pyproject.toml` project so GitHub dependency graph submissions use one
  consistent uv dependency source
* **go:** pin the repository and example Go toolchains to go1.26.5 for reproducible CI and local security checks
* add first-class legacy DynamORM naming support for uppercase `PK`/`SK` plus camelCase non-key attributes
* align Go, TypeScript, Python, and DMS `json` field semantics around native structured storage plus legacy string compatibility
* harden npm audit allowlist handling so audit service errors fail closed
* **ts:** honor opt-in exact number unmarshalling for update-builder return values and native JSON-number attributes
* update Python lockfile security baseline and remove stale pip-audit exception
* prevent Python Lambda timeout guards from being retried by query and scan helpers
* align Python lifecycle and optimistic-lock writes with the shared P0 contract fixtures
* **go:** round lease expiry up to the whole second at or after `now+duration` in `pkg/lease`, so a sub-second lease cannot be taken over inside the second it was acquired and longer leases are never shortened; the TypeScript and Python lease managers round the same way. Whole-second clocks and durations are unchanged
* **go:** bound `MultiAccountDB.Partner` to the requested partner with exponential failure backoff instead of synchronously refreshing every expired account, so unrelated expired or failing accounts can no longer block a request
* **py:** treat `Table.query_count`/`scan_count` `limit` as a total evaluated-item budget instead of deleting it and scanning the whole remaining partition or table; `limit=None` still pages to exhaustion
* **go/py/ts:** align the stateful fakes with DynamoDB: combined conditions whose outer parentheses do not form a matching pair and missing-attribute comparisons are enforced, `Count` is the matched count and `ScannedCount` the evaluated count, and `Limit` bounds evaluated items before the filter
* **ts:** stop `QueryOptimizer.explain` from reporting an executable index — and suppressing the missing-partition-key error — when a filter condition only resembles an index key
* **go:** classify a condition failure as `ErrVersionConflict` only on case-sensitive whole-token placeholders or attribute names, so `#value`, `#n10`, and case-variant names no longer misclassify a generic conditional failure
* **go:** carry `Config.CredentialsProvider`/`Config.AWSConfigOptions` into the KMS AWS config in `NewSessionWithClient`, and fail early with `ErrEncryptionNotConfigured` when a KMS key ARN has no usable credential source; callers that set `KMSKeyARN` without a `KMSClient` must now supply credentials or an explicit KMS client
* **go/py/ts:** release-state transition helpers now bind the immutable event to the actual row they update: an event whose partition key does not match the actual-state row is rejected before any transaction is submitted, so an event can no longer describe a different release than the one that changed
* **go/py/ts:** deploy-authority provenance validation now includes the optional evidence `digest` in the evidence conflict identity, so identical evidence stays idempotent while the same kind/source/ref with a different digest conflicts; the top-level `provenance.system`/`kind`/`ref` (and `digest` when present) must now align with the evidence entry that earned deploy authority, so unrelated evidence can no longer bless a different top-level artifact
* **go/py/ts:** the release-state examples commit the actual-state update, the immutable event append, and the conditional outbox create in one DynamoDB transaction instead of printing an unused outbox
* **docs:** the canonical vocabulary and runtime docs describe Go GSI tags with the supported indexed form `theorydb:"index:<name>,pk"` / `theorydb:"index:<name>,sk"` instead of the rejected bare `theorydb:"gsi1pk"` / `theorydb:"gsi1sk"`; the generative-artifacts verifier now rejects the bare form and a Go test proves the documented tags register
* **py:** the copyable GSI core-pattern uses Python dataclass field names in `IndexSpec`/`gsi(...)` instead of persisted storage names, and the Python scaffold README no longer claims the removed `theorydb_py` compatibility shim exists
* **docs:** the FaceTheory ISR idempotency recipe no longer documents an invalid transaction that issued both a `ConditionCheck` and a `Delete` against the same lease item; it documents the single conditional lease `Delete` the shipped helper uses
* **examples:** the multi-language TTL archive fails closed when a TTL-expiry `REMOVE` record eligible for archival has no `OldImage`, reporting it as a batch item failure instead of a successful skip, and the archive construct rejects a table whose stream view is knowably not `NEW_AND_OLD_IMAGES`
* **cli:** `generate-ts`/`gen --out` and `tabletheory init` (including `--force`) no longer follow a symlink at the output path or an escaping parent directory, so they cannot truncate or overwrite a file outside the intended root; output is replaced atomically and the victim file is left untouched
* **examples:** the local `contacts`/`notes`/`todo` setup checks DynamoDB Local with an explicit DynamoDB protocol call instead of generic HTTP reachability, so any non-DynamoDB HTTP listener on the local endpoint is refused
* **go:** release `pkg/protection.SecureBodyReader`'s request-concurrency slot before its timeout cleanup instead of after it. A client that declares a body and withholds it leaves a Go HTTP/1 request body whose reader and `Close` both wait on the stalled socket; the timeout path previously closed the body and joined the reader before releasing the slot, so the slot was held until the client disconnected and `MaxConcurrentReq` stalled connections rejected every other request. The slot is now released no later than `MaxRequestTimeout`, ahead of the close and join, which can still block the calling handler (the reader is joined, not abandoned) until the client disconnects or a transport deadline fires; a server- or upstream-level body-read deadline remains the robust fix for live HTTP/1 requests. A regression test drives a real HTTP/1 server and a client that withholds its declared body, alongside a complete-body success control
* **ts:** give each `FaceTheoryIsrMetaStore` one immutable table binding by registering its models on a private fork of a caller-supplied `TheorydbClient` (new `TheorydbClient.fork()`) instead of mutating the shared client's name-keyed registry. Previously, constructing a second store for another table with the same client silently rebound the first store's metadata reads and transaction actions to the second table (`register()` does an unconditional `Map.set`), while its lease operations stayed on the original table — a cross-tenant confused-deputy path. Reads, transactions, and leases now share the store's own table, and the supplied client's registry is left untouched; a shared-client regression test asserts store A reads and transacts only against table A after store B is built
* **go/py:** resolve `write_policy.protected_attributes` against the canonical DynamoDB attribute name first, accepting a Go struct field name or Python field name only when no canonical attribute matches. Both runtimes previously preferred the language field name, so when a canonical attribute name also named a different field — for example a Python field `protected_value` stored as `authority` alongside a field `authority` stored as `description`, or the equivalent PascalCase-naming Go collision — the guard protected the wrong attribute and left the intended one mutable through `Table.update`/`TransactUpdate`/`UpdateBuilder` and their Go equivalents. TypeScript has no separate field-name namespace and was unaffected. Regression tests cover the canonical-name resolution in the model metadata and the transaction protected-field guard

## [7.2.5](https://github.com/theory-cloud/TableTheory/compare/v7.2.5-rc...v7.2.5) (2026-12-31)

Stable promotion of `v7.2.5-rc`.


## [7.2.5-rc](https://github.com/theory-cloud/TableTheory/compare/v7.2.4...v7.2.5-rc) (2026-12-31)


### Bug Fixes

* **deps:** fold Go module Dependabot groups into one staging change ([a379d37](https://github.com/theory-cloud/TableTheory/commit/a379d37518fed60fc7c15e65259c206b4b5edd47))
* **deps:** fold npm Dependabot groups into one staging change ([01aa133](https://github.com/theory-cloud/TableTheory/commit/01aa133570be063936b57b497f2a72e0d68cc8a9))
* **deps:** fold the PyYAML 6.0.5 bump in the cdk python lambda ([eaf312c](https://github.com/theory-cloud/TableTheory/commit/eaf312c95d888e6b03e6fb5b202d5e5697c1c575))
* **deps:** re-tidy the sibling Go modules onto smithy-go 1.32.1 ([f691ab7](https://github.com/theory-cloud/TableTheory/commit/f691ab7ece846b451b8637a75064a69621a6e932))
* **deps:** refresh pinned GitHub Actions SHAs (github-actions group) ([458b4ce](https://github.com/theory-cloud/TableTheory/commit/458b4ce476aa86784abfad4d73613134bcf01128))
* **evidence:** re-produce all fifteen records at the visible-exception head ([6fcdaed](https://github.com/theory-cloud/TableTheory/commit/6fcdaed1fa413c24b3991b75f6ff55abfe1e6347))
* **evidence:** re-produce the rubric record at the first-invalid-day head ([d9f55c1](https://github.com/theory-cloud/TableTheory/commit/d9f55c15833e8aad06478b76542a6753bcfef1e8))
* **evidence:** re-produce the rubric record SEC-2 was failing ([3b138de](https://github.com/theory-cloud/TableTheory/commit/3b138de5f6957d09788c0429832114c92d7d5614))
* **evidence:** re-produce the ten records the smithy-go bump stales ([5e582c1](https://github.com/theory-cloud/TableTheory/commit/5e582c14890f72f06e774756e238c746b35aa560))
* **release:** back-merge TableTheory 7.2.4 into staging ([4c222fc](https://github.com/theory-cloud/TableTheory/commit/4c222fce011a1d9f377326c074758864779db16a))
* **security:** add the visible 7-day exception for GHSA-p9q2-3w37-w9wr ([c48307a](https://github.com/theory-cloud/TableTheory/commit/c48307a5e844442acbfb3434089fe7a3d485fd6b))
* **security:** except the two follow-up bundled advisories in SEC-2 ([6630b1d](https://github.com/theory-cloud/TableTheory/commit/6630b1d582622efa8c8d89f2db38185c2a5d3b3f))
* **security:** fold the security dependency updates and add the visible GHSA-p9q2-3w37-w9wr exception ([c12540b](https://github.com/theory-cloud/TableTheory/commit/c12540b563f73eeda3c3b9d0087d2bb908349211))
* **security:** pin ts minimatch override to 11.0.25 ([4ef2ea1](https://github.com/theory-cloud/TableTheory/commit/4ef2ea1afae56aa42d3e6765a202d4e967d0c6d9))
* **security:** read expires_on as the first invalid UTC day ([8368a9d](https://github.com/theory-cloud/TableTheory/commit/8368a9de14ac9605176f2c201f08eddaa70f4bab))

## [7.2.4](https://github.com/theory-cloud/TableTheory/compare/v7.2.4-rc...v7.2.4) (2026-12-22)

Stable promotion of `v7.2.4-rc`.


## [7.2.4-rc](https://github.com/theory-cloud/TableTheory/compare/v7.2.3...v7.2.4-rc) (2026-12-22)


### Bug Fixes

* **deps:** consolidate Dependabot ts, example and runner updates ([92771ab](https://github.com/theory-cloud/TableTheory/commit/92771abbd42a310591f2813de2b73fcac9975c7f))
* **deps:** consolidate Dependabot ts, example and runner updates ([52ed776](https://github.com/theory-cloud/TableTheory/commit/52ed776b80ceeb95b92500d1cc875a0f746f4368))
* **evidence:** re-collect the records for the consolidated npm bumps ([5c28b10](https://github.com/theory-cloud/TableTheory/commit/5c28b10331789bab867e8a73a79e9290f508e3d4))
* **release:** back-merge TableTheory 7.2.3 into staging ([289fe5c](https://github.com/theory-cloud/TableTheory/commit/289fe5ce1f2ad3a8cf8a47792fdf60d564f9ff0c))
* **release:** promote TableTheory 7.2.4 to premain for the patch release ([c7c173e](https://github.com/theory-cloud/TableTheory/commit/c7c173e5abec8f006f28d232178b4b256cf193e2))

## [7.2.3](https://github.com/theory-cloud/TableTheory/compare/v7.2.3-rc...v7.2.3) (2026-12-21)

Stable promotion of `v7.2.3-rc`.


## [7.2.3-rc](https://github.com/theory-cloud/TableTheory/compare/v7.2.2...v7.2.3-rc) (2026-12-21)


### Bug Fixes

* **evidence:** re-collect the records for the consolidated Go bumps ([ebe8177](https://github.com/theory-cloud/TableTheory/commit/ebe8177ec5e4926fda1f8a8e708c7e3c586c62dc))
* **evidence:** re-collect the rubric record for the fact-only release lane ([ccb967d](https://github.com/theory-cloud/TableTheory/commit/ccb967d81e0751538d60ab48806b9a25a42ce864))
* **evidence:** re-collect the rubric record for the re-pinned actions ([e339fe4](https://github.com/theory-cloud/TableTheory/commit/e339fe4fd809cf9b64ea63befd7ba60b02f8acf7))
* **release:** back-merge TableTheory 7.2.2 into staging ([601648f](https://github.com/theory-cloud/TableTheory/commit/601648fa0a78d7c334e717d210569ee6386831fb))
* **release:** promote TableTheory 7.2.3 to premain for the patch release ([3f4ef3e](https://github.com/theory-cloud/TableTheory/commit/3f4ef3e0fccc981f599960894337dc17d63492ba))
* **release:** report the premain/main check asymmetry as information ([ca81b0c](https://github.com/theory-cloud/TableTheory/commit/ca81b0c43d55a5885daa144f47a6d84c354a6910))
* **release:** verify promotion facts, never a pull request's text ([861a080](https://github.com/theory-cloud/TableTheory/commit/861a0805a346dbcfc7399a134cafb71e3245046c))
* **release:** verify promotion facts, never a pull request's text ([4066da4](https://github.com/theory-cloud/TableTheory/commit/4066da4ebc3f7f2eec0778081d8122da056db2eb))

## [7.2.2](https://github.com/theory-cloud/TableTheory/compare/v7.2.2-rc.1...v7.2.2) (2026-12-16)

Stable promotion of `v7.2.2-rc.1`.


## [7.2.2-rc.1](https://github.com/theory-cloud/TableTheory/compare/v7.2.2-rc...v7.2.2-rc.1) (2026-12-16)


### Bug Fixes

* **deps:** take the npm-examples group from Dependabot [#962](https://github.com/theory-cloud/TableTheory/issues/962) (tsx 4.23.16) ([efa2158](https://github.com/theory-cloud/TableTheory/commit/efa21583c4b4737c3239adda9e1f563e798ad401))
* **deps:** take the ts-contract-runner group from Dependabot [#963](https://github.com/theory-cloud/TableTheory/issues/963) (tsx 4.23.16) ([3da79d3](https://github.com/theory-cloud/TableTheory/commit/3da79d31f0b91be85c3b825f3632518ae0a9cfb5))
* **deps:** take the ts-runtime group from Dependabot [#964](https://github.com/theory-cloud/TableTheory/issues/964) (tsx 4.23.16) ([d6ff5dd](https://github.com/theory-cloud/TableTheory/commit/d6ff5dd036bde0a4e9cd46638fc2c1eb10197d69))
* **evidence:** re-produce the eleven records this change stales ([c082573](https://github.com/theory-cloud/TableTheory/commit/c08257334df97673ba13db917930d519790eac67))
* **release:** back-merge premain@739c33ad (7.2.2-rc) into staging ([83cf722](https://github.com/theory-cloud/TableTheory/commit/83cf72237e421e23864451771570b4fceca6f230))
* **release:** back-merge premain@739c33ad into staging and consolidate the tsx Dependabot updates ([#962](https://github.com/theory-cloud/TableTheory/issues/962), [#963](https://github.com/theory-cloud/TableTheory/issues/963), [#964](https://github.com/theory-cloud/TableTheory/issues/964)) ([16f5f2a](https://github.com/theory-cloud/TableTheory/commit/16f5f2a6ac9eb66cc15f44968d20ce90dbaebc66))
* **release:** promote the 7.2.2 back-merge and tsx consolidation to premain ([272f88a](https://github.com/theory-cloud/TableTheory/commit/272f88a927bbf7aaf86aea39e9751faab5024adc))

## [7.2.2-rc](https://github.com/theory-cloud/TableTheory/compare/v7.2.1...v7.2.2-rc) (2026-12-15)


### Bug Fixes

* **deps:** consolidate the December Dependabot npm updates ([#958](https://github.com/theory-cloud/TableTheory/issues/958), [#959](https://github.com/theory-cloud/TableTheory/issues/959), [#960](https://github.com/theory-cloud/TableTheory/issues/960)) ([7526bef](https://github.com/theory-cloud/TableTheory/commit/7526befdc7977c92902b2de3f5fd1c0bdbe1a2f6))
* **deps:** consolidate the smithy-go 1.30.0 update (Dependabot [#951](https://github.com/theory-cloud/TableTheory/issues/951)) ([a862ef8](https://github.com/theory-cloud/TableTheory/commit/a862ef8af862d72931313423c642d11638e7657a))
* **deps:** take the npm-examples group from Dependabot [#959](https://github.com/theory-cloud/TableTheory/issues/959) (4 updates) ([e5b786a](https://github.com/theory-cloud/TableTheory/commit/e5b786a7c13431237f5309c730c7eb1479ee5c39))
* **deps:** take the ts-contract-runner group from Dependabot [#960](https://github.com/theory-cloud/TableTheory/issues/960) (1 update) ([7773e3b](https://github.com/theory-cloud/TableTheory/commit/7773e3b454a6678d19e5b403e45bbcaefb0b441f))
* **deps:** take the ts-runtime group from Dependabot [#958](https://github.com/theory-cloud/TableTheory/issues/958) (7 updates) ([a5fe23c](https://github.com/theory-cloud/TableTheory/commit/a5fe23cbed2ba9e6b29b527dbde70296691c7594))
* **evidence:** re-collect the rubric record, now that SEC-2 can pass ([90395e3](https://github.com/theory-cloud/TableTheory/commit/90395e304f2acd8a9b0324381c26580d60bbdd30))
* **evidence:** re-produce the eleven records this change stales ([815e2d6](https://github.com/theory-cloud/TableTheory/commit/815e2d60668065edc4bae24bff9889708af827b0))
* **release:** back-merge TableTheory 7.2.1 into staging ([bb676e4](https://github.com/theory-cloud/TableTheory/commit/bb676e4ed852cb16c30832280c7a531debeebf48))
* **release:** promote TableTheory 7.2.2 to premain for the patch release ([87cc9cf](https://github.com/theory-cloud/TableTheory/commit/87cc9cf23e0e97b4335790a2e716ecd37237bea7))

## [7.2.1](https://github.com/theory-cloud/TableTheory/compare/v7.2.1-rc...v7.2.1) (2026-12-15)

Stable promotion of `v7.2.1-rc`.


## [7.2.1-rc](https://github.com/theory-cloud/TableTheory/compare/v7.2.0...v7.2.1-rc) (2026-12-15)


### Bug Fixes

* **deps:** consolidate the December Dependabot Go updates ([8d776ba](https://github.com/theory-cloud/TableTheory/commit/8d776ba3cfaf936483bd8d7789134811017fdc89))
* **deps:** re-tidy examples/basic/contacts against the bumped SDK graph ([2f15936](https://github.com/theory-cloud/TableTheory/commit/2f159365c208fabf52864c8afcdb625307754e33))
* **deps:** re-tidy examples/basic/notes against the bumped SDK graph ([5085405](https://github.com/theory-cloud/TableTheory/commit/508540577dccf7ebec58b2bc5c1ab3c94c10f9a4))
* **deps:** re-tidy examples/basic/todo against the bumped SDK graph ([bcc5111](https://github.com/theory-cloud/TableTheory/commit/bcc5111cd76869301a39c08b566988643da8f5b2))
* **deps:** re-tidy examples/blog against the bumped SDK graph ([dd9077f](https://github.com/theory-cloud/TableTheory/commit/dd9077fed6257adf3e1fc0736d1c9dfc561916ef))
* **deps:** re-tidy examples/multi-tenant against the bumped SDK graph ([3c83091](https://github.com/theory-cloud/TableTheory/commit/3c83091f9a431bf2a027490149b8a47b557e13f9))
* **deps:** take Dependabot [#944](https://github.com/theory-cloud/TableTheory/issues/944)'s resolution for the root Go module ([904cf11](https://github.com/theory-cloud/TableTheory/commit/904cf115e56761a415be248d1f7be15eacc38ab6))
* **deps:** take Dependabot [#945](https://github.com/theory-cloud/TableTheory/issues/945)'s resolution for the Go contract runner ([d574e8a](https://github.com/theory-cloud/TableTheory/commit/d574e8ad3c13d27d9139c19b1b14d626756f6608))
* **deps:** take Dependabot [#946](https://github.com/theory-cloud/TableTheory/issues/946)'s resolution for examples/basic/contacts ([3f51b03](https://github.com/theory-cloud/TableTheory/commit/3f51b03292aacb9d4d4947685d9324c1b78c28da))
* **deps:** take Dependabot [#947](https://github.com/theory-cloud/TableTheory/issues/947)'s resolution for examples/basic/todo ([9ac1f0d](https://github.com/theory-cloud/TableTheory/commit/9ac1f0d82ee0d1ff9bc3053f9b04de9f2f4b7b2f))
* **deps:** take Dependabot [#948](https://github.com/theory-cloud/TableTheory/issues/948)'s resolution for examples/basic/notes ([a163546](https://github.com/theory-cloud/TableTheory/commit/a1635462a3f1a5a3e2861d0ada03a46075f9246d))
* **deps:** take Dependabot [#949](https://github.com/theory-cloud/TableTheory/issues/949)'s resolution for examples/multi-tenant ([b4a469b](https://github.com/theory-cloud/TableTheory/commit/b4a469bd97f05318f4378e064744592f7eff023b))
* **evidence:** re-produce the ten records this change stales ([6fca245](https://github.com/theory-cloud/TableTheory/commit/6fca245fffd1598eae01a5da300c4c57fcc2e633))
* **release:** back-merge TableTheory 7.2.0 into staging ([84ab39a](https://github.com/theory-cloud/TableTheory/commit/84ab39a2674c7649be3710f04a5561a2f1e8fa36))
* **release:** promote the December Dependabot Go dependency consolidation to premain ([4d5311e](https://github.com/theory-cloud/TableTheory/commit/4d5311ecf68fd547e50ff29f3379d961352b59dd))

## [7.2.0](https://github.com/theory-cloud/TableTheory/compare/v7.2.0-rc...v7.2.0) (2026-12-13)

Stable promotion of `v7.2.0-rc`.


## [7.2.0-rc](https://github.com/theory-cloud/TableTheory/compare/v7.1.0...v7.2.0-rc) (2026-12-13)


### Features

* **harness:** select the container daemon per command ([b0752b8](https://github.com/theory-cloud/TableTheory/commit/b0752b88d95581d04e1733d081ec8b6aa59e6bfc))


### Bug Fixes

* **deps:** move aws-cdk-lib to 2.279.0 ([e84fbe9](https://github.com/theory-cloud/TableTheory/commit/e84fbe9d51a82e7aa98257f73d1e88845461e6b4))
* **deps:** move aws-cdk-lib to 2.279.0 and retire the bundled-minimatch exception ([e5acbf5](https://github.com/theory-cloud/TableTheory/commit/e5acbf588ef4af0980273ef8037ac562320f0907))
* **docs:** account for all sixteen changed lockfile lines ([0933790](https://github.com/theory-cloud/TableTheory/commit/0933790d5e149c1fc2ffbaeb45c8550cfc2f5d22))
* **docs:** state the analytics entry count as it decodes ([439c305](https://github.com/theory-cloud/TableTheory/commit/439c3056f8627167b873251093c3f0dd13bd186f))
* **evidence:** re-produce the four records this change stales ([c36b8cf](https://github.com/theory-cloud/TableTheory/commit/c36b8cffd58ba3a2a343a83f2f5f9587b3919d65))
* **evidence:** re-produce the one record this documentation change stales ([fe01fda](https://github.com/theory-cloud/TableTheory/commit/fe01fda5fc2f3a36c50981bbe126097177c0aa7a))
* **gov-infra:** retire the bundled-minimatch exception ([630f1cf](https://github.com/theory-cloud/TableTheory/commit/630f1cf116ebdc5f851f58ecacfabf3949edd7c6))
* **harness:** export the daemon selection to the commands a shell caller starts ([d3b7110](https://github.com/theory-cloud/TableTheory/commit/d3b71106284e15c9e89e8f026376740774aafa21))
* **harness:** let a control bind the daemon it needs, not the proof's ([0c7e87b](https://github.com/theory-cloud/TableTheory/commit/0c7e87bc9c94ba119a660a8d1d4deddcef430ec3))
* **harness:** route every docker call through the daemon resolver ([02402b3](https://github.com/theory-cloud/TableTheory/commit/02402b3abeddbf9d2f4960d8753821890da14a01))
* **harness:** select the container daemon per command, and read every Release-As spelling on the premain lane ([8f676be](https://github.com/theory-cloud/TableTheory/commit/8f676be073628525e367e1b64f9f6f1b980ee776))
* **release:** back-merge TableTheory 7.1.0 into staging ([f619bda](https://github.com/theory-cloud/TableTheory/commit/f619bdae01c93cc16e201029e25d19bcd567c811))
* **release:** judge the Release-As footer release-please selects ([0d469f1](https://github.com/theory-cloud/TableTheory/commit/0d469f1d01027f7af4969eff1f3d927e13ccd798))
* **release:** keep a value-less footer from deciding the staging to premain lane ([f2cdbd0](https://github.com/theory-cloud/TableTheory/commit/f2cdbd07758aa96af4909bee0505a92811a7fee9))
* **release:** promote the promotion naming rule, per-command daemon selection and aws-cdk-lib 2.279.0 to premain ([20d4d38](https://github.com/theory-cloud/TableTheory/commit/20d4d38134dc8e414a578e8b996805dcb60d7ac9))
* **release:** read every Release-As spelling on the staging to premain lane ([9872ed7](https://github.com/theory-cloud/TableTheory/commit/9872ed74f40ec8d03d3146b53c1a3091225f62c6))
* **release:** refuse a decorated Release-As footer wherever release-please reads it ([182c460](https://github.com/theory-cloud/TableTheory/commit/182c460e0761439a3041a94c8d8399e0c5e2049b))
* **release:** refuse a malformed Release-As footer on the staging to premain lane ([9d4bfd4](https://github.com/theory-cloud/TableTheory/commit/9d4bfd484be342de649b36d7536f57139730ab4a))
* **release:** require Release-As to sit in the trailing footer block ([0f1403d](https://github.com/theory-cloud/TableTheory/commit/0f1403d206e1c60560177777a423139713775c7b))

## [7.1.0](https://github.com/theory-cloud/TableTheory/compare/v7.1.0-rc...v7.1.0) (2026-12-11)

Stable promotion of `v7.1.0-rc`.


## [7.1.0-rc](https://github.com/theory-cloud/TableTheory/compare/v7.0.2...v7.1.0-rc) (2026-12-11)


### Features

* **ci:** require the Factory provenance trailer on assigned pull requests ([2fa5e50](https://github.com/theory-cloud/TableTheory/commit/2fa5e50b175cc4ad54d1e23102db351dd3c8401d))
* **evidence:** authenticate attestation eligibility against the run itself ([0904f82](https://github.com/theory-cloud/TableTheory/commit/0904f824d17bf73edd415a3f2b05e7ec5a240266))
* **evidence:** land the protected attestation verifier (R3-3a) ([cf631b2](https://github.com/theory-cloud/TableTheory/commit/cf631b255b5f9b1332aafcb4663476f7d099bd48))
* **evidence:** land the R3-3a protected attestation verifier ([126a8f1](https://github.com/theory-cloud/TableTheory/commit/126a8f1e09cbb75ec9f20606abeabd72a608d38c))
* **evidence:** R3-3b attested adoption — authenticate eligibility, bind release lanes, close the ten rows ([e01bf16](https://github.com/theory-cloud/TableTheory/commit/e01bf162d4f6380ae6f006d946d4680fb1d555c4))
* **evidence:** read this run's identity back from the API, independently ([d7383c3](https://github.com/theory-cloud/TableTheory/commit/d7383c3ebfa328d2d62f301a313d1116c2e270bc))
* **evidence:** record the bootstrap run against the current tree ([b98af89](https://github.com/theory-cloud/TableTheory/commit/b98af89e9342092e8df84a70bb4711aa5eb14f7f))
* **evidence:** record the R3-3a bootstrap run and its receipt ([834226a](https://github.com/theory-cloud/TableTheory/commit/834226a8e02f27d3187b95f7284ba297ba0f999a))
* **evidence:** run the collector through a contained, replay-confined path ([3dbaf45](https://github.com/theory-cloud/TableTheory/commit/3dbaf4585ef0646203296300f538a3216bfb69d0))
* **examples:** run the examples gate as a contained gate ([240ddad](https://github.com/theory-cloud/TableTheory/commit/240ddad337aa53fbfb2ba377ae5cbbbdf30e4360))
* **integration:** run the multi-tenant example in the integration target ([7548835](https://github.com/theory-cloud/TableTheory/commit/75488352557bdcaaa701ccbfad423b0a5a44926f))
* **isr:** add the fleet-wide ISR creation accounting model ([3dd4f6b](https://github.com/theory-cloud/TableTheory/commit/3dd4f6b4e901777809974fd325e18d5ed2484f99))
* **isr:** bound ISR creation across the fleet (THE-3799) ([4a4916d](https://github.com/theory-cloud/TableTheory/commit/4a4916d267210ce10083f99c770246ce02cf3ffc))
* **py:** add the ISR creation accounting peer ([acd11e7](https://github.com/theory-cloud/TableTheory/commit/acd11e7181e12a21dd77f4c24617bdfc1b0934ab))
* **schema:** report created-versus-existing table identity on create ([d9fad46](https://github.com/theory-cloud/TableTheory/commit/d9fad464a9630775a00150268a1685402b89e0af))
* **ts:** add the ISR creation accounting peer ([062680c](https://github.com/theory-cloud/TableTheory/commit/062680ca2a2514aed7168e7bf9d95e1046e058c8))


### Bug Fixes

* **atomic:** avoid shadowing the resolution error in the policy check ([bcbc661](https://github.com/theory-cloud/TableTheory/commit/bcbc6611dac7629327e70cc62d374f984ac90ee6))
* **atomic:** enforce model write policies on the atomic primitives ([5055469](https://github.com/theory-cloud/TableTheory/commit/5055469d31f5e830a3971b4848d883761376d8fe))
* **attestation:** authenticate release evidence from refs that survive the merge ([1f1cadb](https://github.com/theory-cloud/TableTheory/commit/1f1cadb8f3274f3f607304f612bcd5a2f9df992d))
* **attestation:** judge a candidate workflow edit as review-only evidence ([7ea1d37](https://github.com/theory-cloud/TableTheory/commit/7ea1d37bbe3f55f37a37e76584a90613828d4118))
* **attestation:** let each phase prove the reach it declares ([55f11ea](https://github.com/theory-cloud/TableTheory/commit/55f11ea365b6c6556b0b168f2de68f7ded212e1d))
* bind release evidence to references that survive the merge, and pin Go 1.27.5 ([045fd0a](https://github.com/theory-cloud/TableTheory/commit/045fd0a236077b8158d1c0cb7594d483b96c49ad))
* **build:** keep the toolchain image defaults equal to the lock ([00fa345](https://github.com/theory-cloud/TableTheory/commit/00fa345929b533e1d5bbdd89784aa7f23a34f15f))
* **build:** pin the Go toolchain to 1.27.5 ([5c63cde](https://github.com/theory-cloud/TableTheory/commit/5c63cde7dea77028efea5f500462223ca3e9af7c))
* **builds:** ask the uv lock check against the registry the lock records ([9d3dae4](https://github.com/theory-cloud/TableTheory/commit/9d3dae4abf1e22f6bb6ad2d8f009df1bf56619b3))
* **ci:** bind release lanes to the protected verifier and the reviewed ref ([c9bba0e](https://github.com/theory-cloud/TableTheory/commit/c9bba0ebd62a8b2080e13b19eac18b4058cf87ce))
* **ci:** cap every pull request job at ten minutes ([f39a33b](https://github.com/theory-cloud/TableTheory/commit/f39a33b60e71c3ddf0e2adfdaf106bc0e3a1e152))
* **ci:** cap the release-hygiene job at ten minutes ([f3df9e2](https://github.com/theory-cloud/TableTheory/commit/f3df9e2dea7a64a296bbc3fbb33cd7bfe8a9061c))
* **ci:** consolidate upload-artifact 7.0.2 ([94c3d48](https://github.com/theory-cloud/TableTheory/commit/94c3d4856f4a5db4e5d699d082a2dcb997372372))
* **ci:** consolidate upload-artifact 7.0.2 ([efe3f6c](https://github.com/theory-cloud/TableTheory/commit/efe3f6cb015c1046139a0a5914cc9164f225d05f))
* **ci:** make the contained producer execute instead of reusing ([cd94310](https://github.com/theory-cloud/TableTheory/commit/cd943101bbf1b677341eb4bcf1443049d175eae0))
* **ci:** name the required rubric check for the evidence it verifies ([1838f42](https://github.com/theory-cloud/TableTheory/commit/1838f42bcc1700d89164e20c29135e4b81a0f051))
* **ci:** pin actions/setup-node to v7.2.0 in the release lanes ([e673703](https://github.com/theory-cloud/TableTheory/commit/e673703889b6bdd161d274d64735733aa6037a53))
* **ci:** read workflow triggers with an awk every image has ([a6a326f](https://github.com/theory-cloud/TableTheory/commit/a6a326f069aca493f4c2c0c500e71268652e58fa))
* **ci:** refuse a workflow that produces evidence in CI ([0fe8b02](https://github.com/theory-cloud/TableTheory/commit/0fe8b02b743586f72dc81faa285758d6743aff66))
* **ci:** refuse the module that writes a record, not just its wrappers ([4c97f3f](https://github.com/theory-cloud/TableTheory/commit/4c97f3f582ea64618a48fce7b46af4778c4b1726))
* **ci:** remove the protected evidence attestation trust layer ([4fcc731](https://github.com/theory-cloud/TableTheory/commit/4fcc731781fac73cec5fe8f9fcdf09060483e7b3))
* **ci:** remove the protected verifier pin ([6341a61](https://github.com/theory-cloud/TableTheory/commit/6341a61b7fba61892a49972850c88ac38a69e092))
* **ci:** stop binding releases to an attestation document ([ff3d491](https://github.com/theory-cloud/TableTheory/commit/ff3d491bb1e9f42f14342c7cc400b70ffd2c1fd5))
* **ci:** stop producing evidence in pull request CI ([3e13807](https://github.com/theory-cloud/TableTheory/commit/3e138070d8ea63bd878692509ea363095e75fc53))
* **ci:** stop running the removed attestation controls ([95d5ce2](https://github.com/theory-cloud/TableTheory/commit/95d5ce215d5c63df07d8bfa821be9bef6d588d3d))
* **ci:** verify the local harness record as its own named check ([05727cd](https://github.com/theory-cloud/TableTheory/commit/05727cdddc4f0a5e90aac55895622249623356f4))
* **contract-tests:** honour an attribute-only TTL expectation in Go ([6303640](https://github.com/theory-cloud/TableTheory/commit/6303640a19187a11cd7ff2768343cd41db18415b))
* **deps:** consolidate [#918](https://github.com/theory-cloud/TableTheory/issues/918)/[#919](https://github.com/theory-cloud/TableTheory/issues/919)/[#920](https://github.com/theory-cloud/TableTheory/issues/920) and tighten the ISR read and error controls ([82794c4](https://github.com/theory-cloud/TableTheory/commit/82794c492860fd14f8844d86481ceaffe9aa0fae))
* **deps:** hold the bundled minimatch copy to the advisory, not a lockfile ([cb8016d](https://github.com/theory-cloud/TableTheory/commit/cb8016d90529574d72997effe0fac5c43a11ef91))
* **docs:** correct the examples-local environment note in the R4 receipt ([0c25dc9](https://github.com/theory-cloud/TableTheory/commit/0c25dc999f5a900374348eb9500fa1c84ddbec29))
* **docs:** describe how an absolute lock-file URL reaches the authority ([c018731](https://github.com/theory-cloud/TableTheory/commit/c018731e92aa072cbd7beca6c57d7ffc6ee06680))
* **docs:** document the example lane and finish the R4 receipt ([84a587a](https://github.com/theory-cloud/TableTheory/commit/84a587a0a112865fe2f39f53279339f5c90ebc30))
* **docs:** record the R1 review closure in the R4 receipt ([9e3b482](https://github.com/theory-cloud/TableTheory/commit/9e3b4821b7c2a793241ff3f985828850b1fb21bf))
* **docs:** record the R5 consolidated receipt ([0be39a1](https://github.com/theory-cloud/TableTheory/commit/0be39a1da1e5bbe6f025b7b2a416b8dedfec6d75))
* **docs:** register the floor-run shell requirement as a finding ([6a9fb76](https://github.com/theory-cloud/TableTheory/commit/6a9fb764a0f61e593669064ad1dd0883a120fd07))
* **evidence:** bind a run to the image's content, not to a digest suffix ([9e36c15](https://github.com/theory-cloud/TableTheory/commit/9e36c1594332ff5974ddcf7c9f31c15f90104fac))
* **evidence:** bind every record to the runner that executed it ([74f769f](https://github.com/theory-cloud/TableTheory/commit/74f769f1296b9443aa115843bb33da7b489ed4c1))
* **evidence:** clear ten CodeQL review findings at their cause ([6520eb6](https://github.com/theory-cloud/TableTheory/commit/6520eb6391f20b4dfe8a6e056d6b080aa1c756e7))
* **evidence:** control the lock comparison without a container runtime ([a4f1ccb](https://github.com/theory-cloud/TableTheory/commit/a4f1ccb390937dbd8047005a0f8fd8ea04bb1469))
* **evidence:** declare the integration lane as a gate input ([bf40853](https://github.com/theory-cloud/TableTheory/commit/bf40853920c1bbd353ca0268e8549a1f516c852c))
* **evidence:** describe this pull request's review-only artifact exactly ([bd9967d](https://github.com/theory-cloud/TableTheory/commit/bd9967d7cc8e8b6f101aa97181f675d42ff533ab))
* **evidence:** document the contained collection path and its boundaries ([e1c8e1d](https://github.com/theory-cloud/TableTheory/commit/e1c8e1d1205a4151cccb0842b25fcc23b9d6d102))
* **evidence:** force execution when a floor record is produced from clean state ([fc3dbc0](https://github.com/theory-cloud/TableTheory/commit/fc3dbc044f67341cbc9f9bad31fef55071740bb0))
* **evidence:** give plan mode a scratch home it can actually write ([2211fec](https://github.com/theory-cloud/TableTheory/commit/2211fec8f961f5f0790fc03d96e32094b7990c93))
* **evidence:** hand the origin a request line, never a client-spelled address ([50dac0f](https://github.com/theory-cloud/TableTheory/commit/50dac0fcf3ca3204e7d858d4a46d9006e924335f))
* **evidence:** join the authority's second listener before it returns ([d380196](https://github.com/theory-cloud/TableTheory/commit/d3801965aa982ab5971564137113daafc61baa15))
* **evidence:** keep a refused run's document truthful and valid ([053a842](https://github.com/theory-cloud/TableTheory/commit/053a8428eb3803984ef7d4e8b6b8d615aa4592a6))
* **evidence:** keep the capture phase inside the origins the run declared ([7cf093b](https://github.com/theory-cloud/TableTheory/commit/7cf093b7ce2a593857699c8d66baf99d4fbb8c19))
* **evidence:** keep the run cache outside the workspace it provisions ([2a8ff20](https://github.com/theory-cloud/TableTheory/commit/2a8ff2054acda74b75552b14acfb9d27cd096c2d))
* **evidence:** keep two control fixtures tied to the registry in force ([912919a](https://github.com/theory-cloud/TableTheory/commit/912919a5b0546ab5d2ceb13736eaf52030df3fbd))
* **evidence:** make floor-run.sh collect under macOS Bash 3.2 ([eb4fdfd](https://github.com/theory-cloud/TableTheory/commit/eb4fdfd623e940679b3ddfac5886443241412c5c))
* **evidence:** make the contained path self-sufficient and refuse its boundaries ([8c1a8ca](https://github.com/theory-cloud/TableTheory/commit/8c1a8cabe18aca5d5768dfa745037b9b8c9f330a))
* **evidence:** move the contained runner out of the attestation directory ([bb35cc5](https://github.com/theory-cloud/TableTheory/commit/bb35cc5014beb014e5e3ed17268dd3d392adbb64))
* **evidence:** name the authority's https hosts in the client trust list ([4c888b8](https://github.com/theory-cloud/TableTheory/commit/4c888b8383b6a9afa2dc5c7e2d7ba3955c833ad1))
* **evidence:** name the fetch client's TLS floor instead of inheriting one ([ef9ece7](https://github.com/theory-cloud/TableTheory/commit/ef9ece7f6cfee7771588c328092578a7f328119d))
* **evidence:** namespace guidance, evidence scope/floor and minimatch (R5) ([674ad7b](https://github.com/theory-cloud/TableTheory/commit/674ad7b30a4d48a673cf34f8dc51ed858a5cf574))
* **evidence:** observe a service at the address the gate is given ([4638e07](https://github.com/theory-cloud/TableTheory/commit/4638e07390072c8f58bee95b3c00cb6da198dabc))
* **evidence:** pin the release-lane wiring control as well ([bebd3fc](https://github.com/theory-cloud/TableTheory/commit/bebd3fc901a738f7d99c662254c1d0ea36d918d6))
* **evidence:** point the collector's default runner at its new path ([1b388e0](https://github.com/theory-cloud/TableTheory/commit/1b388e037629b580767b0ee85c4588b6c2dd01e4))
* **evidence:** produce floor records from clean host state by default ([7b3be5e](https://github.com/theory-cloud/TableTheory/commit/7b3be5e8963ac8275bb10b3a06adffce68e44b28))
* **evidence:** prove the closure handover instead of discovering it as an exit ([eb92c11](https://github.com/theory-cloud/TableTheory/commit/eb92c11f6c90ec1a2affbaf02adfeec72cd9460b))
* **evidence:** re-collect every record the R2 branch and floor lanes changed ([a139447](https://github.com/theory-cloud/TableTheory/commit/a1394472e727a3d7933af56d19acc2be2584bfd6))
* **evidence:** re-collect every record this branch staled ([672b529](https://github.com/theory-cloud/TableTheory/commit/672b5294d0dca1ed20616bb8bf9f75e9549223f1))
* **evidence:** re-collect every record this branch staled ([9bfd7b5](https://github.com/theory-cloud/TableTheory/commit/9bfd7b5450b47527fdddaa2395c32385ca122ef2))
* **evidence:** re-collect every record this branch staled ([caa2c12](https://github.com/theory-cloud/TableTheory/commit/caa2c1201fd7d2bd6ce5d29109232ad470b1fbfa))
* **evidence:** re-collect every record this branch staled ([cf7403a](https://github.com/theory-cloud/TableTheory/commit/cf7403a23ef73df063ecf3f62d13a726d80c9d37))
* **evidence:** re-collect the records the harness and receipt changed ([87ed0c0](https://github.com/theory-cloud/TableTheory/commit/87ed0c05c97b2ec584c474f7e14c178c006e3bce))
* **evidence:** re-collect the rubric record for the bootstrap ([428228b](https://github.com/theory-cloud/TableTheory/commit/428228b101da22644cebce82f78105479fdbbee8))
* **evidence:** re-produce all fifteen records on the review-fix tree ([5d43683](https://github.com/theory-cloud/TableTheory/commit/5d4368341453b184cd32924f77231c634713effb))
* **evidence:** re-produce all fifteen records through the contained path ([0682197](https://github.com/theory-cloud/TableTheory/commit/068219773acef9c78ab12bedf861c5683b2b00ed))
* **evidence:** re-produce all fifteen records through the contained path ([0c00281](https://github.com/theory-cloud/TableTheory/commit/0c00281de39358b10d91f0d44f46befe3462eeeb))
* **evidence:** re-produce builds and integration on the frozen tree ([31b8f1d](https://github.com/theory-cloud/TableTheory/commit/31b8f1d1af4c7a25118c50b79b846218e1b9e3f0))
* **evidence:** re-produce every record after the fetch-client TLS floor ([7cc50a2](https://github.com/theory-cloud/TableTheory/commit/7cc50a2e76ca3091b50cf663aa70da40d67119a3))
* **evidence:** re-produce every record on the contained, quiet tree ([4ae457b](https://github.com/theory-cloud/TableTheory/commit/4ae457b9b9aa08a57bab231ad8d18da552479258))
* **evidence:** re-produce the examples gate record through the contained collector ([235e4a9](https://github.com/theory-cloud/TableTheory/commit/235e4a9b7960b19feea4014c185bd17a5999296b))
* **evidence:** re-produce the rubric record against the settled tree ([2938ce3](https://github.com/theory-cloud/TableTheory/commit/2938ce3877a980809637fdb96367072eb82340f4))
* **evidence:** re-produce the rubric record for the readback step ([d8759ed](https://github.com/theory-cloud/TableTheory/commit/d8759edc34e0c88040222dee16e0276420bff0e3))
* **evidence:** re-produce the rubric record for the receipt correction ([8fc39d4](https://github.com/theory-cloud/TableTheory/commit/8fc39d484d5f04fb8a098740a28478c35204951a))
* **evidence:** re-produce the rubric record on the artifact-pin tree ([b611d79](https://github.com/theory-cloud/TableTheory/commit/b611d79be6b02e10347aad6e313024f86ea6436d))
* **evidence:** read the default endpoint, not the run's declaration ([d01e214](https://github.com/theory-cloud/TableTheory/commit/d01e214a57b88f8af9ad614068c792a973f0534c))
* **evidence:** record the affected gates on the frozen tree ([5259dcd](https://github.com/theory-cloud/TableTheory/commit/5259dcd33dd57e19d26533e02af8c5614bfc2373))
* **evidence:** record the rubric gate against the settled tree ([c3f5bc3](https://github.com/theory-cloud/TableTheory/commit/c3f5bc3e00d0b1b5773108de61d8038ca69888ad))
* **evidence:** refuse a missing container runtime by name ([335b659](https://github.com/theory-cloud/TableTheory/commit/335b65944011cb3e328a7f50caa33c193d7a7960))
* **evidence:** refuse a service that exited instead of waiting it out ([74e7133](https://github.com/theory-cloud/TableTheory/commit/74e713343707c3af55510d2a1e6adfeb32b0a573))
* **evidence:** replay a lock file's absolute artifact URL on the authority ([858281f](https://github.com/theory-cloud/TableTheory/commit/858281f6209437ea6aa652cd59b967c745ea1416))
* **evidence:** run the authority as the owner of the closure it provisions ([58a60ed](https://github.com/theory-cloud/TableTheory/commit/58a60ed518633ea0cd851398530ef285feb6fa8d))
* **evidence:** run the control's runner stub where the policy declares exec ([c1e87fc](https://github.com/theory-cloud/TableTheory/commit/c1e87fc114b2b76b7e17222495d88e88471b376c))
* **evidence:** run the offline controls as offline tests, and name the consumer bootstrap ([76e2de6](https://github.com/theory-cloud/TableTheory/commit/76e2de646db708be3a8208006063f5217025cc58))
* **evidence:** state the row 01 contained-collection program precisely ([1ac25a1](https://github.com/theory-cloud/TableTheory/commit/1ac25a1e4ac662d5d7fe46107d676eaf80aa3650))
* **evidence:** stop presenting a local contained run as an attestation ([545532d](https://github.com/theory-cloud/TableTheory/commit/545532df7a074a9681df07b6f10e9a6e4f642c62))
* **evidence:** verify each record under the profile that produced it ([3fed172](https://github.com/theory-cloud/TableTheory/commit/3fed17231d99b8838ee827605f3aa9be735fd4db))
* **evidence:** write the release fixture's wheel on the pinned Python ([0732aef](https://github.com/theory-cloud/TableTheory/commit/0732aef140fee77c5154a0740b067001c7a11f65))
* **examples-local:** probe the emulator router, never the invocations endpoint ([9cf94c5](https://github.com/theory-cloud/TableTheory/commit/9cf94c51de06965040b2a595e22a23cb8a705a13))
* **examples-local:** prove RIE readiness instead of trusting a port ([1f73c78](https://github.com/theory-cloud/TableTheory/commit/1f73c781be02f353e034803cc63d8e9001c7219c))
* **examples:** accept a declared service name as a local endpoint ([c506eb5](https://github.com/theory-cloud/TableTheory/commit/c506eb51feb545145d80e980e1d2c66dc8eb46cf))
* **examples:** accept the container gateway as a local DynamoDB backend ([75a36ca](https://github.com/theory-cloud/TableTheory/commit/75a36ca8c06026378a4fca55652ad606847e83ed))
* **examples:** attribute the release-state stale rejection to the version condition ([871ecc2](https://github.com/theory-cloud/TableTheory/commit/871ecc288aa3e1997739cd1b8b7687efc94e3422))
* **examples:** bump cryptography to 51.0.1 in the cdk-multilang lambda ([ed1fa5b](https://github.com/theory-cloud/TableTheory/commit/ed1fa5b1705e786932e12730184b4a6745ebfa3f))
* **examples:** bump golang.org/x/crypto to v0.60.0 in multi-tenant ([f7eda3c](https://github.com/theory-cloud/TableTheory/commit/f7eda3cc245ccc0ca337fd0cc4669941c275c7a8))
* **examples:** cover the blog module in dependency updates ([12bce5c](https://github.com/theory-cloud/TableTheory/commit/12bce5c7c5648c00cd0f91b37cbbb9135c6421cb))
* **examples:** detect a live DynamoDB suite by construction, not only by name ([fd53c9a](https://github.com/theory-cloud/TableTheory/commit/fd53c9afd4402762b3c6dad5f604ec90aab96080))
* **examples:** disable the API Gateway authorizer result cache ([8aa7da6](https://github.com/theory-cloud/TableTheory/commit/8aa7da69385c1fe96cad27df1dd22f3d99789af5))
* **examples:** give each multi-tenant test package its own tables ([d071858](https://github.com/theory-cloud/TableTheory/commit/d071858fa6f7656174beac5303ff4142f2a3b0ae))
* **examples:** ignore the compiled release-state example binary ([9b72e98](https://github.com/theory-cloud/TableTheory/commit/9b72e983b3c6981e6990b870df9286380eee368e))
* **examples:** make the initialization example default to the local path ([850e2db](https://github.com/theory-cloud/TableTheory/commit/850e2db41c38dbb86a1e51521cc9b86f2b66eb04))
* **examples:** return the endpoint the stream reader refused to lose ([468b0a0](https://github.com/theory-cloud/TableTheory/commit/468b0a050c066bb29e1f3686c9dc18a665e36acb))
* **examples:** run the multi-tenant module suite one package at a time ([fbd27ee](https://github.com/theory-cloud/TableTheory/commit/fbd27eec663d72231a3450cb4977bd7f7732c2ba))
* **examples:** scope multi-tenant fixtures and omit an empty organization slug ([238db0d](https://github.com/theory-cloud/TableTheory/commit/238db0d32d91b3275b0946d80d32d2e5e6512637))
* **examples:** stage the python asset with a portable copy ([e0c3445](https://github.com/theory-cloud/TableTheory/commit/e0c34453b322eb13acebfbf8af8e79451545b87e))
* **gates:** ask the Python project for the extra that carries the linter ([77fb86b](https://github.com/theory-cloud/TableTheory/commit/77fb86b1bc2d71da8db5eb18951554e0d5962ca3))
* **gates:** audit the locked closure from the declared advisory origin ([2b56608](https://github.com/theory-cloud/TableTheory/commit/2b56608783d2332bad41752a8696f577751475eb))
* **gates:** hold the local runner's publish, and pass govulncheck its origin ([16826ed](https://github.com/theory-cloud/TableTheory/commit/16826ed7ba32abe72eb9611ba72d8a49aa1bb8c9))
* **harness:** gate cleanup on create ownership, cover the multi-tenant example, require provenance trailers ([67225e4](https://github.com/theory-cloud/TableTheory/commit/67225e46db79f01f40ea7158c54121375a486b42))
* **isr:** read strongly consistently and classify only conflict losses as contention ([245674b](https://github.com/theory-cloud/TableTheory/commit/245674b249206fc3e5653c50be44128a09dab902))
* **isr:** require every read_consistency row to declare a strong read ([1f848da](https://github.com/theory-cloud/TableTheory/commit/1f848da3458fb00e9708ec821840d6c51fdd7c24))
* **makefile:** refuse a DynamoDB endpoint that could reach the shell ([0847da9](https://github.com/theory-cloud/TableTheory/commit/0847da987c650bfab3be6a2f36fff8687680de7a))
* **mirror:** rewrite every spelling of a declared origin, not just the absolute one ([35e0e44](https://github.com/theory-cloud/TableTheory/commit/35e0e4458e0a40f4dd792cac07b3a694b7cb8407))
* **provenance:** judge the release exemption by message, not by author ([ca5643f](https://github.com/theory-cloud/TableTheory/commit/ca5643fd1fc12ddbc9b70bdfe44e9b4bf10f4748))
* **provenance:** read the dispatch status before negating it ([0075d08](https://github.com/theory-cloud/TableTheory/commit/0075d08707abd83e46a88880de106b072de5863e))
* **provenance:** record the operator's exception on the commits it names ([bb42281](https://github.com/theory-cloud/TableTheory/commit/bb422812e2c0092badf4028814778739af91eeee))
* **py:** refuse a malformed envelope nonce before any KMS call ([b50b4b2](https://github.com/theory-cloud/TableTheory/commit/b50b4b242eb1bb09cfbb9d3145bf9ddcbd7a720b))
* **py:** sort the new ISR creation imports ([6548764](https://github.com/theory-cloud/TableTheory/commit/6548764c2ac40ba0c089a4d08f330f6b3106476d))
* **r4:** record the harness ownership and provenance receipt ([a5c8dc2](https://github.com/theory-cloud/TableTheory/commit/a5c8dc2a178087b61a50a5888ce1d2c47953fd0a))
* record the module hashes the example modules resolve ([85c8ed4](https://github.com/theory-cloud/TableTheory/commit/85c8ed4eb33c81095eb8a39be86ed50179efd1f6))
* **release:** back-merge TableTheory 7.0.2 into staging ([697bf3b](https://github.com/theory-cloud/TableTheory/commit/697bf3b214fc9c44169a84122387ca0ef4799498))
* **release:** fail closed when the strict-check watchpoint cannot read ([15fa84c](https://github.com/theory-cloud/TableTheory/commit/15fa84c49fd8fd26b5625ba8e3734aeaf394a6e2))
* **release:** promote the Go 1.27.5 toolchain, ISR creation accounting and CI consistency to premain ([68e1f10](https://github.com/theory-cloud/TableTheory/commit/68e1f1012d76fd412b94355e761868a4401a59e4))
* **residual:** resolve R2 review residuals and disposition all 23 open-backlog rows ([1cd9197](https://github.com/theory-cloud/TableTheory/commit/1cd9197b0523e60d489846ae1d9990f799758bd2))
* **security:** record the dependency and ISR control receipt ([12b5c18](https://github.com/theory-cloud/TableTheory/commit/12b5c1891722f2e89b7b734dd66123b54941b78d))
* **test:** classify DynamoDB service errors by type in the harness ([7b97d2d](https://github.com/theory-cloud/TableTheory/commit/7b97d2d927626a7853d51812501f940042652494))
* **test:** own harness tables by create identity, not by a nil error ([a4b4bc1](https://github.com/theory-cloud/TableTheory/commit/a4b4bc147773e9f01d760f7534bc8de6840d1332))
* **test:** stop recreating live integration tables and isolate ISR suites by table ([f07ebcf](https://github.com/theory-cloud/TableTheory/commit/f07ebcfa5b8b6eaba453b3c1b207d97eaae80aa3))
* **transaction:** keep batch creation-time identities injective ([3e4b068](https://github.com/theory-cloud/TableTheory/commit/3e4b0682c3a602b488703e7cfee97341ff28eb4e))

## [7.0.2](https://github.com/theory-cloud/TableTheory/compare/v7.0.2-rc...v7.0.2) (2026-12-08)

Stable promotion of `v7.0.2-rc`.


## [7.0.2-rc](https://github.com/theory-cloud/TableTheory/compare/v7.0.1...v7.0.2-rc) (2026-12-08)


### Bug Fixes

* **cleanup:** prove ownership before every local delete (docs/162 R2) ([10d26c4](https://github.com/theory-cloud/TableTheory/commit/10d26c450b377d2b695377d00b40602f100e98f8))
* **deps:** bump go-contract-runner AWS SDK modules ([#898](https://github.com/theory-cloud/TableTheory/issues/898)) ([1bed47b](https://github.com/theory-cloud/TableTheory/commit/1bed47bfcd601e97f8b84fd985a869d357670fd4))
* **deps:** bump go-examples AWS SDK modules in examples/basic/contacts ([#901](https://github.com/theory-cloud/TableTheory/issues/901)) ([af75518](https://github.com/theory-cloud/TableTheory/commit/af755187f2c6882a9f5a8af24343010f3f4a3787))
* **deps:** bump go-examples AWS SDK modules in examples/basic/notes ([#900](https://github.com/theory-cloud/TableTheory/issues/900)) ([cc4be01](https://github.com/theory-cloud/TableTheory/commit/cc4be01acd47829be415295c475e38b1c0c75f27))
* **deps:** bump go-examples AWS SDK modules in examples/basic/todo ([#899](https://github.com/theory-cloud/TableTheory/issues/899)) ([29ee73e](https://github.com/theory-cloud/TableTheory/commit/29ee73e254df1865b5eccbd6adf83bd5a219a316))
* **deps:** bump go-examples AWS SDK modules in examples/multi-tenant ([#902](https://github.com/theory-cloud/TableTheory/issues/902)) ([10fb9c8](https://github.com/theory-cloud/TableTheory/commit/10fb9c8c9a28280d92f6488a421da41eea7d1fea))
* **deps:** bump go-root AWS SDK modules past stale [#897](https://github.com/theory-cloud/TableTheory/issues/897) head ([5d0bce7](https://github.com/theory-cloud/TableTheory/commit/5d0bce7e5bd78eb5812ea1718e6bb50999767ab8))
* **deps:** bump the github-actions group to current release tags ([#906](https://github.com/theory-cloud/TableTheory/issues/906)) ([e02cbc2](https://github.com/theory-cloud/TableTheory/commit/e02cbc2edaa1ae7521ce41ab19c9e9ea9dec22d8))
* **deps:** bump the npm-examples group in examples/cdk-multilang ([#904](https://github.com/theory-cloud/TableTheory/issues/904)) ([89d4a80](https://github.com/theory-cloud/TableTheory/commit/89d4a805245e11a78f514d6ffdce1a9e88f01c71))
* **deps:** bump the ts-contract-runner group ([#905](https://github.com/theory-cloud/TableTheory/issues/905)) ([f36dd7e](https://github.com/theory-cloud/TableTheory/commit/f36dd7e4303f6183871e15ec7aa14efc7368d9de))
* **deps:** bump the ts-runtime group to current releases ([#908](https://github.com/theory-cloud/TableTheory/issues/908)) ([16b97af](https://github.com/theory-cloud/TableTheory/commit/16b97afb1d27fe241f53a3dfc2e45d25790df9ee))
* **deps:** pin minimatch 11.0.10 and cross-spawn 7.1.2 in the ts toolchain ([918dfe8](https://github.com/theory-cloud/TableTheory/commit/918dfe8889d7e687c53526e1d6cff1adc0a4821e))
* **deps:** re-tidy examples/blog against the bumped SDK graph ([fc2c57d](https://github.com/theory-cloud/TableTheory/commit/fc2c57d94b4ae72306eff3b9f7a23518800563f4))
* **docs:** document the expiring aws-cdk-lib minimatch exception ([e12c01f](https://github.com/theory-cloud/TableTheory/commit/e12c01f8cc74fbc3ef56731984e8657a493924c7))
* **docs:** record the 47-row security scan triage ([93c5e5a](https://github.com/theory-cloud/TableTheory/commit/93c5e5aba14054d9e7472a18cec64ece7b207303))
* **evidence:** re-collect every gate and floor record for the dependency change ([acbb5b4](https://github.com/theory-cloud/TableTheory/commit/acbb5b48c61c62bc2703b4a526d711ed1aa98f24))
* **evidence:** re-record format, lint, integration and ts gates ([945b7f9](https://github.com/theory-cloud/TableTheory/commit/945b7f900cbe3ccbd339829695cd654d20b14282))
* **evidence:** recollect every validation record the R2 branch staled ([dad49e6](https://github.com/theory-cloud/TableTheory/commit/dad49e6e9ff9885975bdf105bc59ce49bcf0db5d))
* **evidence:** recollect the records the entrypoint metering changed ([29030d1](https://github.com/theory-cloud/TableTheory/commit/29030d1c0958c646e1f11d3af88618794075105c))
* **evidence:** recollect the records the R4 repairs changed ([9086e38](https://github.com/theory-cloud/TableTheory/commit/9086e3870e3a9920594a31ca77d1838fa9ec5cc6))
* **evidence:** refresh the nine passing default-profile gate records ([d599cc9](https://github.com/theory-cloud/TableTheory/commit/d599cc9775cab296fd22ac5fb57f63ec6081e38f))
* **evidence:** refresh the records the dependency and exception changed ([a249ac4](https://github.com/theory-cloud/TableTheory/commit/a249ac4dd7472856ee1926339062f46f10a66de0))
* **evidence:** refresh the runtime-floor and Linux Go integration records ([62a7a38](https://github.com/theory-cloud/TableTheory/commit/62a7a383a1e463cab16d12e1a8e1a02315332a76))
* **evidence:** reproduce the linux-arm64 go-integration record ([3ea25ba](https://github.com/theory-cloud/TableTheory/commit/3ea25baab2326f4b6029beea35ec0ea879cc6b8b))
* **examples:** add failing-first security repros and the examples lint gate ([3cd2d89](https://github.com/theory-cloud/TableTheory/commit/3cd2d891900f368b08cb4f83db23dd02cd2a6736))
* **examples:** count each rate-limit cap in its own bucket ([d10ebeb](https://github.com/theory-cloud/TableTheory/commit/d10ebeb666e9a8086054930a670b1065a03c0ab7))
* **examples:** meter after authentication on both entrypoints ([4b77f82](https://github.com/theory-cloud/TableTheory/commit/4b77f82910e13e072e21ebb4ee47c39f014b3068))
* **examples:** mint a signing secret for the local meter fixture ([a879e25](https://github.com/theory-cloud/TableTheory/commit/a879e25019ab2186b8c5bb1e937cbcabfc778025))
* **examples:** omit zero-value sparse usage index keys ([eb478b6](https://github.com/theory-cloud/TableTheory/commit/eb478b65309102ca7a796b06c528ccf28e65ad2e))
* **examples:** prove the local harness scratch tree is owned ([894483d](https://github.com/theory-cloud/TableTheory/commit/894483d627b4cf1d371ce3e9c6849c38c14e429a))
* **examples:** report a usage write the store refused ([2bd3644](https://github.com/theory-cloud/TableTheory/commit/2bd3644ef61f01cd5d220a688049d0b22649ec8a))
* make multi-tenant identity, plans, limits and locks server-side ([a3e1d7a](https://github.com/theory-cloud/TableTheory/commit/a3e1d7a493a90db5950b91dd4e5357d81b51e6fc))
* **make:** anchor clean targets to the checkout that owns them ([ac9ce69](https://github.com/theory-cloud/TableTheory/commit/ac9ce69def431647a56a6a2176022ba89e1e1643))
* **multi-tenant:** assign plans on the server after billing authority ([ee16a29](https://github.com/theory-cloud/TableTheory/commit/ee16a29ccb3d569a13acefbaaece2a9f9fc24cb9))
* **multi-tenant:** consume invitations atomically and stop skipping middleware ([c36ed6a](https://github.com/theory-cloud/TableTheory/commit/c36ed6a94a0300f9863db34f9a13172b883ea82a))
* **multi-tenant:** count API-key usage, meter reads and cap bandwidth ([9b8269e](https://github.com/theory-cloud/TableTheory/commit/9b8269ef7d451217997aa234ea1c04b0001f6cfb))
* **multi-tenant:** make identity a server-issued session, not a signature ([440fa33](https://github.com/theory-cloud/TableTheory/commit/440fa333f108cf66ec17df1555aae8f85ea2d00e))
* **multi-tenant:** refuse to bind the local server off loopback ([c81f437](https://github.com/theory-cloud/TableTheory/commit/c81f43771f932de16df082bf8bf4b7edfb887919))
* **multi-tenant:** scope the organization listing to the caller's memberships ([03620bf](https://github.com/theory-cloud/TableTheory/commit/03620bf48428cf29d1cac21f660e795858d659a1))
* **multi-tenant:** stop an administrator suspending the owner ([b65b230](https://github.com/theory-cloud/TableTheory/commit/b65b23054172f9cfec04d304b52f41889e11b61f))
* **release:** back-merge published 7.0.1 into staging ([3044e15](https://github.com/theory-cloud/TableTheory/commit/3044e155cc5b711302f37e74fd4d8cd947689e13))
* **release:** refuse an unowned subtree staging root ([f5c2e2a](https://github.com/theory-cloud/TableTheory/commit/f5c2e2a3cb85ee5788c4fe01c05e3dce3d05d44f))
* **releasestate:** order the version-binding test structs for fieldalignment ([acafbd4](https://github.com/theory-cloud/TableTheory/commit/acafbd41727fa70e84446ae0a4737f021392c125))
* **releasestate:** require the expected version on every transition ([701aa5a](https://github.com/theory-cloud/TableTheory/commit/701aa5a7e1fe15846ee917e89d879a1987bfb82f))
* **scripts:** correct the cleanup-safety runtime parity reference ([23680eb](https://github.com/theory-cloud/TableTheory/commit/23680ebcc3a171220b20063794cd7dbac30b5c95))
* **scripts:** keep shell cleanup inside its owned target ([8ff0b9b](https://github.com/theory-cloud/TableTheory/commit/8ff0b9bdc99a7e06c8de75f2446b82ad8506d445))
* **scripts:** prove delete ownership before any cleanup runs ([27ebe4a](https://github.com/theory-cloud/TableTheory/commit/27ebe4a345f22056f2288847cf5605f8c2f6d82a))
* **security:** consolidate dependency and Dependabot updates ([57a1813](https://github.com/theory-cloud/TableTheory/commit/57a1813464817404c099e395ee39eb47de96a632))
* **security:** govern the expiring aws-cdk-lib minimatch exception ([549fef8](https://github.com/theory-cloud/TableTheory/commit/549fef889004061e66de304aa021123ac57e9c66))
* **security:** move docs addressable to patched 2.10.0 ([#101](https://github.com/theory-cloud/TableTheory/issues/101)-[#114](https://github.com/theory-cloud/TableTheory/issues/114)) ([248391b](https://github.com/theory-cloud/TableTheory/commit/248391bb7c5e1d8d2c57ac89c0ef1f9f264ace76))
* **security:** release dependency and Dependabot updates ([2d46522](https://github.com/theory-cloud/TableTheory/commit/2d4652204f7a904db8b85880ed83278d3a51fb02))
* **tests:** retarget the local-server allowlist entry to its real line ([391163f](https://github.com/theory-cloud/TableTheory/commit/391163fd8018d558d0e8852904305628d3645418))
* **ts:** report a release-state binding error before the missing version ([595f858](https://github.com/theory-cloud/TableTheory/commit/595f858d66553286a56d42050eef119ec81b49f8))

## [7.0.1](https://github.com/theory-cloud/TableTheory/compare/v7.0.1-rc...v7.0.1) (2026-11-30)

Stable promotion of `v7.0.1-rc`.


## [7.0.1-rc](https://github.com/theory-cloud/TableTheory/compare/v7.0.0...v7.0.1-rc) (2026-11-29)


### Bug Fixes

* 7.0.1 cycle — subtree publish migration, UTC lifecycle timestamps ([#888](https://github.com/theory-cloud/TableTheory/issues/888)), batched transaction pre-reads ([#889](https://github.com/theory-cloud/TableTheory/issues/889)) ([3bb13c3](https://github.com/theory-cloud/TableTheory/commit/3bb13c3fdfae8880fd72580883f355a9c45aa622))
* **ci:** record the gates for the creation-time read fixes ([140544f](https://github.com/theory-cloud/TableTheory/commit/140544fe88f8d3f1f386584230f1618b7be4b4a7))
* **ci:** record the gates for the publish, lifecycle and transaction fixes ([d8098f9](https://github.com/theory-cloud/TableTheory/commit/d8098f96564b47e9b9075e5903f4c8555f3c4eb1))
* **ci:** record the Linux floor proofs for the publish, lifecycle and transaction fixes ([a58f914](https://github.com/theory-cloud/TableTheory/commit/a58f9145a636588be2e33b74e730bb7804a002da))
* **lifecycle:** write managed created_at and updated_at in UTC ([a79c992](https://github.com/theory-cloud/TableTheory/commit/a79c992951ff15c78b78b2bd11d3873515cb3a55))
* **publish:** point the subtree publish lane at the migrated KnowledgeTheory accounts ([c29fdd7](https://github.com/theory-cloud/TableTheory/commit/c29fdd797ed096d4eebdeb1c2949a8f3e7de8955))
* **release:** back-merge published 7.0.0 into staging ([df302bf](https://github.com/theory-cloud/TableTheory/commit/df302bf640bb6f9f4fa8b4c321d8c600f3a3f583))
* **release:** promote the subtree-publish pins and the creation-time read fixes to premain ([1f602d6](https://github.com/theory-cloud/TableTheory/commit/1f602d601cc49ca675b5f2d48be0c91b89a14ff3))
* **transaction:** cover a transaction's models from more than one table ([f7d9965](https://github.com/theory-cloud/TableTheory/commit/f7d996537430cdeb24f71ab63ad41abb4e0a1959))
* **transaction:** keep the creation-time read inside the lint budget ([a836b1a](https://github.com/theory-cloud/TableTheory/commit/a836b1a5685bbb5702e145825fedcb7f6f617f24))
* **transaction:** match a transaction's creation-time read by key value, and ask each key once ([874e100](https://github.com/theory-cloud/TableTheory/commit/874e100caba9d0fa966fe2e6836d18ee53be0566))
* **transaction:** read a transaction's creation-time pre-reads in one batch, inside the execute context ([1455af1](https://github.com/theory-cloud/TableTheory/commit/1455af14f86f52849ee94f6ac4e76caaf8a097b9))
* **ts:** settle a transaction's unprocessed-key retry wait on the caller's abort ([8119848](https://github.com/theory-cloud/TableTheory/commit/8119848d52d7d606022164bf8d4a599b0483237c))

## [7.0.0](https://github.com/theory-cloud/TableTheory/compare/v7.0.0-rc...v7.0.0) (2026-11-29)

Stable promotion of `v7.0.0-rc`.


## [7.0.0-rc](https://github.com/theory-cloud/TableTheory/compare/v6.6.0...v7.0.0-rc) (2026-11-29)


### ⚠ BREAKING CHANGES

* **runtime:** Go models with a `time.Time` field named `CreatedAt` or `UpdatedAt` that does not carry the timestamp tag no longer have that field managed. Add `theorydb:"created_at"` / `theorydb:"updated_at"` to opt in. Models that own the column change nothing and may drop the `RowCreatedAt` rename. See docs/migration/v7.md.

### Features

* **runtime:** close the TT-G1 framework gaps (opt-in timestamps, atomic increment, monotonic advance) ([#879](https://github.com/theory-cloud/TableTheory/issues/879)) ([96d8d61](https://github.com/theory-cloud/TableTheory/commit/96d8d6182d83f1a7f3eab75ac066c03d49c0208c))
* **runtime:** promote TT-G1 primitives, CI fixes and dependency bumps to premain ([2b5d7dd](https://github.com/theory-cloud/TableTheory/commit/2b5d7dd0854590aefbeab2dc7a2bd582f7441aff))


### Bug Fixes

* **ci:** classify review-event semantic-import runs from the PR base ([fa5a671](https://github.com/theory-cloud/TableTheory/commit/fa5a67150d480f2fc5cbec63a500664b443dfa5e))
* **ci:** classify review-event semantic-import runs from the PR base ([efb4f54](https://github.com/theory-cloud/TableTheory/commit/efb4f54c076b691137df47da3ebd9393fc713ec8))
* **ci:** decide the security gate's entry point on real paths, and release hygiene on the base branch ([ccf0903](https://github.com/theory-cloud/TableTheory/commit/ccf0903daab4f29a990aafdf92723bc7ef99b174))
* **ci:** make release hygiene a no-op off the release bases ([b8ca635](https://github.com/theory-cloud/TableTheory/commit/b8ca635655583a3870a805bc26e9ebe6b747d877))
* **ci:** record the rubric and builds gates for the review-event fix ([75882c4](https://github.com/theory-cloud/TableTheory/commit/75882c42fc97c9973ce501c70b76ef71ad861bc7))
* **ci:** record the rubric gate for the CI gate fixes ([f18f9a7](https://github.com/theory-cloud/TableTheory/commit/f18f9a76d48a5a90860c7512a73db94575106bab))
* **ci:** resolve the Lambda-runtime gate's entry point on real paths ([795b299](https://github.com/theory-cloud/TableTheory/commit/795b2991618475ecb3e77011c7218c5f4d9ba10c))
* **deps:** bump pyyaml from 6.0.3 to 6.0.4 in the python lambda example ([4a6f424](https://github.com/theory-cloud/TableTheory/commit/4a6f424ab1a0552638dc401d23288b84816a6198))
* **deps:** bump the github-actions group ([a8c5ddc](https://github.com/theory-cloud/TableTheory/commit/a8c5ddc0be3e580aa91225a79c365436044cbf99))
* **deps:** consolidate the open dependabot bumps ([#877](https://github.com/theory-cloud/TableTheory/issues/877), [#872](https://github.com/theory-cloud/TableTheory/issues/872)) ([41e4722](https://github.com/theory-cloud/TableTheory/commit/41e4722da3113cc39cdff15f7c3bf674d73f838a))
* **deps:** re-collect the evidence records the dependency bumps reach ([1750260](https://github.com/theory-cloud/TableTheory/commit/17502602d321874717131e03bd01d6633db962e0))
* **deps:** record the rubric gate for the dependency bumps ([ba06b89](https://github.com/theory-cloud/TableTheory/commit/ba06b89b4acec0f7dd5a449f5793e7faad1ff5be))
* **release:** back-merge published 6.6.0 into staging ([093e64b](https://github.com/theory-cloud/TableTheory/commit/093e64b6cdef6dfa3b3d0d879ac2169beca23d8c))

## [6.6.0](https://github.com/theory-cloud/TableTheory/compare/v6.6.0-rc...v6.6.0) (2026-11-26)

Stable promotion of `v6.6.0-rc`.


## [6.6.0-rc](https://github.com/theory-cloud/TableTheory/compare/v6.5.3...v6.6.0-rc) (2026-11-26)


### Features

* **runtimes:** promote Node 26 and Python 3.15 support to premain ([53c6f4a](https://github.com/theory-cloud/TableTheory/commit/53c6f4aefe772f32faae0dd012770f4332612b4d))
* **runtimes:** support Node 26 and Python 3.15, deprecate Node 22 ([817fd75](https://github.com/theory-cloud/TableTheory/commit/817fd7558ec76a3cda1d35f829337f0817775521))
* **runtimes:** support Node 26 and Python 3.15, deprecate Node 22 ([358200a](https://github.com/theory-cloud/TableTheory/commit/358200ab023ce688245cc9ab9c32f88827044f04))


### Bug Fixes

* **release:** back-merge published 6.5.3 into staging ([637bd68](https://github.com/theory-cloud/TableTheory/commit/637bd6804cb66c256a7ebeeb1fbb83759f8a0279))

## [6.5.3](https://github.com/theory-cloud/TableTheory/compare/v6.5.3-rc...v6.5.3) (2026-11-24)

Stable promotion of `v6.5.3-rc`.


## [6.5.3-rc](https://github.com/theory-cloud/TableTheory/compare/v6.5.2...v6.5.3-rc) (2026-11-24)


### Bug Fixes

* **deps:** consolidate open dependabot bumps ([#855](https://github.com/theory-cloud/TableTheory/issues/855), [#856](https://github.com/theory-cloud/TableTheory/issues/856), [#857](https://github.com/theory-cloud/TableTheory/issues/857), [#858](https://github.com/theory-cloud/TableTheory/issues/858), [#859](https://github.com/theory-cloud/TableTheory/issues/859), [#860](https://github.com/theory-cloud/TableTheory/issues/860), [#862](https://github.com/theory-cloud/TableTheory/issues/862), [#863](https://github.com/theory-cloud/TableTheory/issues/863), [#864](https://github.com/theory-cloud/TableTheory/issues/864)) ([e92ba2f](https://github.com/theory-cloud/TableTheory/commit/e92ba2f9d5c22c4c3c4992e29164e6596a7b01c8))
* **deps:** consolidate open dependabot bumps into one change ([410ef5e](https://github.com/theory-cloud/TableTheory/commit/410ef5ee2c7f89faff495ac57932b7cbf1644090))
* **deps:** promote the dependency consolidation to premain ([d11e8f8](https://github.com/theory-cloud/TableTheory/commit/d11e8f8cbc20ab64c6a46bad894c0a0fc268f23a))
* **release:** back-merge published 6.5.2 into staging ([9f89f99](https://github.com/theory-cloud/TableTheory/commit/9f89f9994c95d01def59ff593957c19dea2258d7))

## [6.5.2](https://github.com/theory-cloud/TableTheory/compare/v6.5.2-rc.1...v6.5.2) (2026-11-21)

Stable promotion of `v6.5.2-rc.1`.


## [6.5.2-rc.1](https://github.com/theory-cloud/TableTheory/compare/v6.5.2-rc...v6.5.2-rc.1) (2026-11-21)


### Bug Fixes

* **release:** promote the review-event correction to premain ([e7063cf](https://github.com/theory-cloud/TableTheory/commit/e7063cfd67d4302a461da0f29e82d5256b905ca0))
* **release:** resolve release-cycle branch from the pull request ([a150315](https://github.com/theory-cloud/TableTheory/commit/a150315b86d82a2b793531f794f1250a9287e92d))
* **release:** resolve release-cycle branch from the pull request ([43dd80a](https://github.com/theory-cloud/TableTheory/commit/43dd80a88ec210ff05a2275a9246c3125d8d3a5e))
* **release:** scope verified PR refs to the cycle classifier ([884ee7d](https://github.com/theory-cloud/TableTheory/commit/884ee7dbdd664d681a8a7af65a4769796790d0d5))

## [6.5.2-rc](https://github.com/theory-cloud/TableTheory/compare/v6.5.1...v6.5.2-rc) (2026-11-21)


### Bug Fixes

* **deps:** adopt aws-cdk-lib 2.278.0 and retire minimatch exception ([5674d9b](https://github.com/theory-cloud/TableTheory/commit/5674d9bc420d5f30260299cb5ee45a1387582868))
* **deps:** adopt aws-cdk-lib 2.278.0 and retire the minimatch exception ([45dc614](https://github.com/theory-cloud/TableTheory/commit/45dc614cf6a9c919a4468b7ad967d88eca44f98b))
* **release:** back-merge v6.5.1 into staging ([58bf3d3](https://github.com/theory-cloud/TableTheory/commit/58bf3d3a44350b2cdda13911172aef2028447e8b))
* **release:** gate release PRs from the code-owner review event ([cbc1772](https://github.com/theory-cloud/TableTheory/commit/cbc17729530e31e512a842bc5a1ded9a295aa1bf))
* **release:** gate release PRs from the code-owner review event ([a7bbe75](https://github.com/theory-cloud/TableTheory/commit/a7bbe757de5d420074af03a03bc2fc999dd4ee12))
* **release:** promote staging to premain for the fixed CDK dependency ([41da80b](https://github.com/theory-cloud/TableTheory/commit/41da80bc7d69cc293ac4d701a2adecd1af79ab2f))

## [6.5.1](https://github.com/theory-cloud/TableTheory/compare/v6.5.1-rc...v6.5.1) (2026-11-17)

Stable promotion of `v6.5.1-rc`.


## [6.5.1-rc](https://github.com/theory-cloud/TableTheory/compare/v6.5.0...v6.5.1-rc) (2026-11-17)


### Bug Fixes

* **evidence:** stop binding release history as a product input ([befb3c9](https://github.com/theory-cloud/TableTheory/commit/befb3c93cb4f87125b4821e371b7d4f92e31685f))
* **release:** attach the required release check to generated release pull requests ([8d6908d](https://github.com/theory-cloud/TableTheory/commit/8d6908d44582d14baec68a28fd0e8b6deb33a2a0))
* **release:** dispatch release hygiene for generated release pull requests ([22911f9](https://github.com/theory-cloud/TableTheory/commit/22911f915e55ef173cb76cc1b3a75db5af26a4a6))
* **release:** guard every generated release PR against a missing check path ([1c49486](https://github.com/theory-cloud/TableTheory/commit/1c494866c930a87a9de27e6cb01531428e6bd0c3))
* **release:** keep the release-intent pin on the resolved release context ([189b81c](https://github.com/theory-cloud/TableTheory/commit/189b81c6cbb68119ed5787fc064c5a7f4112a7ed))
* **release:** promote staging to premain (self-dispatched release checks, back-merge evidence) ([9c3ad29](https://github.com/theory-cloud/TableTheory/commit/9c3ad29529d97b5fc89a04aeb695950b8d74dfa2))
* **release:** remove the release-please token fallback from every release workflow ([0e19224](https://github.com/theory-cloud/TableTheory/commit/0e1922425e51da6317882688b09368c9d2420ac1))

## [6.5.0](https://github.com/theory-cloud/TableTheory/compare/v6.5.0-rc...v6.5.0) (2026-11-16)

Stable promotion of `v6.5.0-rc`.


## [6.5.0-rc](https://github.com/theory-cloud/TableTheory/compare/v6.4.1...v6.5.0-rc) (2026-11-16)


### Features

* **ci:** verify a local evidence record instead of running gates ([bce4754](https://github.com/theory-cloud/TableTheory/commit/bce47548c1d05346f95fcd2a60f1ae164a6b183f))
* **ci:** verify a local evidence record on the staging pull request ([f72fc66](https://github.com/theory-cloud/TableTheory/commit/f72fc66709c945190dc91dca38d1969326e7bdc8))


### Bug Fixes

* **deps:** bump the root AWS SDK for Go v2 graph ([2f18891](https://github.com/theory-cloud/TableTheory/commit/2f18891129e0f89c7c2c62a389de66bd68d306a9))
* **evidence:** pin DynamoDB Local by digest everywhere it starts ([053e6c6](https://github.com/theory-cloud/TableTheory/commit/053e6c6ff31c1930c35ba3fce0e692e583a68b2b))
* **rubric:** bind the tracked executable bit, not host-local file modes ([a0ef207](https://github.com/theory-cloud/TableTheory/commit/a0ef20789f3dbc264bf35a60fc7f247bf4bac49d))
* **rubric:** verify every coverage record the tree can produce ([32260b9](https://github.com/theory-cloud/TableTheory/commit/32260b9481095da3545e03f595413e8fa2b4b655))

## [6.4.1](https://github.com/theory-cloud/TableTheory/compare/v6.4.1-rc...v6.4.1) (2026-11-11)

Stable promotion of `v6.4.1-rc`.


## [6.4.1-rc](https://github.com/theory-cloud/TableTheory/compare/v6.4.0...v6.4.1-rc) (2026-11-11)


### Bug Fixes

* **build:** bump the Go toolchain pin to 1.27.4 ([0742b68](https://github.com/theory-cloud/TableTheory/commit/0742b6850b7655bfdbe5d222883153dc695e9c69))
* **docs:** correct the Go toolchain prerequisite to go1.27.4 ([#813](https://github.com/theory-cloud/TableTheory/issues/813)) ([c0f84d8](https://github.com/theory-cloud/TableTheory/commit/c0f84d811ce32f1212f67f1d3b49ee8dee3954b8))

## [6.4.0](https://github.com/theory-cloud/TableTheory/compare/v6.4.0-rc.1...v6.4.0) (2026-11-10)

Stable promotion of `v6.4.0-rc.1`.


## [6.4.0-rc.1](https://github.com/theory-cloud/TableTheory/compare/v6.3.0...v6.4.0-rc.1) (2026-11-10)


### Bug Fixes

* **release:** cut the 6.4.0 RC for the dependency refresh ([fd7b06a](https://github.com/theory-cloud/TableTheory/commit/fd7b06a53a07596b51d3bba15472b1784c40dcdb))

## [6.3.0](https://github.com/theory-cloud/TableTheory/compare/v6.3.0-rc...v6.3.0) (2026-11-06)

Stable promotion of `v6.3.0-rc`.


## [6.3.0-rc](https://github.com/theory-cloud/TableTheory/compare/v6.2.0...v6.3.0-rc) (2026-11-06)


### Features

* **examples-local:** deliver real stream and S3 events ([169e91c](https://github.com/theory-cloud/TableTheory/commit/169e91c32775b3de8f0b4ea9239e36ffd17e4266))
* **examples-local:** deliver real stream and S3 events ([98c2120](https://github.com/theory-cloud/TableTheory/commit/98c21201501711474f4183962087ede848215172))


### Bug Fixes

* **examples:** close CodeQL alert 14 and absorb dependabot [#788](https://github.com/theory-cloud/TableTheory/issues/788)/[#790](https://github.com/theory-cloud/TableTheory/issues/790) ([07dadbf](https://github.com/theory-cloud/TableTheory/commit/07dadbf26eaf613bf4be42f917408c8afb28ecd3))
* **examples:** sanitize reconcile failure log (CodeQL alert 14) ([8de1a69](https://github.com/theory-cloud/TableTheory/commit/8de1a6919dbc8b781678baf13c356b8657bc6a9c))

## [6.2.0](https://github.com/theory-cloud/TableTheory/compare/v6.2.0-rc...v6.2.0) (2026-11-02)

Stable promotion of `v6.2.0-rc`.


## [6.2.0-rc](https://github.com/theory-cloud/TableTheory/compare/v6.1.1...v6.2.0-rc) (2026-11-02)


### Features

* **examples-local:** print named gaps and surface the harness ([e0aa7b2](https://github.com/theory-cloud/TableTheory/commit/e0aa7b2875c511679a00a7e667e75e81108da724))
* **examples-local:** print named gaps in the summary ([03d6164](https://github.com/theory-cloud/TableTheory/commit/03d61649f0a4ca44968df8ccd4c6aefd0b5ed32d))
* **examples-local:** run Lambda handlers through the runtime interface ([cd08613](https://github.com/theory-cloud/TableTheory/commit/cd08613013c9d67a8c92c1150ff26de1f4a58aca))
* **examples-local:** run the T4b blog and cdk-multilang handlers locally ([1195f78](https://github.com/theory-cloud/TableTheory/commit/1195f78b5b4b5fde00865780bd3ad0f6a3fccdfa))
* **examples-local:** wire the T4b blog and cdk-multilang rows ([3294ff8](https://github.com/theory-cloud/TableTheory/commit/3294ff84f35f55c75082ae339ce3db7c8bf09335))
* **examples:** add the local DynamoDB profile and harness ([3689b41](https://github.com/theory-cloud/TableTheory/commit/3689b416817f6124be94003594412cd7f2606094))
* **examples:** classify optimization and testing as library demos ([c690346](https://github.com/theory-cloud/TableTheory/commit/c69034604376f7cabac8ba62c777a1a06bb01f35))
* **examples:** drive the loose example files on DynamoDB Local ([8f412cf](https://github.com/theory-cloud/TableTheory/commit/8f412cfa55e3cf73af80e5c51178ea779b525755))
* **examples:** drive typed-go against DynamoDB Local ([7d5a75d](https://github.com/theory-cloud/TableTheory/commit/7d5a75de1c620d4ded469238a42a4083700d3366))
* **examples:** give initialization a real local operation ([8f50640](https://github.com/theory-cloud/TableTheory/commit/8f50640586d18668e1422a33bfc9c4b774961adc))
* **examples:** isolate local runs and add the emulator profile ([7c47ea8](https://github.com/theory-cloud/TableTheory/commit/7c47ea8e2f8fe123252829be94d35b5ba86f2696))
* **examples:** local DynamoDB profile, harness and CI (LOCAL-T1) ([e8c9989](https://github.com/theory-cloud/TableTheory/commit/e8c99896c498bbd70c1be9f964c05d9e2973f7ab))
* **examples:** local T3 emulator profile and encryption examples ([0b5c300](https://github.com/theory-cloud/TableTheory/commit/0b5c300d95c7643d84b22550cf667b23544b31f7))
* **examples:** run basic CLIs from scripted transcripts on DynamoDB Local ([736a4b7](https://github.com/theory-cloud/TableTheory/commit/736a4b747df983a6869dbb44b103bb42e939594d))
* **examples:** run release-state transactions on DynamoDB Local ([598a11d](https://github.com/theory-cloud/TableTheory/commit/598a11d554fc47519b298cf8405060b3513fb9c6))
* **examples:** run the encryption example on the local KMS emulator ([39f92db](https://github.com/theory-cloud/TableTheory/commit/39f92db735e2dc96641c44317ab52adc3e480650))
* **examples:** run the Python GSI query on DynamoDB Local ([be61fb7](https://github.com/theory-cloud/TableTheory/commit/be61fb7b5fc5654d636428668b1a70c730b6a019))
* **examples:** run the T2 examples on DynamoDB Local ([bc9b5f0](https://github.com/theory-cloud/TableTheory/commit/bc9b5f07ddc93708d2bb4859cdbafecafff72a7b))
* **schema:** expose ErrTTLAttributeMismatch for TTL conflicts ([cda7a14](https://github.com/theory-cloud/TableTheory/commit/cda7a14c6c98c492e039c93f4667f4921b84448d))


### Bug Fixes

* **ci:** harden publish refs and runtime scanners ([ffb2903](https://github.com/theory-cloud/TableTheory/commit/ffb2903c30f09104a26f6b0b3d9c394db2620af2))
* **ci:** parse Lambda runtime declarations structurally ([381a1e5](https://github.com/theory-cloud/TableTheory/commit/381a1e5fd5f3289641eda6321371bf01047f31b8))
* **ci:** parse runtime sources with the TypeScript compiler ([7743953](https://github.com/theory-cloud/TableTheory/commit/7743953817a26b90c3a0a6b246ef529609c04799))
* **ci:** provision pinned scanner dependencies before SEC-2 ([77b4f5c](https://github.com/theory-cloud/TableTheory/commit/77b4f5c0d5d99d69dc1bcf58a28c7a7b6cee9be2))
* **ci:** require protected branches for publishing ([29d2481](https://github.com/theory-cloud/TableTheory/commit/29d2481b3c72c386e466b1e21476e6ccad9c7ee6))
* **client:** bind number mode to typed results ([c9f6b5c](https://github.com/theory-cloud/TableTheory/commit/c9f6b5c987cf3b2901f229ad2689f475707859b2))
* **client:** compose conditions without cascading renames ([9f334b9](https://github.com/theory-cloud/TableTheory/commit/9f334b94e7fc7349dc077965babb58e74ce6c6fc))
* **client:** inherit item-image redaction ([4266507](https://github.com/theory-cloud/TableTheory/commit/426650784e54204c1333218ac4a640520419974f))
* **deps:** adopt aws-cdk-lib 2.274.0 with compatible aws-cdk CLI 2.1146.1 ([606190d](https://github.com/theory-cloud/TableTheory/commit/606190db9b063be299dfc73fb47f717e49d5e1fb))
* **deps:** adopt aws-cdk-lib 2.274.0 with compatible CLI 2.1146.1 ([5b56d01](https://github.com/theory-cloud/TableTheory/commit/5b56d01357a8af22f20524be90daf5af66894352))
* **deps:** bump AWS SDK npm graphs and typescript-eslint ([42ed839](https://github.com/theory-cloud/TableTheory/commit/42ed8391679a3a506133a137a02800154e99ba02))
* **deps:** bump npm AWS SDK clients across three surfaces ([467d757](https://github.com/theory-cloud/TableTheory/commit/467d757eea926f2883e4fea40cb715d20f63ea72))
* **deps:** consolidate AWS SDK Go graph across six modules ([ad1dfd4](https://github.com/theory-cloud/TableTheory/commit/ad1dfd4d52f096dcd2bea3419e499a18ccff4fa0))
* **deps:** consolidate Dependabot dependency and action updates ([8f33b31](https://github.com/theory-cloud/TableTheory/commit/8f33b31ffbd1982614f6dc8d54a6c6329141594c))
* **deps:** force the ts dev toolchain onto minimatch 11.0.1 ([c9c38c5](https://github.com/theory-cloud/TableTheory/commit/c9c38c50967e344c7debc0ca87ef1275aee4e05f))
* **deps:** post-merge Dependabot currency consolidation, wave 1 ([f7001b1](https://github.com/theory-cloud/TableTheory/commit/f7001b117d722d69a9685cbf28b3545f30715c21))
* **deps:** update CodeQL and setup-* action pins ([ba73d6f](https://github.com/theory-cloud/TableTheory/commit/ba73d6fed6aee55fc87416f09af177bd96c59bd4))
* **deps:** update CodeQL and setup-ruby action pins ([581ea8a](https://github.com/theory-cloud/TableTheory/commit/581ea8aa5eff26f7b1078aefda359f7b9c9af51b))
* **dms:** preserve JSON string mode in codegen ([62be33a](https://github.com/theory-cloud/TableTheory/commit/62be33a58cd085c06a11645c2529cf191bc5ea88))
* **encryption:** reject malformed envelope nonces ([9147952](https://github.com/theory-cloud/TableTheory/commit/9147952ac911d298bdd81f45423c5cbb497be8f0))
* **examples/blog:** make the blog example locally runnable ([e948d62](https://github.com/theory-cloud/TableTheory/commit/e948d62d1079326155c9e00e4ea19bfecbf939cf))
* **examples/blog:** require secure SMTP delivery ([bde2d3c](https://github.com/theory-cloud/TableTheory/commit/bde2d3c50f9f1b41af4f15a8e2f5ad60db619ef4))
* **examples/blog:** strip the root-comment sentinel from write responses ([38e2373](https://github.com/theory-cloud/TableTheory/commit/38e2373a1a9fab52f8621e52d2ff1b9ce59cf1c7))
* **examples/cdk-multilang:** run the deployed handlers locally ([87c7dca](https://github.com/theory-cloud/TableTheory/commit/87c7dcaf447eeed18436b4ec43a40c53619fe62b))
* **examples/multi-tenant:** enforce active principals and API-key identity ([cdd8581](https://github.com/theory-cloud/TableTheory/commit/cdd858102995103c148b8ae70f70e6645c2d0854))
* **examples/multi-tenant:** fail the route matrix without DynamoDB Local ([0898d42](https://github.com/theory-cloud/TableTheory/commit/0898d42a93dfd33ec48849703cae2184e0014285))
* **examples/multi-tenant:** make the local entrypoint harness-ready ([86e69ee](https://github.com/theory-cloud/TableTheory/commit/86e69eefc918bfa48fe1c5d9a038d440ab6e1f68))
* **examples/multi-tenant:** preserve API-key verification state ([97e3ea3](https://github.com/theory-cloud/TableTheory/commit/97e3ea333044ddd72750366f0c57e826e1b8a741))
* **examples/multi-tenant:** propagate API-key identity ([e9cf2f4](https://github.com/theory-cloud/TableTheory/commit/e9cf2f46d5e9d7e5d7ed30f93dc25e329bcc3e3d))
* **examples/multi-tenant:** require active authorized principals ([cd4daf6](https://github.com/theory-cloud/TableTheory/commit/cd4daf639ed537f5b8eb2cb49e651c2033411234))
* **examples/payment:** account for payment rate limits atomically ([f55512c](https://github.com/theory-cloud/TableTheory/commit/f55512c2bbb13008e1d8cc24b5537e9fdd28b265))
* **examples/payment:** enforce merchant payment policy ([307407d](https://github.com/theory-cloud/TableTheory/commit/307407dea5ce1df5265f8b1c5fcaced8eede226f))
* **examples/payment:** harden webhook destinations and idempotency ([9d78572](https://github.com/theory-cloud/TableTheory/commit/9d785725408cf2bc27424928d936420f115db0a3))
* **examples/payment:** keep rate-limit refusals generic ([e39fae7](https://github.com/theory-cloud/TableTheory/commit/e39fae792aefd622300cb7cdbe2ba135ea86513b))
* **examples/payment:** reject NAT64 webhook destinations ([633cff8](https://github.com/theory-cloud/TableTheory/commit/633cff8949200cb3e57341011e8d15fcd9065276))
* **examples/payment:** validate webhook destinations ([a3b6535](https://github.com/theory-cloud/TableTheory/commit/a3b653587a9503f16fc32e8d7078b1b8d5a23f27))
* **examples:** classify shell runners under ts/examples and py/examples ([e8afd95](https://github.com/theory-cloud/TableTheory/commit/e8afd9538f885679428d0ac57a547ef2b715e1ef))
* **examples:** clear proxy variables from the harness environment ([acdf2f1](https://github.com/theory-cloud/TableTheory/commit/acdf2f1ae28de623ac35a7ed3467fff6ad0e8663))
* **examples:** digest-pin the Lambda runtime images ([089f15b](https://github.com/theory-cloud/TableTheory/commit/089f15bc61277dd54a57126bbb608ec3b2eb4a4f))
* **examples:** discover every runtime entrypoint under examples ([733403e](https://github.com/theory-cloud/TableTheory/commit/733403e76a0412c81cb74ce4dcc238507abddaed))
* **examples:** document the SIGKILL race and unify unittest imports ([0a0b4dc](https://github.com/theory-cloud/TableTheory/commit/0a0b4dcac70c3bf64238aefa243f7628b0b45872))
* **examples:** enforce payment policy and secure delivery ([40b3499](https://github.com/theory-cloud/TableTheory/commit/40b34991e11f43797cb7f12365da9774063d94a7))
* **examples:** install the cdk-multilang toolchain before its row ([c4062c3](https://github.com/theory-cloud/TableTheory/commit/c4062c3f7a9a6b92fcd621665c1227297ded6a41))
* **examples:** keep decrypted secrets out of local example logs ([aa0f543](https://github.com/theory-cloud/TableTheory/commit/aa0f543b5f42746005fcfa035196b22ac6649feb))
* **examples:** make the lambda and payment handlers locally runnable ([d704730](https://github.com/theory-cloud/TableTheory/commit/d704730b5e3cea713a2c5cd003f29b7bb1b42a97))
* **examples:** reject manifest rows that do not name a tree file ([7013ed1](https://github.com/theory-cloud/TableTheory/commit/7013ed1246905efbe8d350a752b3e7d89a9f6ad0))
* **make:** point lambda-test and lambda-bench at the real tests ([1c3fbe3](https://github.com/theory-cloud/TableTheory/commit/1c3fbe303ec2e5cfb148dc4223f451cafe637692))
* **marshal:** share the lifecycle clock with the item preflight ([8ddf979](https://github.com/theory-cloud/TableTheory/commit/8ddf979d1980aae58573f82b1ffc42d4e490931c))
* **preflight:** pin the Python lifecycle clock ([4bc4f77](https://github.com/theory-cloud/TableTheory/commit/4bc4f77f8b73bf1495a425a60905ad491a70379d))
* **preflight:** require the writer clock for lifecycle models ([f389f7e](https://github.com/theory-cloud/TableTheory/commit/f389f7ea43068e7450a56cdd5fa80ffed5ccbc10))
* **protection:** bound timed-out request cleanup ([b103906](https://github.com/theory-cloud/TableTheory/commit/b103906972a7ddbcf6286b993fed22ce4306815d))
* **py:** bound hostile DMS YAML ([4b54637](https://github.com/theory-cloud/TableTheory/commit/4b546370bd3e104da8627711e875ce8337efd157))
* **py:** preserve exact release-state binding identity ([66e423a](https://github.com/theory-cloud/TableTheory/commit/66e423a437269ca79cd0e7da0257e1349819464d))
* **py:** rebind migrated encrypted attributes ([751c226](https://github.com/theory-cloud/TableTheory/commit/751c226aa69b44196c87f091c8f05b591d0de7d4))
* **py:** stop ensure_table from touching TTL on existing tables ([c116ad7](https://github.com/theory-cloud/TableTheory/commit/c116ad74ddfb23bd052336b38c76507d770ae6e5))
* **query:** preserve constructor cancellation ([28b158c](https://github.com/theory-cloud/TableTheory/commit/28b158c656245061f35b217348b5df85e910409d))
* **releasestate:** compare bindings by exact identity ([96f2909](https://github.com/theory-cloud/TableTheory/commit/96f2909b7aa5b39594b4a7dcc8a7c9035814c976))
* **releasestate:** compare canonical client identity ([ec2cc98](https://github.com/theory-cloud/TableTheory/commit/ec2cc98649ccf5f23ea831424eeb5d5d382b9786))
* **releasestate:** guard exact binding comparison edges ([9a7b1fe](https://github.com/theory-cloud/TableTheory/commit/9a7b1fea41ee1f57183eac2dfb530ebfa8defc4e))
* **releasestate:** preserve exact binding identity ([3f542d4](https://github.com/theory-cloud/TableTheory/commit/3f542d4ae573c5c206ed84f5269ec5f74800cf9d))
* **runtime:** bound request cleanup and preserve security context ([af95dfa](https://github.com/theory-cloud/TableTheory/commit/af95dfab260485f61526cb28c0912d210711d906))
* **runtime:** keep operational client in Python scan workers ([b8ea02f](https://github.com/theory-cloud/TableTheory/commit/b8ea02fe75dc797408977119d9afbb899e173cbf))
* **runtime:** resolve TableTheory security extended M4 typed, preflight and contract defects ([43e5817](https://github.com/theory-cloud/TableTheory/commit/43e581772c9876b36ebe97c31de23a1cc2741e8a))
* **schema:** make CreateTable idempotent for existing TTL tables ([faad159](https://github.com/theory-cloud/TableTheory/commit/faad159957c9a18e64a176ed7fe411b274061ec8))
* **schema:** make TTL sync idempotent on repeated CreateTable ([402725a](https://github.com/theory-cloud/TableTheory/commit/402725ab4ff320ffae721266dc7299a8ae3d9ebf))
* **schema:** rebind migrated encrypted attributes ([7658a23](https://github.com/theory-cloud/TableTheory/commit/7658a236b56bcec92e975b6ccff1406843c4e2d6))
* **schema:** restore single-step Unwrap on the TTL conflict error ([6398cf2](https://github.com/theory-cloud/TableTheory/commit/6398cf221778d09d073a0e8e349bc2c264623c54))
* **security:** clear GHSA-g3hv-75wg-m249 (minimatch &lt; 11.0.1) in SEC-2 ([4ba9273](https://github.com/theory-cloud/TableTheory/commit/4ba9273b1ec46090fcc7f2bd2b7677b4a8465a22))
* **security:** govern the AWS-bundled minimatch SEC-2 exception ([63f6c5e](https://github.com/theory-cloud/TableTheory/commit/63f6c5e016577e21eb5249166e2ffdb003b72787))
* **testing:** keep fakedb TTL updates permissive by default ([e00c99a](https://github.com/theory-cloud/TableTheory/commit/e00c99a25dc63158e9eded86928b26e10f87a6f2))
* **tests:** honour DYNAMODB_ENDPOINT in DynamoDB-backed suites ([28732e7](https://github.com/theory-cloud/TableTheory/commit/28732e745a01fdea4d994f5f0d1542f70bf5fc31))
* **tests:** resolve detached-work bindings by scope ([370787d](https://github.com/theory-cloud/TableTheory/commit/370787d66550f35094a40af8c424bfb109b2b111))
* **ts,py:** match Go TTL provisioning in ensureTable ([456db08](https://github.com/theory-cloud/TableTheory/commit/456db08594cf55ca8455dd93c9c94c273da039de))
* **ts:** preserve exact release-state binding numbers ([7ca8b46](https://github.com/theory-cloud/TableTheory/commit/7ca8b46411579053810a21ca36cb166ff5eaaa70))
* **ts:** rebind migrated encrypted attributes ([8ff6123](https://github.com/theory-cloud/TableTheory/commit/8ff61235f9b05835189be1c1164522c7a55593f1))
* **ts:** reject conflicting JSON string mode ([3267893](https://github.com/theory-cloud/TableTheory/commit/3267893b17f19d9b27f2fb429f3a1244efa462ae))
* **ts:** stop ensureTable from touching TTL on existing tables ([4c2a222](https://github.com/theory-cloud/TableTheory/commit/4c2a22270556f854e33ae6174c1176dfdac7a691))

## [6.1.1](https://github.com/theory-cloud/TableTheory/compare/v6.1.1-rc...v6.1.1) (2026-10-21)

Stable promotion of `v6.1.1-rc`.


## [6.1.1-rc](https://github.com/theory-cloud/TableTheory/compare/v6.1.0...v6.1.1-rc) (2026-10-21)


### Bug Fixes

* **deps:** bump certifi to 2026.10.19 in publish tooling lock ([a72201f](https://github.com/theory-cloud/TableTheory/commit/a72201fd7e499eb99e6be309b918a88aefc34887))
* **deps:** bump certifi to 2026.10.19 in publish tooling lock ([91ceabb](https://github.com/theory-cloud/TableTheory/commit/91ceabb472a928f54919c9b073ef09ce0f203cbe))
* **examples/blog:** flatten CRLF in untrusted email fields ([fac264e](https://github.com/theory-cloud/TableTheory/commit/fac264e0ac3862353bbbf51578f5c854fe144a4a))
* **examples/blog:** flatten CRLF in untrusted email fields ([7495924](https://github.com/theory-cloud/TableTheory/commit/74959249fb711eaf937039118e46f2c8cefd17b1))
* **go:** move every module to Go 1.27.3 ([2865c9d](https://github.com/theory-cloud/TableTheory/commit/2865c9deafc5151de30bc40c79a4e4f23539efdc))
* **go:** move every module to Go 1.27.3 ([3088a34](https://github.com/theory-cloud/TableTheory/commit/3088a34331a6b9badf35b8737d47d65d90c5f53f))
* **lambda:** deploy on provided.al2023 and judge templates in the gate ([c6464de](https://github.com/theory-cloud/TableTheory/commit/c6464dec6aff1e02bac782efb7af35e8f5b60e89))

## [6.1.0](https://github.com/theory-cloud/TableTheory/compare/v6.1.0-rc...v6.1.0) (2026-10-18)

Stable promotion of `v6.1.0-rc`.


## [6.1.0-rc](https://github.com/theory-cloud/TableTheory/compare/v6.0.0...v6.1.0-rc) (2026-10-18)


### Features

* **ts:** add an explicit discriminator for S-typed JSON fields ([e6b2e05](https://github.com/theory-cloud/TableTheory/commit/e6b2e05d32fc43db758ffc672a6ae73520bff1a1))
* **ts:** let model-shaped transaction updates advance versions ([61a9b0a](https://github.com/theory-cloud/TableTheory/commit/61a9b0a0908dcc682158b29ba91e8af59f4402e0))


### Bug Fixes

* **blog:** build the Lambda bootstrap artifacts ([2a05d2d](https://github.com/theory-cloud/TableTheory/commit/2a05d2d92fc69c14a8b944b6cb87f38c7f003f4d))
* **blog:** declare and handle the REQUEST authorizer contract ([5ddd16d](https://github.com/theory-cloud/TableTheory/commit/5ddd16da44e521266e64e3ced055f753b359dbab))
* **blog:** declare the REQUEST authorizer in the API auth block ([1552641](https://github.com/theory-cloud/TableTheory/commit/1552641c6a809854dbaef0edd0e0905169158dbc))
* **blog:** synthesize the SAM API with a valid authorizer identity ([cffd30d](https://github.com/theory-cloud/TableTheory/commit/cffd30dd6eecc8f91a1582193376b4ccbd68f3db))
* **ci:** gate release workflows to their release branches ([cc2a65c](https://github.com/theory-cloud/TableTheory/commit/cc2a65c8cb6624f023b4437390ea5c5ff464c107))
* **ci:** reject Pages dispatch from non-publication refs ([0bcedb0](https://github.com/theory-cloud/TableTheory/commit/0bcedb045fedf3d157d981a10d352e448cd04a47))
* **contract:** accept the encryption context in the Py runner ([c2b38f9](https://github.com/theory-cloud/TableTheory/commit/c2b38f9e7d1e5be644b1dd15d9d1fa1d001bbe66))
* **encryption:** bind new envelopes to the record identity ([68d2c45](https://github.com/theory-cloud/TableTheory/commit/68d2c45b7f2f63029487c0ed5951425fb0cbb2a7))
* **encryption:** bind v2 envelopes unambiguously in AAD and KMS ([81138de](https://github.com/theory-cloud/TableTheory/commit/81138de9b32c0e8ec259592a08d9d7de158d7438))
* **examples/blog:** authorize from authorizer context, not caller headers ([07834cd](https://github.com/theory-cloud/TableTheory/commit/07834cdb471993040301578db0e84a33e34a7e96))
* **examples/blog:** keep drafts and commenter PII off public routes ([9918e00](https://github.com/theory-cloud/TableTheory/commit/9918e00b9749fecddb96f47789a95232895669bd))
* **examples/cdk-multilang:** require IAM on demo function URLs ([7ac30d0](https://github.com/theory-cloud/TableTheory/commit/7ac30d049f04c56430ffee87f3c7bced4c3b7f99))
* **examples/multi-tenant:** enforce organization roles and project access ([6de4f65](https://github.com/theory-cloud/TableTheory/commit/6de4f6549490e8b5a271a2dfad9a597b3b87628e))
* **examples/payment:** require JWT secret, expiry, and audience ([5c0d790](https://github.com/theory-cloud/TableTheory/commit/5c0d7907ead5710272c56c023e268e0d098d595e))
* **examples/payment:** scope idempotency keys per merchant ([020febf](https://github.com/theory-cloud/TableTheory/commit/020febfeffdb16afcf80ecc22d16aaf77f191125))
* **py:** fail closed on bool/number binding comparisons ([bef6444](https://github.com/theory-cloud/TableTheory/commit/bef6444f696b858b16d81d47a94797997c55cdb1))
* **py:** fail closed when a migration cannot bind an envelope ([c8de2e0](https://github.com/theory-cloud/TableTheory/commit/c8de2e087cdc04537aa14205db2758d8603fc61c))
* **query:** keep case-colliding reserved placeholders distinct ([01bf4a9](https://github.com/theory-cloud/TableTheory/commit/01bf4a9bd4703235b8f5c3e1a8a2527fc0f181de))
* **releasestate:** bind event and outbox rows to the transition ([86a22b5](https://github.com/theory-cloud/TableTheory/commit/86a22b5e069c7a0ecb7ea80ba3dabfba7d3f35db))
* **releasestate:** bind the transition version field to the model role ([2c708f0](https://github.com/theory-cloud/TableTheory/commit/2c708f01afafe794372fbd83848f58fcc92a1ffe))
* **releasestate:** describe binding rows without model registration ([155fbdd](https://github.com/theory-cloud/TableTheory/commit/155fbdd0101705090139092eda9ecc839c56fbf2))
* **releasestate:** reject numeric string identity coercion ([c8f918b](https://github.com/theory-cloud/TableTheory/commit/c8f918b60e91b5102f47f8602f405870e2e5bcd3))
* **releasestate:** resolve binding roles through registry metadata ([eaa6206](https://github.com/theory-cloud/TableTheory/commit/eaa6206e10b575de0515f6241871cb735ce698b9))
* **releasestate:** resolve the version role through registry metadata ([7f6ef1e](https://github.com/theory-cloud/TableTheory/commit/7f6ef1ee5925a8bef4bde5b85f79979c1e063093))
* **schema:** refuse backup names that would delete tables ([6a25556](https://github.com/theory-cloud/TableTheory/commit/6a2555678db7e860f811bb752237c5d6b31054ca))
* **security:** remediate the 2026-10-18 Codex Security packet ([7bf2628](https://github.com/theory-cloud/TableTheory/commit/7bf262819aa1b4dd72ae8ae2414c5fdfe5b1dd5c))
* **security:** wave 2 remediation for the 2026-10-18 Codex Security packet ([5ecdc68](https://github.com/theory-cloud/TableTheory/commit/5ecdc686ff65028faed6673100f9b9035a72ec05))
* **ts:** honor json_string_mode and native parse-mode reads ([1b58e60](https://github.com/theory-cloud/TableTheory/commit/1b58e60c9289422c958f21ec0a183a4ebbaf748d))
* **ts:** keep keyword-shaped placeholders inside their expression clause ([f0cd2d0](https://github.com/theory-cloud/TableTheory/commit/f0cd2d08c5efc95ff5cae43f6b98b4ed995f7130))

## [6.0.0](https://github.com/theory-cloud/TableTheory/compare/v6.0.0-rc...v6.0.0) (2026-10-16)

Stable promotion of `v6.0.0-rc`.


## [6.0.0-rc](https://github.com/theory-cloud/TableTheory/compare/v5.2.0...v6.0.0-rc) (2026-10-16)


### ⚠ BREAKING CHANGES

* **module:** Go consumers must update their module requirement and every TableTheory import from github.com/theory-cloud/tabletheory/v5 to github.com/theory-cloud/tabletheory/v6; see docs/migration/v6.md.
* **lambda:** LambdaDB.WithLambdaTimeout now returns core.DB instead of *LambdaDB. A call that assigned the result back to a *tabletheory.LambdaDB variable, or passed it to a function taking *LambdaDB, no longer compiles. Hold the derived handle as core.DB/core.ExtendedDB, apply the timeout after the LambdaDB-specific calls (PreRegisterModels, WithLambdaTimeoutConfig), or assert the result back with `.(*tabletheory.LambdaDB)`. Stored representation, key encoding, marshalling, and timeout behavior are unchanged.

### Bug Fixes

* **lambda:** return core.DB from LambdaDB.WithLambdaTimeout ([a1e2980](https://github.com/theory-cloud/TableTheory/commit/a1e29809fd8589baaa26749d1c4dffc25850179f))
* **module:** adopt the /v6 Go module path ([a8afe19](https://github.com/theory-cloud/TableTheory/commit/a8afe19440e14a0d78bd241b4c7bbfed98dbd327))

## [5.2.0](https://github.com/theory-cloud/TableTheory/compare/v5.2.0-rc...v5.2.0) (2026-10-14)

Stable promotion of `v5.2.0-rc`.


## [5.2.0-rc](https://github.com/theory-cloud/TableTheory/compare/v5.1.0...v5.2.0-rc) (2026-10-14)


### Features

* complete the v5.1.0 follow-ups, gate the cross-runtime fixtures, consolidate dependabot bumps ([f3ec04b](https://github.com/theory-cloud/TableTheory/commit/f3ec04b0cc2afc344b4318fa15b5b7decac9dd20))
* **errors:** add a safe error surface and opt-in item-image redaction (py) ([fc3f824](https://github.com/theory-cloud/TableTheory/commit/fc3f824dc35ff209915fdb631a2b68135311b697))
* **errors:** add a safe error surface and opt-in item-image redaction (ts) ([747f8df](https://github.com/theory-cloud/TableTheory/commit/747f8dfd7f522fd401fe8c81de0fee95049017d8))


### Bug Fixes

* **ts:** stamp transactWrite put lifecycle fields from the injected clock ([c6bc87c](https://github.com/theory-cloud/TableTheory/commit/c6bc87c42bfccb65a61996d40ed19e345740efca))

## [5.1.0](https://github.com/theory-cloud/TableTheory/compare/v5.1.0-rc...v5.1.0) (2026-10-14)

Stable promotion of `v5.1.0-rc`.


## [5.1.0-rc](https://github.com/theory-cloud/TableTheory/compare/v5.0.0...v5.1.0-rc) (2026-10-14)


### Features

* **errors:** preserve transaction cancellation causes and reasons ([467a865](https://github.com/theory-cloud/TableTheory/commit/467a865a7472afd65adab2a4c34d2b47034c510c))
* **errors:** preserve transaction cancellation causes and reasons across runtimes ([da2e0a1](https://github.com/theory-cloud/TableTheory/commit/da2e0a1815d0b62b3864f0d805ba6736b3435958))
* **marshal:** add item writer-path preflight API surface ([afbd0eb](https://github.com/theory-cloud/TableTheory/commit/afbd0eb95e2160824c9e6be2b7198392dd392211))
* **marshal:** add writer-path item preflight for nil-collection parity ([c4dbecb](https://github.com/theory-cloud/TableTheory/commit/c4dbecb21439d9362a77408e52c36d7acae6244c))
* **marshal:** implement the Go writer-path item preflight ([1c3fa4d](https://github.com/theory-cloud/TableTheory/commit/1c3fa4ddd02aebdeb5d896fc75d8245a7da70399))
* **py:** implement the writer-path item preflight ([aa7e8e5](https://github.com/theory-cloud/TableTheory/commit/aa7e8e58a16db681763feec7cff1ed5d4c6c7078))
* **ts:** implement the writer-path item preflight ([ab43a5f](https://github.com/theory-cloud/TableTheory/commit/ab43a5f72be7f0d4c99eea9d2cd50b375f3db47a))


### Bug Fixes

* **ci:** publish docs from staging pushes again in pages.yml ([bce9495](https://github.com/theory-cloud/TableTheory/commit/bce9495a0f5c30ceb2d386da2d342b8a69417170))
* **ci:** remove the redundant staging release-eligibility gate ([725ce4f](https://github.com/theory-cloud/TableTheory/commit/725ce4f448a38867959d6c13bfbaf02fccce3618))
* **ci:** remove the redundant staging release-eligibility gate ([61dbd08](https://github.com/theory-cloud/TableTheory/commit/61dbd088a5c31f63b45491ef9deef6fba3c1d61d))
* **ci:** revert the pages push trigger to staging ([9e87b72](https://github.com/theory-cloud/TableTheory/commit/9e87b7277acf89e437a6fa69554044d7289b98da))
* **docs:** link the shared conformance table with an absolute URL ([94bffc1](https://github.com/theory-cloud/TableTheory/commit/94bffc1c1dd0b32f7528cc48a1d5236635a8343c))
* **py:** move the item preflight off Table to a module function ([c3c92e2](https://github.com/theory-cloud/TableTheory/commit/c3c92e2ccc120e6ef59a1121bc5a952e15a57829))
* **py:** preserve transaction cancellation reasons and cause ([66ea044](https://github.com/theory-cloud/TableTheory/commit/66ea0445987de9bc359febe22bc89d3a24af3668))
* **ts:** classify transaction cancellations by reason code ([6a45543](https://github.com/theory-cloud/TableTheory/commit/6a45543fd5c1e017b48f625cdefacc8b5ab6049a))


### Reverts

* **changelog:** drop the release-generated changelog edit from this PR ([1dac474](https://github.com/theory-cloud/TableTheory/commit/1dac4749a8cf52653667e5b27b7b8b0909d44483))

## [5.0.0](https://github.com/theory-cloud/TableTheory/compare/v5.0.0-rc...v5.0.0) (2026-10-12)

Stable promotion of `v5.0.0-rc`.


## [5.0.0-rc](https://github.com/theory-cloud/TableTheory/compare/v4.0.2...v5.0.0-rc) (2026-10-12)


### ⚠ BREAKING CHANGES

* **module:** Go consumers must update their module requirement and every TableTheory import from github.com/theory-cloud/tabletheory/v4 to github.com/theory-cloud/tabletheory/v5; see docs/migration/v5.md.
* **ts:** On the default TheorydbClient (numberUnmarshalMode 'string'), typed items now declare DynamoDB N fields as string and NS fields as string[] instead of number/number[]. Consumer code that relied on the previous number declaration must handle the decimal strings directly, or construct the client/repository in 'number' mode (TheorydbClient<'number'>).

### Bug Fixes

* **ci:** bump theorycloud publish awscurl pin to 0.44 ([485eb98](https://github.com/theory-cloud/TableTheory/commit/485eb98a80b2059b14e8822b223207dd0e1c6b29))
* **ci:** bump theorycloud publish awscurl pin to 0.44 for --fail-with-body ([e26a07f](https://github.com/theory-cloud/TableTheory/commit/e26a07f234bb12738e55cf2dbd1fcc89e6f6dda3))
* **ci:** make Lambda runtime discovery comment-aware ([d9fe7f4](https://github.com/theory-cloud/TableTheory/commit/d9fe7f4266d427bb7d5a20c62a69d9b3f0927da9))
* **ci:** remove reusable release-hygiene bootstrap and PR-head verifier bypasses ([520d502](https://github.com/theory-cloud/TableTheory/commit/520d50298436ffd8393e2b791bdadbdd596a9d1a))
* **ci:** run release hygiene from a single head checkout ([92eeb2c](https://github.com/theory-cloud/TableTheory/commit/92eeb2ca85b0964435ec3dd8059320cf6c233323))
* **ci:** run release hygiene from a single head checkout ([cd67bbc](https://github.com/theory-cloud/TableTheory/commit/cd67bbc1f048e293ff579d537c68aed14d38e7bd))
* **ci:** stage release pages in temp files instead of jq arguments ([6ea0e9a](https://github.com/theory-cloud/TableTheory/commit/6ea0e9a389a6f05c3a55e919b831df25200a7cc4))
* **ci:** stage release pages in temp files instead of jq arguments ([6f426e3](https://github.com/theory-cloud/TableTheory/commit/6f426e3c12422df470fbc96ed15c6020849a49ca))
* **cli:** refuse symlinked output paths and unsafe parents ([11e7316](https://github.com/theory-cloud/TableTheory/commit/11e731600873debb711649362c31e2890ea3522d))
* **contract:** fail item_absent closed on unexpected operation errors ([e976ad3](https://github.com/theory-cloud/TableTheory/commit/e976ad33ebb0e27cb4db70d00f8def8318f79a40))
* **count:** bound Python count helpers and keep optimizer diagnostics honest ([b57f54b](https://github.com/theory-cloud/TableTheory/commit/b57f54bceda9ba87966c3284c1fd24d78aeadbca))
* **deps:** bump AWS SDKs to 3.1146.0, eslint, and aws-cdk-lib 2.273.0 ([ed1d5cb](https://github.com/theory-cloud/TableTheory/commit/ed1d5cb9069a037a9447406d94b524cfc50518c7))
* **deps:** bump contract runner client-dynamodb to ^3.1146.0 ([84a4cdb](https://github.com/theory-cloud/TableTheory/commit/84a4cdbc032e3ac5372d928b07854202aadd068a))
* **deps:** bump example SDKs and aws-cdk-lib; retire brace exception ([b9b6e12](https://github.com/theory-cloud/TableTheory/commit/b9b6e122930a805258e5410ae90fa96bceec69da))
* **deps:** bump ts runtime AWS SDKs, eslint, and @types/node ([f97d74d](https://github.com/theory-cloud/TableTheory/commit/f97d74d6a4307c181a2849211c244d9d000dd7d9))
* **dms:** emit json.Number for decimal_string so N round-trips ([b449191](https://github.com/theory-cloud/TableTheory/commit/b449191e4fc07714f22be8d81c60e8585c364105))
* **docs:** document supported Go GSI index tags in the vocabulary ([a48cf27](https://github.com/theory-cloud/TableTheory/commit/a48cf27aaf5a9e23e52361445544ab0580e98ff0))
* **examples:** bind DynamoDB Local to loopback ([5983bd4](https://github.com/theory-cloud/TableTheory/commit/5983bd42d5e0f84dc860b9a162c8915c7f0e71e9))
* **examples:** bound blog SMTP delivery by the caller context ([29ff63d](https://github.com/theory-cloud/TableTheory/commit/29ff63d77a23c8adc23614a331fca4191b514377))
* **examples:** bound pre-auth API-key work, loopback local server ([6b53aa9](https://github.com/theory-cloud/TableTheory/commit/6b53aa916a89d2d0a8e30b03ad11362accaa449a))
* **examples:** fail closed on unarchivable TTL stream records ([9c63c8f](https://github.com/theory-cloud/TableTheory/commit/9c63c8ff9e73fd9b037a83c8d9b12601b3d10733))
* **examples:** verify DynamoDB Local with a protocol check ([ac39545](https://github.com/theory-cloud/TableTheory/commit/ac3954555b70452539b68dcad146934123c21e0b))
* **fakes:** enforce combined conditions and DynamoDB COUNT/Limit semantics ([92d991e](https://github.com/theory-cloud/TableTheory/commit/92d991e17feaafebf5796ac7fa847b91593a7469))
* **guard:** M2 detector and contract-harness integrity (TTSEC2-M2) ([10b1aa4](https://github.com/theory-cloud/TableTheory/commit/10b1aa404e69262cb505b1e4c96602c7f0648ef0))
* **guard:** resolve Python launch bindings at statement position ([ccb40bc](https://github.com/theory-cloud/TableTheory/commit/ccb40bc434c620d74b13bde964ce76da4d99c4a9))
* **guard:** run a labeled transfer's finally in the TS detector ([c7f21b6](https://github.com/theory-cloud/TableTheory/commit/c7f21b69f8de3e29e756769f3453abcd2277c397))
* **guard:** stop awaiting a timer handle from joining it in the TS detector ([b08a7c3](https://github.com/theory-cloud/TableTheory/commit/b08a7c3088c1df12aa0bf10318a79f00109dc536))
* **lease:** round lease expiry up so a lease holds for its full duration ([7c691d3](https://github.com/theory-cloud/TableTheory/commit/7c691d3ff0e2b19688d93fb1333adcf410758875))
* **marshal:** honor anonymous-embed exclusion tags on encode and decode ([c685185](https://github.com/theory-cloud/TableTheory/commit/c685185b9af1113c45314c037862baeaa2566b75))
* **model:** reject present-but-empty attribute-name overrides ([e446b21](https://github.com/theory-cloud/TableTheory/commit/e446b21ceac74315389ed8838a47b861df8fb984))
* **model:** resolve protected attributes canonically ([30c1a74](https://github.com/theory-cloud/TableTheory/commit/30c1a746b95e9cea2cb9d3f09135032fd0d18606))
* **module:** adopt the /v5 Go module path ([946a47e](https://github.com/theory-cloud/TableTheory/commit/946a47e74df1d96f79a9ca3806cb8e9cf7ee5fe7))
* **multiaccount:** bound partner refresh to the requested partner with backoff ([29d1e0e](https://github.com/theory-cloud/TableTheory/commit/29d1e0e7f7d5055c3045ec166c586093800db132))
* **multiaccount:** harden partner refresh failure path ([9f87d5e](https://github.com/theory-cloud/TableTheory/commit/9f87d5e6e6098fcc9daba492a26e440f335f96e4))
* **protection:** free the request slot before body cleanup ([550b251](https://github.com/theory-cloud/TableTheory/commit/550b25156e66049c777963a9189418d06e7252a0))
* **py:** bound derived-key numeric coercion to DynamoDB bounds ([68b1709](https://github.com/theory-cloud/TableTheory/commit/68b170982296b24e0685fb7e0957db53d566a802))
* **py:** make auto_migrate target-encryption aware ([4f83dd4](https://github.com/theory-cloud/TableTheory/commit/4f83dd45dab5e47c07d763ed7620829ef36372c5))
* **py:** return from the bounded count loop to satisfy the type checker ([82cbdb5](https://github.com/theory-cloud/TableTheory/commit/82cbdb55b2a9b1d50e8c6faf4b9dccee93cf5db4))
* **py:** use field names in the GSI pattern and correct scaffold docs ([643c961](https://github.com/theory-cloud/TableTheory/commit/643c961726b9f989e972439d7ad8f92ea040afef))
* **query:** keep a live base context across QueryTimeout changes ([5f4cb39](https://github.com/theory-cloud/TableTheory/commit/5f4cb394bf566b19714f9db0ba972ee4f12d8523))
* **query:** keep cancellation live across QueryTimeout changes ([d3c2fcf](https://github.com/theory-cloud/TableTheory/commit/d3c2fcf2b4d62d0905493115dd3a8df1cde1934d))
* **query:** preserve QueryTimeout deadline across WithCancellation ([f8574d4](https://github.com/theory-cloud/TableTheory/commit/f8574d4b6c822062ee7ec99f680fa967855ac905))
* **query:** report only unprocessed batch requests as failed ([b32c544](https://github.com/theory-cloud/TableTheory/commit/b32c54483095dabd1e2153f29d821249836784a5))
* **query:** tokenize version-conflict classification ([03ffedd](https://github.com/theory-cloud/TableTheory/commit/03ffedd842425b18daa301bf1ec213a44973ecb1))
* **query:** use the deadline zero value instead of a companion flag ([46f6f68](https://github.com/theory-cloud/TableTheory/commit/46f6f68c660f3681094b20c54705eac1d50c93e9))
* **release:** harden release and publishing trust boundaries ([87d7ef5](https://github.com/theory-cloud/TableTheory/commit/87d7ef5e32d05a432b7ca480f6d77dc5747fccfe))
* **release:** harden release and publishing trust boundaries (P-THE-109 M0 / THE-3226–THE-3230) ([73d930e](https://github.com/theory-cloud/TableTheory/commit/73d930eeeb1db388d6336f6549f1f9e8c2539846))
* **releasestate:** bind release-state events and evidence digests ([d716f2c](https://github.com/theory-cloud/TableTheory/commit/d716f2cb46d10d5548cf4ff205fd05fe8825c956))
* **schema:** refuse unsafe encryption in data-copying migrations ([26797a7](https://github.com/theory-cloud/TableTheory/commit/26797a7c99df412e644163ea3daf873c8979c989))
* **scripts:** aggregate coverage by unique source segment ([4b420ca](https://github.com/theory-cloud/TableTheory/commit/4b420ca84bf5f644a8231ade0efd67492bd177a5))
* **scripts:** init generated-key verifier before top-level await ([98a4f78](https://github.com/theory-cloud/TableTheory/commit/98a4f78e47e633986eccd2d0efe9db1d9498abda))
* **scripts:** make npm audit range comparator strict and fail-closed ([88df877](https://github.com/theory-cloud/TableTheory/commit/88df877a2a68a3a1aef6e06f83ae7e5644036202))
* **security:** fail closed in the Pages gate and released baseline ([bc9f98c](https://github.com/theory-cloud/TableTheory/commit/bc9f98cb5c12d541bc89e446df66bd58cf51ba50))
* **security:** fail closed on encrypted json:"-" fields and preserve exact numbers ([4b70a7a](https://github.com/theory-cloud/TableTheory/commit/4b70a7a0641b07be203fc62a5fb66e480dc5a827))
* **security:** harden release and Pages publication trust boundaries ([3e5b6f4](https://github.com/theory-cloud/TableTheory/commit/3e5b6f40c71271b4f753f0a11cf19359babdcf27))
* **security:** harden release and Pages publication trust boundaries ([f80ebc0](https://github.com/theory-cloud/TableTheory/commit/f80ebc0ef8d8ae6c16656943fd84df6eb01b7702))
* **security:** M3 transaction, lease, query and fake semantics ([3295d7e](https://github.com/theory-cloud/TableTheory/commit/3295d7ebff974f9829c09cfe5f9dca667471d549))
* **security:** P-THE-109 M1 data and authorization boundaries (THE-3231–THE-3235) ([3d2dc6b](https://github.com/theory-cloud/TableTheory/commit/3d2dc6b730b44eefe67c7ec85a344a6e0841f8e1))
* **security:** P-THE-109 M2 cross-runtime encryption and exact-number semantics (THE-3236–THE-3240) ([5362fdc](https://github.com/theory-cloud/TableTheory/commit/5362fdceb5d41720a84aac9ee5ff7603ecb2b5f3))
* **security:** preserve registered custom converters on struct and transaction reads ([585db63](https://github.com/theory-cloud/TableTheory/commit/585db63e29f5fb250023e6a443a839519a7ca8b1))
* **security:** reject unsafe DMS names before Go code generation ([ab45ead](https://github.com/theory-cloud/TableTheory/commit/ab45ead051e5673174365e5be5eca73ed35317a2))
* **security:** TableTheory M4 release-state parity, documentation and local safety ([571b7ab](https://github.com/theory-cloud/TableTheory/commit/571b7abf0c8b0563552f02f3dd869284f95b4cbd))
* **security:** TTSEC2-M0 bound slot cleanup, immutable ISR binding, canonical write policy ([c179a5d](https://github.com/theory-cloud/TableTheory/commit/c179a5d4cbdee770eb325fe10641427a9b070537))
* **security:** TTSEC2-M1 runtime result and type integrity (5 findings) ([0bed24d](https://github.com/theory-cloud/TableTheory/commit/0bed24def432d44ca181a0f28056237b7e183fe2))
* **security:** TTSEC2-M4 tooling, example, and local-development safety ([99385da](https://github.com/theory-cloud/TableTheory/commit/99385dafdd29370f947151acb6db053fc4fad85a))
* **security:** verify signed tokens and bind org access in multi-tenant example ([9a743c7](https://github.com/theory-cloud/TableTheory/commit/9a743c7a1a2f8a3eda46b2be84244eaf80804fa0))
* **session:** preserve KMS credentials for injected-client sessions ([fcb44ee](https://github.com/theory-cloud/TableTheory/commit/fcb44ee676e92e48bf129fbc04ba6e168ad9adf2))
* **testkit:** make stateful fake composite keys injective ([581636d](https://github.com/theory-cloud/TableTheory/commit/581636d9b8029de3ec63a80b8005602a9009a615))
* **ts:** aggregate exact decimal-string numbers numerically ([43d6419](https://github.com/theory-cloud/TableTheory/commit/43d6419857c5c2e571995eb8a0ad56e1c8145fee))
* **ts:** align typed numeric reads with the number-unmarshal mode ([1ad13a3](https://github.com/theory-cloud/TableTheory/commit/1ad13a36432c386898a57370cb08b01fba2f0201))
* **ts:** bind ISR store models to a private client ([78c4457](https://github.com/theory-cloud/TableTheory/commit/78c4457be3377dc0329171de132ff202d2a4a10f))
* **ts:** bound aggregate decimals and require exact results ([96c2773](https://github.com/theory-cloud/TableTheory/commit/96c277322215d3ca34a189a6629b23e43195f856))
* **ts:** declare default typed N/NS reads as string ([eccae47](https://github.com/theory-cloud/TableTheory/commit/eccae47ddc2905b63ec65d0b3696f7b5a53bf832))
* **ts:** linear decimal parsing and lossy-number aggregate parity ([5a40a7e](https://github.com/theory-cloud/TableTheory/commit/5a40a7e22ad9bedcf9c40b8bf975f850f94725af))
* **ts:** make autoMigrate target-encryption aware ([4fd0d90](https://github.com/theory-cloud/TableTheory/commit/4fd0d9051a9b56ed3a30ff934a800c56440feee6))
* **ts:** retain and compare DMS attribute format ([16b2d13](https://github.com/theory-cloud/TableTheory/commit/16b2d1372ee9d9a02ca131b4f2d463e74c7aa909))

## [4.0.2](https://github.com/theory-cloud/TableTheory/compare/v4.0.2-rc...v4.0.2) (2026-10-09)

Stable promotion of `v4.0.2-rc`.


## [4.0.2-rc](https://github.com/theory-cloud/TableTheory/compare/v4.0.1...v4.0.2-rc) (2026-10-09)


### Bug Fixes

* **deps:** consolidate eligible Dependabot npm updates within the cooldown ([7446460](https://github.com/theory-cloud/TableTheory/commit/7446460c2ade97f013745954df63300a03e2b8e9))
* **deps:** consolidate eligible Dependabot npm updates within the cooldown ([bca7f63](https://github.com/theory-cloud/TableTheory/commit/bca7f63b580b40093da2207bbbde08e06f98bc4f))
* **deps:** consolidate open Dependabot npm updates within the cooldown ([1ea975b](https://github.com/theory-cloud/TableTheory/commit/1ea975b9b263c5132e7e04a9bd95b8fb82b5597b))
* **deps:** consolidate open Dependabot npm updates within the cooldown ([6a33a88](https://github.com/theory-cloud/TableTheory/commit/6a33a88d1642732187cc383d077c0c3ec56de7bc))
* **deps:** refresh eligible AWS SDK, globals, and cryptography pins ([699bc04](https://github.com/theory-cloud/TableTheory/commit/699bc0435a3c646a600964c1faf0d929a3989e1d))
* **deps:** refresh eligible AWS SDK, globals, and cryptography pins ([6ab3238](https://github.com/theory-cloud/TableTheory/commit/6ab32385b541a47fb4075f5d59a5d0ae0f3c3cae))
* **errors:** expose the empty-update condition as a matchable sentinel ([fdefedc](https://github.com/theory-cloud/TableTheory/commit/fdefedc454433b3914bab36b9f086f962fb2c325))
* **go:** inline reflect.Ptr as reflect.Pointer for Go 1.27 ([ebca0b1](https://github.com/theory-cloud/TableTheory/commit/ebca0b13e3328633f6a27d3f676dd748a41932e1))
* **go:** move every module to Go 1.27.2 ([d8a911b](https://github.com/theory-cloud/TableTheory/commit/d8a911b1d25441995d4414cce5ec5a48594b6a69))
* **go:** move TableTheory to Go 1.27.2 and clear the 2026-10-08 Go advisories ([50799f7](https://github.com/theory-cloud/TableTheory/commit/50799f77a17d20200de8ffb97b5e30ac92347f8b))
* **model:** guard nil models in the registry instead of panicking ([350576e](https://github.com/theory-cloud/TableTheory/commit/350576ede5ef1f90d8d5eb1b0190249c6a9b9854))
* **security:** pin govulncheck to v1.8.0 for Go 1.27.2 analysis ([f60bc6f](https://github.com/theory-cloud/TableTheory/commit/f60bc6f9e335160eeb50e34b0f26e73bf2c5e325))
* **security:** resolve gosec findings reported under Go 1.27 ([c2231ce](https://github.com/theory-cloud/TableTheory/commit/c2231ce65d3b3321354fce998a6d52ed3a1991d8))
* **transaction:** legacy transaction index-path correctness, nil guards, and test hygiene ([4b62278](https://github.com/theory-cloud/TableTheory/commit/4b622782b24ad23dca3ef9cecc602b45445a332f))
* **transaction:** read the legacy delete version through its index path ([51063f1](https://github.com/theory-cloud/TableTheory/commit/51063f1123a7d6e45aa6b60fd0f2e34f48c4daac))
* **transaction:** resolve model fields through metadata index paths ([c2a7b8b](https://github.com/theory-cloud/TableTheory/commit/c2a7b8b841194e46e4f86df1ca920688a99e3d80))

## [4.0.1](https://github.com/theory-cloud/TableTheory/compare/v4.0.1-rc...v4.0.1) (2026-10-04)

Stable promotion of `v4.0.1-rc`.


## [4.0.1-rc](https://github.com/theory-cloud/TableTheory/compare/v4.0.0...v4.0.1-rc) (2026-10-04)


### Bug Fixes

* **py:** update urllib3 2.7.0 -&gt; 2.8.0 (PYSEC-2026-4175/4176/4177) ([0e8e69f](https://github.com/theory-cloud/TableTheory/commit/0e8e69fdf9a7ed9acb8965f47e4eb5de1d4c4c3b))
* **security:** bump brace-expansion to 5.0.12 in ts dev tree ([f2aac4c](https://github.com/theory-cloud/TableTheory/commit/f2aac4ce7a9bb8fdf6a8e06d5e31f75ce6aeeb67))
* **security:** clear the ts brace-expansion advisory and run the cooldown dependency wave ([1206474](https://github.com/theory-cloud/TableTheory/commit/1206474e344e22dc0ad9b415077650e99841302d))
* **security:** govern the AWS-bundled brace-expansion SEC-2 exception ([1d34dca](https://github.com/theory-cloud/TableTheory/commit/1d34dcae730ee25fd6191dd3fdbd437bc2f1ae6e))
* **security:** write one npm audit JSON per retry attempt ([80b0dd3](https://github.com/theory-cloud/TableTheory/commit/80b0dd31c96b34af16927b532db56d22d3c55cbf))

## [4.0.0](https://github.com/theory-cloud/TableTheory/compare/v4.0.0-rc...v4.0.0) (2026-09-28)

Stable promotion of `v4.0.0-rc`.


## [4.0.0-rc](https://github.com/theory-cloud/TableTheory/compare/v3.1.0...v4.0.0-rc) (2026-09-28)


### ⚠ BREAKING CHANGES

* **module:** the Go module path is now github.com/theory-cloud/tabletheory/v4. Go consumers must change their module requirement and every TableTheory import from github.com/theory-cloud/tabletheory/v3 to github.com/theory-cloud/tabletheory/v4, then run `go get github.com/theory-cloud/tabletheory/v4@v4.0.0` and `go mod tidy`. See docs/migration/v4.md.
* **examples:** the template no longer declares BillingFunction, AuditCleanupFunction, or the StripeSecretKey parameter, and deploys on provided.al2023. A deployment that supplied StripeSecretKey must drop it.
* **protection:** MemoryMonitor.Start, MemoryMonitor.Stop, ResourceProtector.StartMemoryMonitoring, ResourceProtector.StopMemoryMonitoring, and ResourceLimits.MemoryCheckInterval are removed and replaced by MemoryMonitor.Sample, ResourceProtector.SampleMemory, and ResourceProtector.SetMemoryAlertCallback.

### Features

* **ci:** guard action pinning, lockfile installs and trigger parity ([b7395f3](https://github.com/theory-cloud/TableTheory/commit/b7395f309dde5f7495a715a2b8a42a57a5aa62d0))
* detached-work guard parity and [#621](https://github.com/theory-cloud/TableTheory/issues/621) review follow-ups ([3088552](https://github.com/theory-cloud/TableTheory/commit/30885522e1eae4b801e104cdca5e6218b8bec529))
* **gov:** enforce report validity and materialization fidelity ([250b1fc](https://github.com/theory-cloud/TableTheory/commit/250b1fceb2da0e1c2bb49db852db43e9146c46ba))
* **multi-tenant:** add the Lambda entrypoint the template declares ([e9f86c6](https://github.com/theory-cloud/TableTheory/commit/e9f86c6bf204753232494cdffec7fc8013fc426a))


### Bug Fixes

* **blog:** bound webhook retry backoff by ctx ([efb58e1](https://github.com/theory-cloud/TableTheory/commit/efb58e1e9dd9b252ce97246e073f55e02134408f))
* **ci:** conform CI to software_repo_gov_infra (R-F1/R-G2/R-G3/R-G5) ([f019a83](https://github.com/theory-cloud/TableTheory/commit/f019a8362637049e6296aaea51b9d05ab21a86cf))
* **ci:** disable install scripts for lockfile installs ([10f0671](https://github.com/theory-cloud/TableTheory/commit/10f0671d94f24c85f6956eaa37ce8186cfdcdc0b))
* **ci:** exercise promotion-path jobs on staging pull requests ([3997c91](https://github.com/theory-cloud/TableTheory/commit/3997c91f9f7a806ec84fe059004b94657398aa0e))
* **ci:** provision the detached-work guard toolchain in unit-cover ([d6a9924](https://github.com/theory-cloud/TableTheory/commit/d6a9924a0ce3f0598e46a887c2856894fccc4159))
* **ci:** provision the pinned scanner toolchain for unit-cover ([995382c](https://github.com/theory-cloud/TableTheory/commit/995382c7bac4e6033183e5822b67dc1286f0b92f))
* **ci:** retry transient upstream failures in dependency scans ([9533889](https://github.com/theory-cloud/TableTheory/commit/953388900808a4464557868432a2da92cbc53735))
* **ci:** run unit-cover on pull requests targeting staging ([e7d1e51](https://github.com/theory-cloud/TableTheory/commit/e7d1e51a2ef5ad989cf15bab576a8ced176f9b13))
* **deps:** bump the pinned GitHub Actions group ([b682a5c](https://github.com/theory-cloud/TableTheory/commit/b682a5caba72b0fa323afe2ded234ccd88d4c44e))
* **deps:** consolidate the open Dependabot Go module groups ([cf06314](https://github.com/theory-cloud/TableTheory/commit/cf063146052aa1a53082ca859a7e037356e85576))
* **deps:** fold the open Dependabot updates into one release-eligible PR ([a086ff0](https://github.com/theory-cloud/TableTheory/commit/a086ff0ce4b1439d8385c78a3f1632c9b4475211))
* **examples:** delete the blog notification async path ([f1a6184](https://github.com/theory-cloud/TableTheory/commit/f1a61843a8f8c05c5fc7f7b9a074b53e7f790d28))
* **examples:** keep Lambda work inside the invocation ([f771685](https://github.com/theory-cloud/TableTheory/commit/f77168599592a780e0cb1b946a1bad15100f8bfe))
* **examples:** make the multi-tenant template deployable and honest ([b6ed7f7](https://github.com/theory-cloud/TableTheory/commit/b6ed7f756d46aa8fdb97d0ae22490ef5bf5ddbdb))
* **examples:** remove the payment example's retry worker ([459bf91](https://github.com/theory-cloud/TableTheory/commit/459bf919d26f2048461842ba0a7585e185d4c75f))
* **gov:** cover every materialized surface with a gitignore rule ([d4e44ee](https://github.com/theory-cloud/TableTheory/commit/d4e44eed71dccdcac8d3fbe23b14737bb6aa2094))
* **guard:** fail the TypeScript scan on a source the parser rejects ([5546368](https://github.com/theory-cloud/TableTheory/commit/554636819dc5dc8bbbcbddd8b9279eb20ce0ec64))
* **guard:** parse a TypeScript labeled break as loop control ([3dbf164](https://github.com/theory-cloud/TableTheory/commit/3dbf164eff8e860ca351a9fb6170d6545cb97957))
* **guard:** recognize detached work beyond one Python function scope ([a832731](https://github.com/theory-cloud/TableTheory/commit/a83273100c882a062f6be408da447b069162b759))
* **guard:** scan TypeScript class field initializers and static blocks ([37da70f](https://github.com/theory-cloud/TableTheory/commit/37da70f221e4d80a51d31dd2776b2e99cd2e0408))
* **lambda:** no work may outlive a Lambda invocation (remove the detached cold-start pre-warm) ([5784b5a](https://github.com/theory-cloud/TableTheory/commit/5784b5a2f54901cbef91eee2c7939b9f188fe96a))
* **lambda:** refresh multi-account sessions on the invocation path ([3673e7b](https://github.com/theory-cloud/TableTheory/commit/3673e7beb051a77632a1a46537bde19f69c45112))
* **lambda:** remove the detached cold-start pre-warm ([71a0aa1](https://github.com/theory-cloud/TableTheory/commit/71a0aa1022cb1e5075b078f0ba4cd5c45ec1ead4))
* **module:** adopt the /v4 Go module path ([467d73d](https://github.com/theory-cloud/TableTheory/commit/467d73d0a405c2879d72eb0e072898680e77fc9f))
* **payment:** state what the export endpoint actually does ([124fa10](https://github.com/theory-cloud/TableTheory/commit/124fa10464e6ebc8141f8e243237593c1097a45f))
* **protection:** join the request-body reader on timeout ([d6da564](https://github.com/theory-cloud/TableTheory/commit/d6da56488d5727594cabf6ddc932e57faa53754c))
* **protection:** keep MemoryMonitor fields fieldalignment-clean ([97ad004](https://github.com/theory-cloud/TableTheory/commit/97ad004c4d68e202cceeb98e6f6910f7b2c151a5))
* **protection:** sample memory on demand instead of a ticker goroutine ([02b0386](https://github.com/theory-cloud/TableTheory/commit/02b038648106f20742c17fc2ee0d2f475db42fe7))
* **py:** import the runtime module with a single style ([f4cb663](https://github.com/theory-cloud/TableTheory/commit/f4cb6634b8c5fbe0fa2c2936021a4216afaab2bf))
* **query:** join every fan-out worker on all paths ([2c58ee2](https://github.com/theory-cloud/TableTheory/commit/2c58ee22401730656e86e890fb0886c374ab92b3))
* **test:** make the memory monitor threshold tests deterministic ([3e6358c](https://github.com/theory-cloud/TableTheory/commit/3e6358c959c55c811b10ff5bcb14f81c77529e2e))
* **test:** make the memory monitor threshold tests deterministic ([2bc8a6e](https://github.com/theory-cloud/TableTheory/commit/2bc8a6e4fd9c4bd17d5ab34a92fb687ba2a180aa))

## [3.1.0](https://github.com/theory-cloud/TableTheory/compare/v3.1.0-rc...v3.1.0) (2026-09-23)

Stable promotion of `v3.1.0-rc`.


## [3.1.0-rc](https://github.com/theory-cloud/TableTheory/compare/v3.0.7...v3.1.0-rc) (2026-09-23)


### Features

* **ci:** read bracket, second-hop, and destructured runtime receivers ([0bd7915](https://github.com/theory-cloud/TableTheory/commit/0bd791593899813c01a2cd2385a758fa9f1b1194))


### Bug Fixes

* **ci:** close the prerelease false pass in the npm engines-floor gate ([daad28c](https://github.com/theory-cloud/TableTheory/commit/daad28c122c60d639f19d78188e207e70e1768f0))
* **ci:** cross-check the audited lockfile set against the npm audit scanner ([4e53e64](https://github.com/theory-cloud/TableTheory/commit/4e53e64e5eaeeda53794e2d702d60864aef7e800))
* **ci:** gate deprecated Lambda runtimes and judge npm lockfile roots ([221dfa1](https://github.com/theory-cloud/TableTheory/commit/221dfa1e8077698ab9e5ab5c93231c3f8d0c11e5))
* **ci:** gate deprecated Lambda runtimes on the CDK surfaces we ship ([593497c](https://github.com/theory-cloud/TableTheory/commit/593497ca45d5f24f31944a1c2c8a0bafadf77a90))
* **ci:** gate npm lockfiles on the Node engines floor ([c260117](https://github.com/theory-cloud/TableTheory/commit/c26011728cdda9f55fb1f8368523743591d6759d))
* **ci:** give the Lambda runtime coverage walk one error boundary ([a94da48](https://github.com/theory-cloud/TableTheory/commit/a94da4815f5668d27b8836e368cf12df513fc8fd))
* **ci:** harden the Lambda runtime deprecation gate (parity port of FaceTheory [#481](https://github.com/theory-cloud/TableTheory/issues/481)) ([1927e35](https://github.com/theory-cloud/TableTheory/commit/1927e3574872fc43b525f53ce72ab2192dc75def))
* **ci:** harden the npm engines-floor matcher and fold in the Dependabot queue ([9690c60](https://github.com/theory-cloud/TableTheory/commit/9690c60c201dcfe37fce12432266eccb55baa757))
* **ci:** judge npm lockfile roots against the Node floor ([63f72e2](https://github.com/theory-cloud/TableTheory/commit/63f72e2407ee49bae28afc2068bc8d5e1cec0c54))
* **ci:** pin the TypeScript Node matrix ([726bf41](https://github.com/theory-cloud/TableTheory/commit/726bf413a38e6aca1817bff2c1ceb408c4ef8281))
* **ci:** recognize Node 22 release verifier policy ([48d1a47](https://github.com/theory-cloud/TableTheory/commit/48d1a476d96ad77d12f2b3a4a1d8432691a8ff21))
* **ci:** recognize Node 22 release verifier policy ([3461384](https://github.com/theory-cloud/TableTheory/commit/3461384aba65bda73b3f83bd8f6a20440ec272c3))
* **ci:** scope the runtime-literal rule to fromString receivers ([2e4beb6](https://github.com/theory-cloud/TableTheory/commit/2e4beb680f63bf009346a1625e9eada4f53f1271))
* **ci:** wire the Lambda runtime gate into SEC-2 and pin its scope ([8d54cf9](https://github.com/theory-cloud/TableTheory/commit/8d54cf92864bfcea51a2f2e0cfadbd095fb284e9))
* **security:** raise the Node floor to 22 ([1f269ac](https://github.com/theory-cloud/TableTheory/commit/1f269ac5f5cbec91a77a04f30084c866d3f8d9f3))
* **security:** raise the Node floor to 22 and gate engines drift ([6ff3891](https://github.com/theory-cloud/TableTheory/commit/6ff38913abb3fa7cf13f6396afa86c0ac9a4672f))
* **security:** remove the stale cdk-multilang brace-expansion exception ([8bda8b6](https://github.com/theory-cloud/TableTheory/commit/8bda8b61e7f564fefe8db6e6d77e24a6e247f673))

## [3.0.7](https://github.com/theory-cloud/TableTheory/compare/v3.0.7-rc...v3.0.7) (2026-09-20)

Stable promotion of `v3.0.7-rc`.


## [3.0.7-rc](https://github.com/theory-cloud/TableTheory/compare/v3.0.6...v3.0.7-rc) (2026-09-20)


### Bug Fixes

* **ci:** harden pages dispatch tag validation and cache surface ([4eb3696](https://github.com/theory-cloud/TableTheory/commit/4eb3696ccc7b9a84f5653a19ab8f1e50983de3a6))
* **ci:** include Python wheel and sdist in release SHA256SUMS ([71028f8](https://github.com/theory-cloud/TableTheory/commit/71028f80d5915762fdbf19ff3233cc6e46d50709))
* **ci:** include Python wheel and sdist in release SHA256SUMS ([872c11b](https://github.com/theory-cloud/TableTheory/commit/872c11b54f3e81b814c728387e590944d79c79e7))
* **ci:** include TS tarball in release SHA256SUMS ([de86a9d](https://github.com/theory-cloud/TableTheory/commit/de86a9da0efd026f288eaed7b6ec51c982c04251))
* **ci:** include TS tarball in release SHA256SUMS ([1a599db](https://github.com/theory-cloud/TableTheory/commit/1a599db3cace4ea7b608e16b57ef8cf669c515ee))
* **ci:** pass repo context to pages deploy dispatch ([4ec1fc4](https://github.com/theory-cloud/TableTheory/commit/4ec1fc4e980cc9737a13ff67196a146bf6e8cee2))
* **ci:** pass repo context to pages deploy dispatch ([d9a1fdf](https://github.com/theory-cloud/TableTheory/commit/d9a1fdfb3bdc531cf4fd0e9bed9e0f7288220a8d))
* **ci:** restore automated Pages deploys stamped from the deployed release ([aaabd3a](https://github.com/theory-cloud/TableTheory/commit/aaabd3a3a6a482b1e43a61b4181de18930b38094))
* **ci:** restore pages deploy correctness after adversarial review ([584c2e0](https://github.com/theory-cloud/TableTheory/commit/584c2e060fd6209fd196a4418c0b6e5add2c8a71))
* **deps:** apply consolidated dependency sweep 2026-09 ([47092ed](https://github.com/theory-cloud/TableTheory/commit/47092ed305821589a3c94b0a17fe9562b4cb7099))
* **deps:** apply dependency wave 2026-08 ([9d3b363](https://github.com/theory-cloud/TableTheory/commit/9d3b36302272257645947fa749cb2d2675ef0c38))
* **deps:** apply dependency wave 2026-08 ([3d8d33b](https://github.com/theory-cloud/TableTheory/commit/3d8d33b38f67f430d8729d63dd14c99626d7cc5f))
* **deps:** bump github-actions group ([137ae42](https://github.com/theory-cloud/TableTheory/commit/137ae42c9b640a5e3e1b97dccd012dd5562c8c7f))
* **deps:** bump go dependency groups (root, contract-runner, examples) ([6d8029a](https://github.com/theory-cloud/TableTheory/commit/6d8029a68d1f4a579cd6997374b8e275c14762b2))
* **deps:** bump python example dependencies ([0027599](https://github.com/theory-cloud/TableTheory/commit/00275996b35bbd02694b6ac8858977c25417a6c2))
* **deps:** bump ts runtime, contract-runner, and npm example groups ([1471b91](https://github.com/theory-cloud/TableTheory/commit/1471b91ffdc4f8ab3e1571a2dc8582ffcd9f7ed1))
* **gov-infra:** treat gov-rubric-report.json as generated untracked evidence ([9e68f0b](https://github.com/theory-cloud/TableTheory/commit/9e68f0b00328638e9775ba288f73410ba9431fe5))
* **gov-infra:** untrack generated rubric report evidence ([c469d63](https://github.com/theory-cloud/TableTheory/commit/c469d638afef7205fe003604c2492f6e8591f1e4))
* **query:** make BatchCreateWithResult report per-item results ([9cc4eb0](https://github.com/theory-cloud/TableTheory/commit/9cc4eb0e7ff74212e80cbd2b9f967c12eea60f1c))
* **query:** make BatchCreateWithResult report per-item results ([83d5503](https://github.com/theory-cloud/TableTheory/commit/83d550365b32caf53801271696c17c24144eb704))
* **query:** report only marshaled items on batch-create chunk write failure ([3af0ce7](https://github.com/theory-cloud/TableTheory/commit/3af0ce7c859a849c00de00eb910c58403139a7f9))
* **query:** resolve data race in parallel batch get ([a691c20](https://github.com/theory-cloud/TableTheory/commit/a691c2094f08b5b6aaf8cad84f2e91b0d3755681))
* **query:** resolve data race in parallel batch get ([d43f010](https://github.com/theory-cloud/TableTheory/commit/d43f010659b5bc9a1d4df0ce00f6d5bf3885d777))
* **query:** synchronize BatchUpdate parallel progress callback delivery ([ec20240](https://github.com/theory-cloud/TableTheory/commit/ec20240b0f17d6971718b13c567b1628a9308cda))
* **query:** synchronize remaining parallel batch error callback delivery ([880f895](https://github.com/theory-cloud/TableTheory/commit/880f895bec46eee9284dff2a812bda76bfe41f6d))

## [3.0.6](https://github.com/theory-cloud/TableTheory/compare/v3.0.6-rc...v3.0.6) (2026-08-21)

Stable promotion of `v3.0.6-rc`.


## [3.0.6-rc](https://github.com/theory-cloud/TableTheory/compare/v3.0.5...v3.0.6-rc) (2026-08-21)


### Bug Fixes

* **gov-infra:** align rubric report provenance ([6e47aab](https://github.com/theory-cloud/TableTheory/commit/6e47aab5375cd65e41677c47c78bcf68a6a880b6))
* **gov-infra:** block git checks outside intended root ([c2b4ab6](https://github.com/theory-cloud/TableTheory/commit/c2b4ab6a5ebf961f72f54ddca01901f1d74d6180))
* **release-notes:** document v3.0.5 Create() conditional flip and migration path ([e3d610c](https://github.com/theory-cloud/TableTheory/commit/e3d610caf9e8b3b524ec5b357d8ceff349785eea))
* **release-notes:** document v3.0.5 Create() migration ([2a00809](https://github.com/theory-cloud/TableTheory/commit/2a0080987b69b3ff23833c987a464d892d459d98))
* **release:** carry curated notes through RC and stable workflows ([9e5d0d4](https://github.com/theory-cloud/TableTheory/commit/9e5d0d416742c7c0fee98972e7fc16bb251acd4b))
* **release:** carry curated release notes from docs/release-notes via release workflow ([6a2300b](https://github.com/theory-cloud/TableTheory/commit/6a2300bbe3ca7a2476a207587951cfa5c41031b2))
* **release:** cover bare RC curated notes ([60a86c3](https://github.com/theory-cloud/TableTheory/commit/60a86c32a9c8fd7a6188bece2861d3fe51654d63))

## [3.0.5](https://github.com/theory-cloud/TableTheory/compare/v3.0.5-rc.1...v3.0.5) (2026-08-18)

Stable promotion of `v3.0.5-rc.1`.

### Behavioral change

> **Go `Create()` is now strict.** As of v3.0.5, ordinary `Create()` always applies `attribute_not_exists` to the
> partition key and returns `ErrConditionFailed` when an item with that key already exists. This prevents the silent
> overwrite reported in [#523](https://github.com/theory-cloud/TableTheory/issues/523) and shipped through
> [#524](https://github.com/theory-cloud/TableTheory/pull/524). Consumers that used `Create()` for overwrite/upsert
> semantics must migrate those call sites to `CreateOrUpdate()`; strict-create call sites require no change. See the
> [migration note](docs/migration/v3.0.5-create.md) and the release-visibility follow-up
> [#552](https://github.com/theory-cloud/TableTheory/issues/552).


## [3.0.5-rc.1](https://github.com/theory-cloud/TableTheory/compare/v3.0.4...v3.0.5-rc.1) (2026-08-18)


### Bug Fixes

* **ci:** make branch-release AGENTS.md assertions materialization-aware ([5fb115e](https://github.com/theory-cloud/TableTheory/commit/5fb115ee78af08e17ffe3afbeab9afa1cdbe91f1))
* **ci:** materialization-aware trusted-base verifier selection ([a404dec](https://github.com/theory-cloud/TableTheory/commit/a404dec4e903df4782bbd8d30a2fed6c5e291f2e))
* materialization hygiene — untrack AGENTS.md + branch-release fidelity patch ([1b8dde2](https://github.com/theory-cloud/TableTheory/commit/1b8dde215cb9b9c525737c7357838dacb693919d))
* Release-As 3.0.5 — single-PR restoration of release-please derivation ([416495f](https://github.com/theory-cloud/TableTheory/commit/416495f35b6ad8a6f04c813f0f50f8e027071242))
* Release-As 3.0.5 — single-PR restoration of release-please derivation ([41cfc18](https://github.com/theory-cloud/TableTheory/commit/41cfc184e2a54070229532ce1c90027340e8353b))
* Release-As 3.0.5-rc.1 — RC-shaped footer for release-please derivation ([295700c](https://github.com/theory-cloud/TableTheory/commit/295700c7e24b67be4f7c384bef100d7effbab94a))
* Release-As 3.0.5-rc.1 — RC-shaped footer for release-please derivation ([41694ab](https://github.com/theory-cloud/TableTheory/commit/41694aba87b60ed0f447440ff3aeba9270ab79be))
* release-please resync trigger ([#530](https://github.com/theory-cloud/TableTheory/issues/530)) ([a1ab302](https://github.com/theory-cloud/TableTheory/commit/a1ab3023554978da884389da79f2cfd4841c9808))
* **release:** honor newest Release-As footer ([6dcfd8d](https://github.com/theory-cloud/TableTheory/commit/6dcfd8d16d81af088da52608155e8f52451ab9da))
* **release:** honor newest Release-As footer ([00a2849](https://github.com/theory-cloud/TableTheory/commit/00a28490e3f21c6e48a22ccf0ff580518f3eb19b))
* **release:** restore release-please baseline ([b7c9812](https://github.com/theory-cloud/TableTheory/commit/b7c9812cf9922b0938bd2a08e30e5bea9d78e8ce))
* **release:** restore release-please baseline for v3.0.5 RC ([12b5247](https://github.com/theory-cloud/TableTheory/commit/12b5247807560979277db3fc815a478683acaf12))
* revert empty staging commit a404dec (net-zero placeholder, no content) ([#527](https://github.com/theory-cloud/TableTheory/issues/527)) ([bfc2141](https://github.com/theory-cloud/TableTheory/commit/bfc2141936229ca31fc8cb1447b13a1ad176682d))
* untrack materialized AGENTS.md ([246a716](https://github.com/theory-cloud/TableTheory/commit/246a716320e8953654eafa453415e89b77290779))

## [3.0.4](https://github.com/theory-cloud/TableTheory/compare/v3.0.4-rc...v3.0.4) (2026-08-07)

Stable promotion of `v3.0.4-rc`.


## [3.0.4-rc](https://github.com/theory-cloud/TableTheory/compare/v3.0.3...v3.0.4-rc) (2026-08-07)


### Bug Fixes

* **ci:** restore supported action and AWS SDK dependencies ([1d980ee](https://github.com/theory-cloud/TableTheory/commit/1d980eea128b1f0289255d5ada6e6191c3daa55d))
* **release:** accept first release candidate titles ([c6ae8cb](https://github.com/theory-cloud/TableTheory/commit/c6ae8cbf9c09d0467e3cb6d79613223dfef0498a))
* **release:** accept first release candidate titles ([0a69b70](https://github.com/theory-cloud/TableTheory/commit/0a69b70f89289c79b773626afe34caab0b5a7ecd))

## [3.0.3](https://github.com/theory-cloud/TableTheory/compare/v3.0.3-rc...v3.0.3) (2026-08-06)

Stable promotion of `v3.0.3-rc`.


## [3.0.3-rc](https://github.com/theory-cloud/TableTheory/compare/v3.0.2...v3.0.3-rc) (2026-08-06)


### Bug Fixes

* **deps:** consolidate dependabot security updates for v3.0.3 ([d07863e](https://github.com/theory-cloud/TableTheory/commit/d07863e0c43817d02a08849e6c1dcb92831c5114))
* **deps:** consolidate dependabot security updates for v3.0.3 ([7953626](https://github.com/theory-cloud/TableTheory/commit/79536260ee9ec7f345d763c30e556bd1482f7e96))
* **governance:** enforce materialization hygiene ([ba5c74d](https://github.com/theory-cloud/TableTheory/commit/ba5c74d4ef244f4eb896606aad580e8e6f207284))
* **validation:** accept bound expression values containing SQL comment tokens ([a82248e](https://github.com/theory-cloud/TableTheory/commit/a82248e280022aa24c2194b2bd05deb6f309e346))

## [3.0.2](https://github.com/theory-cloud/TableTheory/compare/v3.0.2-rc...v3.0.2) (2026-08-01)

Stable promotion of `v3.0.2-rc`.


## [3.0.2-rc](https://github.com/theory-cloud/TableTheory/compare/v3.0.1...v3.0.2-rc) (2026-08-01)


### Bug Fixes

* **errors:** preserve duplicate key sentinel type ([86f45fd](https://github.com/theory-cloud/TableTheory/commit/86f45fd393bcb500693cc8d48901423e13b95e37))
* **model:** align duplicate mapping diagnostics ([9dde04b](https://github.com/theory-cloud/TableTheory/commit/9dde04b5124b37f35862af7cd20628f35dc4d364))
* **model:** preserve duplicate mapping diagnostics ([e42e776](https://github.com/theory-cloud/TableTheory/commit/e42e776c77560a899f4281c60c0c11a53449f535))
* **model:** reject duplicate database attribute mappings ([1acd29a](https://github.com/theory-cloud/TableTheory/commit/1acd29ac03e351bb1018b932ab01f4b5bf9ce438))
* **model:** reject duplicate database attribute mappings ([293cea9](https://github.com/theory-cloud/TableTheory/commit/293cea9e8f88c949b9c16790369d87fe3048e444))
* **query:** support unsigned optimistic lock versions ([db75b15](https://github.com/theory-cloud/TableTheory/commit/db75b15f2ec17de3348d09370f0eef26a39c5025))
* **transaction:** harden version locks and recovery ([93e2d20](https://github.com/theory-cloud/TableTheory/commit/93e2d20b5ca00ca517a729f7260ae811f87038de))
* **transaction:** lock zero versions and poison failed updates ([be4dd64](https://github.com/theory-cloud/TableTheory/commit/be4dd6489a9829bdb287f90aa78e384e6059f902))
* **transaction:** lock zero versions and poison failed updates ([484f9a0](https://github.com/theory-cloud/TableTheory/commit/484f9a0da7d6613451f93233920b200e87b8f71b))
* **transaction:** restore zero-version delete parity ([20ac8bf](https://github.com/theory-cloud/TableTheory/commit/20ac8bf78de9da241ceeba655208d20657576331))

## [3.0.1](https://github.com/theory-cloud/TableTheory/compare/v3.0.1-rc...v3.0.1) (2026-08-01)

Stable promotion of `v3.0.1-rc`.


## [3.0.1-rc](https://github.com/theory-cloud/TableTheory/compare/v3.0.0...v3.0.1-rc) (2026-08-01)


### Bug Fixes

* **deps:** bump aws-cdk-lib to 2.263.0 and retire bundled exception ([87d52bc](https://github.com/theory-cloud/TableTheory/commit/87d52bc1ceec695683e509bfd120e8f66b216b1d))
* **deps:** bump aws-cdk-lib to 2.263.0 and retire bundled exception ([f90f50d](https://github.com/theory-cloud/TableTheory/commit/f90f50dfd1d4a285bee0f24990868c594ab4ad79))
* **go:** align legacy transaction update lifecycle semantics ([560abfc](https://github.com/theory-cloud/TableTheory/commit/560abfc6c317258129dec2443098e47fd977b4b7))
* **go:** align legacy transaction update lifecycle semantics ([0ca2ac3](https://github.com/theory-cloud/TableTheory/commit/0ca2ac307e0966534084d295ad9849b724586565))
* **transaction:** exclude managed legacy update fields ([ab0b065](https://github.com/theory-cloud/TableTheory/commit/ab0b065d84c0ce84e4c26e405269be6e43928aee))
* **transaction:** preserve implicit update compatibility ([be48d17](https://github.com/theory-cloud/TableTheory/commit/be48d170c6db38bd63858cffb54da489b71af103))
* **transaction:** reject empty legacy updates ([61e431d](https://github.com/theory-cloud/TableTheory/commit/61e431d44b8a4ef6294018f8c02e66d05910e042))

## [3.0.0](https://github.com/theory-cloud/TableTheory/compare/v3.0.0-rc...v3.0.0) (2026-07-31)

Stable promotion of `v3.0.0-rc`.


## [3.0.0-rc](https://github.com/theory-cloud/TableTheory/compare/v2.0.6...v3.0.0-rc) (2026-07-31)


### ⚠ BREAKING CHANGES

* Explicitly selected empty omitempty fields now remove their DynamoDB attributes. DMS advances to v0.2, and the Go module path moves to github.com/theory-cloud/tabletheory/v3.

### Features

* adopt DMS v0.2 explicit-empty updates ([1b09947](https://github.com/theory-cloud/TableTheory/commit/1b099475f68dda5816e2b1ce71116cd3da74a7e5))
* **ts:** add transactional model update with DMS empty rule ([8d02e99](https://github.com/theory-cloud/TableTheory/commit/8d02e998b18cb29a867cdf04e459fdbd165c998a))


### Bug Fixes

* **ci:** detect pending major transition verifier support ([e91421d](https://github.com/theory-cloud/TableTheory/commit/e91421da5fb46f18d9542cc75b37a623e91832dd))
* **ci:** detect pending major transition verifier support ([6799e46](https://github.com/theory-cloud/TableTheory/commit/6799e46f6c9a8d3c62a8787c1d366ebbef6f80b1))
* **contract:** close DMS v0.2 parity gaps ([d452b57](https://github.com/theory-cloud/TableTheory/commit/d452b571d6f51b5603200e33c538a44bc5c03f64))
* **contract:** close remaining DMS v0.2 parity gaps ([a8816cc](https://github.com/theory-cloud/TableTheory/commit/a8816cc4745222e8faedb0d0a45196699df85bfe))
* **contract:** eliminate representation-dependent emptiness ([025a464](https://github.com/theory-cloud/TableTheory/commit/025a46495c74b5495fe33a0ab7cc5a6ddd17ff13))
* **contract:** preserve sparse structured updates ([8025999](https://github.com/theory-cloud/TableTheory/commit/8025999b612aac35e36422ed55fb87535a10482b))
* **transaction:** align explicit update parity ([67d462d](https://github.com/theory-cloud/TableTheory/commit/67d462dabb9ac69b1b777e7de29517e3c17ae99e))
* **transaction:** align explicit update parity ([5f74dae](https://github.com/theory-cloud/TableTheory/commit/5f74dae41cc8582de2e09075c407275268e5e3e1))
* **transaction:** align Python version rejection ([3e90b8a](https://github.com/theory-cloud/TableTheory/commit/3e90b8a8bb6117db9fc753e5bd8905b46c9bbdff))
* **transaction:** reject lifecycle field selection ([edea977](https://github.com/theory-cloud/TableTheory/commit/edea9775600ded74e9c2549253d2226e9a105083))

## [2.0.6](https://github.com/theory-cloud/TableTheory/compare/v2.0.6-rc...v2.0.6) (2026-07-30)

Stable promotion of `v2.0.6-rc`.


## [2.0.6-rc](https://github.com/theory-cloud/TableTheory/compare/v2.0.5...v2.0.6-rc) (2026-07-30)


### Bug Fixes

* **ci:** fail fast for unreleasable staging PRs ([db33147](https://github.com/theory-cloud/TableTheory/commit/db33147abf2c76653cc626f41a937b9d52fa5d54))
* **ci:** honor prerelease promotion release driver ([b700911](https://github.com/theory-cloud/TableTheory/commit/b7009115cf0171f3b9e9fccf014e6981a8b7eef7))
* **ci:** honor prerelease promotion release driver ([8be086f](https://github.com/theory-cloud/TableTheory/commit/8be086f56974048113959c60b2913e877b72d6af))

## [2.0.5](https://github.com/theory-cloud/TableTheory/compare/v2.0.5-rc...v2.0.5) (2026-07-24)

Stable promotion of `v2.0.5-rc`.


## [2.0.5-rc](https://github.com/theory-cloud/TableTheory/compare/v2.0.4...v2.0.5-rc) (2026-07-24)


### Bug Fixes

* **transaction:** preserve nested empty collections ([4e887fd](https://github.com/theory-cloud/TableTheory/commit/4e887fda4b6aae37827e372d3894a0c12a3bdbee))
* **transaction:** preserve nested empty collections ([fd2d9c2](https://github.com/theory-cloud/TableTheory/commit/fd2d9c2b3f1fb98b9850e2b3e7283a85663c7c90))

## [2.0.4](https://github.com/theory-cloud/TableTheory/compare/v2.0.4-rc...v2.0.4) (2026-07-22)

Stable promotion of `v2.0.4-rc`.


## [2.0.4-rc](https://github.com/theory-cloud/TableTheory/compare/v2.0.3...v2.0.4-rc) (2026-07-22)


### Bug Fixes

* **ci:** bootstrap direct PR verifiers ([838e5d7](https://github.com/theory-cloud/TableTheory/commit/838e5d7f92fb591472c1ce699fd4c6251f40d4f1))
* **ci:** bootstrap direct PR verifiers ([a3f4fff](https://github.com/theory-cloud/TableTheory/commit/a3f4fffb9c5a57912c145e4f80eca68f8e80e8e6))
* **ci:** restore direct protected PR lane ([e993f70](https://github.com/theory-cloud/TableTheory/commit/e993f70079932c4cd537c94640dc8d3e6597a0ae))
* **deps:** consolidate dependency updates ([f1907d6](https://github.com/theory-cloud/TableTheory/commit/f1907d6e220757ed32beb16f5acfb51968427c5b))
* **deps:** repair dependency security and graph ([33aa8b9](https://github.com/theory-cloud/TableTheory/commit/33aa8b986e8beacd6db7992581cada02a16cc0c3))
* **deps:** repair dependency security and graph ([7f24a9e](https://github.com/theory-cloud/TableTheory/commit/7f24a9e4d206a6682221586adeac9f851a66ce8e))

## [2.0.3](https://github.com/theory-cloud/TableTheory/compare/v2.0.3-rc...v2.0.3) (2026-07-08)

Stable promotion of `v2.0.3-rc`.


## [2.0.3-rc](https://github.com/theory-cloud/TableTheory/compare/v2.0.2...v2.0.3-rc) (2026-07-08)


### Bug Fixes

* **go:** record Go 1.26.5 release driver ([3a9bf51](https://github.com/theory-cloud/TableTheory/commit/3a9bf5193a7a00a46254669fae9be801b14eb8bf))
* **go:** record Go 1.26.5 release driver ([6ca2e11](https://github.com/theory-cloud/TableTheory/commit/6ca2e119be1c22e726b12fb4112b6c79f3ad5ad4))

## [2.0.2](https://github.com/theory-cloud/TableTheory/compare/v2.0.2-rc...v2.0.2) (2026-07-07)

Stable promotion of `v2.0.2-rc`.


## [2.0.2-rc](https://github.com/theory-cloud/TableTheory/compare/v2.0.1...v2.0.2-rc) (2026-07-07)


### Bug Fixes

* **ci:** sign generated stable release pr commits ([c7c2a59](https://github.com/theory-cloud/TableTheory/commit/c7c2a590ab7e6a49db71163c3541c4e3e497c722))
* **go:** make v2 module path consumable ([b768036](https://github.com/theory-cloud/TableTheory/commit/b768036891f3590b0b20127cbb6f4a6394c01a54))
* **go:** make v2 module path consumable ([c6c5981](https://github.com/theory-cloud/TableTheory/commit/c6c59816390eb0219b9c0a63f04bd036a8ab1202))

## [2.0.1](https://github.com/theory-cloud/TableTheory/compare/v2.0.1-rc.2...v2.0.1) (2026-07-07)

Stable promotion of `v2.0.1-rc.2`.


## [2.0.1-rc.2](https://github.com/theory-cloud/TableTheory/compare/v2.0.1-rc.1...v2.0.1-rc.2) (2026-07-07)


### Bug Fixes

* **ci:** generate stable release pr deterministically ([de0daee](https://github.com/theory-cloud/TableTheory/commit/de0daeeff4d1a4beb395fded12296a3d3881581a))
* **ci:** generate stable release pr deterministically ([bd3a49b](https://github.com/theory-cloud/TableTheory/commit/bd3a49b4f67b58d044561be9ec366db8aa69b1aa))
* **ci:** no-op premain during pending stable repair ([4f202f1](https://github.com/theory-cloud/TableTheory/commit/4f202f14a5fc70ffe8dedaadaa97dcebbb187cca))
* **ci:** no-op premain during pending stable repair ([1da1099](https://github.com/theory-cloud/TableTheory/commit/1da109999f0e576e0cd7e9e627ac4bd6cf39a150))
* **ci:** run fuzz smoke with one worker ([0a45db7](https://github.com/theory-cloud/TableTheory/commit/0a45db7b934c2ba37eafda87180aa6b6b7775f4b))

## [2.0.1-rc.1](https://github.com/theory-cloud/TableTheory/compare/v2.0.1-rc...v2.0.1-rc.1) (2026-07-07)


### Bug Fixes

* **ci:** allow premain rc repair into staging ([22e0750](https://github.com/theory-cloud/TableTheory/commit/22e0750e0afb590e21d89427ae91cd7fc1bd24d8))
* **ci:** allow staging rc follow-up repair ([b0aa876](https://github.com/theory-cloud/TableTheory/commit/b0aa876c52cea79e2c570ff6afb14f23cf3bc43b))
* **ci:** derive stable promotion intent ([1d23401](https://github.com/theory-cloud/TableTheory/commit/1d23401a500c420c81d58202b18467ebffae634e))
* **ci:** derive stable promotion intent from premain ([df53986](https://github.com/theory-cloud/TableTheory/commit/df539866d75d807e77f412c6af904000accb725a))
* **ci:** detect resolved supply-chain verifier ([079810a](https://github.com/theory-cloud/TableTheory/commit/079810a06f1e2de11644e6449c3890aa8c85e9e1))
* **ci:** detect resolved supply-chain verifier ([1b154a7](https://github.com/theory-cloud/TableTheory/commit/1b154a7d337a26e1ff478834471851753169a50d))
* **ci:** use resolved promotion verifier ([e389b3b](https://github.com/theory-cloud/TableTheory/commit/e389b3b8d4427c717a2e070c832830e99dffab92))
* **ci:** use resolved promotion verifier ([31d5b2d](https://github.com/theory-cloud/TableTheory/commit/31d5b2dbe523d5a9d063afe42abd2af4cfc72031))

## [2.0.1-rc](https://github.com/theory-cloud/TableTheory/compare/v2.0.0...v2.0.1-rc) (2026-07-06)


### Bug Fixes

* **ci:** add fuzz smoke timeout margin ([31c56e5](https://github.com/theory-cloud/TableTheory/commit/31c56e5d81f6d60f165d4fefb09a0de1b8f28ad8))
* **ci:** cover lower runtime staging gates ([6b11553](https://github.com/theory-cloud/TableTheory/commit/6b115533965c202ba62be2903b26407483a9e2a6))
* **ci:** derive queued main release head ([28ff9a0](https://github.com/theory-cloud/TableTheory/commit/28ff9a0fee3b7379db6c0bbfd75015c7b2b72e44))
* **ci:** harden post-v2 release hygiene gates ([757af07](https://github.com/theory-cloud/TableTheory/commit/757af0787f6c75f03db46f6d4aa61054aeb1d565))
* **ci:** no-op stable release-pr after publish ([e051377](https://github.com/theory-cloud/TableTheory/commit/e0513772cf261d7751c20044beb369135ec9ebac))
* **ci:** no-op stable release-pr after publish ([7c393bb](https://github.com/theory-cloud/TableTheory/commit/7c393bb7fab29c742e8e3eedc5b5ebffab593310))
* **ci:** select v5 verifier for promotions ([3b08dd6](https://github.com/theory-cloud/TableTheory/commit/3b08dd647f2c11a1c3249a256e0bdc996d076efc))
* **ci:** select v5 verifier for promotions ([41342b1](https://github.com/theory-cloud/TableTheory/commit/41342b1516e647d372c59dfd0b7530cdfad69940))
* **ci:** split Python lower-runtime pytest ([8cb0170](https://github.com/theory-cloud/TableTheory/commit/8cb017095c58d7b7b45115e3691f35131b3710c4))
* **contract:** harden harness assertion semantics ([84c7670](https://github.com/theory-cloud/TableTheory/commit/84c7670c4e88cf27808bbfbd3685845e6fc9963a))
* **release:** reject RC-shaped main PR titles ([d38ecc4](https://github.com/theory-cloud/TableTheory/commit/d38ecc4dd84460ba3d2d620c74a8ca690fb52bff))

## [2.0.0](https://github.com/theory-cloud/TableTheory/compare/v2.0.0-rc...v2.0.0) (2026-07-06)


### Bug Fixes

* **ci:** bootstrap main release hygiene for v2 ([49155b5](https://github.com/theory-cloud/TableTheory/commit/49155b5d07b6d2943aa73f67dc96018641e93ab0))
* **ci:** bootstrap main release hygiene for v2 ([a962dfd](https://github.com/theory-cloud/TableTheory/commit/a962dfd03ff004fad1342e83c05366d55a08408b))

## [2.0.0-rc](https://github.com/theory-cloud/TableTheory/compare/v1.10.1...v2.0.0-rc) (2026-07-06)


### ⚠ BREAKING CHANGES

* promote TableTheory product strengthening program
* **py:** the deprecated theorydb_py Python import package is removed in v2; consumers must import tabletheory_py.
* **query:** Go consumers must stop constructing pkg/query.MainExecutor, query.NewExecutor, or pkg/query.DynamoDBAPI directly; use DB.Model/tabletheory.Model flows for execution and query.UnmarshalItem(s) or NewWithClient plus pkg/testing/fakedb for tests.
* **core:** Go callers can no longer pass arbitrary opts ...any values to AutoMigrateWithOptions or CreateTable; use schema.AutoMigrateOption and schema.TableOption values or concrete slices.
* **ts:** TypeScript consumers must import FaceTheory ISR, release-state, and lease helpers from @theory-cloud/tabletheory-ts/facetheory, /release-state, and /lease; the root package now exposes only generic ORM APIs.
* **py:** Python consumers must import tabletheory_py as the canonical runtime package; theorydb_py is no longer the implementation package and remains only as a DeprecationWarning transition shim.
* **ts:** TypeScript now unmarshals DynamoDB N and NS values to canonical decimal strings by default; consumers that intentionally want historical JavaScript Number coercion must configure numberUnmarshalMode: 'number'.
* **core:** Go consumers must replace DB.Transaction, ExtendedDB.TransactionFunc, core.Tx, mocks, and pkg/testing helpers built around the non-atomic callback API with the DynamoDB-backed Transact()/TransactWrite transaction builder.
* Go writes now persist []byte and set-tagged numeric/binary slices as canonical DynamoDB B/NS/BS/NULL shapes and reject unsupported set element types. Legacy shape-driven reads remain, but consumers with raw filters or conditions over old list-shaped data may need backfill.

### Features

* **api:** add typed API surfaces ([b82860c](https://github.com/theory-cloud/TableTheory/commit/b82860c25d4fe4e1336642ab95843f03b5fb779f))
* **ci:** adopt merge queue for protected branches ([4cf17fb](https://github.com/theory-cloud/TableTheory/commit/4cf17fb6d93ce9d3c9a0f245b22f1218287be089))
* **cli:** add DMS validate and codegen ([990c07b](https://github.com/theory-cloud/TableTheory/commit/990c07ba97f52129a155a2ddc21909e7f6701adf))
* **cli:** add init scaffold command ([d625d6e](https://github.com/theory-cloud/TableTheory/commit/d625d6ef26a0d598bae6190dac6e37499d442fce))
* **cli:** generate CDK table constructs from DMS ([d220248](https://github.com/theory-cloud/TableTheory/commit/d220248985a2f88c4968bb8eedb1f88e810eb275))
* **contract:** add cross-runtime interop scenario support ([509b103](https://github.com/theory-cloud/TableTheory/commit/509b103cab64e939241727819a59324e0e3c1942))
* **contract:** add GSI projection P1 scenarios ([b058043](https://github.com/theory-cloud/TableTheory/commit/b0580435dd7cdd6952bb54cfdfbfe78e91175c9f))
* **contract:** add key-contract v0.2 transforms spec ([338d8f3](https://github.com/theory-cloud/TableTheory/commit/338d8f38afd1319007b8e7d90346442c9225e839))
* **contract:** add naming and encryption parity scenarios ([2cf26b6](https://github.com/theory-cloud/TableTheory/commit/2cf26b6338efe6ab60f8531156045080fbf5e147))
* **contract:** add native count P1 scenario ([46ad3ca](https://github.com/theory-cloud/TableTheory/commit/46ad3ca9b1c577bdf29ab666eed17083fcb76a6e))
* **contract:** add optional get P1 scenario ([70f4237](https://github.com/theory-cloud/TableTheory/commit/70f423716efea46238ca582f78d862e583ee92a0))
* **contract:** add pagination cursor scenarios ([c036ba5](https://github.com/theory-cloud/TableTheory/commit/c036ba50f2240bdb55267c093ea6794a55347116))
* **contract:** add query and scan ops to the scenario harness ([f2d7f37](https://github.com/theory-cloud/TableTheory/commit/f2d7f37311a1a5edadf59291e4597af08fd4e0b8))
* **contract:** add query semantics P1 scenarios ([b351bcc](https://github.com/theory-cloud/TableTheory/commit/b351bcc3b710f12b00c5dc13b2888f928e965659))
* **contract:** add transaction and lazy iteration scenarios ([49d7686](https://github.com/theory-cloud/TableTheory/commit/49d76862f1908fe2ae8246629b138332e168f8eb))
* **contract:** add type matrix P0 scenario ([87c852b](https://github.com/theory-cloud/TableTheory/commit/87c852b6cc56ad2b19cabf26ccf0fdd6a8af065b))
* **contract:** add version-conflict error scenario ([fc57f56](https://github.com/theory-cloud/TableTheory/commit/fc57f56c1e756fb590890c0fa095f1bf48ca40b6))
* **contract:** generate runner models from DMS ([6012701](https://github.com/theory-cloud/TableTheory/commit/6012701977aff5fe8b8e8ef91d91982dfd69de76))
* **contract:** implement item_equals and cursor_equals assertions ([af9d827](https://github.com/theory-cloud/TableTheory/commit/af9d827cd9db11651e8f5613962fa46890540e28))
* **contract:** pin exact number precision scenario ([df1855e](https://github.com/theory-cloud/TableTheory/commit/df1855e02c45f04b85d212647e40c6bb6342a759))
* **core:** remove non-atomic Transaction API in favor of Transact() ([5241ba1](https://github.com/theory-cloud/TableTheory/commit/5241ba10eabc3801fbc9ec48e42d7c8ab319b148))
* **core:** require typed schema options ([9d86388](https://github.com/theory-cloud/TableTheory/commit/9d86388032785702ee5f877eb8aab06b0b698ea3))
* **docs:** generate API references from source ([88c7d94](https://github.com/theory-cloud/TableTheory/commit/88c7d9445662bfac78856e199c73db7ef9773369))
* **docs:** ship generative-coding artifacts ([feb423e](https://github.com/theory-cloud/TableTheory/commit/feb423e4a8c5d6e3d13e8c88a12497e04e555dba))
* **examples:** add DynamoDB-Local variant to cdk-multilang ([dcf1867](https://github.com/theory-cloud/TableTheory/commit/dcf18678dbefca5a2ac55ed19a7ec5c63a2d4855))
* **examples:** add one-command Go local quickstart ([35635a9](https://github.com/theory-cloud/TableTheory/commit/35635a9c34770cbb1d69687db3d02f8bb4bfa613))
* **go:** add injectable DynamoDB client constructor ([9f4d17a](https://github.com/theory-cloud/TableTheory/commit/9f4d17ab756f3a66615ca3d8bd275aa20817cb3f))
* **go:** add state-backed DynamoDB fake ([f36cc70](https://github.com/theory-cloud/TableTheory/commit/f36cc709f699bfa1991458a1c565c8d97327c9a0))
* **keycontract:** implement v0.2 transforms across runtimes ([041cc73](https://github.com/theory-cloud/TableTheory/commit/041cc7303b21e23e22df277639ad30b0dff76ca2))
* **make:** add rubric-fast contributor gate ([579b0a7](https://github.com/theory-cloud/TableTheory/commit/579b0a78fdd9903cebddcf2d947ace97936259bb))
* promote TableTheory product strengthening program ([5130b5d](https://github.com/theory-cloud/TableTheory/commit/5130b5dd35e66b05a3ca4ce2020dd8d659007a26))
* **py:** add DMS equivalence gate ([f169d2a](https://github.com/theory-cloud/TableTheory/commit/f169d2a783c26be98acaada344f6c06b4597074a))
* **py:** add native query and scan count ([21b50d2](https://github.com/theory-cloud/TableTheory/commit/21b50d2ae2f13df5a3ab32c872593593c5d94767))
* **py:** add optional get API ([cb4c52d](https://github.com/theory-cloud/TableTheory/commit/cb4c52d305662712929b10aaf57c8c57831711be))
* **py:** add schema migration and transform support ([7ef69c1](https://github.com/theory-cloud/TableTheory/commit/7ef69c17e9b83c76e93174637af972bcd032cc76))
* **py:** add stateful DynamoDB testkit fake ([4616356](https://github.com/theory-cloud/TableTheory/commit/46163564d5bfc9051b988f8c0d914d7f5666a03d))
* **py:** add tabletheory_py canonical import alias ([58723c2](https://github.com/theory-cloud/TableTheory/commit/58723c2e01ad9ec270b2cfdef43f3803f4c9e442))
* **py:** make tabletheory_py the canonical package ([ea60a1a](https://github.com/theory-cloud/TableTheory/commit/ea60a1a4ac0ae80e716b9917e38824218840792a))
* **py:** remove legacy theorydb_py shim ([2aa4a46](https://github.com/theory-cloud/TableTheory/commit/2aa4a4625362f5a69829efe9dbcd64996648ca66))
* **py:** support Python 3.12+ ([e1100ac](https://github.com/theory-cloud/TableTheory/commit/e1100accb49d2c59cfe862de985074ccfa4352fd))
* **query:** add optional first helper in Go ([9b6eec3](https://github.com/theory-cloud/TableTheory/commit/9b6eec30a3de5a3f748d19c60e297fccffd5a819))
* **query:** remove deprecated MainExecutor ([90997b4](https://github.com/theory-cloud/TableTheory/commit/90997b4069809dd41a93cc15143fa9842daf73fa))
* **query:** use native DynamoDB count in Go ([c2467dc](https://github.com/theory-cloud/TableTheory/commit/c2467dc7e47a08c9b0ef03f2ff35f453b5f2359a))
* **release:** publish pip find-links index for Python releases ([fe4ebbb](https://github.com/theory-cloud/TableTheory/commit/fe4ebbbd49fc4c16db6c9a3182285ede3ee9a48b))
* **release:** publish tabletheory CLI as a release asset ([adf1e3d](https://github.com/theory-cloud/TableTheory/commit/adf1e3d16af754438895a26fa06e72509fc70138))
* **ts:** add DMS equivalence gate ([688217c](https://github.com/theory-cloud/TableTheory/commit/688217cd2375479426faf7a4c8b1b1b80ce6bb80))
* **ts:** add domain subpath exports ([eceff7a](https://github.com/theory-cloud/TableTheory/commit/eceff7ac19716b0c89a85205900729c933bf81dd))
* **ts:** add exact number unmarshal mode ([54ecfcc](https://github.com/theory-cloud/TableTheory/commit/54ecfcc3f3d915e5016ecfff135565217b8c2da5))
* **ts:** add native query and scan count ([f6d2030](https://github.com/theory-cloud/TableTheory/commit/f6d2030a05a691e1c38ed1c81f1b66928a8a8ee2))
* **ts:** add optional get API ([66840a0](https://github.com/theory-cloud/TableTheory/commit/66840a07ffb286ed4cd92ef9baf35f5f59ca8d42))
* **ts:** add schema migration and transform support ([6753cc5](https://github.com/theory-cloud/TableTheory/commit/6753cc51972de00da784e81aed90ed5ae62170b6))
* **ts:** add stateful DynamoDB testkit fake ([01c9e06](https://github.com/theory-cloud/TableTheory/commit/01c9e06090239b97f2976739d9d13c15d4d0bfa9))
* **ts:** declare AWS SDK clients as peer dependencies ([0353a2f](https://github.com/theory-cloud/TableTheory/commit/0353a2f0d0fc40b318d27db1536f4fb8c0779e5e))
* **ts:** default to precision-safe number unmarshaling ([7813d7e](https://github.com/theory-cloud/TableTheory/commit/7813d7e193f41319cdd72c9266a75f126a496238))
* **ts:** ground optimizer index selection ([2f3af60](https://github.com/theory-cloud/TableTheory/commit/2f3af609f2dfe0e9cb802dac963ac7eaec0b884c))
* **ts:** move domain helpers to subpath exports ([54d8cc0](https://github.com/theory-cloud/TableTheory/commit/54d8cc09800defb988af9d49ab74ae633c07dfc4))
* **ts:** support Node 20 LTS and CommonJS consumers ([5e039c9](https://github.com/theory-cloud/TableTheory/commit/5e039c91ece867ff1881daf9504adb312b1cc380))


### Bug Fixes

* **ci:** accept unnumbered release-please RC PRs ([e5c26aa](https://github.com/theory-cloud/TableTheory/commit/e5c26aae6e306f6c4eee068b2cdea04f07d9b080))
* **ci:** accept unnumbered release-please RC PRs ([bfc8e52](https://github.com/theory-cloud/TableTheory/commit/bfc8e529af69383619872b6fa48a37e18c689c44))
* **ci:** allow pinned runtime matrices in toolchain check ([7285b0c](https://github.com/theory-cloud/TableTheory/commit/7285b0cb0cef11a6ad4318759c1e15471735c850))
* **ci:** select v2 verifiers for protected promotions ([9e447d4](https://github.com/theory-cloud/TableTheory/commit/9e447d4a15bcc6abd606f94217b38f3a8a75b6a2))
* **ci:** select v2 verifiers for protected promotions ([b8d3cd2](https://github.com/theory-cloud/TableTheory/commit/b8d3cd2c7ccb673a8d3a47a1aa4f0496ebe6cb50))
* **ci:** support premain compatibility checks ([dfdcf97](https://github.com/theory-cloud/TableTheory/commit/dfdcf97f3444f6cb2e8c8aceaa7097e209a9ba7b))
* **ci:** support premain compatibility checks ([5dd6bde](https://github.com/theory-cloud/TableTheory/commit/5dd6bdeeda4dc3735f70947a731e6893f47496f1))
* **cli:** show persisted version in Go scaffold ([ed96d22](https://github.com/theory-cloud/TableTheory/commit/ed96d22d6327a384352a86c8d702ad120f353c4e))
* complete M6 review rework ([1e866c8](https://github.com/theory-cloud/TableTheory/commit/1e866c89999fb054041e83984a59ef3281e81fef))
* **contract:** assert DynamoDB numbers as canonical decimal strings ([e14c485](https://github.com/theory-cloud/TableTheory/commit/e14c485f8f1d088f92b029900f7e03812dd66d9b))
* **contract:** fail closed on interop read assertions ([929a101](https://github.com/theory-cloud/TableTheory/commit/929a101c8fd46de0bb1bb297fb07c8f9ce41ca10))
* **contract:** map encryption error codes in Go driver ([85eeeea](https://github.com/theory-cloud/TableTheory/commit/85eeeea9b46ea6a008f63e6e8e7c7a7745f6b95b))
* **contract:** use consistent reads for raw-item assertions in all runners ([3758b21](https://github.com/theory-cloud/TableTheory/commit/3758b215772744eada1dea44029c73d05ef8d9be))
* **dms:** align naming convention enum ([8e76cdc](https://github.com/theory-cloud/TableTheory/commit/8e76cdcd529baa16a38e42bb45cd0ff9cb3cc18e))
* **dms:** make Python codegen dataclass ordering safe ([0e7f7a4](https://github.com/theory-cloud/TableTheory/commit/0e7f7a41734c7a774359763bedbec2f35e3082e5))
* **go:** classify AWS errors with errors.As ([45efbf3](https://github.com/theory-cloud/TableTheory/commit/45efbf3d1f92ff877a892cf3816e3a8b82267a06))
* **go:** distinguish version conflict errors ([0c83ff1](https://github.com/theory-cloud/TableTheory/commit/0c83ff1a952027eb11b4d6ee4ac66ecf07c62624))
* **go:** satisfy update executor lint ([6718067](https://github.com/theory-cloud/TableTheory/commit/6718067662ea710fa4e4d3452290eb3dddd29b38))
* **gov:** store repo-relative evidence paths in rubric report ([4684391](https://github.com/theory-cloud/TableTheory/commit/46843919e80afdd120deb5be7ac3d9ea55d13c42))
* keep correctness-trap deprecations lint-clean ([5c0052a](https://github.com/theory-cloud/TableTheory/commit/5c0052a8a8590e2e9d673ef7c64ba5bd57a52fc1))
* **lambda:** return cached init error instead of (nil, nil) after failed cold start ([ad0837a](https://github.com/theory-cloud/TableTheory/commit/ad0837af2bf756ed59f8248b0ae78d0d876baf37))
* **lambda:** synchronize lambdaTimeoutBuffer access ([ecd8e40](https://github.com/theory-cloud/TableTheory/commit/ecd8e40dacfd70607ed60f573c9e8d9974efd061))
* **lambda:** synchronize timeout buffer reads ([353edb8](https://github.com/theory-cloud/TableTheory/commit/353edb859273f235365f94e90502cf8cfefed3c7))
* **mocks:** fail assertions instead of panicking on type mismatches ([02bd5ec](https://github.com/theory-cloud/TableTheory/commit/02bd5ec0dae0ac61bd90030670e619620ec89796))
* **model:** improve tag validation diagnostics ([efc8484](https://github.com/theory-cloud/TableTheory/commit/efc8484d563382923760ff1f0a7ee862a2563f8b))
* **py:** distinguish version conflict errors ([cf76ce4](https://github.com/theory-cloud/TableTheory/commit/cf76ce4d96db5426362e836ab339b832b6da6758))
* **py:** keep count helpers within size gate ([96fb8e7](https://github.com/theory-cloud/TableTheory/commit/96fb8e7d0cdbfbb507b622763407b99858085903))
* **py:** keep key contract exports lazy ([961c10f](https://github.com/theory-cloud/TableTheory/commit/961c10ff77d58a46075a8a51d44a19f5723845a8))
* **py:** keep storage type helper typed for build verification ([95a7dde](https://github.com/theory-cloud/TableTheory/commit/95a7ddeb7a9a61a459125d5acffa64154baeb016))
* **py:** preserve legacy shims without wildcards ([b29800a](https://github.com/theory-cloud/TableTheory/commit/b29800af29339d4ecbf33e4207c809213b87dc80))
* **py:** reject unsupported union annotations and unify storage-type resolution ([64c2ad1](https://github.com/theory-cloud/TableTheory/commit/64c2ad1221416d650081f1a048c03404edb24751))
* **query:** keep native count gates green ([9fbac15](https://github.com/theory-cloud/TableTheory/commit/9fbac15eff90809139cd03dc0d648e40d8f09492))
* **release:** accept release-please first RC publishing ([e117879](https://github.com/theory-cloud/TableTheory/commit/e1178795dd6df7130cc6558a875b1ee4848f4701))
* **release:** accept release-please first RC publishing ([0d0873e](https://github.com/theory-cloud/TableTheory/commit/0d0873e9b8d6603d1ef9456053134a7796d7d50b))
* **release:** read branch-sync JSON from git refs ([c7da8e7](https://github.com/theory-cloud/TableTheory/commit/c7da8e7e37a04af6003735d04882ce8c79bb3818))
* **release:** read branch-sync JSON from git refs ([aec7779](https://github.com/theory-cloud/TableTheory/commit/aec7779fee10c21e59c45a9b022cc7cd14440a13))
* **release:** tolerate Python version path transition ([f698ffd](https://github.com/theory-cloud/TableTheory/commit/f698ffd3c1162c2c88b36a1756d4fe33dd1b4440))
* resolve PR export checks ([9c7bee4](https://github.com/theory-cloud/TableTheory/commit/9c7bee47f98869673c112900cb79113e05ce4fed))
* **rubric:** enforce generated model drift gate ([8c1673d](https://github.com/theory-cloud/TableTheory/commit/8c1673deedd16382388e8ad9fbc9060713b8409a))
* **testing:** return explicit error from DefaultDBFactory instead of nil DB ([a3bcb5b](https://github.com/theory-cloud/TableTheory/commit/a3bcb5beeb47fa44cd854294ac0a76b2822f369c))
* **transaction:** document non-atomic DB.Transaction and deprecate in favor of Transact() ([371cb04](https://github.com/theory-cloud/TableTheory/commit/371cb04628d77afc345b8eea4fb82ec22344d04c))
* **ts:** build package exports in unit test ([2a9ebb1](https://github.com/theory-cloud/TableTheory/commit/2a9ebb12109443e02125883e0e913d715c0b2a45))
* **ts:** distinguish version conflict errors ([e509a72](https://github.com/theory-cloud/TableTheory/commit/e509a7299a360d4365e626d79440fffc0a255829))

## [1.10.1](https://github.com/theory-cloud/TableTheory/compare/v1.10.0...v1.10.1) (2026-06-18)


### Bug Fixes

* harden release hygiene and derived key contracts ([ad7fc83](https://github.com/theory-cloud/TableTheory/commit/ad7fc839836b594738abc330f23d613ba564b7d7))
* **release:** allow cycle-state bootstrap repair ([5c32373](https://github.com/theory-cloud/TableTheory/commit/5c32373953d533b798eda265763f487af1276333))
* **release:** allow cycle-state bootstrap repair ([9429dfc](https://github.com/theory-cloud/TableTheory/commit/9429dfce5add1915d471a6910e0e4732f1f0a22d))
* **release:** repair promotion hygiene checks ([74a9eb7](https://github.com/theory-cloud/TableTheory/commit/74a9eb7665aa30f5557db864e418915be815569e))
* **release:** repair promotion hygiene checks ([03f82aa](https://github.com/theory-cloud/TableTheory/commit/03f82aa89dc3ebf0ddfb40294193a22cc6c9ac69))
* **release:** repair promotion hygiene checks ([cfb32d1](https://github.com/theory-cloud/TableTheory/commit/cfb32d12997969e5d3574bb675ef8f1ac26a22c2))
* **release:** scope main hygiene bootstrap ([474f2a9](https://github.com/theory-cloud/TableTheory/commit/474f2a95f663523d05179f04f23b50f28534e21b))
* **release:** validate cycle state target checkout ([02ed9a2](https://github.com/theory-cloud/TableTheory/commit/02ed9a23c2c38c46b65a76b2c75ea9e2fc4361a1))
* **release:** validate cycle state target checkout ([bec4917](https://github.com/theory-cloud/TableTheory/commit/bec4917f45890a7bad86e7724fafcd84c92a726c))
* **security:** clear rubric dependency scans ([a0f757b](https://github.com/theory-cloud/TableTheory/commit/a0f757bbe2c8cb2cd46b2301859ed51f29b46cee))
* **security:** clear TableTheory example dependency alerts ([2916ea5](https://github.com/theory-cloud/TableTheory/commit/2916ea575aa131c7e2192ca4d53c5c6be85e7eec))
* **security:** clear TableTheory example dependency alerts ([f0983b8](https://github.com/theory-cloud/TableTheory/commit/f0983b86873a3671e56d04f2c9d28ddcc7e451d5))
* **security:** recover release cycle for 1.10.1 ([a8e50d0](https://github.com/theory-cloud/TableTheory/commit/a8e50d0e9e733b359a58d37792ed9617456290db))
* **security:** recover TableTheory release cycle for 1.10.1 ([1c595da](https://github.com/theory-cloud/TableTheory/commit/1c595dafb03e765704453399b3e49ea012cce1b3))

## [1.10.1-rc.3](https://github.com/theory-cloud/TableTheory/compare/v1.10.1-rc.2...v1.10.1-rc.3) (2026-06-18)


### Bug Fixes

* **release:** repair promotion hygiene checks ([74a9eb7](https://github.com/theory-cloud/TableTheory/commit/74a9eb7665aa30f5557db864e418915be815569e))
* **release:** repair promotion hygiene checks ([cfb32d1](https://github.com/theory-cloud/TableTheory/commit/cfb32d12997969e5d3574bb675ef8f1ac26a22c2))

## [1.10.1-rc.2](https://github.com/theory-cloud/TableTheory/compare/v1.10.1-rc.1...v1.10.1-rc.2) (2026-06-18)


### Bug Fixes

* **security:** clear TableTheory example dependency alerts ([2916ea5](https://github.com/theory-cloud/TableTheory/commit/2916ea575aa131c7e2192ca4d53c5c6be85e7eec))
* **security:** clear TableTheory example dependency alerts ([f0983b8](https://github.com/theory-cloud/TableTheory/commit/f0983b86873a3671e56d04f2c9d28ddcc7e451d5))

## [1.10.1-rc.1](https://github.com/theory-cloud/TableTheory/compare/v1.10.0...v1.10.1-rc.1) (2026-06-18)


### Bug Fixes

* harden release hygiene and derived key contracts ([ad7fc83](https://github.com/theory-cloud/TableTheory/commit/ad7fc839836b594738abc330f23d613ba564b7d7))
* **security:** clear rubric dependency scans ([a0f757b](https://github.com/theory-cloud/TableTheory/commit/a0f757bbe2c8cb2cd46b2301859ed51f29b46cee))
* **security:** recover release cycle for 1.10.1 ([a8e50d0](https://github.com/theory-cloud/TableTheory/commit/a8e50d0e9e733b359a58d37792ed9617456290db))
* **security:** recover TableTheory release cycle for 1.10.1 ([1c595da](https://github.com/theory-cloud/TableTheory/commit/1c595dafb03e765704453399b3e49ea012cce1b3))

## [1.10.0](https://github.com/theory-cloud/TableTheory/compare/v1.9.4...v1.10.0) (2026-06-09)


### Features

* **keycontract:** add derived-key contract parity (THE-2032/THE-2041/THE-2042/THE-2043) ([7e99b12](https://github.com/theory-cloud/TableTheory/commit/7e99b129dc3254aa4d684ed98a0744de10c7055d))
* **keycontract:** define derived-key sidecar contract ([d86b715](https://github.com/theory-cloud/TableTheory/commit/d86b71590b16402cd3d45d9f248ed9d7e9ac0ddb))
* **keycontract:** generate ts key helpers ([4d2071f](https://github.com/theory-cloud/TableTheory/commit/4d2071f1d869a7c5a3c35aaed232ccd166e5ba0c))
* **ts:** add derived-key contract evaluator ([88fbc05](https://github.com/theory-cloud/TableTheory/commit/88fbc050b97c56dad58f6405c7faf56b9346384d))


### Bug Fixes

* **keycontract:** harden cross-runtime key transforms ([4bc99a4](https://github.com/theory-cloud/TableTheory/commit/4bc99a4f0c521da9321638da05f0497dff94ee17))

## [1.10.0-rc](https://github.com/theory-cloud/TableTheory/compare/v1.9.4...v1.10.0-rc) (2026-06-09)


### Features

* **keycontract:** add derived-key contract parity (THE-2032/THE-2041/THE-2042/THE-2043) ([7e99b12](https://github.com/theory-cloud/TableTheory/commit/7e99b129dc3254aa4d684ed98a0744de10c7055d))
* **keycontract:** define derived-key sidecar contract ([d86b715](https://github.com/theory-cloud/TableTheory/commit/d86b71590b16402cd3d45d9f248ed9d7e9ac0ddb))
* **keycontract:** generate ts key helpers ([4d2071f](https://github.com/theory-cloud/TableTheory/commit/4d2071f1d869a7c5a3c35aaed232ccd166e5ba0c))
* **ts:** add derived-key contract evaluator ([88fbc05](https://github.com/theory-cloud/TableTheory/commit/88fbc050b97c56dad58f6405c7faf56b9346384d))


### Bug Fixes

* **keycontract:** harden cross-runtime key transforms ([4bc99a4](https://github.com/theory-cloud/TableTheory/commit/4bc99a4f0c521da9321638da05f0497dff94ee17))

## [1.9.4](https://github.com/theory-cloud/TableTheory/compare/v1.9.3...v1.9.4) (2026-06-03)


### Bug Fixes

* **release:** accept release-please RC version shape ([7c519e7](https://github.com/theory-cloud/TableTheory/commit/7c519e741e9466d5ad2bb54c3aba3bbe352cc627))
* **release:** accept release-please RC version shape ([8b9edc7](https://github.com/theory-cloud/TableTheory/commit/8b9edc7dcdf0bea577a52b9b5b062b9d6b57f2e7))
* **release:** require release creation on gated promotions ([d4ef97c](https://github.com/theory-cloud/TableTheory/commit/d4ef97c81aeefe5fb7cc9110ac0c9f07e37b8e2a))
* **release:** require release creation on gated promotions ([e35acdd](https://github.com/theory-cloud/TableTheory/commit/e35acdd9cf1ce22dc0d7c10df91e0334a276d4d5))

## [1.9.4-rc](https://github.com/theory-cloud/TableTheory/compare/v1.9.3...v1.9.4-rc) (2026-06-03)


### Bug Fixes

* **release:** accept release-please RC version shape ([7c519e7](https://github.com/theory-cloud/TableTheory/commit/7c519e741e9466d5ad2bb54c3aba3bbe352cc627))
* **release:** accept release-please RC version shape ([8b9edc7](https://github.com/theory-cloud/TableTheory/commit/8b9edc7dcdf0bea577a52b9b5b062b9d6b57f2e7))
* **release:** require release creation on gated promotions ([d4ef97c](https://github.com/theory-cloud/TableTheory/commit/d4ef97c81aeefe5fb7cc9110ac0c9f07e37b8e2a))
* **release:** require release creation on gated promotions ([e35acdd](https://github.com/theory-cloud/TableTheory/commit/e35acdd9cf1ce22dc0d7c10df91e0334a276d4d5))

## [1.9.3](https://github.com/theory-cloud/TableTheory/compare/v1.9.1...v1.9.3) (2026-06-03)


### Bug Fixes

* adopt go1.26.4 toolchain to clear Go stdlib CVEs (GO-2026-5037/5038/5039) ([35a6149](https://github.com/theory-cloud/TableTheory/commit/35a61497585ed83d6c140cade71fd63777e95a9c))
* release go1.26.4 toolchain adoption as 1.9.2-rc.1 ([5060eed](https://github.com/theory-cloud/TableTheory/commit/5060eed52ebe1921f94d840676e644a485a0f48b))
* **release:** advance release lane to 1.9.3 ([5c9e9f5](https://github.com/theory-cloud/TableTheory/commit/5c9e9f5778dd43ef84b3bec7d51afb1743346eac))
* **release:** advance release lane to 1.9.3 ([0fffa03](https://github.com/theory-cloud/TableTheory/commit/0fffa03ce70580fd3c7fb7609203784b06471f69))
* **release:** allow pending stable promotion guard ([40c44a5](https://github.com/theory-cloud/TableTheory/commit/40c44a5ac779d4585eda53c8f4f2f6e1fe5a398a))
* **release:** carry CI-driven stable promotion to premain ([09e3c9e](https://github.com/theory-cloud/TableTheory/commit/09e3c9e613790f83a64cfd23c839b6428012b57c))
* **release:** detect exhausted immutable RC state ([f2ba073](https://github.com/theory-cloud/TableTheory/commit/f2ba0739b5b6e48d3afa0921e529b2f98c6d46f5))
* **release:** detect exhausted immutable RC state ([dc593a3](https://github.com/theory-cloud/TableTheory/commit/dc593a3b0f6ac47b4d6e643d6f4defd8309e9027))
* **release:** make stable promotion CI-driven ([325e3be](https://github.com/theory-cloud/TableTheory/commit/325e3be580f56b0d8ddaa55fe7a8d3e9288245fc))
* **release:** make stable promotion CI-driven ([f25efba](https://github.com/theory-cloud/TableTheory/commit/f25efbae55786e4eac8f904bb3d317a28b0f5f34))
* **release:** recover immutable RC publish flow ([bd2e481](https://github.com/theory-cloud/TableTheory/commit/bd2e481be6068d00307331e61849fbb2ba9d9b07))
* **release:** recover release cycle guardrails ([b32693a](https://github.com/theory-cloud/TableTheory/commit/b32693ad01d1c24169fde1bd61edc05d96a81490))
* **release:** recover release cycle guardrails ([df7e4f7](https://github.com/theory-cloud/TableTheory/commit/df7e4f71af65fb990e0ef2a42a77d12e8d5d2bae))
* **release:** sync premain baseline after stable releases ([9a26ea6](https://github.com/theory-cloud/TableTheory/commit/9a26ea63b26a6fee7ac274a97f43c26d349934a7))
* **release:** sync premain baseline after stable releases ([807442d](https://github.com/theory-cloud/TableTheory/commit/807442dc55aa38859e92beef79cb883d9e783bfe))

## [1.9.3-rc.1](https://github.com/theory-cloud/TableTheory/compare/v1.9.2-rc.1...v1.9.3-rc.1) (2026-06-03)


### Features

* add FaceTheory ISR MetaStore helper ([0812a68](https://github.com/theory-cloud/TableTheory/commit/0812a68b1203f9179d987dd62eb3529e0332d705))
* add TTL archival lifecycle support ([0f1b88d](https://github.com/theory-cloud/TableTheory/commit/0f1b88d7012ea3436964328a73978ff680137f94))
* add TTL archival lifecycle support ([22ffedc](https://github.com/theory-cloud/TableTheory/commit/22ffedcfccff7f4732eaad50473a89bcffd7815e))
* **dms:** add release-state contract foundation ([ce7d3d3](https://github.com/theory-cloud/TableTheory/commit/ce7d3d3961a36ca4a514faf08e89e1f1b9be4957))
* **dms:** add release-state write policy metadata ([c7862d0](https://github.com/theory-cloud/TableTheory/commit/c7862d0f9462aa49c2a4b2911470f5aaeae9fc28))
* **docs:** add Theory Cloud GitHub Pages site ([8f1b7ec](https://github.com/theory-cloud/TableTheory/commit/8f1b7ec0bc30df2024b2129ce78649e80221591f))
* **docs:** add Theory Cloud GitHub Pages site ([7a3fac9](https://github.com/theory-cloud/TableTheory/commit/7a3fac9138eba9901bc81efaedcd700148d3c118))
* **errors:** add release-state mutation errors ([1ce0a38](https://github.com/theory-cloud/TableTheory/commit/1ce0a38e6aae5e13de21ad7850809ed53a04ca32))
* FaceTheory ISR support (FT-T0..FT-T4) ([66eb65a](https://github.com/theory-cloud/TableTheory/commit/66eb65af9b253946c53f4f88af9dc10668e6d5bd))
* FT-T1 lease helper (Go) ([bb6860a](https://github.com/theory-cloud/TableTheory/commit/bb6860a46380f1227a067dd87ea9fd0d8c4f4f34))
* FT-T1 lease helper (Py) ([71b1c01](https://github.com/theory-cloud/TableTheory/commit/71b1c01ca9d8347e8443627c023d698f4ce4d34b))
* FT-T1 lease helper (TS) ([b04dbb1](https://github.com/theory-cloud/TableTheory/commit/b04dbb17cc72b25d0ba328680170b64fcc37efc6))
* **go:** add LambdaDB timeout configuration ([5b070f1](https://github.com/theory-cloud/TableTheory/commit/5b070f111b95651efab5315a39ca0ead13c87ee1))
* **go:** add opt-in flat encoding for anonymous embeds ([d25d85c](https://github.com/theory-cloud/TableTheory/commit/d25d85cc323a8c2e9c97fa20af24495f133d8c66))
* **go:** enforce release-state write policies ([15eaf11](https://github.com/theory-cloud/TableTheory/commit/15eaf1188c60612101ea0363a81e452f61d76735))
* **go:** enforce release-state write policies ([5d2c433](https://github.com/theory-cloud/TableTheory/commit/5d2c4332c68222948009c5a17469e62ae68e1d37))
* **go:** parse release-state write policy metadata ([c1f912b](https://github.com/theory-cloud/TableTheory/commit/c1f912b237dcfe25a8aa4700899d15ae8bc2277e))
* **mocks:** add transaction builder mock ([ea39672](https://github.com/theory-cloud/TableTheory/commit/ea39672edffd22bf24b1471e244c14b79f06211d))
* **mocks:** add transaction builder mock ([16ab5a5](https://github.com/theory-cloud/TableTheory/commit/16ab5a5d7b22d1087973f96a5c69b2c3a3796c3e))
* **py:** add lambda timeout helper ([d43d776](https://github.com/theory-cloud/TableTheory/commit/d43d776d4e156ce4473a4fe838ad125dec007397))
* **py:** enforce release-state write policies ([0cb8fd4](https://github.com/theory-cloud/TableTheory/commit/0cb8fd47ce53f813db2ba7f7d608c78c94c44371))
* **py:** enforce release-state write policies ([bde01a5](https://github.com/theory-cloud/TableTheory/commit/bde01a56ce8ffa1affda1a3c1bdab3c9df062aff))
* **releasestate:** add release-state helpers ([49bdc14](https://github.com/theory-cloud/TableTheory/commit/49bdc144cb6627d74d28a0e6535df67385e8c676))
* **releasestate:** add transactional transition helpers ([87a0fa6](https://github.com/theory-cloud/TableTheory/commit/87a0fa635ce8c2c7a4be5386ab5af38fcb9fd8f0))
* **releasestate:** validate provenance confidence metadata ([8228344](https://github.com/theory-cloud/TableTheory/commit/82283447200a6c3b96524cd7dd42511642bbf14e))
* **runtime:** add lambda timeout buffer parity ([ce82176](https://github.com/theory-cloud/TableTheory/commit/ce821765944b255bbe9437883c74386d5a5f6eeb))
* TableTheory FaceTheory ISR MetaStore ([f57744d](https://github.com/theory-cloud/TableTheory/commit/f57744d5275744d6399563d29f920bcc045a2f68))
* **ts:** enforce release-state write policies ([85c0ebe](https://github.com/theory-cloud/TableTheory/commit/85c0ebef53bb454d97fffa9d8da77ac975024110))
* **ts:** enforce release-state write policies ([45dba94](https://github.com/theory-cloud/TableTheory/commit/45dba949eb408d815315cc1f0c45f6be76207111))


### Bug Fixes

* add encrypted compat mode for legacy plaintext ([d42d1f5](https://github.com/theory-cloud/TableTheory/commit/d42d1f533e7966ee041829d9bc736d31a419c376))
* add first-class DynamORM naming support ([4ef6e22](https://github.com/theory-cloud/TableTheory/commit/4ef6e225941a93c34aa51f35c0418c8ac51c0499))
* address dependabot alerts 52-55 and pin Go 1.26.2 ([37e0fcb](https://github.com/theory-cloud/TableTheory/commit/37e0fcb982bd6dbf4d996d690b269daa067e4d2e))
* address nested naming review feedback ([2cccc21](https://github.com/theory-cloud/TableTheory/commit/2cccc2194943049f460b540b603db7d9ac6c26e0))
* address security/quality findings ([3b56fb4](https://github.com/theory-cloud/TableTheory/commit/3b56fb4986d2a0e93ced5c682caa2fd401a62087))
* address security/quality findings ([f7adaf7](https://github.com/theory-cloud/TableTheory/commit/f7adaf79d1e7248d3b2654f5c82b33f79cc6e4ac))
* adopt go1.26.4 toolchain to clear Go stdlib CVEs (GO-2026-5037/5038/5039) ([35a6149](https://github.com/theory-cloud/TableTheory/commit/35a61497585ed83d6c140cade71fd63777e95a9c))
* align multilang json field semantics ([4eb0a3b](https://github.com/theory-cloud/TableTheory/commit/4eb0a3bf89a8f12789806d4d1dbea4a6acd515a0))
* bump example cryptography dependency ([452c78f](https://github.com/theory-cloud/TableTheory/commit/452c78f03cdff5cbb2c9ca18b68ead69239fe53a))
* camel case nested dynamorm attributes ([4b24fe3](https://github.com/theory-cloud/TableTheory/commit/4b24fe3c0b016b55edcdd1444fad3b9eb57c6241))
* **ci:** add local theorycloud subtree staging for tabletheory ([0760427](https://github.com/theory-cloud/TableTheory/commit/0760427d60010f404c12443adc19e2ec6367da0f))
* **ci:** add local theorycloud subtree staging for tabletheory ([b7e6913](https://github.com/theory-cloud/TableTheory/commit/b7e6913cfee641cdda0f1975c4d7dd4f1cb054bf))
* **ci:** add theorycloud subtree sync and publish commands ([c205c38](https://github.com/theory-cloud/TableTheory/commit/c205c380aaa179ad654a855512d3f289d2baed03))
* **ci:** add theorycloud subtree sync and publish commands ([3a2c338](https://github.com/theory-cloud/TableTheory/commit/3a2c3381793c99648bd4347e36aea90ca3d6edc4))
* **ci:** align theorycloud publish workflow with KT role contract ([002dfd1](https://github.com/theory-cloud/TableTheory/commit/002dfd1fa23c6c1827022f2af5d7ba36a173e2b6)), closes [#135](https://github.com/theory-cloud/TableTheory/issues/135)
* **ci:** allow stable version alignment on premain promotion ([56984bd](https://github.com/theory-cloud/TableTheory/commit/56984bd4cec3490246b7aeed0b7e17de3268105f))
* **ci:** allow stable version alignment on premain promotion ([4f679a8](https://github.com/theory-cloud/TableTheory/commit/4f679a87f30e9bdb99539a0eeb65d396b2614fc9))
* **ci:** automate theorycloud subtree publishing for tabletheory ([7c47ed2](https://github.com/theory-cloud/TableTheory/commit/7c47ed26cf3e4c72ea67621912a3be8c455460ee))
* **ci:** automate theorycloud subtree publishing for tabletheory ([849c359](https://github.com/theory-cloud/TableTheory/commit/849c35967094a663e00ffc8418f781c8e6726968))
* **ci:** finalize theorycloud publish workflow against KT lab contract ([5f10fc0](https://github.com/theory-cloud/TableTheory/commit/5f10fc0f5271744bbf0f57c21ddaf65cd523129e))
* **ci:** make release assets immutable ([1ef4aca](https://github.com/theory-cloud/TableTheory/commit/1ef4aca7bbd6ef6fffe9a86b9f33b1c0c28e1e97))
* **ci:** make release assets immutable ([e9ad219](https://github.com/theory-cloud/TableTheory/commit/e9ad219f7d806e8faff7422c45ea2b1f066e3904))
* **ci:** make theorycloud publish helper awscurl-compatible ([87945e2](https://github.com/theory-cloud/TableTheory/commit/87945e28d020ff5c516f6c13b4fe6b4e29ff22c5))
* **ci:** publish pages from staging ([6fad410](https://github.com/theory-cloud/TableTheory/commit/6fad410eabcf5305782f019667bddd50a1728f61))
* **ci:** publish pages from staging ([720034c](https://github.com/theory-cloud/TableTheory/commit/720034c9b83989df45c2c1eecb440805d3b0d8fa))
* **ci:** retry git fetch in branch-version-sync ([1b4d855](https://github.com/theory-cloud/TableTheory/commit/1b4d8557fe66c5c333846469369d9e5285cc1232))
* **ci:** unblock dependency scan gates ([addb0e4](https://github.com/theory-cloud/TableTheory/commit/addb0e46088cd066440fff3ddc12747304749896))
* clear rubric failures locally ([2c39a7b](https://github.com/theory-cloud/TableTheory/commit/2c39a7bccbd70b6b8ffc0ee74328442f8eb0cc17))
* clear rubric lint regressions ([f40bb1f](https://github.com/theory-cloud/TableTheory/commit/f40bb1f923320cd03556a6ca7add6f6fe3b526d3))
* complete theorydb json field semantics ([93f36a1](https://github.com/theory-cloud/TableTheory/commit/93f36a179d5b36fc3d1f0c31fe69da0426fe5367))
* **deps:** address dependabot alerts 56 and 57 ([aa73fe8](https://github.com/theory-cloud/TableTheory/commit/aa73fe829a37be4e8c70b3855fdf45bb2def161b))
* **deps:** address dependabot alerts 56 and 57 ([df77c48](https://github.com/theory-cloud/TableTheory/commit/df77c48f831e8cd537c4aa8f26d2055251d86ec0))
* **deps:** patch fast xml builder advisories ([c212509](https://github.com/theory-cloud/TableTheory/commit/c2125093f8f0f30e36cfdfb88865afc0c91e5899))
* **deps:** release dependency security refresh ([bfba142](https://github.com/theory-cloud/TableTheory/commit/bfba14202b5470459ebe907faefc4c38a65db499))
* **deps:** release dependency security refresh ([d459e61](https://github.com/theory-cloud/TableTheory/commit/d459e61c557ebea5fb3f221eafec2c711234d4fc))
* **deps:** resolve npm audit vulnerabilities ([83fadbd](https://github.com/theory-cloud/TableTheory/commit/83fadbd3a7d5e8f3bab0fa85f0da4250bbb1e27a))
* **deps:** update python deps for security ([712cfb5](https://github.com/theory-cloud/TableTheory/commit/712cfb5b08c410d57bbc28bd6664768b2c74b30b))
* **dms:** complete release-state contract plumbing ([4560a6a](https://github.com/theory-cloud/TableTheory/commit/4560a6a03c8ceedbba47c21b4ffe2d18e37c3bbb))
* **docs:** align workflow and transaction docs ([e39b02e](https://github.com/theory-cloud/TableTheory/commit/e39b02e48eb0d13e06971ada2718dcb877deb268))
* **docs:** correct transaction and locking examples ([4af61ab](https://github.com/theory-cloud/TableTheory/commit/4af61abcc849c88c7d6821d70aab7f0f212508f6))
* **docs:** correct wheel-asset name, encryption descriptor, transactions, and update signatures ([1691abc](https://github.com/theory-cloud/TableTheory/commit/1691abcf294783abf9e2ec98450ea70df97ff07a))
* **docs:** narrow ttl and lifecycle claims ([3a4f464](https://github.com/theory-cloud/TableTheory/commit/3a4f4641d280aa1be515cc5d41d3696db76f65f4))
* **docs:** replace internal-doc links in subtree-published pages ([5af9535](https://github.com/theory-cloud/TableTheory/commit/5af9535eafe6b6c52e3af1daffc73b166e5c26fc))
* **docs:** replace invented APIs with the real public surface ([cc45c6e](https://github.com/theory-cloud/TableTheory/commit/cc45c6e7928fc99f933dbfe7e01b60257df4caef))
* **docs:** replace invented APIs with the real public surface ([dbf261a](https://github.com/theory-cloud/TableTheory/commit/dbf261a91279e3ee4e7a9f2e5989737e2b5d2d9a))
* **docs:** use markdown-file relative links across new content ([0b7c6e9](https://github.com/theory-cloud/TableTheory/commit/0b7c6e9d7a817ebebc8cf5541745dc3f17c5df03))
* **expr:** remap grouped filter placeholders on merge ([fd18b2a](https://github.com/theory-cloud/TableTheory/commit/fd18b2a097c26f7fdde4cf9fca216bf5cf8b02e1))
* **go:** add promoted-field plan for anonymous embeds ([0c6edbc](https://github.com/theory-cloud/TableTheory/commit/0c6edbca9ea3525b9693a452f6dd562949f393d0))
* **go:** restore rubric for promoted embed helper parity ([5f7b861](https://github.com/theory-cloud/TableTheory/commit/5f7b86101caf5ed26e1b1bd506dd914b5cfbb4a6))
* improved transaction handling ([30a5d7a](https://github.com/theory-cloud/TableTheory/commit/30a5d7acc371cbcbd38bee1d240e5eab24d49882))
* keep brace-expansion audit finding visible ([1b9d1f6](https://github.com/theory-cloud/TableTheory/commit/1b9d1f6e563e6975f66db147b278cb18c2e5fe82))
* keep brace-expansion audit finding visible (THE-1757) ([27e379c](https://github.com/theory-cloud/TableTheory/commit/27e379c138489b0f47d64239705b5c20b3d5ba7a))
* keep brace-expansion visible without failing SEC-2 ([158e3c5](https://github.com/theory-cloud/TableTheory/commit/158e3c5b72b61668c936451dd56e2de26d329c0f))
* **marshal:** preserve omitempty pointer zero values ([6d1077c](https://github.com/theory-cloud/TableTheory/commit/6d1077cd1d3928ca07a92a5dfcc6ace723da1d8f))
* **marshal:** preserve omitempty pointer zero values ([bf83062](https://github.com/theory-cloud/TableTheory/commit/bf83062d1f84d301b78597c102ceb408209aaf70))
* **marshal:** restore anonymous embed custom hook handling ([2a61893](https://github.com/theory-cloud/TableTheory/commit/2a61893fce94ad3184969b85fa6b88b147f20847))
* **marshal:** restore anonymous embed custom hook handling ([a60ccb4](https://github.com/theory-cloud/TableTheory/commit/a60ccb4272ed287421cc5b246addc0f7c2eb910c))
* **marshal:** share anonymous-embed field traversal across helpers ([384ccdc](https://github.com/theory-cloud/TableTheory/commit/384ccdcaab94cd688df045c0789b12edfe785d51))
* **mocks:** satisfy lint gates ([a9cd117](https://github.com/theory-cloud/TableTheory/commit/a9cd1170fc200489369b76f098635321ed3d81c0))
* **pages:** build docs at custom-domain root ([9c25333](https://github.com/theory-cloud/TableTheory/commit/9c253336aaaff867982c4c1c60edf09505183922))
* **pages:** build docs at custom-domain root ([1cd1e89](https://github.com/theory-cloud/TableTheory/commit/1cd1e89e01df6758ff4ff1af48bbcb1fc8bf7c93))
* **pages:** pin third-party action refs to commit SHAs ([4b2e477](https://github.com/theory-cloud/TableTheory/commit/4b2e4772cc12a47fb2f76eee75c5b8f90845caa1))
* pass SEC-2 dependency scans ([a3e0390](https://github.com/theory-cloud/TableTheory/commit/a3e0390d31d99435fd8c8aa7d48c2aeb7845d977))
* **premain:** restore prerelease version alignment ([9b07cdb](https://github.com/theory-cloud/TableTheory/commit/9b07cdb7df5e69be8012374f742d89252ffde942))
* **py:** execute shared P0 contract fixtures ([b2e72f7](https://github.com/theory-cloud/TableTheory/commit/b2e72f706f4b07eaf99498f70b4451d747ec8acb))
* **py:** reject lifecycle timestamp update tampering ([8448730](https://github.com/theory-cloud/TableTheory/commit/844873044c4f95efabebf1f02034873eefed2ff2))
* **py:** reject lifecycle timestamp update tampering (THE-1750) ([3835d07](https://github.com/theory-cloud/TableTheory/commit/3835d078337484a26974068f3114553491a98439))
* **query:** bind named updates to matched attribute names ([a054b34](https://github.com/theory-cloud/TableTheory/commit/a054b34004b47ace31a18608b87467674411e424))
* **query:** honor promoted anonymous embeds in public unmarshal helpers ([3128cc8](https://github.com/theory-cloud/TableTheory/commit/3128cc898bccbbda809de5dddfb9358f2883ca2e))
* **query:** make encrypted batch retries safe ([f6ec65c](https://github.com/theory-cloud/TableTheory/commit/f6ec65c158401b752c530a4b888ec020390edc41))
* **query:** make encrypted batch retries safe ([e343a29](https://github.com/theory-cloud/TableTheory/commit/e343a2917a7f0121818ebca9aaccbe57109ce0d5))
* **query:** migrate remaining anonymous-embed helper walkers ([7dbdd5f](https://github.com/theory-cloud/TableTheory/commit/7dbdd5f1957b99b9205495cb4370988423ad83d1))
* release go1.26.4 toolchain adoption as 1.9.2-rc.1 ([5060eed](https://github.com/theory-cloud/TableTheory/commit/5060eed52ebe1921f94d840676e644a485a0f48b))
* **release:** advance release lane to 1.9.3 ([5c9e9f5](https://github.com/theory-cloud/TableTheory/commit/5c9e9f5778dd43ef84b3bec7d51afb1743346eac))
* **release:** advance release lane to 1.9.3 ([0fffa03](https://github.com/theory-cloud/TableTheory/commit/0fffa03ce70580fd3c7fb7609203784b06471f69))
* **release:** allow pending stable promotion guard ([40c44a5](https://github.com/theory-cloud/TableTheory/commit/40c44a5ac779d4585eda53c8f4f2f6e1fe5a398a))
* **release:** carry CI-driven stable promotion to premain ([09e3c9e](https://github.com/theory-cloud/TableTheory/commit/09e3c9e613790f83a64cfd23c839b6428012b57c))
* **release:** detect exhausted immutable RC state ([f2ba073](https://github.com/theory-cloud/TableTheory/commit/f2ba0739b5b6e48d3afa0921e529b2f98c6d46f5))
* **release:** detect exhausted immutable RC state ([dc593a3](https://github.com/theory-cloud/TableTheory/commit/dc593a3b0f6ac47b4d6e643d6f4defd8309e9027))
* **release:** keep staging aligned with premain RC line ([ba9f9c6](https://github.com/theory-cloud/TableTheory/commit/ba9f9c697da23b746f5549114e4800331df0ee90))
* **release:** keep staging aligned with premain RC line ([9827164](https://github.com/theory-cloud/TableTheory/commit/9827164cfc907b56ca099afcfa312e40dfd53269))
* **release:** make stable promotion CI-driven ([325e3be](https://github.com/theory-cloud/TableTheory/commit/325e3be580f56b0d8ddaa55fe7a8d3e9288245fc))
* **release:** make stable promotion CI-driven ([f25efba](https://github.com/theory-cloud/TableTheory/commit/f25efbae55786e4eac8f904bb3d317a28b0f5f34))
* **release:** recover immutable RC publish flow ([bd2e481](https://github.com/theory-cloud/TableTheory/commit/bd2e481be6068d00307331e61849fbb2ba9d9b07))
* **release:** recover release cycle guardrails ([b32693a](https://github.com/theory-cloud/TableTheory/commit/b32693ad01d1c24169fde1bd61edc05d96a81490))
* **release:** recover release cycle guardrails ([df7e4f7](https://github.com/theory-cloud/TableTheory/commit/df7e4f71af65fb990e0ef2a42a77d12e8d5d2bae))
* **release:** reset premain manifest baseline ([33cf3bc](https://github.com/theory-cloud/TableTheory/commit/33cf3bce6460db569f017c3127a1606a2414c432))
* **release:** reset premain manifest baseline ([69020e6](https://github.com/theory-cloud/TableTheory/commit/69020e6ab46a9358f0d50347e62a2895a63ff5a2))
* **release:** sync premain baseline after stable releases ([9a26ea6](https://github.com/theory-cloud/TableTheory/commit/9a26ea63b26a6fee7ac274a97f43c26d349934a7))
* **release:** sync premain baseline after stable releases ([807442d](https://github.com/theory-cloud/TableTheory/commit/807442dc55aa38859e92beef79cb883d9e783bfe))
* remediate dependabot dependency alerts ([b9fce7b](https://github.com/theory-cloud/TableTheory/commit/b9fce7ba34b4a0b9a39405bc4020eb678637d9a7))
* remediate dependabot dependency alerts ([9a3dbcb](https://github.com/theory-cloud/TableTheory/commit/9a3dbcb3ec159568d12ea74aed6472d480767f5e))
* remediate rubric dependency scan failures ([0c6b9ee](https://github.com/theory-cloud/TableTheory/commit/0c6b9eec7d38719af075bb09a7908d0a97556ee8))
* remove unreachable json null branch return ([245429b](https://github.com/theory-cloud/TableTheory/commit/245429b8bdc9c3fb307253d44529a53cd1cc683c))
* remove unreachable json null branch return ([aa7902b](https://github.com/theory-cloud/TableTheory/commit/aa7902bfeb560a967408fe038193f8a7e77b5989))
* resolve rubric failures on dynamorm branch ([d2dd8e1](https://github.com/theory-cloud/TableTheory/commit/d2dd8e1da14a7d29eb88a1c53f3bc3eb2591bd9d))
* resolve security alerts in examples ([d986a2f](https://github.com/theory-cloud/TableTheory/commit/d986a2f07aace9a5e8262a3c8a039885885fc6a6))
* **runtime:** apply lambda timeout buffers once ([633cb39](https://github.com/theory-cloud/TableTheory/commit/633cb3923a04449fce837bec97317bb7b02d388e))
* **scripts:** reject symlinks in subtree staging ([91764cd](https://github.com/theory-cloud/TableTheory/commit/91764cd2bba3ef11e7326d4e6302bfd784286e5b))
* **scripts:** reject symlinks in subtree staging ([06747e6](https://github.com/theory-cloud/TableTheory/commit/06747e68a006537a26063fe26b395ac62c952918))
* **security:** bump Go toolchain to go1.25.7 ([033b62c](https://github.com/theory-cloud/TableTheory/commit/033b62cdb9551482020293e4a006e29adb601dac))
* **security:** clear rubric dependency scans ([bbf4481](https://github.com/theory-cloud/TableTheory/commit/bbf44812ff313b534a4d30c6d06cb51573da9b82))
* **security:** harden API key hashing ([2c47b6c](https://github.com/theory-cloud/TableTheory/commit/2c47b6c7dac1084b66448f81dc3d49ce4e4114e0))
* **security:** harden audit and lambda timeout guards ([0e05d23](https://github.com/theory-cloud/TableTheory/commit/0e05d23261b8d6aafa9511c72411d41c42fa5b10))
* **security:** harden protected write policies ([b5e2156](https://github.com/theory-cloud/TableTheory/commit/b5e2156749da4ef6e6de125173c865672811f756))
* **security:** harden protected write policies ([f021d85](https://github.com/theory-cloud/TableTheory/commit/f021d852e9d519e3c9c9f5b83ac14658d285e3bb))
* **security:** upgrade eslint and migrate to flat config ([50b44dc](https://github.com/theory-cloud/TableTheory/commit/50b44dc27e551691e946ea7b1251b25ad8980086))
* support map[string]any model round-trips ([9723c62](https://github.com/theory-cloud/TableTheory/commit/9723c628a0539133c7893a71b802d153fa0f37fd))
* **ts:** raise fast-xml-parser override for audit baseline ([c24b50b](https://github.com/theory-cloud/TableTheory/commit/c24b50bd64c5aad035d6bc6b6d62d051ef104b87))
* **ts:** reject raw transact updates on encrypted models ([f2bcf84](https://github.com/theory-cloud/TableTheory/commit/f2bcf84940b6137c406fbf4048052358210e0c90))
* **types:** decode promoted anonymous embed fields ([c8404d3](https://github.com/theory-cloud/TableTheory/commit/c8404d39e79b2d1eed92c9ad66439a066404c84e))
* unblock legacy naming and lambda KMS config ([897ea3c](https://github.com/theory-cloud/TableTheory/commit/897ea3cd37bff7bc795facc91a3b0451a693d817))

## [1.9.2-rc.1](https://github.com/theory-cloud/TableTheory/compare/v1.9.2-rc.1...v1.9.2-rc.1) (2026-06-03)


### Features

* add FaceTheory ISR MetaStore helper ([0812a68](https://github.com/theory-cloud/TableTheory/commit/0812a68b1203f9179d987dd62eb3529e0332d705))
* add TTL archival lifecycle support ([0f1b88d](https://github.com/theory-cloud/TableTheory/commit/0f1b88d7012ea3436964328a73978ff680137f94))
* add TTL archival lifecycle support ([22ffedc](https://github.com/theory-cloud/TableTheory/commit/22ffedcfccff7f4732eaad50473a89bcffd7815e))
* **dms:** add release-state contract foundation ([ce7d3d3](https://github.com/theory-cloud/TableTheory/commit/ce7d3d3961a36ca4a514faf08e89e1f1b9be4957))
* **dms:** add release-state write policy metadata ([c7862d0](https://github.com/theory-cloud/TableTheory/commit/c7862d0f9462aa49c2a4b2911470f5aaeae9fc28))
* **docs:** add Theory Cloud GitHub Pages site ([8f1b7ec](https://github.com/theory-cloud/TableTheory/commit/8f1b7ec0bc30df2024b2129ce78649e80221591f))
* **docs:** add Theory Cloud GitHub Pages site ([7a3fac9](https://github.com/theory-cloud/TableTheory/commit/7a3fac9138eba9901bc81efaedcd700148d3c118))
* **errors:** add release-state mutation errors ([1ce0a38](https://github.com/theory-cloud/TableTheory/commit/1ce0a38e6aae5e13de21ad7850809ed53a04ca32))
* FaceTheory ISR support (FT-T0..FT-T4) ([66eb65a](https://github.com/theory-cloud/TableTheory/commit/66eb65af9b253946c53f4f88af9dc10668e6d5bd))
* FT-T1 lease helper (Go) ([bb6860a](https://github.com/theory-cloud/TableTheory/commit/bb6860a46380f1227a067dd87ea9fd0d8c4f4f34))
* FT-T1 lease helper (Py) ([71b1c01](https://github.com/theory-cloud/TableTheory/commit/71b1c01ca9d8347e8443627c023d698f4ce4d34b))
* FT-T1 lease helper (TS) ([b04dbb1](https://github.com/theory-cloud/TableTheory/commit/b04dbb17cc72b25d0ba328680170b64fcc37efc6))
* **go:** add LambdaDB timeout configuration ([5b070f1](https://github.com/theory-cloud/TableTheory/commit/5b070f111b95651efab5315a39ca0ead13c87ee1))
* **go:** add opt-in flat encoding for anonymous embeds ([d25d85c](https://github.com/theory-cloud/TableTheory/commit/d25d85cc323a8c2e9c97fa20af24495f133d8c66))
* **go:** enforce release-state write policies ([15eaf11](https://github.com/theory-cloud/TableTheory/commit/15eaf1188c60612101ea0363a81e452f61d76735))
* **go:** enforce release-state write policies ([5d2c433](https://github.com/theory-cloud/TableTheory/commit/5d2c4332c68222948009c5a17469e62ae68e1d37))
* **go:** parse release-state write policy metadata ([c1f912b](https://github.com/theory-cloud/TableTheory/commit/c1f912b237dcfe25a8aa4700899d15ae8bc2277e))
* **mocks:** add transaction builder mock ([ea39672](https://github.com/theory-cloud/TableTheory/commit/ea39672edffd22bf24b1471e244c14b79f06211d))
* **mocks:** add transaction builder mock ([16ab5a5](https://github.com/theory-cloud/TableTheory/commit/16ab5a5d7b22d1087973f96a5c69b2c3a3796c3e))
* **py:** add lambda timeout helper ([d43d776](https://github.com/theory-cloud/TableTheory/commit/d43d776d4e156ce4473a4fe838ad125dec007397))
* **py:** enforce release-state write policies ([0cb8fd4](https://github.com/theory-cloud/TableTheory/commit/0cb8fd47ce53f813db2ba7f7d608c78c94c44371))
* **py:** enforce release-state write policies ([bde01a5](https://github.com/theory-cloud/TableTheory/commit/bde01a56ce8ffa1affda1a3c1bdab3c9df062aff))
* **releasestate:** add release-state helpers ([49bdc14](https://github.com/theory-cloud/TableTheory/commit/49bdc144cb6627d74d28a0e6535df67385e8c676))
* **releasestate:** add transactional transition helpers ([87a0fa6](https://github.com/theory-cloud/TableTheory/commit/87a0fa635ce8c2c7a4be5386ab5af38fcb9fd8f0))
* **releasestate:** validate provenance confidence metadata ([8228344](https://github.com/theory-cloud/TableTheory/commit/82283447200a6c3b96524cd7dd42511642bbf14e))
* **runtime:** add lambda timeout buffer parity ([ce82176](https://github.com/theory-cloud/TableTheory/commit/ce821765944b255bbe9437883c74386d5a5f6eeb))
* TableTheory FaceTheory ISR MetaStore ([f57744d](https://github.com/theory-cloud/TableTheory/commit/f57744d5275744d6399563d29f920bcc045a2f68))
* **ts:** enforce release-state write policies ([85c0ebe](https://github.com/theory-cloud/TableTheory/commit/85c0ebef53bb454d97fffa9d8da77ac975024110))
* **ts:** enforce release-state write policies ([45dba94](https://github.com/theory-cloud/TableTheory/commit/45dba949eb408d815315cc1f0c45f6be76207111))


### Bug Fixes

* add encrypted compat mode for legacy plaintext ([d42d1f5](https://github.com/theory-cloud/TableTheory/commit/d42d1f533e7966ee041829d9bc736d31a419c376))
* add first-class DynamORM naming support ([4ef6e22](https://github.com/theory-cloud/TableTheory/commit/4ef6e225941a93c34aa51f35c0418c8ac51c0499))
* address dependabot alerts 52-55 and pin Go 1.26.2 ([37e0fcb](https://github.com/theory-cloud/TableTheory/commit/37e0fcb982bd6dbf4d996d690b269daa067e4d2e))
* address nested naming review feedback ([2cccc21](https://github.com/theory-cloud/TableTheory/commit/2cccc2194943049f460b540b603db7d9ac6c26e0))
* address security/quality findings ([3b56fb4](https://github.com/theory-cloud/TableTheory/commit/3b56fb4986d2a0e93ced5c682caa2fd401a62087))
* address security/quality findings ([f7adaf7](https://github.com/theory-cloud/TableTheory/commit/f7adaf79d1e7248d3b2654f5c82b33f79cc6e4ac))
* adopt go1.26.4 toolchain to clear Go stdlib CVEs (GO-2026-5037/5038/5039) ([35a6149](https://github.com/theory-cloud/TableTheory/commit/35a61497585ed83d6c140cade71fd63777e95a9c))
* align multilang json field semantics ([4eb0a3b](https://github.com/theory-cloud/TableTheory/commit/4eb0a3bf89a8f12789806d4d1dbea4a6acd515a0))
* bump example cryptography dependency ([452c78f](https://github.com/theory-cloud/TableTheory/commit/452c78f03cdff5cbb2c9ca18b68ead69239fe53a))
* camel case nested dynamorm attributes ([4b24fe3](https://github.com/theory-cloud/TableTheory/commit/4b24fe3c0b016b55edcdd1444fad3b9eb57c6241))
* **ci:** add local theorycloud subtree staging for tabletheory ([0760427](https://github.com/theory-cloud/TableTheory/commit/0760427d60010f404c12443adc19e2ec6367da0f))
* **ci:** add local theorycloud subtree staging for tabletheory ([b7e6913](https://github.com/theory-cloud/TableTheory/commit/b7e6913cfee641cdda0f1975c4d7dd4f1cb054bf))
* **ci:** add theorycloud subtree sync and publish commands ([c205c38](https://github.com/theory-cloud/TableTheory/commit/c205c380aaa179ad654a855512d3f289d2baed03))
* **ci:** add theorycloud subtree sync and publish commands ([3a2c338](https://github.com/theory-cloud/TableTheory/commit/3a2c3381793c99648bd4347e36aea90ca3d6edc4))
* **ci:** align theorycloud publish workflow with KT role contract ([002dfd1](https://github.com/theory-cloud/TableTheory/commit/002dfd1fa23c6c1827022f2af5d7ba36a173e2b6)), closes [#135](https://github.com/theory-cloud/TableTheory/issues/135)
* **ci:** allow stable version alignment on premain promotion ([56984bd](https://github.com/theory-cloud/TableTheory/commit/56984bd4cec3490246b7aeed0b7e17de3268105f))
* **ci:** allow stable version alignment on premain promotion ([4f679a8](https://github.com/theory-cloud/TableTheory/commit/4f679a87f30e9bdb99539a0eeb65d396b2614fc9))
* **ci:** automate theorycloud subtree publishing for tabletheory ([7c47ed2](https://github.com/theory-cloud/TableTheory/commit/7c47ed26cf3e4c72ea67621912a3be8c455460ee))
* **ci:** automate theorycloud subtree publishing for tabletheory ([849c359](https://github.com/theory-cloud/TableTheory/commit/849c35967094a663e00ffc8418f781c8e6726968))
* **ci:** finalize theorycloud publish workflow against KT lab contract ([5f10fc0](https://github.com/theory-cloud/TableTheory/commit/5f10fc0f5271744bbf0f57c21ddaf65cd523129e))
* **ci:** make release assets immutable ([1ef4aca](https://github.com/theory-cloud/TableTheory/commit/1ef4aca7bbd6ef6fffe9a86b9f33b1c0c28e1e97))
* **ci:** make release assets immutable ([e9ad219](https://github.com/theory-cloud/TableTheory/commit/e9ad219f7d806e8faff7422c45ea2b1f066e3904))
* **ci:** make theorycloud publish helper awscurl-compatible ([87945e2](https://github.com/theory-cloud/TableTheory/commit/87945e28d020ff5c516f6c13b4fe6b4e29ff22c5))
* **ci:** publish pages from staging ([6fad410](https://github.com/theory-cloud/TableTheory/commit/6fad410eabcf5305782f019667bddd50a1728f61))
* **ci:** publish pages from staging ([720034c](https://github.com/theory-cloud/TableTheory/commit/720034c9b83989df45c2c1eecb440805d3b0d8fa))
* **ci:** retry git fetch in branch-version-sync ([1b4d855](https://github.com/theory-cloud/TableTheory/commit/1b4d8557fe66c5c333846469369d9e5285cc1232))
* **ci:** unblock dependency scan gates ([addb0e4](https://github.com/theory-cloud/TableTheory/commit/addb0e46088cd066440fff3ddc12747304749896))
* clear rubric failures locally ([2c39a7b](https://github.com/theory-cloud/TableTheory/commit/2c39a7bccbd70b6b8ffc0ee74328442f8eb0cc17))
* clear rubric lint regressions ([f40bb1f](https://github.com/theory-cloud/TableTheory/commit/f40bb1f923320cd03556a6ca7add6f6fe3b526d3))
* complete theorydb json field semantics ([93f36a1](https://github.com/theory-cloud/TableTheory/commit/93f36a179d5b36fc3d1f0c31fe69da0426fe5367))
* **deps:** address dependabot alerts 56 and 57 ([aa73fe8](https://github.com/theory-cloud/TableTheory/commit/aa73fe829a37be4e8c70b3855fdf45bb2def161b))
* **deps:** address dependabot alerts 56 and 57 ([df77c48](https://github.com/theory-cloud/TableTheory/commit/df77c48f831e8cd537c4aa8f26d2055251d86ec0))
* **deps:** patch fast xml builder advisories ([c212509](https://github.com/theory-cloud/TableTheory/commit/c2125093f8f0f30e36cfdfb88865afc0c91e5899))
* **deps:** release dependency security refresh ([bfba142](https://github.com/theory-cloud/TableTheory/commit/bfba14202b5470459ebe907faefc4c38a65db499))
* **deps:** release dependency security refresh ([d459e61](https://github.com/theory-cloud/TableTheory/commit/d459e61c557ebea5fb3f221eafec2c711234d4fc))
* **deps:** resolve npm audit vulnerabilities ([83fadbd](https://github.com/theory-cloud/TableTheory/commit/83fadbd3a7d5e8f3bab0fa85f0da4250bbb1e27a))
* **deps:** update python deps for security ([712cfb5](https://github.com/theory-cloud/TableTheory/commit/712cfb5b08c410d57bbc28bd6664768b2c74b30b))
* **dms:** complete release-state contract plumbing ([4560a6a](https://github.com/theory-cloud/TableTheory/commit/4560a6a03c8ceedbba47c21b4ffe2d18e37c3bbb))
* **docs:** align workflow and transaction docs ([e39b02e](https://github.com/theory-cloud/TableTheory/commit/e39b02e48eb0d13e06971ada2718dcb877deb268))
* **docs:** correct transaction and locking examples ([4af61ab](https://github.com/theory-cloud/TableTheory/commit/4af61abcc849c88c7d6821d70aab7f0f212508f6))
* **docs:** correct wheel-asset name, encryption descriptor, transactions, and update signatures ([1691abc](https://github.com/theory-cloud/TableTheory/commit/1691abcf294783abf9e2ec98450ea70df97ff07a))
* **docs:** narrow ttl and lifecycle claims ([3a4f464](https://github.com/theory-cloud/TableTheory/commit/3a4f4641d280aa1be515cc5d41d3696db76f65f4))
* **docs:** replace internal-doc links in subtree-published pages ([5af9535](https://github.com/theory-cloud/TableTheory/commit/5af9535eafe6b6c52e3af1daffc73b166e5c26fc))
* **docs:** replace invented APIs with the real public surface ([cc45c6e](https://github.com/theory-cloud/TableTheory/commit/cc45c6e7928fc99f933dbfe7e01b60257df4caef))
* **docs:** replace invented APIs with the real public surface ([dbf261a](https://github.com/theory-cloud/TableTheory/commit/dbf261a91279e3ee4e7a9f2e5989737e2b5d2d9a))
* **docs:** use markdown-file relative links across new content ([0b7c6e9](https://github.com/theory-cloud/TableTheory/commit/0b7c6e9d7a817ebebc8cf5541745dc3f17c5df03))
* **expr:** remap grouped filter placeholders on merge ([fd18b2a](https://github.com/theory-cloud/TableTheory/commit/fd18b2a097c26f7fdde4cf9fca216bf5cf8b02e1))
* **go:** add promoted-field plan for anonymous embeds ([0c6edbc](https://github.com/theory-cloud/TableTheory/commit/0c6edbca9ea3525b9693a452f6dd562949f393d0))
* **go:** restore rubric for promoted embed helper parity ([5f7b861](https://github.com/theory-cloud/TableTheory/commit/5f7b86101caf5ed26e1b1bd506dd914b5cfbb4a6))
* improved transaction handling ([30a5d7a](https://github.com/theory-cloud/TableTheory/commit/30a5d7acc371cbcbd38bee1d240e5eab24d49882))
* keep brace-expansion audit finding visible ([1b9d1f6](https://github.com/theory-cloud/TableTheory/commit/1b9d1f6e563e6975f66db147b278cb18c2e5fe82))
* keep brace-expansion audit finding visible (THE-1757) ([27e379c](https://github.com/theory-cloud/TableTheory/commit/27e379c138489b0f47d64239705b5c20b3d5ba7a))
* keep brace-expansion visible without failing SEC-2 ([158e3c5](https://github.com/theory-cloud/TableTheory/commit/158e3c5b72b61668c936451dd56e2de26d329c0f))
* **marshal:** preserve omitempty pointer zero values ([6d1077c](https://github.com/theory-cloud/TableTheory/commit/6d1077cd1d3928ca07a92a5dfcc6ace723da1d8f))
* **marshal:** preserve omitempty pointer zero values ([bf83062](https://github.com/theory-cloud/TableTheory/commit/bf83062d1f84d301b78597c102ceb408209aaf70))
* **marshal:** restore anonymous embed custom hook handling ([2a61893](https://github.com/theory-cloud/TableTheory/commit/2a61893fce94ad3184969b85fa6b88b147f20847))
* **marshal:** restore anonymous embed custom hook handling ([a60ccb4](https://github.com/theory-cloud/TableTheory/commit/a60ccb4272ed287421cc5b246addc0f7c2eb910c))
* **marshal:** share anonymous-embed field traversal across helpers ([384ccdc](https://github.com/theory-cloud/TableTheory/commit/384ccdcaab94cd688df045c0789b12edfe785d51))
* **mocks:** satisfy lint gates ([a9cd117](https://github.com/theory-cloud/TableTheory/commit/a9cd1170fc200489369b76f098635321ed3d81c0))
* **pages:** build docs at custom-domain root ([9c25333](https://github.com/theory-cloud/TableTheory/commit/9c253336aaaff867982c4c1c60edf09505183922))
* **pages:** build docs at custom-domain root ([1cd1e89](https://github.com/theory-cloud/TableTheory/commit/1cd1e89e01df6758ff4ff1af48bbcb1fc8bf7c93))
* **pages:** pin third-party action refs to commit SHAs ([4b2e477](https://github.com/theory-cloud/TableTheory/commit/4b2e4772cc12a47fb2f76eee75c5b8f90845caa1))
* pass SEC-2 dependency scans ([a3e0390](https://github.com/theory-cloud/TableTheory/commit/a3e0390d31d99435fd8c8aa7d48c2aeb7845d977))
* **premain:** restore prerelease version alignment ([9b07cdb](https://github.com/theory-cloud/TableTheory/commit/9b07cdb7df5e69be8012374f742d89252ffde942))
* **py:** execute shared P0 contract fixtures ([b2e72f7](https://github.com/theory-cloud/TableTheory/commit/b2e72f706f4b07eaf99498f70b4451d747ec8acb))
* **py:** reject lifecycle timestamp update tampering ([8448730](https://github.com/theory-cloud/TableTheory/commit/844873044c4f95efabebf1f02034873eefed2ff2))
* **py:** reject lifecycle timestamp update tampering (THE-1750) ([3835d07](https://github.com/theory-cloud/TableTheory/commit/3835d078337484a26974068f3114553491a98439))
* **query:** bind named updates to matched attribute names ([a054b34](https://github.com/theory-cloud/TableTheory/commit/a054b34004b47ace31a18608b87467674411e424))
* **query:** honor promoted anonymous embeds in public unmarshal helpers ([3128cc8](https://github.com/theory-cloud/TableTheory/commit/3128cc898bccbbda809de5dddfb9358f2883ca2e))
* **query:** make encrypted batch retries safe ([f6ec65c](https://github.com/theory-cloud/TableTheory/commit/f6ec65c158401b752c530a4b888ec020390edc41))
* **query:** make encrypted batch retries safe ([e343a29](https://github.com/theory-cloud/TableTheory/commit/e343a2917a7f0121818ebca9aaccbe57109ce0d5))
* **query:** migrate remaining anonymous-embed helper walkers ([7dbdd5f](https://github.com/theory-cloud/TableTheory/commit/7dbdd5f1957b99b9205495cb4370988423ad83d1))
* release go1.26.4 toolchain adoption as 1.9.2-rc.1 ([5060eed](https://github.com/theory-cloud/TableTheory/commit/5060eed52ebe1921f94d840676e644a485a0f48b))
* **release:** allow pending stable promotion guard ([40c44a5](https://github.com/theory-cloud/TableTheory/commit/40c44a5ac779d4585eda53c8f4f2f6e1fe5a398a))
* **release:** detect exhausted immutable RC state ([f2ba073](https://github.com/theory-cloud/TableTheory/commit/f2ba0739b5b6e48d3afa0921e529b2f98c6d46f5))
* **release:** detect exhausted immutable RC state ([dc593a3](https://github.com/theory-cloud/TableTheory/commit/dc593a3b0f6ac47b4d6e643d6f4defd8309e9027))
* **release:** keep staging aligned with premain RC line ([ba9f9c6](https://github.com/theory-cloud/TableTheory/commit/ba9f9c697da23b746f5549114e4800331df0ee90))
* **release:** keep staging aligned with premain RC line ([9827164](https://github.com/theory-cloud/TableTheory/commit/9827164cfc907b56ca099afcfa312e40dfd53269))
* **release:** recover immutable RC publish flow ([bd2e481](https://github.com/theory-cloud/TableTheory/commit/bd2e481be6068d00307331e61849fbb2ba9d9b07))
* **release:** recover release cycle guardrails ([b32693a](https://github.com/theory-cloud/TableTheory/commit/b32693ad01d1c24169fde1bd61edc05d96a81490))
* **release:** recover release cycle guardrails ([df7e4f7](https://github.com/theory-cloud/TableTheory/commit/df7e4f71af65fb990e0ef2a42a77d12e8d5d2bae))
* **release:** reset premain manifest baseline ([33cf3bc](https://github.com/theory-cloud/TableTheory/commit/33cf3bce6460db569f017c3127a1606a2414c432))
* **release:** reset premain manifest baseline ([69020e6](https://github.com/theory-cloud/TableTheory/commit/69020e6ab46a9358f0d50347e62a2895a63ff5a2))
* **release:** sync premain baseline after stable releases ([9a26ea6](https://github.com/theory-cloud/TableTheory/commit/9a26ea63b26a6fee7ac274a97f43c26d349934a7))
* **release:** sync premain baseline after stable releases ([807442d](https://github.com/theory-cloud/TableTheory/commit/807442dc55aa38859e92beef79cb883d9e783bfe))
* remediate dependabot dependency alerts ([b9fce7b](https://github.com/theory-cloud/TableTheory/commit/b9fce7ba34b4a0b9a39405bc4020eb678637d9a7))
* remediate dependabot dependency alerts ([9a3dbcb](https://github.com/theory-cloud/TableTheory/commit/9a3dbcb3ec159568d12ea74aed6472d480767f5e))
* remediate rubric dependency scan failures ([0c6b9ee](https://github.com/theory-cloud/TableTheory/commit/0c6b9eec7d38719af075bb09a7908d0a97556ee8))
* remove unreachable json null branch return ([245429b](https://github.com/theory-cloud/TableTheory/commit/245429b8bdc9c3fb307253d44529a53cd1cc683c))
* remove unreachable json null branch return ([aa7902b](https://github.com/theory-cloud/TableTheory/commit/aa7902bfeb560a967408fe038193f8a7e77b5989))
* resolve rubric failures on dynamorm branch ([d2dd8e1](https://github.com/theory-cloud/TableTheory/commit/d2dd8e1da14a7d29eb88a1c53f3bc3eb2591bd9d))
* resolve security alerts in examples ([d986a2f](https://github.com/theory-cloud/TableTheory/commit/d986a2f07aace9a5e8262a3c8a039885885fc6a6))
* **runtime:** apply lambda timeout buffers once ([633cb39](https://github.com/theory-cloud/TableTheory/commit/633cb3923a04449fce837bec97317bb7b02d388e))
* **scripts:** reject symlinks in subtree staging ([91764cd](https://github.com/theory-cloud/TableTheory/commit/91764cd2bba3ef11e7326d4e6302bfd784286e5b))
* **scripts:** reject symlinks in subtree staging ([06747e6](https://github.com/theory-cloud/TableTheory/commit/06747e68a006537a26063fe26b395ac62c952918))
* **security:** bump Go toolchain to go1.25.7 ([033b62c](https://github.com/theory-cloud/TableTheory/commit/033b62cdb9551482020293e4a006e29adb601dac))
* **security:** clear rubric dependency scans ([bbf4481](https://github.com/theory-cloud/TableTheory/commit/bbf44812ff313b534a4d30c6d06cb51573da9b82))
* **security:** harden API key hashing ([2c47b6c](https://github.com/theory-cloud/TableTheory/commit/2c47b6c7dac1084b66448f81dc3d49ce4e4114e0))
* **security:** harden audit and lambda timeout guards ([0e05d23](https://github.com/theory-cloud/TableTheory/commit/0e05d23261b8d6aafa9511c72411d41c42fa5b10))
* **security:** harden protected write policies ([b5e2156](https://github.com/theory-cloud/TableTheory/commit/b5e2156749da4ef6e6de125173c865672811f756))
* **security:** harden protected write policies ([f021d85](https://github.com/theory-cloud/TableTheory/commit/f021d852e9d519e3c9c9f5b83ac14658d285e3bb))
* **security:** upgrade eslint and migrate to flat config ([50b44dc](https://github.com/theory-cloud/TableTheory/commit/50b44dc27e551691e946ea7b1251b25ad8980086))
* support map[string]any model round-trips ([9723c62](https://github.com/theory-cloud/TableTheory/commit/9723c628a0539133c7893a71b802d153fa0f37fd))
* **ts:** raise fast-xml-parser override for audit baseline ([c24b50b](https://github.com/theory-cloud/TableTheory/commit/c24b50bd64c5aad035d6bc6b6d62d051ef104b87))
* **ts:** reject raw transact updates on encrypted models ([f2bcf84](https://github.com/theory-cloud/TableTheory/commit/f2bcf84940b6137c406fbf4048052358210e0c90))
* **types:** decode promoted anonymous embed fields ([c8404d3](https://github.com/theory-cloud/TableTheory/commit/c8404d39e79b2d1eed92c9ad66439a066404c84e))
* unblock legacy naming and lambda KMS config ([897ea3c](https://github.com/theory-cloud/TableTheory/commit/897ea3cd37bff7bc795facc91a3b0451a693d817))

## [1.9.2-rc.1](https://github.com/theory-cloud/TableTheory/compare/v1.9.1...v1.9.2-rc.1) (2026-06-03)


### Bug Fixes

* adopt go1.26.4 toolchain to clear Go stdlib CVEs (GO-2026-5037/5038/5039) ([35a6149](https://github.com/theory-cloud/TableTheory/commit/35a61497585ed83d6c140cade71fd63777e95a9c))
* release go1.26.4 toolchain adoption as 1.9.2-rc.1 ([5060eed](https://github.com/theory-cloud/TableTheory/commit/5060eed52ebe1921f94d840676e644a485a0f48b))
* **release:** allow pending stable promotion guard ([40c44a5](https://github.com/theory-cloud/TableTheory/commit/40c44a5ac779d4585eda53c8f4f2f6e1fe5a398a))
* **release:** recover release cycle guardrails ([b32693a](https://github.com/theory-cloud/TableTheory/commit/b32693ad01d1c24169fde1bd61edc05d96a81490))
* **release:** recover release cycle guardrails ([df7e4f7](https://github.com/theory-cloud/TableTheory/commit/df7e4f71af65fb990e0ef2a42a77d12e8d5d2bae))
* **release:** sync premain baseline after stable releases ([9a26ea6](https://github.com/theory-cloud/TableTheory/commit/9a26ea63b26a6fee7ac274a97f43c26d349934a7))
* **release:** sync premain baseline after stable releases ([807442d](https://github.com/theory-cloud/TableTheory/commit/807442dc55aa38859e92beef79cb883d9e783bfe))

## [1.9.1](https://github.com/theory-cloud/TableTheory/compare/v1.9.0...v1.9.1) (2026-05-30)


### Bug Fixes

* **ci:** publish pages from staging ([6fad410](https://github.com/theory-cloud/TableTheory/commit/6fad410eabcf5305782f019667bddd50a1728f61))
* keep brace-expansion audit finding visible ([1b9d1f6](https://github.com/theory-cloud/TableTheory/commit/1b9d1f6e563e6975f66db147b278cb18c2e5fe82))
* keep brace-expansion audit finding visible (THE-1757) ([27e379c](https://github.com/theory-cloud/TableTheory/commit/27e379c138489b0f47d64239705b5c20b3d5ba7a))
* keep brace-expansion visible without failing SEC-2 ([158e3c5](https://github.com/theory-cloud/TableTheory/commit/158e3c5b72b61668c936451dd56e2de26d329c0f))
* **pages:** build docs at custom-domain root ([9c25333](https://github.com/theory-cloud/TableTheory/commit/9c253336aaaff867982c4c1c60edf09505183922))
* **pages:** build docs at custom-domain root ([1cd1e89](https://github.com/theory-cloud/TableTheory/commit/1cd1e89e01df6758ff4ff1af48bbcb1fc8bf7c93))
* **py:** reject lifecycle timestamp update tampering ([8448730](https://github.com/theory-cloud/TableTheory/commit/844873044c4f95efabebf1f02034873eefed2ff2))
* **py:** reject lifecycle timestamp update tampering (THE-1750) ([3835d07](https://github.com/theory-cloud/TableTheory/commit/3835d078337484a26974068f3114553491a98439))

## [1.9.0-rc.2](https://github.com/theory-cloud/TableTheory/compare/v1.9.0-rc.1...v1.9.0-rc.2) (2026-05-30)


### Bug Fixes

* **ci:** publish pages from staging ([6fad410](https://github.com/theory-cloud/TableTheory/commit/6fad410eabcf5305782f019667bddd50a1728f61))
* **ci:** publish pages from staging ([720034c](https://github.com/theory-cloud/TableTheory/commit/720034c9b83989df45c2c1eecb440805d3b0d8fa))
* keep brace-expansion audit finding visible ([1b9d1f6](https://github.com/theory-cloud/TableTheory/commit/1b9d1f6e563e6975f66db147b278cb18c2e5fe82))
* keep brace-expansion audit finding visible (THE-1757) ([27e379c](https://github.com/theory-cloud/TableTheory/commit/27e379c138489b0f47d64239705b5c20b3d5ba7a))
* keep brace-expansion visible without failing SEC-2 ([158e3c5](https://github.com/theory-cloud/TableTheory/commit/158e3c5b72b61668c936451dd56e2de26d329c0f))
* **pages:** build docs at custom-domain root ([9c25333](https://github.com/theory-cloud/TableTheory/commit/9c253336aaaff867982c4c1c60edf09505183922))
* **pages:** build docs at custom-domain root ([1cd1e89](https://github.com/theory-cloud/TableTheory/commit/1cd1e89e01df6758ff4ff1af48bbcb1fc8bf7c93))
* **py:** reject lifecycle timestamp update tampering ([8448730](https://github.com/theory-cloud/TableTheory/commit/844873044c4f95efabebf1f02034873eefed2ff2))
* **py:** reject lifecycle timestamp update tampering (THE-1750) ([3835d07](https://github.com/theory-cloud/TableTheory/commit/3835d078337484a26974068f3114553491a98439))

## [1.9.0](https://github.com/theory-cloud/TableTheory/compare/v1.8.4...v1.9.0) (2026-05-28)


### Features

* **docs:** add Theory Cloud GitHub Pages site ([8f1b7ec](https://github.com/theory-cloud/TableTheory/commit/8f1b7ec0bc30df2024b2129ce78649e80221591f))
* **docs:** add Theory Cloud GitHub Pages site ([7a3fac9](https://github.com/theory-cloud/TableTheory/commit/7a3fac9138eba9901bc81efaedcd700148d3c118))


### Bug Fixes

* **docs:** align workflow and transaction docs ([e39b02e](https://github.com/theory-cloud/TableTheory/commit/e39b02e48eb0d13e06971ada2718dcb877deb268))
* **docs:** correct transaction and locking examples ([4af61ab](https://github.com/theory-cloud/TableTheory/commit/4af61abcc849c88c7d6821d70aab7f0f212508f6))
* **docs:** correct wheel-asset name, encryption descriptor, transactions, and update signatures ([1691abc](https://github.com/theory-cloud/TableTheory/commit/1691abcf294783abf9e2ec98450ea70df97ff07a))
* **docs:** narrow ttl and lifecycle claims ([3a4f464](https://github.com/theory-cloud/TableTheory/commit/3a4f4641d280aa1be515cc5d41d3696db76f65f4))
* **docs:** replace internal-doc links in subtree-published pages ([5af9535](https://github.com/theory-cloud/TableTheory/commit/5af9535eafe6b6c52e3af1daffc73b166e5c26fc))
* **docs:** replace invented APIs with the real public surface ([cc45c6e](https://github.com/theory-cloud/TableTheory/commit/cc45c6e7928fc99f933dbfe7e01b60257df4caef))
* **docs:** replace invented APIs with the real public surface ([dbf261a](https://github.com/theory-cloud/TableTheory/commit/dbf261a91279e3ee4e7a9f2e5989737e2b5d2d9a))
* **docs:** use markdown-file relative links across new content ([0b7c6e9](https://github.com/theory-cloud/TableTheory/commit/0b7c6e9d7a817ebebc8cf5541745dc3f17c5df03))
* **pages:** pin third-party action refs to commit SHAs ([4b2e477](https://github.com/theory-cloud/TableTheory/commit/4b2e4772cc12a47fb2f76eee75c5b8f90845caa1))
* **py:** execute shared P0 contract fixtures ([b2e72f7](https://github.com/theory-cloud/TableTheory/commit/b2e72f706f4b07eaf99498f70b4451d747ec8acb))

## [1.9.0-rc.1](https://github.com/theory-cloud/TableTheory/compare/v1.8.3-rc.1...v1.9.0-rc.1) (2026-05-28)


### Features

* **docs:** add Theory Cloud GitHub Pages site ([8f1b7ec](https://github.com/theory-cloud/TableTheory/commit/8f1b7ec0bc30df2024b2129ce78649e80221591f))
* **docs:** add Theory Cloud GitHub Pages site ([7a3fac9](https://github.com/theory-cloud/TableTheory/commit/7a3fac9138eba9901bc81efaedcd700148d3c118))


### Bug Fixes

* **docs:** align workflow and transaction docs ([e39b02e](https://github.com/theory-cloud/TableTheory/commit/e39b02e48eb0d13e06971ada2718dcb877deb268))
* **docs:** correct transaction and locking examples ([4af61ab](https://github.com/theory-cloud/TableTheory/commit/4af61abcc849c88c7d6821d70aab7f0f212508f6))
* **docs:** correct wheel-asset name, encryption descriptor, transactions, and update signatures ([1691abc](https://github.com/theory-cloud/TableTheory/commit/1691abcf294783abf9e2ec98450ea70df97ff07a))
* **docs:** narrow ttl and lifecycle claims ([3a4f464](https://github.com/theory-cloud/TableTheory/commit/3a4f4641d280aa1be515cc5d41d3696db76f65f4))
* **docs:** replace internal-doc links in subtree-published pages ([5af9535](https://github.com/theory-cloud/TableTheory/commit/5af9535eafe6b6c52e3af1daffc73b166e5c26fc))
* **docs:** replace invented APIs with the real public surface ([cc45c6e](https://github.com/theory-cloud/TableTheory/commit/cc45c6e7928fc99f933dbfe7e01b60257df4caef))
* **docs:** replace invented APIs with the real public surface ([dbf261a](https://github.com/theory-cloud/TableTheory/commit/dbf261a91279e3ee4e7a9f2e5989737e2b5d2d9a))
* **docs:** use markdown-file relative links across new content ([0b7c6e9](https://github.com/theory-cloud/TableTheory/commit/0b7c6e9d7a817ebebc8cf5541745dc3f17c5df03))
* **pages:** pin third-party action refs to commit SHAs ([4b2e477](https://github.com/theory-cloud/TableTheory/commit/4b2e4772cc12a47fb2f76eee75c5b8f90845caa1))
* **py:** execute shared P0 contract fixtures ([b2e72f7](https://github.com/theory-cloud/TableTheory/commit/b2e72f706f4b07eaf99498f70b4451d747ec8acb))

## [1.8.4](https://github.com/theory-cloud/TableTheory/compare/v1.8.3...v1.8.4) (2026-05-26)


### Bug Fixes

* **deps:** release dependency security refresh ([bfba142](https://github.com/theory-cloud/TableTheory/commit/bfba14202b5470459ebe907faefc4c38a65db499))
* **deps:** release dependency security refresh ([d459e61](https://github.com/theory-cloud/TableTheory/commit/d459e61c557ebea5fb3f221eafec2c711234d4fc))

## [1.8.3-rc.1](https://github.com/theory-cloud/TableTheory/compare/v1.8.3-rc...v1.8.3-rc.1) (2026-05-26)


### Bug Fixes

* **deps:** release dependency security refresh ([bfba142](https://github.com/theory-cloud/TableTheory/commit/bfba14202b5470459ebe907faefc4c38a65db499))
* **deps:** release dependency security refresh ([d459e61](https://github.com/theory-cloud/TableTheory/commit/d459e61c557ebea5fb3f221eafec2c711234d4fc))

## [1.8.3](https://github.com/theory-cloud/TableTheory/compare/v1.8.2...v1.8.3) (2026-05-15)


### Bug Fixes

* **security:** harden audit and lambda timeout guards ([0e05d23](https://github.com/theory-cloud/TableTheory/commit/0e05d23261b8d6aafa9511c72411d41c42fa5b10))

## [1.8.3-rc](https://github.com/theory-cloud/TableTheory/compare/v1.8.2...v1.8.3-rc) (2026-05-14)


### Bug Fixes

* **security:** harden audit and lambda timeout guards ([0e05d23](https://github.com/theory-cloud/TableTheory/commit/0e05d23261b8d6aafa9511c72411d41c42fa5b10))

## [1.8.2](https://github.com/theory-cloud/TableTheory/compare/v1.8.1...v1.8.2) (2026-05-10)


### Bug Fixes

* **deps:** patch fast xml builder advisories ([c212509](https://github.com/theory-cloud/TableTheory/commit/c2125093f8f0f30e36cfdfb88865afc0c91e5899))
* **query:** make encrypted batch retries safe ([f6ec65c](https://github.com/theory-cloud/TableTheory/commit/f6ec65c158401b752c530a4b888ec020390edc41))
* **query:** make encrypted batch retries safe ([e343a29](https://github.com/theory-cloud/TableTheory/commit/e343a2917a7f0121818ebca9aaccbe57109ce0d5))
* **security:** clear rubric dependency scans ([bbf4481](https://github.com/theory-cloud/TableTheory/commit/bbf44812ff313b534a4d30c6d06cb51573da9b82))

## [1.8.0-rc.2](https://github.com/theory-cloud/TableTheory/compare/v1.8.0-rc.1...v1.8.0-rc.2) (2026-05-10)


### Bug Fixes

* **deps:** patch fast xml builder advisories ([c212509](https://github.com/theory-cloud/TableTheory/commit/c2125093f8f0f30e36cfdfb88865afc0c91e5899))
* **query:** make encrypted batch retries safe ([f6ec65c](https://github.com/theory-cloud/TableTheory/commit/f6ec65c158401b752c530a4b888ec020390edc41))
* **query:** make encrypted batch retries safe ([e343a29](https://github.com/theory-cloud/TableTheory/commit/e343a2917a7f0121818ebca9aaccbe57109ce0d5))
* **security:** clear rubric dependency scans ([bbf4481](https://github.com/theory-cloud/TableTheory/commit/bbf44812ff313b534a4d30c6d06cb51573da9b82))

## [1.8.1](https://github.com/theory-cloud/TableTheory/compare/v1.8.0...v1.8.1) (2026-05-04)


### Bug Fixes

* **marshal:** preserve omitempty pointer zero values ([6d1077c](https://github.com/theory-cloud/TableTheory/commit/6d1077cd1d3928ca07a92a5dfcc6ace723da1d8f))
* **marshal:** preserve omitempty pointer zero values ([bf83062](https://github.com/theory-cloud/TableTheory/commit/bf83062d1f84d301b78597c102ceb408209aaf70))

## [1.8.0-rc.1](https://github.com/theory-cloud/TableTheory/compare/v1.8.0-rc...v1.8.0-rc.1) (2026-05-04)


### Bug Fixes

* **marshal:** preserve omitempty pointer zero values ([6d1077c](https://github.com/theory-cloud/TableTheory/commit/6d1077cd1d3928ca07a92a5dfcc6ace723da1d8f))
* **marshal:** preserve omitempty pointer zero values ([bf83062](https://github.com/theory-cloud/TableTheory/commit/bf83062d1f84d301b78597c102ceb408209aaf70))

## [1.8.0](https://github.com/theory-cloud/TableTheory/compare/v1.7.1...v1.8.0) (2026-04-30)


### Features

* **go:** add LambdaDB timeout configuration ([5b070f1](https://github.com/theory-cloud/TableTheory/commit/5b070f111b95651efab5315a39ca0ead13c87ee1))
* **py:** add lambda timeout helper ([d43d776](https://github.com/theory-cloud/TableTheory/commit/d43d776d4e156ce4473a4fe838ad125dec007397))
* **runtime:** add lambda timeout buffer parity ([ce82176](https://github.com/theory-cloud/TableTheory/commit/ce821765944b255bbe9437883c74386d5a5f6eeb))


### Bug Fixes

* **runtime:** apply lambda timeout buffers once ([633cb39](https://github.com/theory-cloud/TableTheory/commit/633cb3923a04449fce837bec97317bb7b02d388e))

## [1.8.0-rc](https://github.com/theory-cloud/TableTheory/compare/v1.7.1-rc...v1.8.0-rc) (2026-04-30)


### Features

* **go:** add LambdaDB timeout configuration ([5b070f1](https://github.com/theory-cloud/TableTheory/commit/5b070f111b95651efab5315a39ca0ead13c87ee1))
* **py:** add lambda timeout helper ([d43d776](https://github.com/theory-cloud/TableTheory/commit/d43d776d4e156ce4473a4fe838ad125dec007397))
* **runtime:** add lambda timeout buffer parity ([ce82176](https://github.com/theory-cloud/TableTheory/commit/ce821765944b255bbe9437883c74386d5a5f6eeb))


### Bug Fixes

* **runtime:** apply lambda timeout buffers once ([633cb39](https://github.com/theory-cloud/TableTheory/commit/633cb3923a04449fce837bec97317bb7b02d388e))

## [1.7.1](https://github.com/theory-cloud/TableTheory/compare/v1.7.0...v1.7.1) (2026-04-27)


### Bug Fixes

* **security:** harden protected write policies ([b5e2156](https://github.com/theory-cloud/TableTheory/commit/b5e2156749da4ef6e6de125173c865672811f756))
* **security:** harden protected write policies ([f021d85](https://github.com/theory-cloud/TableTheory/commit/f021d852e9d519e3c9c9f5b83ac14658d285e3bb))

## [1.7.1-rc](https://github.com/theory-cloud/TableTheory/compare/v1.7.0...v1.7.1-rc) (2026-04-27)


### Bug Fixes

* **security:** harden protected write policies ([b5e2156](https://github.com/theory-cloud/TableTheory/commit/b5e2156749da4ef6e6de125173c865672811f756))
* **security:** harden protected write policies ([f021d85](https://github.com/theory-cloud/TableTheory/commit/f021d852e9d519e3c9c9f5b83ac14658d285e3bb))

## [1.7.0](https://github.com/theory-cloud/TableTheory/compare/v1.6.1...v1.7.0) (2026-04-25)


### Features

* **dms:** add release-state contract foundation ([ce7d3d3](https://github.com/theory-cloud/TableTheory/commit/ce7d3d3961a36ca4a514faf08e89e1f1b9be4957))
* **dms:** add release-state write policy metadata ([c7862d0](https://github.com/theory-cloud/TableTheory/commit/c7862d0f9462aa49c2a4b2911470f5aaeae9fc28))
* **errors:** add release-state mutation errors ([1ce0a38](https://github.com/theory-cloud/TableTheory/commit/1ce0a38e6aae5e13de21ad7850809ed53a04ca32))
* **go:** enforce release-state write policies ([15eaf11](https://github.com/theory-cloud/TableTheory/commit/15eaf1188c60612101ea0363a81e452f61d76735))
* **go:** enforce release-state write policies ([5d2c433](https://github.com/theory-cloud/TableTheory/commit/5d2c4332c68222948009c5a17469e62ae68e1d37))
* **go:** parse release-state write policy metadata ([c1f912b](https://github.com/theory-cloud/TableTheory/commit/c1f912b237dcfe25a8aa4700899d15ae8bc2277e))
* **py:** enforce release-state write policies ([0cb8fd4](https://github.com/theory-cloud/TableTheory/commit/0cb8fd47ce53f813db2ba7f7d608c78c94c44371))
* **py:** enforce release-state write policies ([bde01a5](https://github.com/theory-cloud/TableTheory/commit/bde01a56ce8ffa1affda1a3c1bdab3c9df062aff))
* **releasestate:** add release-state helpers ([49bdc14](https://github.com/theory-cloud/TableTheory/commit/49bdc144cb6627d74d28a0e6535df67385e8c676))
* **releasestate:** add transactional transition helpers ([87a0fa6](https://github.com/theory-cloud/TableTheory/commit/87a0fa635ce8c2c7a4be5386ab5af38fcb9fd8f0))
* **releasestate:** validate provenance confidence metadata ([8228344](https://github.com/theory-cloud/TableTheory/commit/82283447200a6c3b96524cd7dd42511642bbf14e))
* **ts:** enforce release-state write policies ([85c0ebe](https://github.com/theory-cloud/TableTheory/commit/85c0ebef53bb454d97fffa9d8da77ac975024110))
* **ts:** enforce release-state write policies ([45dba94](https://github.com/theory-cloud/TableTheory/commit/45dba949eb408d815315cc1f0c45f6be76207111))


### Bug Fixes

* **deps:** address dependabot alerts 56 and 57 ([aa73fe8](https://github.com/theory-cloud/TableTheory/commit/aa73fe829a37be4e8c70b3855fdf45bb2def161b))
* **deps:** address dependabot alerts 56 and 57 ([df77c48](https://github.com/theory-cloud/TableTheory/commit/df77c48f831e8cd537c4aa8f26d2055251d86ec0))
* **dms:** complete release-state contract plumbing ([4560a6a](https://github.com/theory-cloud/TableTheory/commit/4560a6a03c8ceedbba47c21b4ffe2d18e37c3bbb))

## [1.6.1](https://github.com/theory-cloud/TableTheory/compare/v1.6.0...v1.6.1) (2026-04-23)


### Bug Fixes

* **expr:** remap grouped filter placeholders on merge ([fd18b2a](https://github.com/theory-cloud/TableTheory/commit/fd18b2a097c26f7fdde4cf9fca216bf5cf8b02e1))
* **marshal:** restore anonymous embed custom hook handling ([2a61893](https://github.com/theory-cloud/TableTheory/commit/2a61893fce94ad3184969b85fa6b88b147f20847))
* **marshal:** restore anonymous embed custom hook handling ([a60ccb4](https://github.com/theory-cloud/TableTheory/commit/a60ccb4272ed287421cc5b246addc0f7c2eb910c))
* **query:** bind named updates to matched attribute names ([a054b34](https://github.com/theory-cloud/TableTheory/commit/a054b34004b47ace31a18608b87467674411e424))
* **scripts:** reject symlinks in subtree staging ([91764cd](https://github.com/theory-cloud/TableTheory/commit/91764cd2bba3ef11e7326d4e6302bfd784286e5b))
* **scripts:** reject symlinks in subtree staging ([06747e6](https://github.com/theory-cloud/TableTheory/commit/06747e68a006537a26063fe26b395ac62c952918))
* **ts:** raise fast-xml-parser override for audit baseline ([c24b50b](https://github.com/theory-cloud/TableTheory/commit/c24b50bd64c5aad035d6bc6b6d62d051ef104b87))
* **ts:** reject raw transact updates on encrypted models ([f2bcf84](https://github.com/theory-cloud/TableTheory/commit/f2bcf84940b6137c406fbf4048052358210e0c90))

## [1.6.0-rc.1](https://github.com/theory-cloud/TableTheory/compare/v1.6.0-rc...v1.6.0-rc.1) (2026-04-23)


### Bug Fixes

* **expr:** remap grouped filter placeholders on merge ([fd18b2a](https://github.com/theory-cloud/TableTheory/commit/fd18b2a097c26f7fdde4cf9fca216bf5cf8b02e1))
* **marshal:** restore anonymous embed custom hook handling ([2a61893](https://github.com/theory-cloud/TableTheory/commit/2a61893fce94ad3184969b85fa6b88b147f20847))
* **marshal:** restore anonymous embed custom hook handling ([a60ccb4](https://github.com/theory-cloud/TableTheory/commit/a60ccb4272ed287421cc5b246addc0f7c2eb910c))
* **query:** bind named updates to matched attribute names ([a054b34](https://github.com/theory-cloud/TableTheory/commit/a054b34004b47ace31a18608b87467674411e424))
* **scripts:** reject symlinks in subtree staging ([91764cd](https://github.com/theory-cloud/TableTheory/commit/91764cd2bba3ef11e7326d4e6302bfd784286e5b))
* **scripts:** reject symlinks in subtree staging ([06747e6](https://github.com/theory-cloud/TableTheory/commit/06747e68a006537a26063fe26b395ac62c952918))
* **ts:** raise fast-xml-parser override for audit baseline ([c24b50b](https://github.com/theory-cloud/TableTheory/commit/c24b50bd64c5aad035d6bc6b6d62d051ef104b87))
* **ts:** reject raw transact updates on encrypted models ([f2bcf84](https://github.com/theory-cloud/TableTheory/commit/f2bcf84940b6137c406fbf4048052358210e0c90))

## [1.6.0](https://github.com/theory-cloud/TableTheory/compare/v1.5.5...v1.6.0) (2026-04-18)


### Features

* **go:** add opt-in flat encoding for anonymous embeds ([d25d85c](https://github.com/theory-cloud/TableTheory/commit/d25d85cc323a8c2e9c97fa20af24495f133d8c66))


### Bug Fixes

* **go:** add promoted-field plan for anonymous embeds ([0c6edbc](https://github.com/theory-cloud/TableTheory/commit/0c6edbca9ea3525b9693a452f6dd562949f393d0))
* **go:** restore rubric for promoted embed helper parity ([5f7b861](https://github.com/theory-cloud/TableTheory/commit/5f7b86101caf5ed26e1b1bd506dd914b5cfbb4a6))
* **marshal:** share anonymous-embed field traversal across helpers ([384ccdc](https://github.com/theory-cloud/TableTheory/commit/384ccdcaab94cd688df045c0789b12edfe785d51))
* **query:** honor promoted anonymous embeds in public unmarshal helpers ([3128cc8](https://github.com/theory-cloud/TableTheory/commit/3128cc898bccbbda809de5dddfb9358f2883ca2e))
* **query:** migrate remaining anonymous-embed helper walkers ([7dbdd5f](https://github.com/theory-cloud/TableTheory/commit/7dbdd5f1957b99b9205495cb4370988423ad83d1))
* **types:** decode promoted anonymous embed fields ([c8404d3](https://github.com/theory-cloud/TableTheory/commit/c8404d39e79b2d1eed92c9ad66439a066404c84e))

## [1.6.0-rc](https://github.com/theory-cloud/TableTheory/compare/v1.5.5-rc...v1.6.0-rc) (2026-04-18)


### Features

* **go:** add opt-in flat encoding for anonymous embeds ([d25d85c](https://github.com/theory-cloud/TableTheory/commit/d25d85cc323a8c2e9c97fa20af24495f133d8c66))


### Bug Fixes

* **go:** add promoted-field plan for anonymous embeds ([0c6edbc](https://github.com/theory-cloud/TableTheory/commit/0c6edbca9ea3525b9693a452f6dd562949f393d0))
* **go:** restore rubric for promoted embed helper parity ([5f7b861](https://github.com/theory-cloud/TableTheory/commit/5f7b86101caf5ed26e1b1bd506dd914b5cfbb4a6))
* **marshal:** share anonymous-embed field traversal across helpers ([384ccdc](https://github.com/theory-cloud/TableTheory/commit/384ccdcaab94cd688df045c0789b12edfe785d51))
* **query:** honor promoted anonymous embeds in public unmarshal helpers ([3128cc8](https://github.com/theory-cloud/TableTheory/commit/3128cc898bccbbda809de5dddfb9358f2883ca2e))
* **query:** migrate remaining anonymous-embed helper walkers ([7dbdd5f](https://github.com/theory-cloud/TableTheory/commit/7dbdd5f1957b99b9205495cb4370988423ad83d1))
* **types:** decode promoted anonymous embed fields ([c8404d3](https://github.com/theory-cloud/TableTheory/commit/c8404d39e79b2d1eed92c9ad66439a066404c84e))

## [1.5.5-rc](https://github.com/theory-cloud/TableTheory/compare/v1.5.4...v1.5.5-rc) (2026-04-14)


### Bug Fixes

* **ci:** add local theorycloud subtree staging for tabletheory ([0760427](https://github.com/theory-cloud/TableTheory/commit/0760427d60010f404c12443adc19e2ec6367da0f))
* **ci:** add local theorycloud subtree staging for tabletheory ([b7e6913](https://github.com/theory-cloud/TableTheory/commit/b7e6913cfee641cdda0f1975c4d7dd4f1cb054bf))
* **ci:** add theorycloud subtree sync and publish commands ([c205c38](https://github.com/theory-cloud/TableTheory/commit/c205c380aaa179ad654a855512d3f289d2baed03))
* **ci:** add theorycloud subtree sync and publish commands ([3a2c338](https://github.com/theory-cloud/TableTheory/commit/3a2c3381793c99648bd4347e36aea90ca3d6edc4))
* **ci:** align theorycloud publish workflow with KT role contract ([002dfd1](https://github.com/theory-cloud/TableTheory/commit/002dfd1fa23c6c1827022f2af5d7ba36a173e2b6)), closes [#135](https://github.com/theory-cloud/TableTheory/issues/135)
* **ci:** automate theorycloud subtree publishing for tabletheory ([7c47ed2](https://github.com/theory-cloud/TableTheory/commit/7c47ed26cf3e4c72ea67621912a3be8c455460ee))
* **ci:** automate theorycloud subtree publishing for tabletheory ([849c359](https://github.com/theory-cloud/TableTheory/commit/849c35967094a663e00ffc8418f781c8e6726968))
* **ci:** finalize theorycloud publish workflow against KT lab contract ([5f10fc0](https://github.com/theory-cloud/TableTheory/commit/5f10fc0f5271744bbf0f57c21ddaf65cd523129e))
* **ci:** make theorycloud publish helper awscurl-compatible ([87945e2](https://github.com/theory-cloud/TableTheory/commit/87945e28d020ff5c516f6c13b4fe6b4e29ff22c5))

## [1.5.4](https://github.com/theory-cloud/TableTheory/compare/v1.5.3...v1.5.4) (2026-04-13)


### Bug Fixes

* align multilang json field semantics ([4eb0a3b](https://github.com/theory-cloud/TableTheory/commit/4eb0a3bf89a8f12789806d4d1dbea4a6acd515a0))
* clear rubric failures locally ([2c39a7b](https://github.com/theory-cloud/TableTheory/commit/2c39a7bccbd70b6b8ffc0ee74328442f8eb0cc17))
* complete theorydb json field semantics ([93f36a1](https://github.com/theory-cloud/TableTheory/commit/93f36a179d5b36fc3d1f0c31fe69da0426fe5367))
* remove unreachable json null branch return ([245429b](https://github.com/theory-cloud/TableTheory/commit/245429b8bdc9c3fb307253d44529a53cd1cc683c))
* remove unreachable json null branch return ([aa7902b](https://github.com/theory-cloud/TableTheory/commit/aa7902bfeb560a967408fe038193f8a7e77b5989))
* support map[string]any model round-trips ([9723c62](https://github.com/theory-cloud/TableTheory/commit/9723c628a0539133c7893a71b802d153fa0f37fd))

## [1.5.3](https://github.com/theory-cloud/TableTheory/compare/v1.5.2...v1.5.3) (2026-04-09)


### Bug Fixes

* address dependabot alerts 52-55 and pin Go 1.26.2 ([37e0fcb](https://github.com/theory-cloud/TableTheory/commit/37e0fcb982bd6dbf4d996d690b269daa067e4d2e))

## [1.5.2](https://github.com/theory-cloud/TableTheory/compare/v1.5.1...v1.5.2) (2026-04-03)


### Bug Fixes

* add first-class DynamORM naming support ([4ef6e22](https://github.com/theory-cloud/TableTheory/commit/4ef6e225941a93c34aa51f35c0418c8ac51c0499))
* address nested naming review feedback ([2cccc21](https://github.com/theory-cloud/TableTheory/commit/2cccc2194943049f460b540b603db7d9ac6c26e0))
* bump example cryptography dependency ([452c78f](https://github.com/theory-cloud/TableTheory/commit/452c78f03cdff5cbb2c9ca18b68ead69239fe53a))
* camel case nested dynamorm attributes ([4b24fe3](https://github.com/theory-cloud/TableTheory/commit/4b24fe3c0b016b55edcdd1444fad3b9eb57c6241))
* clear rubric lint regressions ([f40bb1f](https://github.com/theory-cloud/TableTheory/commit/f40bb1f923320cd03556a6ca7add6f6fe3b526d3))
* resolve rubric failures on dynamorm branch ([d2dd8e1](https://github.com/theory-cloud/TableTheory/commit/d2dd8e1da14a7d29eb88a1c53f3bc3eb2591bd9d))
* resolve security alerts in examples ([d986a2f](https://github.com/theory-cloud/TableTheory/commit/d986a2f07aace9a5e8262a3c8a039885885fc6a6))

## [1.5.1](https://github.com/theory-cloud/TableTheory/compare/v1.5.0...v1.5.1) (2026-03-28)


### Bug Fixes

* **ci:** unblock dependency scan gates ([addb0e4](https://github.com/theory-cloud/TableTheory/commit/addb0e46088cd066440fff3ddc12747304749896))
* remediate dependabot dependency alerts ([b9fce7b](https://github.com/theory-cloud/TableTheory/commit/b9fce7ba34b4a0b9a39405bc4020eb678637d9a7))
* remediate dependabot dependency alerts ([9a3dbcb](https://github.com/theory-cloud/TableTheory/commit/9a3dbcb3ec159568d12ea74aed6472d480767f5e))

## [1.5.0](https://github.com/theory-cloud/TableTheory/compare/v1.4.2...v1.5.0) (2026-03-23)


### Features

* add TTL archival lifecycle support ([0f1b88d](https://github.com/theory-cloud/TableTheory/commit/0f1b88d7012ea3436964328a73978ff680137f94))
* add TTL archival lifecycle support ([22ffedc](https://github.com/theory-cloud/TableTheory/commit/22ffedcfccff7f4732eaad50473a89bcffd7815e))


### Bug Fixes

* remediate rubric dependency scan failures ([0c6b9ee](https://github.com/theory-cloud/TableTheory/commit/0c6b9eec7d38719af075bb09a7908d0a97556ee8))

## [1.5.0-rc](https://github.com/theory-cloud/TableTheory/compare/v1.4.2...v1.5.0-rc) (2026-03-23)


### Features

* add TTL archival lifecycle support ([0f1b88d](https://github.com/theory-cloud/TableTheory/commit/0f1b88d7012ea3436964328a73978ff680137f94))
* add TTL archival lifecycle support ([22ffedc](https://github.com/theory-cloud/TableTheory/commit/22ffedcfccff7f4732eaad50473a89bcffd7815e))


### Bug Fixes

* remediate rubric dependency scan failures ([0c6b9ee](https://github.com/theory-cloud/TableTheory/commit/0c6b9eec7d38719af075bb09a7908d0a97556ee8))

## [1.4.2](https://github.com/theory-cloud/TableTheory/compare/v1.4.1...v1.4.2) (2026-03-05)


### Bug Fixes

* add encrypted compat mode for legacy plaintext ([d42d1f5](https://github.com/theory-cloud/TableTheory/commit/d42d1f533e7966ee041829d9bc736d31a419c376))
* **ci:** allow stable version alignment on premain promotion ([56984bd](https://github.com/theory-cloud/TableTheory/commit/56984bd4cec3490246b7aeed0b7e17de3268105f))
* **ci:** allow stable version alignment on premain promotion ([4f679a8](https://github.com/theory-cloud/TableTheory/commit/4f679a87f30e9bdb99539a0eeb65d396b2614fc9))

## [1.4.1](https://github.com/theory-cloud/TableTheory/compare/v1.4.0...v1.4.1) (2026-02-24)


### Bug Fixes

* unblock legacy naming and lambda KMS config ([897ea3c](https://github.com/theory-cloud/TableTheory/commit/897ea3cd37bff7bc795facc91a3b0451a693d817))

## [1.4.1-rc](https://github.com/theory-cloud/TableTheory/compare/v1.4.0...v1.4.1-rc) (2026-02-24)


### Bug Fixes

* unblock legacy naming and lambda KMS config ([897ea3c](https://github.com/theory-cloud/TableTheory/commit/897ea3cd37bff7bc795facc91a3b0451a693d817))

## [1.4.0](https://github.com/theory-cloud/TableTheory/compare/v1.3.0...v1.4.0) (2026-02-14)


### Features

* add FaceTheory ISR MetaStore helper ([0812a68](https://github.com/theory-cloud/TableTheory/commit/0812a68b1203f9179d987dd62eb3529e0332d705))
* TableTheory FaceTheory ISR MetaStore ([f57744d](https://github.com/theory-cloud/TableTheory/commit/f57744d5275744d6399563d29f920bcc045a2f68))


### Bug Fixes

* **deps:** resolve npm audit vulnerabilities ([83fadbd](https://github.com/theory-cloud/TableTheory/commit/83fadbd3a7d5e8f3bab0fa85f0da4250bbb1e27a))
* **deps:** update python deps for security ([712cfb5](https://github.com/theory-cloud/TableTheory/commit/712cfb5b08c410d57bbc28bd6664768b2c74b30b))
* pass SEC-2 dependency scans ([a3e0390](https://github.com/theory-cloud/TableTheory/commit/a3e0390d31d99435fd8c8aa7d48c2aeb7845d977))
* **release:** reset premain manifest baseline ([33cf3bc](https://github.com/theory-cloud/TableTheory/commit/33cf3bce6460db569f017c3127a1606a2414c432))
* **release:** reset premain manifest baseline ([69020e6](https://github.com/theory-cloud/TableTheory/commit/69020e6ab46a9358f0d50347e62a2895a63ff5a2))
* **security:** bump Go toolchain to go1.25.7 ([033b62c](https://github.com/theory-cloud/TableTheory/commit/033b62cdb9551482020293e4a006e29adb601dac))

## [1.4.0-rc](https://github.com/theory-cloud/TableTheory/compare/v1.3.0...v1.4.0-rc) (2026-02-14)


### Features

* add FaceTheory ISR MetaStore helper ([0812a68](https://github.com/theory-cloud/TableTheory/commit/0812a68b1203f9179d987dd62eb3529e0332d705))
* TableTheory FaceTheory ISR MetaStore ([f57744d](https://github.com/theory-cloud/TableTheory/commit/f57744d5275744d6399563d29f920bcc045a2f68))


### Bug Fixes

* **deps:** resolve npm audit vulnerabilities ([83fadbd](https://github.com/theory-cloud/TableTheory/commit/83fadbd3a7d5e8f3bab0fa85f0da4250bbb1e27a))
* **deps:** update python deps for security ([712cfb5](https://github.com/theory-cloud/TableTheory/commit/712cfb5b08c410d57bbc28bd6664768b2c74b30b))
* pass SEC-2 dependency scans ([a3e0390](https://github.com/theory-cloud/TableTheory/commit/a3e0390d31d99435fd8c8aa7d48c2aeb7845d977))
* **release:** reset premain manifest baseline ([33cf3bc](https://github.com/theory-cloud/TableTheory/commit/33cf3bce6460db569f017c3127a1606a2414c432))
* **release:** reset premain manifest baseline ([69020e6](https://github.com/theory-cloud/TableTheory/commit/69020e6ab46a9358f0d50347e62a2895a63ff5a2))
* **security:** bump Go toolchain to go1.25.7 ([033b62c](https://github.com/theory-cloud/TableTheory/commit/033b62cdb9551482020293e4a006e29adb601dac))

## [1.3.0](https://github.com/theory-cloud/TableTheory/compare/v1.2.1...v1.3.0) (2026-01-29)


### Bug Fixes

* **release:** keep staging aligned with premain RC line ([ba9f9c6](https://github.com/theory-cloud/TableTheory/commit/ba9f9c697da23b746f5549114e4800331df0ee90))
* **release:** keep staging aligned with premain RC line ([9827164](https://github.com/theory-cloud/TableTheory/commit/9827164cfc907b56ca099afcfa312e40dfd53269))
* **security:** upgrade eslint and migrate to flat config ([50b44dc](https://github.com/theory-cloud/TableTheory/commit/50b44dc27e551691e946ea7b1251b25ad8980086))

## [1.3.0-rc.2](https://github.com/theory-cloud/TableTheory/compare/v1.3.0-rc.1...v1.3.0-rc.2) (2026-01-29)


### Bug Fixes

* **release:** keep staging aligned with premain RC line ([ba9f9c6](https://github.com/theory-cloud/TableTheory/commit/ba9f9c697da23b746f5549114e4800331df0ee90))
* **release:** keep staging aligned with premain RC line ([9827164](https://github.com/theory-cloud/TableTheory/commit/9827164cfc907b56ca099afcfa312e40dfd53269))
* **security:** upgrade eslint and migrate to flat config ([50b44dc](https://github.com/theory-cloud/TableTheory/commit/50b44dc27e551691e946ea7b1251b25ad8980086))

## [1.2.1](https://github.com/theory-cloud/TableTheory/compare/v1.2.0...v1.2.1) (2026-01-23)


### Bug Fixes

* improved transaction handling ([30a5d7a](https://github.com/theory-cloud/TableTheory/commit/30a5d7acc371cbcbd38bee1d240e5eab24d49882))

## [1.3.0-rc.1](https://github.com/theory-cloud/TableTheory/compare/v1.3.0-rc...v1.3.0-rc.1) (2026-01-23)


### Features

* FaceTheory ISR support (FT-T0..FT-T4) ([66eb65a](https://github.com/theory-cloud/TableTheory/commit/66eb65af9b253946c53f4f88af9dc10668e6d5bd))
* FT-T1 lease helper (Go) ([bb6860a](https://github.com/theory-cloud/TableTheory/commit/bb6860a46380f1227a067dd87ea9fd0d8c4f4f34))
* FT-T1 lease helper (Py) ([71b1c01](https://github.com/theory-cloud/TableTheory/commit/71b1c01ca9d8347e8443627c023d698f4ce4d34b))
* FT-T1 lease helper (TS) ([b04dbb1](https://github.com/theory-cloud/TableTheory/commit/b04dbb17cc72b25d0ba328680170b64fcc37efc6))
* **mocks:** add transaction builder mock ([ea39672](https://github.com/theory-cloud/TableTheory/commit/ea39672edffd22bf24b1471e244c14b79f06211d))
* **mocks:** add transaction builder mock ([16ab5a5](https://github.com/theory-cloud/TableTheory/commit/16ab5a5d7b22d1087973f96a5c69b2c3a3796c3e))


### Bug Fixes

* address security/quality findings ([3b56fb4](https://github.com/theory-cloud/TableTheory/commit/3b56fb4986d2a0e93ced5c682caa2fd401a62087))
* address security/quality findings ([f7adaf7](https://github.com/theory-cloud/TableTheory/commit/f7adaf79d1e7248d3b2654f5c82b33f79cc6e4ac))
* **ci:** make release assets immutable ([1ef4aca](https://github.com/theory-cloud/TableTheory/commit/1ef4aca7bbd6ef6fffe9a86b9f33b1c0c28e1e97))
* **ci:** make release assets immutable ([e9ad219](https://github.com/theory-cloud/TableTheory/commit/e9ad219f7d806e8faff7422c45ea2b1f066e3904))
* **ci:** retry git fetch in branch-version-sync ([1b4d855](https://github.com/theory-cloud/TableTheory/commit/1b4d8557fe66c5c333846469369d9e5285cc1232))
* improved transaction handling ([30a5d7a](https://github.com/theory-cloud/TableTheory/commit/30a5d7acc371cbcbd38bee1d240e5eab24d49882))
* **mocks:** satisfy lint gates ([a9cd117](https://github.com/theory-cloud/TableTheory/commit/a9cd1170fc200489369b76f098635321ed3d81c0))
* **premain:** restore prerelease version alignment ([9b07cdb](https://github.com/theory-cloud/TableTheory/commit/9b07cdb7df5e69be8012374f742d89252ffde942))
* **security:** harden API key hashing ([2c47b6c](https://github.com/theory-cloud/TableTheory/commit/2c47b6c7dac1084b66448f81dc3d49ce4e4114e0))

## [1.2.1](https://github.com/theory-cloud/TableTheory/compare/v1.2.0...v1.2.1) (2026-01-23)


### Bug Fixes

* improved transaction handling ([30a5d7a](https://github.com/theory-cloud/TableTheory/commit/30a5d7acc371cbcbd38bee1d240e5eab24d49882))

## [1.2.0](https://github.com/theory-cloud/TableTheory/compare/v1.1.5...v1.2.0) (2026-01-22)


### Features

* **mocks:** add transaction builder mock ([ea39672](https://github.com/theory-cloud/TableTheory/commit/ea39672edffd22bf24b1471e244c14b79f06211d))
* **mocks:** add transaction builder mock ([16ab5a5](https://github.com/theory-cloud/TableTheory/commit/16ab5a5d7b22d1087973f96a5c69b2c3a3796c3e))


### Bug Fixes

* **ci:** retry git fetch in branch-version-sync ([1b4d855](https://github.com/theory-cloud/TableTheory/commit/1b4d8557fe66c5c333846469369d9e5285cc1232))
* **mocks:** satisfy lint gates ([a9cd117](https://github.com/theory-cloud/TableTheory/commit/a9cd1170fc200489369b76f098635321ed3d81c0))
* **premain:** restore prerelease version alignment ([9b07cdb](https://github.com/theory-cloud/TableTheory/commit/9b07cdb7df5e69be8012374f742d89252ffde942))

## [1.2.0-rc](https://github.com/theory-cloud/TableTheory/compare/v1.1.5...v1.2.0-rc) (2026-01-22)


### Features

* **mocks:** add transaction builder mock ([ea39672](https://github.com/theory-cloud/TableTheory/commit/ea39672edffd22bf24b1471e244c14b79f06211d))
* **mocks:** add transaction builder mock ([16ab5a5](https://github.com/theory-cloud/TableTheory/commit/16ab5a5d7b22d1087973f96a5c69b2c3a3796c3e))


### Bug Fixes

* **ci:** retry git fetch in branch-version-sync ([1b4d855](https://github.com/theory-cloud/TableTheory/commit/1b4d8557fe66c5c333846469369d9e5285cc1232))
* **mocks:** satisfy lint gates ([a9cd117](https://github.com/theory-cloud/TableTheory/commit/a9cd1170fc200489369b76f098635321ed3d81c0))
* **premain:** restore prerelease version alignment ([9b07cdb](https://github.com/theory-cloud/TableTheory/commit/9b07cdb7df5e69be8012374f742d89252ffde942))

## [1.1.5](https://github.com/theory-cloud/TableTheory/compare/v1.1.4...v1.1.5) (2026-01-20)


### Bug Fixes

* address security/quality findings ([3b56fb4](https://github.com/theory-cloud/TableTheory/commit/3b56fb4986d2a0e93ced5c682caa2fd401a62087))
* address security/quality findings ([f7adaf7](https://github.com/theory-cloud/TableTheory/commit/f7adaf79d1e7248d3b2654f5c82b33f79cc6e4ac))

## [1.1.5-rc](https://github.com/theory-cloud/TableTheory/compare/v1.1.4...v1.1.5-rc) (2026-01-20)


### Bug Fixes

* address security/quality findings ([3b56fb4](https://github.com/theory-cloud/TableTheory/commit/3b56fb4986d2a0e93ced5c682caa2fd401a62087))
* address security/quality findings ([f7adaf7](https://github.com/theory-cloud/TableTheory/commit/f7adaf79d1e7248d3b2654f5c82b33f79cc6e4ac))

## [1.1.4](https://github.com/theory-cloud/TableTheory/compare/v1.1.3...v1.1.4) (2026-01-19)


### Bug Fixes

* **ci:** make release assets immutable ([1ef4aca](https://github.com/theory-cloud/TableTheory/commit/1ef4aca7bbd6ef6fffe9a86b9f33b1c0c28e1e97))
* **ci:** make release assets immutable ([e9ad219](https://github.com/theory-cloud/TableTheory/commit/e9ad219f7d806e8faff7422c45ea2b1f066e3904))

## [1.1.4-rc](https://github.com/theory-cloud/TableTheory/compare/v1.1.3...v1.1.4-rc) (2026-01-19)


### Bug Fixes

* **ci:** make release assets immutable ([1ef4aca](https://github.com/theory-cloud/TableTheory/commit/1ef4aca7bbd6ef6fffe9a86b9f33b1c0c28e1e97))
* **ci:** make release assets immutable ([e9ad219](https://github.com/theory-cloud/TableTheory/commit/e9ad219f7d806e8faff7422c45ea2b1f066e3904))

## [1.1.3](https://github.com/theory-cloud/TableTheory/compare/v1.1.2...v1.1.3) (2026-01-19)


### Bug Fixes

* **security:** harden API key hashing ([2c47b6c](https://github.com/theory-cloud/TableTheory/commit/2c47b6c7dac1084b66448f81dc3d49ce4e4114e0))

## [1.1.3-rc](https://github.com/theory-cloud/TableTheory/compare/v1.1.2...v1.1.3-rc) (2026-01-19)


### Bug Fixes

* **security:** harden API key hashing ([2c47b6c](https://github.com/theory-cloud/TableTheory/commit/2c47b6c7dac1084b66448f81dc3d49ce4e4114e0))

## [1.1.2](https://github.com/theory-cloud/TableTheory/compare/v1.1.1...v1.1.2) (2026-01-19)


### Bug Fixes

* **ci:** add release PR workflow ([07a5cc8](https://github.com/theory-cloud/TableTheory/commit/07a5cc8d12195ba8f702ecbe21b8d9c57b9efa9a))
* **ci:** align versions for v1.1.1 ([bb74851](https://github.com/theory-cloud/TableTheory/commit/bb74851ae8871c2cf6b8e6906b66f15669a2f928))
* **ci:** allow manual asset upload for existing tag ([0f8ea9e](https://github.com/theory-cloud/TableTheory/commit/0f8ea9eeae26035670adfe5f8c4d469694ccda12))
* **ci:** make release dispatch input compatible ([cd0c245](https://github.com/theory-cloud/TableTheory/commit/cd0c245d6987bdbbc1b15754abe4f1f1337dd9cf))

## 1.0.0 (2026-01-19)


### Bug Fixes

* **ci:** address ruff and coverage ([f38a930](https://github.com/theory-cloud/TableTheory/commit/f38a9308b7397314168f68a5ee99ff9d2695d2c0))
* **ci:** bootstrap release-please for v1.0.0 ([fbfa057](https://github.com/theory-cloud/TableTheory/commit/fbfa057aa208b3074d25bfde3da22915eaa7802d))
* **ci:** make release-pr workflows valid ([69ef5da](https://github.com/theory-cloud/TableTheory/commit/69ef5da01717ccaf0a0d852396d11888117e1bb4))
* **ci:** prevent release-please PR loops ([85bcb20](https://github.com/theory-cloud/TableTheory/commit/85bcb2031a9bb66bdea22ce8a92b1c82bb021bb3))
* **ci:** stop release-please release PR loops ([6ed99ab](https://github.com/theory-cloud/TableTheory/commit/6ed99abb4c58b9cdb40da6851941d9b2884cbdc8))
* **ci:** support immutable releases ([#4](https://github.com/theory-cloud/TableTheory/issues/4)) ([372fc1e](https://github.com/theory-cloud/TableTheory/commit/372fc1e5d3b1ce036525270425f8a69123019d1f))
* **release:** bootstrap v1.0.0 ([bfec532](https://github.com/theory-cloud/TableTheory/commit/bfec532f54596504954eaf1a09dd747f5b4397a4))

## Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
