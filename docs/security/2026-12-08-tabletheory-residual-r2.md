# TableTheory residual remediation R2 — THE-3778 disposition receipt

- Milestone: P-THE-127, accepted residual roadmap R2-TT (`docs/163-residual-remediation-roadmap-2026-12-08.md`).
- Assignment: `asgn_20261208_tt_residual_r2`; Linear THE-3778; branch `tabletheory/residual-r2-20261208`;
  base `staging@697bf3b214fc9c44169a84122387ca0ef4799498`.
- Maturity: **tier1_emulation / lab-bound source candidate**. Every disposition below is
  derived from local source inspection plus local test and rubric runs. Nothing here is a
  claim about a deployed environment, a live AWS account, or a hosted CI run.
- Scope sources: `docs/security/2026-12-06-tabletheory-scan-triage.md` (the accepted 47-row
  triage), `factory-receipts/waves/2026-12-06-remediation-wave/m3-tt-review-r4.md` (the
  accepted paired review, including ADV-M3TT-R4-01/-02/-03),
  `factory-receipts/2026-12-07/tabletheory-909-closeout.md` and `tabletheory-910-closeout.md`
  (the accepted closeouts whose named residuals this assignment resolves).

This receipt exists so one artifact carries every disposition, joinable row by row, instead
of a PR body that enumerates 23 rows twice over. It is a disposition record, not a re-scan.

## 1. Review residuals

| id | residual (source) | owner | disposition | evidence |
| --- | --- | --- | --- | --- |
| R-1 | Authorizer-cache revocation delay (M3-TT R4 acceptance, `deployed authorizer-cache caveat`) | this repo, `examples/multi-tenant` | **fixed at source** | `deployment/template.yaml` sets `Identity.ReauthorizeEvery: 0` on both REQUEST authorizers, with the reason recorded inline; `cmd/lambda/main_test.go:TestReproAuthorizerCacheRevocationDelayIsDisabled`. Before: 300 s (JWT) / 60 s (API key) of cached authorization after a session revoke or key delete. Deployed stacks are unchanged until redeployed — no deployment claim. |
| R-2 | Fixed-ID local fixtures (ADV-M3TT-R4-01) | this repo, `examples/multi-tenant/tests` | **fixed** | every fixture identifier is run-scoped (`fixtureNonce()`), mirroring the metering fixtures; `TestReproFixtureIdentifiersAreRunScoped` creates two scopes and requires both rows to survive. Before: `org#test-123`, `test-org`, `org#test-456`, `settings-test` and fixed owner addresses, so a second run overwrote the first run's row. |
| R-3 | `Organization.Slug` sparse field without `omitempty` (ADV-M3TT-R4-02) | this repo, `examples/multi-tenant/models` | **fixed** | tag now `index:gsi-slug,pk,sparse,omitempty`, mirroring `Domain`. `TestReproOrganizationSlugSparseFieldIsOmitted` failed against DynamoDB Local with `ValidationException … a secondary index key is not supported … IndexName: gsi-slug, IndexKey: slug` and passes after. The note was latent because the example always supplies a slug. |
| R-4 | premain/main strict-check watchpoint (ADV-M3TT-R4-03) | this repo, `scripts/watch-release-cycle.sh`; the *setting* is operator-owned | **fixed at source; setting remains operator-owned** | `--strict` now reports FAIL when the required-status-check protection cannot be read, instead of passing on an unverified gate; observation mode keeps the WARN. `scripts/test-release-strict-watch-policy.sh` proves readable-strict (PASS), readable-loose (FAIL) and unreadable (FAIL under `--strict`, WARN + exit 0 otherwise) with a stubbed `gh`. Readback of the live setting is still required and is not claimed here. |
| R-5 | #910 evidence narrative precision (adversary F-01) | this repo, evidence model | **fixed** | `docs/development/validation-evidence.md` now states the applicability rule the record model already implements: a record proves that the gate's *scope inputs* match, not that it was produced at the final commit, and `recordedAt` therefore may precede the last source change. The records this branch touches were re-collected from a clean, committed tree (§5). |
| R-6 | `examples/blog` missing from Dependabot coverage (#910 SAN-910-R0-03) | this repo, `.github/dependabot.yml` | **fixed** | gomod entry added for `/examples/blog`, grouped with the other Go examples; `scripts/test-dependabot-coverage-policy.sh` derives every tracked manifest from `git ls-files` and refuses an uncovered directory, with two hostile fixtures (uncovered manifest, removed blog entry). Wired into the rubric. |
| R-7 | Lambda RIE readiness under load (`load-sensitive Lambda RIE startup`) | this repo, `scripts/local/lambda_runtime.py` | **fixed** | readiness is behavioural: the published port must answer an HTTP request, not merely accept a connection; the budget is bounded, named in the failure, and adjustable with `TABLETHEORY_RIE_READY_SECONDS` (default 90). The probe speaks to the emulator's own router (`GET /`, answered 404) and **never** to the invocations endpoint: a GET there is an invocation, and when the runtime had not finished INIT the overlapping probes made the emulator reserve one sandbox twice (`ReserveFailed: AlreadyReserved`) and panic with a nil-pointer dereference in `rapidcore.(*Server).Invoke`, exiting the container 2 and failing five to six Lambda rows per run. Reproduced through the harness's own start path against the pinned node image (failing containers exited 2 with that panic while 8/8 standalone starts of the same image were ready in under 1.3 s). Four self-tests cover silent-listener, any-status, exhausted-budget and the probed path (`test_runtime_readiness_never_invokes_the_function`). The full matrix then ran `counts: 47 passed, 0 failed` (gate record PASS). One payment row also failed in those runs by not observing its webhook-refusal lines although the container had logged both of them; it passes with this change, and the probe's extra invocations are the common factor, so it is recorded as the same defect rather than a second one. |
| R-8 | Floor evidence requires forced clean host state | this repo, `scripts/evidence/floor-run.sh` | **fixed** | clean host state is the default; `--keep-host-state` is the single explicit, reported exception (`host-state=clean|kept` on every run). `scripts/test-floor-clean-state-policy.sh` stubs `docker`, asserts the arch-bound trees are removed by default and retained only on request, captures the container argv and requires `--force` for a clean run (a reused command in a clean container is a proof the run did not produce — that is what skipped `py-sync` and then failed `py-integration` with `Failed to spawn: pytest`), and refuses the retired silent opt-in. |

## 2. The 23 open-backlog packet rows

Lane vocabulary is the accepted triage's: a row is either repaired here, or refuted by a
focused reproduction against this head, or already repaired at source with the repair's
commit and covering test named. No row is left without an owner and a next step.

| # | packet claim (short) | criticality | owner | disposition | reproduction / pin |
| --- | --- | --- | --- | --- | --- |
| 03 | Deployable demo exposes unauthenticated read/write and decryption endpoints | high | this repo, `examples/cdk-multilang` | **already fixed at `7ac30d04`**; pin added | new `test/multilang-demo-stack-auth.test.ts` requires `AuthType: AWS_IAM` on every `AWS::Lambda::Url` and no anonymous `AWS::Lambda::Permission`. The `/enc` route named by the packet no longer exists; encryption happens inside the model behind the IAM URL. |
| 04 | Blog authorization trusts caller-controlled identity and role headers | high | this repo, `examples/blog` | **already fixed at `07834cdb`**; refutation | identity comes only from the authorizer context (`handlers/posts.go` `identityFromRequest`), the header path is opt-in via `BLOG_ALLOW_HEADER_IDENTITY` and the shipped template does not set it; `handlers/authorization_test.go` (6 tests) and `authorizer/template_test.go` pin both halves. |
| 08 | Backup fallback can delete the source or an unrelated table | high | this repo, `pkg/schema` | **already fixed at `6a255567`**; public-entrypoint pin added | new `TestReproROW08AutomigrateRefusesDestructiveBackupNames` drives `AutoMigrateWithOptions`, requires the refusal and zero `DeleteTable` requests; helper-level `cov5_copy_table_test.go` pins the pre-existing-target half. |
| 09 | Ambiguous batch key identities corrupt creation timestamps | medium | this repo, `pkg/transaction` + Py + TS | **fixed here** | identity components are length-prefixed, so a key value cannot forge another key's framing. `TestReproROW09KeyFramingInsideAValueKeepsIdentitiesDistinct` (Go), `test_repro_row09_…` (Py), `a key value holding the identity framing is a different key` (TS) all failed before with one shared identity and pass after. |
| 10 | Atomic writes bypass model mutation policies | medium | this repo, `internal/theorydb` + Py + TS | **fixed here** | `Increment`/`Advance` now apply `write_once` and protected-attribute policies in Go (`atomicWritePolicyError`) and Python (`_atomic_attribute`), and the protected half in TypeScript (`resolveAtomicTarget`). Three failing-first repro tests, one per runtime, each with an unprotected-counter control. |
| 16 | Lossy numeric coercion lets distinct DynamoDB numbers satisfy release-state bindings | medium | this repo, `pkg/releasestate` + Py + TS | **already fixed at `96f2909b` / `7ca8b464` / `66e423a4`**; refutation | `binding_test.go:TestBindingValuesEqualComparesNumbersExactly` (adjacent integers above 2^53), `TestTransitionNextVersionRejectsAdjacentLargeIntegers`, `TestTransitionNextVersionRejectsNumericStringCoercion`; TS `release-state.test.ts` rejects before submitting; Py `test_release_state.py` uses `Decimal`. Contract scenario `p0/18-release-state-binding-exactness.yml` pins all three. |
| 18 | Malformed encrypted envelope nonces can panic Go readers | medium | this repo, `internal/encryption`; `py/src/tabletheory_py/encryption.py` | **Go already fixed at `9147952a`; Python hardened here** | Go rejects a non-12-byte nonce while parsing, before KMS (`service_test.go:TestDecryptAttributeValueRejectsMalformedNonce`, six lengths). Python paid for a KMS `Decrypt` and then reported a generic failure; it now refuses while parsing. `test_repro_row18_malformed_nonce_is_refused_before_any_kms_call` asserts zero KMS calls. |
| 19 | Cross-table migrations copy encrypted fields without rebinding them to target records | medium | this repo, `pkg/schema` + Py + TS | **already fixed at `7658a236`**; refutation | `migrate_encryption.go:rebindAttribute` decrypts under the source binding and re-encrypts under the target binding; `migrate_encryption_e2e_test.go:TestAutoMigrateWithOptionsRebindsSharedEncryptedAttributes` reads the migrated row back through the target model and asserts the stored envelope is v2. The remaining verbatim copy is the *backup* path, which is intended backup semantics. |
| 20 | Request timeout releases concurrency accounting while HTTP/1 body readers remain blocked | medium | this repo, `pkg/protection` | **already fixed at `b1039069`**; refutation | the timed-out reader joins before the deferred slot release and stat decrement run (`resource_limiter.go` `releaseSlot`/`ConcurrentRequests`); `resource_limiter_http1_test.go` pins the semaphore held past the timeout (`TestSecureBodyReaderStalledHTTP1BodyHoldsSlotUntilCleanup`) and the bounded transport-deadline form. The remaining HTTP/1 read-and-close bound is documented at the call site and prefers the deadline form. |
| 21 | Recursive YAML aliases can exhaust the Python DMS parser | medium | this repo, `py/src/tabletheory_py/dms.py` | **already fixed at `4b546370`**; refutation | `_BoundedSafeLoader` refuses more than 50 aliases while composing, bounds document bytes, node count and depth, and rejects cyclic or shared references after load; `tests/unit/test_dms.py` covers recursive alias, shared identity, alias amplification, over-deep nesting, oversize and node count. The loader is `SafeLoader`-based, so no object construction is reachable at all. |
| 22 | Path-based output anchors allow scaffold escapes and generator races | medium | this repo, `cmd/tabletheory` + `internal/safeoutput` | **already fixed at `11e73160`**; refutation | writes go through `os.OpenRoot`-confined helpers, `..`/absolute paths are refused, symlinked components are refused rather than followed, the final symlink is replaced, and each write is an exclusive temp file renamed into place; `internal/safeoutput/safeoutput_test.go` (6 tests) and `cmd/tabletheory/init_symlink_test.go` (3 tests) pin escapes, symlinks and the atomic write. |
| 27 | Encrypted envelopes can be replayed across records and models | medium | this repo, `internal/encryption` + Py + TS | **fixed for v2 at `68d2c45b`, hardened at `81138de9`; cross-table pin added** | v2 authenticates attribute, table, partition key and sort key in the AAD *and* as the KMS `EncryptionContext`; a v2 envelope without a binding fails closed. New subtest `a replayed envelope fails on another table` closes the last untested direction. **Accepted residual:** legacy v1 envelopes carry no binding by design and remain readable (documented in `docs/features/encryption.md`); making v1 strict would break the no-migration guarantee, so it is recorded here rather than changed. |
| 30 | Release-state outbox work is not bound to its authorizing state | medium | this repo, `pkg/releasestate` + Py + TS | **already fixed at `86a22b5e`**; refutation | `validateEventAndOutboxBindings` runs before submission; `binding_test.go` rejects a mismatched outbox partition, an outbox binding without an outbox row and a missing partition key, and allows a differently-keyed outbox model (pinned deliberately). TS and Py implement the same two-stage contract. |
| 31 | Keyword-shaped placeholders evade TypeScript protected-field parsing | medium | this repo, `ts/src/write-policy.ts` | **already fixed at `f0cd2d08`**; refutation | the section regex uses a `(?<![#:\w])` lookbehind, so `#SET`/`:SET` stay inside a clause body; `ts/test/unit/client.test.ts` "raw transaction update does not treat keyword-shaped placeholders as sections" requires `ErrProtectedFieldMutation` for `SET #SET = :v, #p = :p` and asserts nothing is sent. |
| 32 | Public blog endpoints expose unpublished content and commenter PII | medium | this repo, `examples/blog` | **already fixed at `9918e00b`**; refutation | listing always filters `Status = published` and ignores a caller `status` parameter, a non-published post is a 404 with no authorization escape, and `publicAuthor`/`publicComment` projections omit email, role, IP and user agent; `handlers/public_projection_test.go` (4 tests) covers draft listing, draft fetch with spoofed admin headers, comment status/PII and the root sentinel. |
| 34 | Case-colliding reserved placeholders bypass protected-field updates | medium | this repo, `internal/expr`, `pkg/query` | **already fixed at `01bf4a9b`**; refutation | `reservedNamePlaceholder` allocates a fresh placeholder when the reserved-word token already maps to a different attribute; `builder_test.go:TestReservedPlaceholderCaseCollisionKeepsAttributesDistinct` and `write_policy_test.go:TestWritePolicy_CaseCollidingReservedNameCannotRedirectProtectedUpdate` pin it at both levels. |
| 36 | Release-state events are not bound to the transition they attest | medium | this repo, `pkg/releasestate` + Py + TS | **already fixed at `d716f2cb`**; refutation | the event partition is derived from the actual row and a mismatch is `ErrInvalidModel` before submission (`validateEventBindsToActual`); `transition_test.go:TestTransitionAppendEventRejectsMismatchedEventPartition` and `…BindsEventToActualPartitionAcrossRetry` pin it, and `TestTransitionAppendEventAddsTransactionalUpdateAndCreate` pins the transactional shape. **Reported divergence, not changed here:** Go compares partition *values* while TS/Py also require the attribute *names* to match, so Go is more permissive; aligning it is a behaviour change and is listed in §6. |
| 40 | Go TTL runner breaks attribute-only expectations | informational | this repo, `contract-tests/runners/go` | **fixed here** | the scenario loader accepts `ttl_attribute` alone; Go asserted the always-observed status against the absent expectation, so an attribute-only step failed in Go while TS and Py honoured it. `assertTTLExpectation` guards each half; `TestReproROW40AttributeOnlyTTLExpectationIsHonoured` failed with the unguarded comparison and passes now, with negative controls for a wrong attribute and a wrong status. |
| 41 | Stale-version test is masked by duplicate immutable rows | informational | this repo, `examples/release-state` (Go, TS, Py) | **fixed here** | each example retried with the original immutable keys, so the event/outbox not-exists conditions alone cancelled the transaction and "an error occurred" could not distinguish a version-condition failure. Each now retries with fresh event/outbox keys, asserts the disposition (Go: cancellation reason at operation 0; TS: error code/message; Py: `ValidationError`/`ConditionFailedError`), and re-reads the row to prove the rejected write changed nothing. `TestReproROW41StaleRejectionIsAttributedToTheVersionCondition` fails against an any-error predicate. |
| 42 | Shared round-trip test writes to real AWS by default | informational | this repo, `examples/initialization` | **fixed here** | `-mode` defaults to `local`; `aws`, `profile`, `minimal`, `debug` and `all` are explicit choices. `TestReproROW42DefaultModeStaysLocal` failed with "got \"all\"" before and pins the shared flag registration after. |
| 43 | Unquoted DynamoDB endpoint enables Makefile command injection | informational | this repo, `Makefile` | **fixed here** | the endpoint is validated with make-only functions (metacharacter, scheme and whitespace refusals naming the offending character) before any recipe runs, and the probe argument is single-quoted. `scripts/test-makefile-endpoint-injection-policy.sh` proves the refusals for `;`, `&&`, `|`, backticks and quotes with a sentinel file that must not appear, and proves a valid endpoint still expands. **Recorded limit:** make expands `$(shell …)` inside a command-line variable assignment before any Makefile logic exists; the value is refused afterwards, and no Makefile can prevent the expansion. |
| 46 | Lifecycle preflight accepts advancing clocks | informational | this repo, `pkg/marshal` | **refuted — design, already pinned** | the preflight does not compare against a monotonic source because it does not claim to: it takes the caller's clock, reads it once per item, and fails closed when a lifecycle model is put without a clock. `preflight_clock_test.go:TestMarshalItemForWriterPathIsStillAClockComparison` asserts that a clock the writer did not read produces a *different payload, reported not hidden*, and `…RefusesLifecycleModelWithoutClock` pins the fail-closed half. TS and Py take a fixed stamp, so an advancing clock is structurally impossible there. |
| 47 | Reusing envelope v2 makes existing encrypted data unreadable | informational | this repo, `internal/encryption` (Go, TS, Py) | **refuted — no release can hold pre-canonical v2 data** | the v2 AAD was introduced at `68d2c45b` (delimited, no length prefix, no KMS context) and canonicalised at `81138de9` (length-prefixed components + the same AAD as the KMS context). `git tag --contains` both commits yields the same 27 tags starting at `v6.1.0-rc`; the set difference is empty, so **no published tag ever wrote the superseded form**, and `git diff 81138de9 HEAD -- internal/encryption/binding.go` shows only a module-path change, so the canonical form has not moved since. Legacy v1 stays readable by design (`theorydb_encryption_binding_test.go:legacy v1 envelopes still decrypt`, Py/TS equivalents), and the canonical string is pinned by `TestAADLengthPrefixesPreventDelimiterCollisions` plus the cross-runtime golden in `p0/13-encryption-deterministic-envelope.yml`. |

## 3. Rows routed elsewhere (not this assignment's to close)

| lane | rows | owner | status |
| --- | --- | --- | --- |
| CI/governance trust chain (10) | 02, 05, 11, 12, 13, 14, 15, 29, 39, 45 | THE-3780 (R3) | routed by exact id; no gate was weakened, suppressed or re-tuned here |
| M1-ADV lane (1) | 01 (`commit:a16bb121…`, `ADV-CI-TABLETHEORY`) | THE-3780 (R3) | routed by exact id; stays in the adversary lane |
| pay-theory exemplar (5) | 07, 23, 24, 28, 33 | THE-3780 (R3) + operator exception at R4.4 | **narrow scope exclusion only.** These rows are *not* asserted safe and *not* asserted remediated. R4.4 must obtain and record an explicit operator exception before closeout. |

## 4. Merge-preserved work and standing exceptions

- **Version lock pair preserved.** `TT-SCAN-VERSION-LOCK` and its paired
  `AT-SCAN-CUSTOM-VERSION-LOCK` remain in `P2-TT-VERSION-LOCK`, with their failing-first
  reproductions (`pkg/releasestate/version_lock_repro_test.go`:
  `TestReproVersionLockRequiresExpectedVersion`,
  `TestReproVersionLockRejectsUntaggedCustomVersionField`) untouched by this branch. Their
  **retest is tied to R4**, not claimed here.
- **Merged R2/R3/R4 metering and locking fixes preserved.** The entrypoint metering,
  rate-limit and version-lock repairs recorded in the M3-TT acceptance are unchanged; the
  tests that pin them (`examples/multi-tenant/...`, `pkg/releasestate/...`) still pass on
  this branch. This branch neither re-labels them nor folds the 23 rows into them.
- **Alert #115 unchanged.** `examples/cdk-multilang/package-lock.json` / GHSA-3924-r96c-gp9w
  remains open, undismissed, under the unchanged exception expiring **2026-12-14**. No alert
  was dismissed, suppressed or re-scoped, and the recheck date is neither extended nor
  implied complete.
- **`tt6`/`TT-1..TT-6` and version-lock work are not a hiding place.** None of the 23 rows
  above is dispositioned as "covered by the merged metering/locking work" or as "next
  examples wave".

## 5. Accepted cleanup limits from #909 (recorded, not broadened)

The #909 closeout accepted these limits. They are preserved as-is; this assignment does not
widen, "fix up" or silently re-derive them:

1. Python/shell guard wording and behaviour diverge on symlinked roots and whitespace, with
   no current unsafe call site.
2. Temporary-root ownership is location-based rather than creation-attested.
3. Subtree staging creates an empty caller-named directory before its ownership refusal.
4. Bash 3 floor-runner portability (the floor helper's quoted here-document inside a command
   substitution expands under Bash 3.2). `scripts/test-floor-clean-state-policy.sh` therefore
   runs the helper with Bash 4+ when present and states the limit instead of pretending to
   cover it.
5. Literal Docker cleanup names (containers are addressed by name, not by label).
6. Scanner false-positive limits: the row dispositions rest on source inspection and local
   tests, not on a re-scan.

Process deviations are preserved, not rewritten: the M3-TT reset/recommit deviation and its
reviewer findings (`ADV-666-04`, `SAN-666-R2-01` for the sibling repository) remain as
recorded, as do #910's platform-side branch-ref deletions and its F-01 narrative note.

## 6. Open items this assignment deliberately does not absorb

- **R-4's live setting** (premain/main "require branches to be up to date") is operator-owned
  GitHub state. This branch makes the readback fail closed and adds the test; it does not
  claim the live setting is enabled.
- **Row 27's legacy v1 replay** is documented design, not a defect to close here.
- **Row 36's Go/TS partition-attribute-name permissiveness** is a real cross-runtime
  divergence (Go compares values only). Aligning it changes accepted behaviour, so it is
  reported for a scoped follow-up rather than changed inside this assignment.
- **Row 43's `$(shell …)` expansion** is make's own evaluation order; the value is refused
  but the payload runs before any Makefile logic.
- **The examples harness holds every started function container for the whole run** on a
  3.8 GB Docker VM, and the emulator's images are large. That is a host-capacity limit,
  not a product claim: the gate is a local lab gate and its record says so.
- Deprecated runtime floors in CI (Go `1.26.3` in `govulncheck`, floor legs) are watched by
  the existing `verify-branch-*` / `watch-release-cycle.sh` checks; none was relaxed.

## 7. Validation performed on this branch

- Go: `go test` over every touched package (`pkg/transaction`, `internal/theorydb`,
  `pkg/query`, `pkg/schema`, `internal/encryption`, `contract-tests/runners/go/...`,
  `examples/initialization`, `examples/release-state`, `examples/multi-tenant/...`).
- Python: `uv --directory py run pytest tests/unit` plus `ruff`.
- TypeScript: `npx tsx --test` over the touched suites plus `tsc --noEmit`.
- Harness: `python3 -m unittest scripts.local.test_examples_local` (the whole module,
  including the four readiness self-tests) and the complete `make examples-local` matrix
  (`counts: 47 passed, 0 failed, 0 pending-milestone`).
- Floor lanes: the five digest-pinned `linux/arm64` records were re-produced with clean
  host state and forced execution — `py` under `floor-py3.12` and `floor-py3.15`, `ts`
  under `floor-node22` and `floor-node26`, and `go-integration` under `linux-arm64` — each
  `5 executed / 0 reused` (or `1 executed`), all PASS. This host's active Docker daemon is
  an x86_64 emulation profile that cannot run the arm64 producer (`exec format error`, no
  binfmt), so the lanes ran against the arm64 colima profile through a `DOCKER_HOST` scoped
  to those commands instead of switching the shared context, with a DynamoDB Local
  published in that arm64 VM (`--dynamodb-endpoint http://host.docker.internal:8000`;
  the helper's `127.0.0.1:8000` default is `ECONNREFUSED` from inside the container).
- Policy tests: dependabot coverage, strict release watchpoint, floor clean host state,
  Makefile endpoint injection — each with a hostile fixture and a positive control.
- Cross-runtime and integration suites, the full rubric and the release-cycle watchpoints are
  run on the exact PR head; the evidence records under `gov-infra/evidence/validation/` are
  re-collected from a clean, committed tree and verify against this branch.

## 8. Non-claims

- No row is claimed fixed in a deployed environment, a live AWS account or a hosted CI run.
- Row severities are reproduced from the accepted packet; this receipt does not re-score them.
- The five pay-theory exemplar rows are excluded by scope, not judged safe.
- The version-lock pair's retest, the operator exception for the exemplar rows and the live
  ruleset setting all remain open outside this assignment.
