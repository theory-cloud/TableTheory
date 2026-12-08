# TableTheory dependency and ISR control receipt R3 — THE-3804 / THE-3818

- Milestone: P-THE-127, R2-TT. Assignment `asgn_20261208_tt_dependencies_and_isr_controls_r3`;
  branch `tabletheory/dependencies-isr-controls-r3-20261208`; base `staging@4a4916d2`.
- Maturity: **tier1_emulation / lab-bound source candidate**. Every statement below comes from
  local source inspection plus local suite and rubric runs on this host. Nothing here is a claim
  about a deployed environment, a live AWS account, or a hosted CI run.
- Supersedes the intent of Dependabot #918, #919 and #920, which were opened against an older
  base. Their intended changes are reapplied here deliberately; the source PRs stay open.

## 1. Dependency consolidation

| row | surface | before → after | proof |
| --- | --- | --- | --- |
| #918 | `examples/multi-tenant/go.mod` | `golang.org/x/crypto` 0.59.0 → 0.60.0 | `go get` + `go mod tidy` on that module; `go mod tidy -diff` clean in all seven tracked modules, so nothing else in the graph moved |
| #919 | `examples/cdk-multilang/lambdas/python` | `cryptography` 50.0.2 → 51.0.1 | `uv lock` on this tree; only the cryptography block changes version and file hashes, `uv lock --check` clean. The source PR moved `pyproject.toml` only and left `uv.lock` stale, so its lockfile did not describe the resolved graph |
| #920 | `.github/workflows/{release,prerelease}.yml` | `actions/setup-node` v7.1.0 → v7.2.0 | the pin is the full commit SHA the tag resolves to (`8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce`, verified against `refs/tags/v7.2.0` and reachable from the action's `main`); `scripts/verify-ci-toolchain.sh` passes. Signing and merge rules untouched |

## 2. Alert #115 (GHSA-3924-r96c-gp9w, minimatch) — upstream-blocked, still open

The alert is on `examples/cdk-multilang/package-lock.json` at
`node_modules/aws-cdk-lib/node_modules/minimatch`, vulnerable range `>= 11.0.6, <= 11.0.9`,
first patched `11.0.10`. The dependency graph cannot be made to select the patched version from
this repository:

1. **No upstream release carries the fix.** `npm view aws-cdk-lib dist-tags` still resolves
   `latest` to `2.278.0` (rechecked 2026-12-08; `versions` ends at `2.278.0`).
2. **The copy is bundled inside that tarball.** `aws-cdk-lib@2.278.0` lists `minimatch` in
   `bundledDependencies` and the lock records the nested copy with `inBundle: true`, version
   `11.0.9`.
3. **Overrides cannot reach a bundled dependency.** Adding `minimatch: 11.0.10` to
   `overrides` and re-resolving with `npm install --package-lock-only` leaves the nested entry at
   `11.0.9 (inBundle: true)`; the same is true for the parent-keyed form
   `{"aws-cdk-lib": {"minimatch": "11.0.10"}}`.
4. **npm's only suggested fix is a downgrade.** `npm audit --package-lock-only` reports
   `fixAvailable = downgrade aws-cdk-lib to 2.277.0`, which fails the repo's own
   `CDK_LIB_FLOOR = 2.278.0` guard in `scripts/test-npm-audit-policy.sh` and re-opens
   GHSA-g3hv-75wg-m249.

No alert was dismissed, suppressed or re-scoped, no dependency was added to shadow the bundled
copy, and no exception was renewed or widened. The reviewed two-row visible-finding pair in
`gov-infra/planning/theorydb-visible-npm-audit-findings.json` is unchanged, including its
`2026-12-14` expiry, and the operator recheck it asks for is still owed. The alert closes only
when a published `aws-cdk-lib` bundles minimatch `>= 11.0.10`.

## 3. Fixture-column strictness (THE-3818 / ADV-TT921-R1-F1)

`contract-tests/isr-creation/accounting.yml` states the read discipline as one row per request.
The Go, TypeScript and Python columns each folded the rows of an op together, so a true row
masked a sibling row that pinned an eventually consistent read. All three now check every row on
its own, keep the per-op coverage requirement, and keep the compiled/wire request assertions from
#921. Each runtime carries a failing-first control that adds a false row beside a true row for the
same op and requires the checker to name it:

| runtime | control | against the per-op OR | on this tree |
| --- | --- | --- | --- |
| Go | `pkg/isrcreation/read_consistency_test.go` `TestReproISRCreationReadConsistencyRejectsMaskedFalseRow` | fails `a false row must fail even when a true row covers the same op` | passes |
| TypeScript | `ts/test/unit/isr-creation-conformance.test.ts` `read consistency rejects a false row masked by a true row` | same assertion fails | passes |
| Python | `py/tests/unit/test_isr_creation_conformance.py` `test_read_consistency_rejects_a_false_row_masked_by_a_true_row` | same assertion fails | passes |

## 4. Typed integration errors (THE-3818 / ADV-TT921-R1-F2)

`tests/integration/test_utils.go` classified two service failures by message text. A delete whose
error text mentioned `ResourceNotFoundException` was read as a completed deletion, and a create
whose text mentioned `ResourceInUseException` or `already exists` was read as an adopted table, so
an unrelated failure could leave the harness operating on a table it did not create. Both
predicates now ask the typed smithy DynamoDB errors through `errors.As` (which unwraps SDK and
framework wrapping), and the same predicates replace the two remaining text matches in
`DeleteTable`.

`tests/integration/test_utils_classification_test.go` pins ordinary classification, wrapped and
joined errors, an unrelated typed error, a message-only lookalike, a generic API error that only
carries the code, and `nil`; the wire controls drive the real SDK error decoder through a stub
HTTP client. Test-harness scope only: no product API change.
