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

Each package then deleted only what it created, but the packages still shared the example's table
names, so the package that *created* a table could delete it under a package that had adopted it. From
R1 each package names its own tables — it declares a namespace in `TestMain`
(`testdb.Scope("cmd-local")`, see `internal/tablenames`) and every table it creates carries the prefix —
so two packages cannot share a table at all. `-p 1` stays in the example's `make test` and in the lane
because it is the cheapest scheduling against one shared local backend, not because correctness depends
on it (see 7.4).

Observed on this host: after deleting the example's tables and running the suite, the tables the run
created were gone and none remained.

### 2.4 The guard

`scripts/example_integration_lanes.py` derives, from the tree, every example module whose tests reach a
live DynamoDB and requires each one to be a lane or an exemption with a written reason. "Reach" is
decided by construction as well as by name: an AWS SDK DynamoDB client, a boto3 client, a TableTheory
handle, a table-lifecycle call, or a DynamoDB Local endpoint written out as a literal all count, because a
marker-only scan missed a suite that hardcoded where it dials (ADV-TT923-R4-3, see 7.3). A handle bound to
`pkg/testing/fakedb` still needs no lane. It also fails a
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
- Release-process commits are exempt: merges, and the release commit release-please generates. The
  latter is recognised by the message it generates — a `chore(main):`/`chore(premain):` subject naming a
  full version, with the generated template and nothing else — never by an author name, which any local
  commit can type (ADV-TT923-R4-2, see 7.2). A `chore(release):` subject, a hand-written `chore`, and a
  commit that merely names `release-please` all need the trailer.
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

## 7. R1 rework — the review findings (PR #923)

Nothing above was rewritten, squashed or amended. R0's commits and receipt stand as they were delivered;
this section records the R1 repairs as appended commits.

### 7.1 ADV-TT923-R4-1 — the `--event` path failed after its own skip

**Reproduced first.** The required Quality Gates job runs the check as
`bash scripts/verify-factory-provenance.sh --event "${GITHUB_EVENT_PATH}"`, and the manual rubric dispatch
is the same job with no pull request in the payload:

```
$ printf '%s' '{"workflow_dispatch":{}}' > event.json
$ bash scripts/verify-factory-provenance.sh --event event.json
factory-provenance: SKIP (this run has no pull request to bind an assignment to)
factory-provenance: FAIL (the event payload could not be read)
EXIT=1
```

The reader signals "no pull request" with exit 3, but the caller read the status from a negated command:
`if ! python3 …; then status=$?` captures the *negated* status, which is 0 exactly when the reader failed,
so 3 was never observed and every dispatch without a pull request reported a failure after its skip. The
status is now captured directly (`set +e; python3 …; status=$?`), and an unreadable payload reports its own
reason instead of a traceback.

Controls added to `scripts/test-factory-provenance-policy.sh`, all through the real `--event` entry point
and a production-shaped pull-request payload: no-PR skip (exit 0, a `SKIP` line, and no `FAIL` line), a
valid PR pass, a wrong-assignment rejection, an ordinary-maintenance skip, an unreadable payload, a
non-object payload, and a missing payload.

| control | R0 behaviour | R1 behaviour |
| --- | --- | --- |
| `{"workflow_dispatch":{}}` | skip printed, then FAIL, exit 1 (policy suite: `FAIL: a workflow_dispatch event (no pull request) exited non-zero instead of skipping`) | SKIP, exit 0, no FAIL line |
| unreadable payload (`{"pull_request": `) | FAIL, exit 1 (correct by accident) | FAIL naming why, exit 1, no traceback |
| valid PR payload whose commit carries the trailer | not exercised through `--event` | PASS |
| PR payload declaring another assignment | not exercised through `--event` | FAIL, "another assignment's trailer" |

Old-fails evidence was produced by restoring only the `if ! python3` status handling in a scratch copy of
the checker and running the R1 policy suite against it: the suite fails at the dispatch control above.
Genuine failures stay red — every negative control above still exits 1.

### 7.2 ADV-TT923-R4-2 — the release exemption could be spoofed

R0 exempted any commit whose subject began `chore(release):`, whose subject matched
`chore(main):`/`chore: release …`, **or** whose author name contained `release-please`. A hand-authored
commit could therefore skip the trailer by choosing a subject or typing an author. The exemption is now
the generated release *message* release-please produces in this repository:

- subject exactly `chore(main): release X.Y.Z` or `chore(premain): release X.Y.Z-rc[.N]`;
- and the rest of the message is the generated template — nothing, the subject repeated, or the generated
  changelog whose `## [<version>]` heading names the version the subject names, with at least one `### `
  section.

An author that *looks* like the release automation is reported as a `NOTE` and confers nothing: a commit
named `release-please[bot]` that is not a generated release commit still needs the trailer. A
`chore(release):` subject is not exempt, and no hand-written `chore` is (the zero-chore rule for human and
steward commits is unchanged).

| control (no trailer) | R0 | R1 |
| --- | --- | --- |
| hand-authored `chore(release): …` | exempt (policy suite: `FAIL: a hand-authored chore(release) subject: the check passed`) | rejected |
| author `release-please[bot]`, subject `chore: …` | exempt (`PASS … 1 release-process commit(s) exempt`) | rejected, and the author is reported |
| `chore(main): release 9.9.9` whose changelog heading names `1.2.3` | exempt | rejected |
| genuine `chore(premain): release 1.9.3-rc.1` (production shape, body = subject) | exempt | exempt |
| genuine `chore(main): release 1.9.3` (production shape, no body) | exempt | exempt |
| genuine `chore(main): release 1.9.3` with a generated changelog body | exempt | exempt |

The genuine shapes are also checked against this repository's own release commits (`2c49d82b`
`chore(main): release 7.0.2` and `233b1ce4` `chore(premain): release 7.0.2-rc`): both remain exempt.

Residual: any local signal can be typed by hand, so a commit that reproduces the generated subject *and*
template is indistinguishable from a generated one by message alone. That is why the criterion is the
generated message and the author is only reported — the exemption no longer widens with an author name.

### 7.3 ADV-TT923-R4-3 — a marker-free DynamoDB module was invisible

R0's lane guard looked for three strings (`DYNAMODB_ENDPOINT`, `AWS_ENDPOINT_URL`, `dynamodbprobe`). A
module whose tests build the AWS SDK client themselves and hardcode the endpoint matched nothing. The
guard now decides reachability by construction as well as by name: the AWS SDK DynamoDB client (Go v2,
`@aws-sdk/client-dynamodb`, boto3 `client("dynamodb")`), a TableTheory handle or `session.Config`, a
`CreateTable`/`EnsureTable`/`DeleteTable` call, and a DynamoDB Local endpoint written out as a literal.
Handle-shaped signals yield to `pkg/testing/fakedb`, so an in-memory example still needs no lane.

| fixture | R0 | R1 |
| --- | --- | --- |
| `marker-free` (client built by hand, endpoint hardcoded, no lane, no exemption) | invisible: the guard instead rejected the *lane* it could see (`FAIL: … the rejection did not name 'no integration lane runs'`) | rejected: "{module} has DynamoDB-backed tests (tests/live_test.go.fixture) that no integration lane runs" |
| `fake-client` (TableTheory handle + `CreateTable` bound to `pkg/testing/fakedb`) | not applicable (no handle signal existed) | accepted — no lane needed |
| real tree | PASS (1 lane, 0 exemptions, 5 modules) | PASS (1 lane, 0 exemptions, 5 modules) |

Existing exemptions keep their written reason and are still checked for a missing module; nothing here
contacts a cloud endpoint.

### 7.4 S923-R0-1 / THE-3859 — a bare `go test ./...` could cross-delete

**Reproduced under controlled repetition.** In `examples/multi-tenant`, five consecutive bare
`go test ./...` runs (no `-p 1`) against the real DynamoDB Local:

```
run 1 exit 1   run 2 exit 1   run 3 exit 1   run 4 exit 1   run 5 exit 1
--- FAIL: TestReproADV_M3TT_R3_MeterFailureIsReportedThroughTheLocalEntrypoint
  Messages: a failed usage write must not fail the request the caller made:
  operation error DynamoDB: GetItem … ResourceNotFoundException:
  Cannot do operations on a non-existent table
```

One package deleted the tables it had created while another package — which had adopted them — was still
using them.

**Repair: each package owns its table identity.** `internal/tablenames` holds a process-scoped namespace;
`internal/testdb.Scope("…")` declares it from `TestMain` before anything provisions a table, and every
model's new `TableName()` prefixes the example's deployed name with it. `Provision` now refuses to run
without a declared namespace, and `DropOwned` refuses a recorded table whose namespace is not this
process's, so a cleanup cannot delete a table this process cannot account for. The example's local server
and Lambda entrypoint declare no namespace, so deployed table names are unchanged — pinned by
`models/table_names_test.go` against the eleven names the framework derived before the methods existed.
`internal/testdb/testdb_test.go` additionally scans the module and fails when a provisioning package
declares no namespace, declares it outside `TestMain`, or shares another package's namespace.

After the repair, the same five bare runs all exit 0 with no `ResourceNotFoundException`, and the standard
`-p 1` lane is unchanged and still passes. Ownership semantics are untouched: a package still deletes only
the tables *it created*, and every R0 foreign/concurrent/adoption control still passes.

### 7.5 Validation for R1

- `make rubric`: PASS (pass=36, fail=0, blocked=0) on this tree, including both policy suites and the doc/API-reference integrity checks.

- `make fmt`: clean (no reformatting).
- `make lint`: 0 issues. `go vet ./...` and `go build ./...` in the example module: clean.
- `go test -count=1 -run TestHarnessOwnership ./tests/integration/ -v`: all six R0 controls pass.
- `make integration`: root Go integration suite plus the example lane, PASS
  (`example-integration: PASS (1 module(s) built, vetted and tested)`).
- Bare and standard multi-tenant execution: five bare runs PASS; the standard `-p 1` module suite PASS
  with no leftover tables.
- `bash scripts/test-factory-provenance-policy.sh`: 21 controls PASS, including the eight `--event`
  controls and the four exemption-spoof/generated-shape controls.
- `bash scripts/test-example-integration-lane-policy.sh`: PASS, including the `marker-free` rejection and
  the `fake-client` acceptance.
- Evidence records: recollected for every gate this branch staled, at checkout-identical modes; see the
  pull request for the final digests and the exact-head CI result.
- No foreign table was deleted by any test, control or lane: the foreign-table ownership control asserts
  the refusal and the survival of the table and its rows.

### 7.6 R1 findings and residual risks

- **R1-F1 — the failed status protocol was invisible to the policy suite.** R0's suite exercised the
  checker through `--pr-body` only, so the one path CI actually uses was never run. Two policy suites now
  exercise their real entry points (the `--event` fixtures here), which is the durable lesson.
- **R1-F2 — a release exemption based on a name is not an exemption.** Authors and subjects are claims a
  commit makes about itself. The criterion is now the generated message, and an author is report-only.
- **R1-F3 — package table identity is the only reliable cross-process guard.** Ownership answers "did
  this run create it?"; only a per-package name answers "could anyone else still be using it?". Both are
  needed, and both are now enforced.
- **Residual — interrupted runs leave their namespace behind.** A crashed run's tables are adopted and
  never deleted by the next run of that package, exactly as R0 documented for interrupted runs. The
  standard lanes still finish clean (verified: no `tests-`, `cmd-local-` or `cmd-lambda-` tables remain).
- **Residual — evidence scope does not cover the lane scripts** (R4-F5). Each lane change in R1 was
  followed by a re-collection of the affected records; the wide gate-scope change is still its own pass.
- **R1-F4 — `scripts/evidence/floor-run.sh` needs a newer bash than macOS ships.**
  `python_floor_setup="$(cat <<'FLOOR_SETUP' … )"` contains `case … esac`, and the `aarch64)` branch's
  parenthesis ends the command substitution early under `/bin/bash` 3.2, so the heredoc body is parsed as
  shell code and the run dies with `go_pin: unbound variable` before any container starts:

  ```
  $ bash scripts/evidence/floor-run.sh --profile linux-arm64 --gate go-integration --dynamodb-endpoint …/8000
  scripts/evidence/floor-run.sh: line 129: go_pin: unbound variable
  EXIT=1
  $ /opt/homebrew/bin/bash --version | head -1
  GNU bash, version 5.3.20(1)-release
  ```

  The same invocation with bash 5.3 in `PATH` collects the record normally, so this is a portability bug in
  the evidence tooling (unrelated to this branch's changes) that makes floor collection depend on which
  `bash` an operator's `PATH` resolves. The R1 floor record was produced with bash 5.3 and the workaround is
  not committed here: fixing the tooling is its own change.
- THE-3852 and THE-3853 remain separate follow-ups and were not folded into this work.
