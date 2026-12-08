# TableTheory harness ownership, example coverage and provenance receipt R4 — THE-3821 / THE-3822 / THE-3825

- Milestone: P-THE-127, R2-TT. Assignment `asgn_20261208_tt_harness_r4`; branch
  `tabletheory/harness-r4-20261208`; base `staging@82794c492860fd14f8844d86481ceaffe9aa0fae` (merged #922).
- Maturity: **tier1_emulation / lab-bound source candidate**. Every statement below comes from local
  source inspection and local suite runs against digest-pinned DynamoDB Local on this host. Nothing here
  is a claim about a deployed environment, a live AWS account, a release, or a hosted CI run that has
  not happened at the time of writing.
- Scope: the integration harness' create/adopt/ownership contract, the multi-tenant example's place in
  the standard integration target, and a forward-only Factory provenance control. No product ISR
  behaviour, dependency graph, alert disposition, release/signing/merge rule or unrelated integration
  semantic is changed.

## 1. THE-3821 — creation versus adoption ownership

### 1.1 The defect

`pkg/schema.(*Manager).CreateTable` asks the service to create the table, and on a typed
`ResourceInUseException` it returns `nil` — deliberately, because a repeated create is a no-op rather
than a failure. `TestContext.CreateTable` then read ownership off that error:

```go
if !isTableExistsError(err) {
    tc.ownedTables[tableName] = true
}
```

The error was always `nil`, so the branch was always taken. A lane that met a pre-existing table —
another lane's, an operator's tooling, an earlier interrupted run's — marked it cleanup-owned, and
`DropOwnedTable` deleted a table it had never created.

The reproduction below is a temporary test (never committed) that creates the table through a second
handle, records one row, meets it through the harness' ordinary create path, and then asks to drop it.

Before the fix:

```
owned after meeting a foreign table: [TestHarnessOwnershipForeign]
drop of the foreign table returned: <nil>
foreign table still exists afterwards: false
```

After the fix, the same reproduction:

```
owned after meeting a foreign table: []
drop of the foreign table returned: refusing to drop table TestHarnessOwnershipForeign: this context does not own it
foreign table still exists afterwards: true
```

### 1.2 The API — additive, and fail-closed

| surface | change | compatibility |
| --- | --- | --- |
| `pkg/schema.TableCreation{TableName, Created}` | new type; `Created` is true only for a create this call performed **and confirmed** | additive |
| `pkg/schema.(*Manager).CreateTableWithOwnership` | new method; returns the identity. `CreateTable` is now a wrapper that drops it | additive; `CreateTable` still returns `nil` for an existing table, which is pinned by the pre-existing `TestManager_CreateTable_IgnoresResourceInUse_COV6` |
| `pkg/core.TableOwnershipReporter` | additive extension interface, following the existing `core.TransactGetter` precedent, so `core.DB`/`core.ExtendedDB` and every existing implementation stay source-compatible | additive |
| `internal/theorydb.(*DB).CreateTableWithOwnership` | the concrete handle `tabletheory.New` boxes in `core.ExtendedDB`, with a compile-time assertion | additive |

Two decisions are deliberate:

- **The identity is the service's answer, not an inference.** The create is attempted unconditionally and
  only the typed `ResourceInUseException` says the table pre-existed. A caller cannot reach `Created:
  true` by any other path.
- **Ambiguity fails closed.** A create the service accepted but the waiter never confirmed returns an
  error and an empty identity, so no caller can mistake a failed or unconfirmed create for ownership. A
  handle that does not implement the interface confers nothing.

`docs/api-reference.md` is regenerated for the two new exported types.

### 1.3 The harness

- `TestContext.CreateTable` asks for the identity (`createTableWithKnownOwnership`) and records a table
  as owned only when `Created` is true.
- `DropOwnedTable` keeps its fatal refusal, and the shared guard is now also reachable as
  `TryDropOwnedTable`, which returns the refusal as an error so a control can assert it.
- #921's adopt-and-clear behaviour is preserved: `CreateTableIfNotExists` still adopts a shape-matching
  table and clears its rows, and the adopter still gains no delete right. #922's typed classification is
  preserved: the fallback create path still classifies `ResourceInUseException` by type, never by text.
- `Cleanup` still deletes nothing: it clears the rows of the tables the context recorded.

### 1.4 Controls (old fails / new passes)

Every row was executed against real DynamoDB Local. "Old" is the behaviour restored by a real mutation
of this branch's code, run, then reverted; "new" is the committed behaviour.

| control | old behaviour | new behaviour |
| --- | --- | --- |
| `TestManager_CreateTableWithOwnership_ReportsExistingTable` (mutation: report `Created: true` on `ResourceInUseException`) | `FAIL a table that already existed is not created by this call` | PASS |
| `TestHarnessOwnership_ForeignPreexistingTableIsNeverOwned` (mutation: harness returns `true` for any create that did not error — the pre-fix inference) | `FAIL ... Should be empty, but was [TestHarnessOwnershipForeign]` | PASS: not owned, drop refused, table and its row survive the refusal, cleanup clears inherited rows and keeps the table |
| `TestHarnessOwnership_InterruptedRecoveryNeverClaimsTheLeftover` (same mutation) | `FAIL ... Should be empty, but was [TestHarnessOwnershipInterrupted]` | PASS: the leftover is adopted and cleared, never deleted |
| `TestHarnessOwnership_ConcurrentCreatorsOnlyTheWinnerOwns` (same mutation) | `FAIL ... Should be empty, but was [TestHarnessOwnershipConcurrent]` | PASS: exactly one of two racing creates reports `Created: true`; neither context may delete a table it did not create in that context |
| `TestHarnessOwnership_FreshCreateIsOwned` | unchanged by either mutation (ordinary create) | PASS: owned, and the owner may drop it |
| `TestHarnessOwnership_ExplicitAdoptionClearsRowsAndKeepsTheTable` | unchanged by either mutation | PASS: rows cleared, table kept, adopter refused, creator allowed |
| `TestHarnessOwnership_UnreportedOwnershipFailsClosed` | unchanged | PASS: a handle with no identity creates the table and owns nothing, so nothing may be deleted |

The full Go integration suite (`go test ./tests/integration/`, 84.3s) passes with the new ownership
rule, including the #921 per-test-table ISR suites.

## 2. THE-3822 — multi-tenant integration coverage

### 2.1 The gap

`INTEGRATION_PACKAGES := $(shell go list ./tests/integration/...)`. `examples/multi-tenant` is a separate
Go module, so no amount of running the standard integration target ever reached its DynamoDB-backed
suites (`tests/organization_test.go`, `cmd/local/metering_dynamodb_test.go`,
`cmd/lambda/route_matrix_test.go`). `make integration` reported success while they had not run: an
omission, not a failure. This receipt does not claim the root Go integration suite repeated that coverage
— it never ran it at all.

### 2.2 The lane

`scripts/verify-example-integration.sh` builds, vets and tests every module in
`scripts/example-integration-lanes.txt`. `make integration` invokes it as its last step, and
`scripts/verify-integration-tests.sh` is what runs `make integration`, so the integration evidence record
executes the lane too. Containment: the endpoint is the one the integration target already started and
the suites refuse a non-loopback URL; `-p 1` runs one package at a time; placeholder credentials are
scoped to the lane's commands.

### 2.3 Owned cleanup

`examples/multi-tenant/internal/testdb` provisions each model's table through
`core.TableOwnershipReporter` and each package drops only the tables this run created, from `TestMain`,
after every test has run:

- a table this run created is deleted;
- a table that already existed — the local server's, another package's, an earlier interrupted run's — is
  adopted and left in place;
- a handle that reports no identity owns nothing.

Because the packages share the example's table names and delete what they created, they run one at a
time: the example's `make test` and the lane both pass `-p 1`, and the README says why.

Observed on this host: after deleting the example's tables and running the suite, the tables the run
created were gone and none remained.

### 2.4 The guard

`scripts/example_integration_lanes.py` derives, from the tree, every example module whose tests reach a
live DynamoDB and requires each one to be a lane or an exemption with a written reason. It also fails a
lane whose module has no DynamoDB-backed test (a claim without coverage), a lane that names a missing
module, an exemption without a reason, an exemption for a missing module, and an empty lane list.

`scripts/test-example-integration-lane-policy.sh` proves all of it, and `make rubric` runs that test:

```
PASS rejects a DynamoDB-backed example module that no lane runs
PASS rejects a lane whose module has no DynamoDB-backed test
PASS rejects a lane that names a module which does not exist
PASS rejects an exemption with no written reason
PASS rejects an empty lane list that would prove nothing
PASS
```

The same test reads the real `integration` recipe and fails when it stops invoking the lane, so the
guard covers the wiring and not only the data.

## 3. THE-3825 — forward Factory provenance

### 3.1 What is not done

The seven commits of #922 are accepted history and are **not** rewritten. They still carry no trailer.
The control names them (see 3.3), which is the evidence that the requirement below is forward-only.

### 3.2 The control

`scripts/verify-factory-provenance.sh` binds the trailer requirement to the pull request:

- A body whose leading YAML front matter declares `assignment_id: asgn_...` is a Factory-assigned pull
  request. Every commit it adds — reachable from `head`, not reachable from `base` — must carry
  `Refs Factory docs/058 <assignment_id>.` on its own line.
- No front matter, or front matter with no `assignment_id`, is ordinary maintenance: nothing is required
  and no historical commit is re-judged.
- Release-process commits are exempt: merges, and release-please's own release commits
  (`chore(main): release ...`, `chore(release): ...`, or commits authored by `release-please`).
- Fail closed: an `assignment_id` with no value, a malformed id, an opted-in range with no commits, and a
  head or base that is not present locally all fail rather than pass quietly.

It runs in the required **Quality Gates** rubric job (with `fetch-depth: 0` so the pull request range is
present) and locally through `make rubric`, which runs
`scripts/test-factory-provenance-policy.sh`.

### 3.3 Controls (positive, negative, release exemption)

| control | expectation | result |
| --- | --- | --- |
| declared assignment, authored commits carry the trailer, a release-please release commit and a merge in range | pass, and the release-process count is reported | PASS (`2 release-process commit(s) exempt`) |
| declared assignment, one commit without the trailer | fail, naming the commit | PASS (rejected, commit named) |
| commit carrying another assignment's trailer | fail, distinguishing it | PASS (rejected) |
| no front matter (ordinary maintenance) | not applicable | PASS (SKIP) |
| front matter without `assignment_id` | not applicable | PASS (SKIP) |
| `assignment_id:` with no value | fail closed | PASS (rejected) |
| malformed `assignment_id` | fail closed | PASS (rejected) |
| opted-in range with no commits | fail closed | PASS (rejected) |
| head that is not in the repository | fail closed | PASS (rejected) |
| accepted #922 history (`82794c49^1..82794c49^2`) under its own assignment | fail, naming all seven commits | PASS (all seven named) |

Guidance for contributors lands in `CONTRIBUTING.md` (commit messages). `AGENTS.md` is a
materialization of the published `tabletheory` namespace agent — it is git-ignored and untracked here — so
it is deliberately **not** hand-edited by this change; the durable steward guidance has to be published
through the namespace agent (see R4-F4).

## 4. Findings registered for P-THE-127

- **R4-F1 — the ownership trap is public, not harness-local.** `CreateTable` returns `nil` for a table
  that already exists, so *any* consumer that reads ownership off that error claims a foreign table. The
  contract is deliberately unchanged (making an existing table an error would break every caller that
  treats a repeated create as a no-op); the way to ask is `core.TableOwnershipReporter`. A consumer that
  deletes tables it created should assert it. The harness does, and fails closed when it cannot.
- **R4-F2 — the example lane was invisible.** The standard integration target could not reach
  `examples/multi-tenant` at all, and nothing said so. The lane plus its guard close the omission; the
  guard, not the lane, is what keeps it closed when a new example appears.
- **R4-F3 — accepted history carries no trailer.** #922's seven commits are reported by name and left
  intact. The requirement is bound to the pull request declaration, so no historical commit can start
  failing retroactively and none was rewritten to satisfy it.
- **R4-F5 — the integration gate's input scope stops at the Makefile.** The `integration` gate's
  declared paths include `Makefile` and the four `scripts/verify-*.sh` entrypoints it runs, but not
  `scripts/verify-example-integration.sh` or the lane data files, so editing the lane alone does not stale
  a valid integration record. Widening a gate's scope is a `scripts/evidence/validation-gates.json` change,
  which stales all fifteen pairs including the three TypeScript ones; this branch deliberately did not pay
  that cost mid-flight and instead re-collected the integration record after every lane change. The scope
  should be widened in a dedicated pass.
- **R4-F4 — the steward guidance surface is materialized, not tracked.** `AGENTS.md` is git-ignored
  (`.gitignore:162`) and untracked: it is installed from the published namespace agent. The provenance
  guidance therefore lands in the tracked `CONTRIBUTING.md`, and the equivalent paragraph for agents has
  to be published through the namespace agent rather than committed here. Until it is, an agent reading
  only its materialized `AGENTS.md` will not see the trailer requirement, even though the required check
  enforces it.

## 5. Validation

Run on this host with the pinned Go toolchain (`go1.27.4`), Node 24, Python 3.14, against the
digest-pinned DynamoDB Local, with the evidence collector's required `python3` 3.14 shim ahead of the
system interpreter:

- `make fmt`, `make lint` (0 issues), `go vet ./...`, `go build ./...`.
- Focused controls: `go test ./pkg/schema -run TestManager_CreateTable`, and
  `go test ./tests/integration -run TestHarnessOwnership` (all seven controls above).
- `go test ./tests/integration/` (full Go integration suite, 84.3s).
- `bash scripts/verify-example-integration.sh` (build, vet, `-p 1` test for `examples/multi-tenant`).
- `bash scripts/test-example-integration-lane-policy.sh`, `bash scripts/test-factory-provenance-policy.sh`.
- `bash scripts/verify-doc-integrity.sh` (doc links, generated API reference, generative artifacts).
- `make rubric`: PASS (35 checks pass, 0 fail, 0 blocked) on the committed tree, including the two new
  policy controls and the doc/API-reference integrity checks.
- Evidence records: twelve of the fifteen gate/profile pairs were re-produced from this committed tree at
  checkout-identical file modes - the ten default-profile gates plus the `py` floors and the
  `go-integration` Linux floor. The three `ts` pairs were unchanged by this branch (`ts/` is untouched) and
  their records already applied. The exact-head CI result is recorded on the pull request rather than
  asserted here.

Two environment facts about producing these records on this host, both pre-existing and neither caused by
this change:

- A floor run needs the local backend's address, not loopback: inside the container the local DynamoDB is
  reached through `host.docker.internal`, which is why the example's "local endpoint" definition had to
  accept the container gateway (section 2.2) and why the floor commands are given
  `--dynamodb-endpoint http://host.docker.internal:8000`.
- `make examples-local` starts its own compose stack from digest-pinned `linux/arm64` images, so it has to
  run against the arm64 colima VM. This host's current docker context is the `colima-ck-amd64-producer`
  VM, and against that context the pinned images accept a forwarded port and then reset it ("Empty reply
  from server"), so the harness never sees its DynamoDB Local and the gate fails before any product code
  runs. Every failing attempt here used that context; running the same gate on the same tree with
  `DOCKER_HOST` pointing at the default arm64 colima passed (43 checks, 0 failed). The record is produced
  under the arm64 VM, and the mispointed attempts are an operator-context artefact, not a product result.

No foreign table was deleted by any test, control or lane in this work: the foreign-table controls assert
the refusal and the survival of the table and its rows.

## 6. Residual risks

- **Parallel packages in the example module.** Its packages share table names and delete what they
  created, so they must run one at a time. The lane and the example's `make test` pass `-p 1` and the
  README says why, but a bare `go test ./...` in that module is racy by construction. It was racy before
  this change in the other direction (tables were never deleted, so leftover state accumulated instead).
- **Consumers that still infer ownership from a `nil` error** keep the R4-F1 hazard until they assert
  `core.TableOwnershipReporter`. Nothing in this change removes the old inference; it adds the correct
  question to ask.
- **Provenance is PR-scoped.** A commit that arrives outside a declared-assignment pull request carries
  no requirement, by design. The control deliberately does not police history.
- **The example lane's cost.** It adds roughly 20–40 seconds to `make integration` on this host
  (build + vet + five packages, one at a time), and it needs the DynamoDB Local the target already starts.
