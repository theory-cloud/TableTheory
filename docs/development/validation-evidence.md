# Validation evidence

TableTheory's gates run **once, locally, on a production host**. A records-only
commit binds each result to the exact input digests it was produced against. CI
on the pull request into `staging` **verifies** that record; it never executes a
gate.

The machine-readable half of this policy is `scripts/evidence/validation-gates.json`.
`scripts/evidence/check-policy.py` fails when the two drift apart, and it runs
inside the rubric (COM-6), so a policy edit that leaves the documentation behind
cannot merge.

## What "passing" means

- An item passes when its verifier result is in a locally produced, input-bound
  evidence record that CI verifies on the pull request to `staging`.
- The record binds a **declared input scope** per gate: the tracked file digests
  inside that scope, the gate's approved command set, and the **proof profile**
  (Go pin, Node major, Python major.minor, platform) the claim belongs to.
- CI verifies that the record still applies to the pull-request tree: no gate executes in CI.
  Verification recomputes the input projections and compares them with the
  record.
- A missing, stale, mismatched or failed record fails the job and prints
  **produce evidence locally** with the exact command that produces one.
- Records are unsigned. The controls against a hand-edited record are paired
  review of the records-only commit's diff plus the catch-all rubric record, whose
  scope is every path, so an edit to verifier tooling cannot leave a record
  looking current.

### What a record proves, precisely

A record proves **scope applicability**, not same-commit production. Verification
recomputes the gate's declared input scope and compares it with the record; it
never compares the record's commit with the candidate commit, because the record
does not carry one.

Two consequences follow, and both are normal rather than a defect:

- **`recordedAt` may precede the last source change.** If a later commit touches
  only files outside a gate's scope — another gate's inputs, documentation, or
  the evidence directory itself — that gate's record still applies and is not
  re-collected. A record's timestamp is therefore evidence of *when the proof was
  produced*, not of *which commit last changed the tree*.
- **A record re-collected in the same commit as the change it proves is the
  exception, not the rule.** The collector refuses a dirty tree, so a branch
  normally lands source commits first and a records-only commit second; the
  records then predate that records-only commit by construction.

Read a set of records as "each gate's scope inputs match this tree", and never as
"every command re-ran at this commit". The second reading is what makes an
otherwise-correct evidence set look inconsistent (adversary F-01 on the dependency
consolidation): four records were recorded before the final source commit, their
in-scope digests matched it exactly, and the acceptance claim was valid while the
narrative was not.

## Gates

| Gate | Proof profiles | Approved commands |
|---|---|---|
| `rubric` | `linux-arm64` | `make rubric` (composes the recorded product gates) |
| `unit` | `linux-arm64` | `bash scripts/verify-unit-tests.sh` |
| `integration` | `linux-arm64` | `bash scripts/verify-integration-tests.sh` |
| `coverage` | `linux-arm64` | `make unit-cover`; `bash scripts/verify-coverage.sh` |
| `format` | `linux-arm64` | `bash scripts/verify-formatting.sh` |
| `lint` | `linux-arm64` | `bash scripts/verify-lint.sh` |
| `builds` | `linux-arm64` | `bash scripts/verify-builds.sh` |
| `ts` | `linux-arm64`, `floor-node22`, `floor-node26` | deps; `npm --prefix ts run check`; coverage; `test:integration`; `scripts/verify-consumer-install.sh --language ts` |
| `py` | `linux-arm64`, `floor-py3.12`, `floor-py3.15` | `uv sync`; `scripts/verify-python-static.sh`; coverage; integration; `scripts/verify-consumer-install.sh --language py` |
| `go-integration` | `linux-arm64` | `bash scripts/verify-go-integration.sh` |
| `examples-local` | `linux-arm64` | `make examples-local` |

Every gate is produced by the digest-pinned image of its own profile, inside the
contained runner. There is no `default` (host) profile and no gate that declares
host execution: `runner: "isolated"` is the only accepted value, and
`scripts/evidence/validation_evidence.py` refuses anything else by name.

`rubric` is the catch-all: its scope is `**`, so any edit to tracked content —
including the evidence tooling under `scripts/` and `gov-infra/` — stales the
record the staging pull request verifies.

## Clean-consumer installs

The `ts` and `py` gates end with `scripts/verify-consumer-install.sh`: it packs
the TypeScript tarball or builds the Python wheel, installs it into an empty
directory that holds nothing from this repository, and runs one real call path
against DynamoDB Local through the published entry points. A package suite that
imports `ts/src` or `py/src` proves the sources compile; only an installed
artifact proves what a consumer receives, which is what a release promises.

The step runs per supported line, so the record for `ts/floor-node26` carries a
Node 26 consumer install and `py/floor-py3.15` carries a Python 3.15 one, next to
the oldest-line records that keep proving the floor. The log names the
interpreter, the artifact and the package version it exercised; a missing
DynamoDB endpoint fails closed instead of recording a skipped install as a PASS.

## Release history is not a product input

A generated release moves exactly two tracked files: `.release-please-manifest.json`
and `CHANGELOG.md`. Neither carries product bytes, so neither can change a claim,
and binding them as product input made every `**`-scoped record go stale on every
release and every `main` → `staging` back-merge.

The registry's **`release-notes`** class narrows only those two paths. A changelog
contributes its path and mode and never its bytes, so a generated section, a hand
edit and a reordering project identically. The release-please manifest contributes
its structure with the version values excluded, so a version bump projects
identically while a structural edit still fails closed. Every other release-only
path keeps version-literal normalization only, and a product byte still stales the
records whose scope covers it.

`scripts/evidence/check-policy.py` fixes the reviewed allowlist for the class and
requires the registry to match it exactly. It rejects a prefix, a glob or a
directory entry, a path that is not release-only, a path inside a product-bytes
prefix, a path that is also a dependency-scan input, and a path that is not a
tracked file, so the class cannot grow silently.

## What CI verifies

`quality-gates.yml` verifies one record per step. Every declared gate profile has
exactly one verification path, and `scripts/evidence/check-policy.py` fails when
a declared profile has none:

| Step | Record | Path |
|---|---|---|
| `rubric` | `rubric/linux-arm64` | direct |
| `unit`, `integration`, `coverage`, `format`, `lint`, `builds` | `<gate>/linux-arm64` | composed by the verified `rubric` record |
| `ts` | `ts/linux-arm64` | direct |
| `py` | `py/linux-arm64` | direct |
| `examples-local` | `examples-local/linux-arm64` | direct |
| `ts` | `ts/floor-node22` | direct (Linux arm64 floor) |
| `py` | `py/floor-py3.12` | direct (Linux arm64 floor) |
| `ts` | `ts/floor-node26` | direct (Linux arm64 floor) |
| `py` | `py/floor-py3.15` | direct (Linux arm64 floor) |
| `go-integration` | `go-integration/linux-arm64` | direct (Linux arm64 floor) |

The local harness record is also verified under its own name: the
`Local harness evidence` check (`.github/workflows/local-harness-evidence.yml`)
runs the `examples-local/linux-arm64` verification alone — one verify step, no
toolchain setup, no container, no credential — so the harness proof is legible as
one named check without moving it out of `rubric`, which keeps its step. Neither
check executes a gate.

A pair that is **produced but unverified** — declared by a gate, no verification
step, no verified gate composing it — fails the policy, so a record nothing reads
cannot sit in the tree. A verification step that names a gate or profile the
registry does not declare fails the policy too, rather than turning the required
check red after the push.

The integration and floor producers start DynamoDB Local from
`amazon/dynamodb-local:3.1.0@sha256:7ef4a2c4…7752`. A tag is mutable, so the
digest is what binds the evidence to the binary the gate executed;
`scripts/verify-dynamodb-local-pin.sh` (COM-7) fails on any unpinned reference in
a compose file, Makefile, shell script, container template or checked-in profile.

## Acceptance, and what the checks are called

Acceptance of a pull request into `staging` is the paired review plus Factory
approval. There is no hosted job that judges merge eligibility, no attestation
document a release binds to, and no second trust mechanism beside the review: the
checks verify the records the pull request carries, and nothing else decides.

Every check is named for the evidence it verifies - `<evidence being verified>
evidence` - so a list of checks reads as a list of proofs:

| Check | Verifies |
|---|---|
| `Rubric evidence` | the `rubric/linux-arm64` record, the product records it composes, and the records no other check covers (`ts`/`py` on their floor profiles, `go-integration`) |
| `Local harness evidence` | the `examples-local/linux-arm64` record, on its own |

`Rubric evidence` is the job id `rubric` in `quality-gates.yml`; the display name
is the check context, which is what a branch ruleset binds to. Both checks verify
only, both finish in seconds, and both declare a ten-minute timeout so a
verification that starts doing work fails loudly instead of holding a pull
request open.

The `release.yml` and `prerelease.yml` lanes publish from the tree they resolved
and validated themselves: they build the assets, stamp the package versions from
`tag_name`, upload, publish and verify. They read no hosted eligibility
judgement, because this repository produces none.

## Proof profiles and production hosts

A **proof profile** is a tracked declaration of a supported environment. The
collector probes the host it runs on and refuses to record a profile that host
does not satisfy, so a receipt's environment is always the real probe. A
platform-bound claim that cannot be produced on the default host has an explicit
fallback profile and a digest-pinned Linux producer.

| Profile | Go | Node | Python | Platform | Produced by |
|---|---|---|---|---|---|
| `floor-node22` | go1.27.5 | 22 | 3.14 | linux/arm64 | `node:22-bookworm@sha256:f796bda8…0ee3` |
| `floor-node26` | go1.27.5 | 26 | 3.14 | linux/arm64 | `node:26-bookworm@sha256:893ea481…2255` |
| `floor-py3.12` | go1.27.5 | 24 | 3.12 | linux/arm64 | `python:3.12-bookworm@sha256:3dc01f34…904e` |
| `floor-py3.15` | go1.27.5 | 24 | 3.15 | linux/arm64 | `python:3.15-bookworm@sha256:2bf84838…d12` |
| `linux-arm64` | go1.27.5 | 24 | 3.14 | linux/arm64 | `golang:1.27-bookworm@sha256:8d18482d…5da9` |

Floor records are produced the same way as any other record — in the container
of the profile they claim — and verified in CI under their own profile name, so a
changed floor or a changed input invalidates only that proof.

## Producing and verifying

Evidence is produced locally, by the steward, on the approved host: no CI job
produces a record. CI carries no credential and runs no local runner (Factory
`docs/128` Amendment A-1), so a pull request *carries* its records and CI verifies
that they apply to the exact tree it is judging.

The producing path is one script: `contained-collect.sh` builds (or checks) the
pinned toolchain family, captures the replay closure in a phase that may reach a
declared origin, executes the gates in a phase that cannot reach anything but that
closure, and then verifies every record it wrote against this checkout. Every gate
and every floor is produced this way; there is no host producer and no `default`
profile.

```bash
# Produce a profile's records: capture, execute with no egress, verify.
bash scripts/evidence/contained-collect.sh --profile linux-arm64
bash scripts/evidence/contained-collect.sh --profile floor-py3.12 --run <dir>
bash scripts/evidence/contained-collect.sh --profile floor-node22 --skip-toolchains

# Inspect the phases without running a gate.
python3 scripts/evidence/validation_evidence.py probe --profile floor-py3.12

# Verify exactly what CI verifies, without executing anything.
bash scripts/evidence/verify-gate.sh --gate rubric --profile linux-arm64
```

The collector refuses a dirty working tree, a closure that was never pinned, an
image built from a different lock, and a gate that is not produced by its own
declared profile. A local run of `make examples-local` is a developer
convenience, not a produced record: it runs the same gate inside the same image,
but it writes no evidence and claims nothing.

The older command surface still works and now forwards: `scripts/evidence/collect.sh`
executes `validation_evidence.py collect` (which delegates every command to the
contained runner and refuses a gate that declares anything else), and
`scripts/evidence/floor-run.sh` forwards to `contained-collect.sh` in the floor
profile's own image, refusing by name the host-state options that no longer mean
anything.

`floor-run.sh` is written for Bash 3.2, the `/bin/bash` macOS ships, because a
steward may invoke it from that shell and the shell `PATH` resolves must not decide
whether a floor proof can be collected. Two constructs are therefore banned in it,
and `scripts/test-floor-clean-state-policy.sh` fails on the first and exercises the
rest under the oldest bash on the host: a here-document inside a command
substitution (Bash 3.2 does not scan the body for the closing paren, so the
substitution ends early and the tail runs as host code), and a bare `"${arr[@]}"`
on an array that may be empty (`set -u` calls that unbound before 4.4). Optional
argument groups use `${arr[@]+"${arr[@]}"}`.

Collection is incremental. `--all` enumerates the required coverage
and schedules only missing, failed, stale or affected gates; a second run over
unchanged inputs executes **zero commands**. `--force` is the explicit
re-execution override and is never the default. `--dry-run` prints the schedule
without executing it.

Each gate declares its input scope, its dependencies and its **resource group**
(`cpu`, `repo-write`, `docker`, `network`), so independent gates overlap while
conflicting build, filesystem and container work serializes. Bounded workers are
the scheduler's default; `--jobs` overrides it within a tracked bound.

### A gate's scope must cover the inputs its command chain reads

A declared path is only worth something if changing that file changes the gate's
scope digest. When it does not, the record keeps verifying while the command it
proves has changed underneath it. `scripts/` is a declared non-product path, so a
verifier file that no gate claims is not even an *unknown input*: nothing flags
it, and the gap is silent.

The integration gate was the case in point. `make integration` runs the example
lane (`scripts/verify-example-integration.sh`) for every module
`scripts/example-integration-lanes.txt` names, and the lane's omission guard
(`scripts/example_integration_lanes.py`, its policy suite and its fixtures)
decides what belongs in that list — none of which the gate declared. Its scope now
names those inputs plus `examples/`, where the lane's modules live.

Two controls keep it that way:

- `scripts/evidence/check-policy.py` fails when the integration gate does not
  declare one of those inputs. It derives the module list from the lane file, so a
  newly listed module cannot arrive uncovered.
- `scripts/test-validation-evidence.sh` mutates each lane input against the real
  registry and the real snapshot and requires the gate's scope digest to change.
  A file the gate does not claim is the negative control, so the check cannot pass
  by matching everything.

A `--profile` names the proof profile to verify. The gate's first declared
profile is the default; a **fallback profile** is tried in declaration order only
when the requested one cannot be applied.

## Composition instead of re-execution

The rubric composes the product gates instead of running their commands a second
time. Each composed gate's script calls
`scripts/evidence/reuse-if-recorded.sh <gate>`: when the reviewed record applies
to these exact inputs, the script exits without executing anything, and the
rubric records that attribution. When the record does not apply — stale, missing,
failed, or produced for another profile — the script runs its real command.

## The execution matrix

| Leg | Event |
|---|---|
| `pr-staging` | pull request into `staging`: verify the record, execute no gate |
| `push-staging` | merge push: publish side effects only (pages deploy, subtree publish) |
| `pr-staging-premain` | promotion pull request: release hygiene only |
| `push-premain` | release-please generation and publish only |
| `release-pr-premain` | generated RC pull request: release hygiene only |
| `release-merge-premain` | RC merge: publish only |
| `pr-premain-main` | promotion pull request: release hygiene only |
| `push-main` | release-please generation and publish only |
| `release-pr-main` | generated stable pull request: release hygiene only |
| `release-merge-main` | stable merge: publish only |
| `backmerge-main-staging` | records-only refresh, then the staging verification set |

## Accepted audit findings

`gov-infra/planning/theorydb-visible-npm-audit-findings.json` holds one accepted
finding set. It is visible, expiring, and reviewed:

- `GHSA-3924-r96c-gp9w` on the `minimatch@11.0.9` copy that `aws-cdk-lib@2.278.0`
  bundles into `examples/cdk-multilang`, plus npm's derived `aws-cdk-lib` parent
  entry for that same bundled copy. `aws-cdk-lib@2.278.0` is the newest published
  release, npm's only other remedy is a downgrade to 2.277.0 (which fails the
  `2.278.0` floor guard and re-opens `GHSA-g3hv-75wg-m249`), and an override
  cannot reach a copy shipped inside the AWS tarball.
- Expiry: **2026-12-14**. Removal: recheck the npm `latest` dist-tag for
  `aws-cdk-lib` and remove both entries as soon as a release bundles
  `minimatch >= 11.0.10`. `scripts/test-npm-audit-policy.sh` fails if the
  bundled copy reaches `11.0.10` while the entries are still declared, so the
  removal condition is enforced rather than advised.
- Rechecked **2026-12-09** for THE-3804 and still upstream-blocked at the copy,
  not the package: `minimatch@11.0.10`–`11.0.12` are published, but `aws-cdk-lib`
  `latest` is still `2.278.0` and its tarball still ships
  `package/node_modules/minimatch` at `11.0.9`. A lockfile bump was measured and
  rejected: with the entry moved to `11.0.12` and `inBundle` dropped, `npm audit`
  reported **zero** findings while `npm ls` and `node_modules` still held
  `11.0.9`, and `npm install` rewrote the entry back. Bumping the lockfile would
  therefore have greened SEC-2 over a vulnerable tree, so the entries and alert
  #115 were left exactly as they were.
- `scripts/verify-cdk-bundled-minimatch.mjs` closes that hole. It reads the
  installed copy, reproduces the advisory's own `__proto__` cache-poisoning proof
  against it, and asserts ordinary matching still works. A reproduced defect
  requires exactly the reviewed, unexpired, visible pair; an absent defect
  requires no entries at all. A lockfile that disagrees with the tree therefore
  fails in whichever direction it disagrees, and `scripts/verify-cdk-synth.sh`
  runs it in the builds gate after `npm ci`.
- Operator evidence: the Option A R2 decision recorded at
  `factory-receipts/waves/2026-12-06-remediation-wave/m3-tt-operator-decision-r2.md`
  (wave `wave_t2_fa_fw_20261206`, milestone M3-TT, THE-3762).

Dev-tooling copies are fixed by upgrade, never by exception: `ts/package.json`
overrides `minimatch` to exactly `11.0.10` and `cross-spawn` to `7.1.2`. The
guard keeps those two contracts apart — an exact pin for the copies this repo
resolves, a `>= 11.0.1` floor for the bundled and contract-test runner copies
that AWS or a wider range controls.

`scripts/sec-npm-audit.sh` enables `NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS` only for
the reviewed-policy check, so a matching, non-expired entry keeps SEC-2 green
while the finding stays printed in the evidence. Nothing is suppressed: the
supply-chain allowlist stays empty, the checker fails closed for any finding
without a matching entry, and it fails when an entry has expired. A future
upstream-bundled regression must be handled by a reviewed visible entry (or an
upgrade), never by a silent acceptance.

## Records-only commits

A records-only commit contains the record files under
`gov-infra/evidence/validation/<gate>/<profile>.json` and nothing else. That is a
review control: the reviewer reads the commit's diff, and the paired review
covers the claim that the record is a real local result for that tree. The raw
command logs beside the records stay untracked.

## When CI says "produce evidence locally"

1. Check out the exact head the pull request carries.
2. Run the printed command, or `bash scripts/evidence/contained-collect.sh
   --profile <profile>` for the profile whose record is missing or stale.
3. Commit only the record files.
4. Push the records-only commit. CI verifies again; nothing re-executes.

A generated release pull request and a release-merge push never verify a product
record: they carry release hygiene and publish work only.
