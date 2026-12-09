# TableTheory R3-3 evidence-trust adoption — THE-3780 disposition receipt

- Milestone: P-THE-127; framework adoption R3-3 (`docs/164` R3-1 / R3-3 / R3-4).
- Assignment: `asgn_20261209_tt_r3_3_trust_adoption`; branch
  `tabletheory/r3-3-trust-adoption-20261209`; base `staging@674ad7b30a4d48a673cf34f8dc51ed858a5cf574`.
- Accepted sources: `docs/164-ci-evidence-trust-remediation-roadmap-2026-12-08.md`
  (R3-3 and R3-4 scope), `contracts/gov-evidence/execution-attestation/v0.1/`
  (vendored here byte-identically), and the accepted residual analysis
  `docs/security/2026-12-08-tabletheory-residual-r2.md`, which routed all eleven
  rows below to THE-3780 by exact id.
- Maturity: **source + local evidence**. Every disposition below is derived from
  local execution, local policy-test controls and real container or synthesizer
  runs on this branch. Nothing here is a claim about a deployed environment, a
  live AWS account, a hosted CI run, or a GitHub setting observed live.

This artifact joins each row to its implementation and its observable control, so
the pull request does not have to enumerate eleven rows in its body.

## Row dispositions

| # | row | disposition |
| --- | --- | --- |
| 01 | collector executes PR code on a trusted host | **closed at source** |
| 02 | off-lane reviews spoof release hygiene | **closed at source** |
| 05 | privileged workflows execute arbitrary dispatch refs | **closed at source** |
| 11 | lexical workflow checks allow a no-op release gate | **closed at source** |
| 12 | release-note projection reuses stale CI evidence | **closed at source (bounded)** |
| 13 | PR heads replace release-hygiene authority | **mitigated at source — residual named** |
| 14 | Pages gate authorizes integration publication | **closed at source** |
| 15 | staging publishes production docs | **closed at source** |
| 29 | tagless Pages dispatch publishes an arbitrary branch | **closed at source** |
| 39 | review events block valid pending-major promotions | **not adopted — diagnosed, deferred** |
| 45 | post-synth gate ignores nested cloud assemblies | **closed at source** |

### Row 01 — collector executes PR code on a trusted host

The evidence collector runs gate commands as children of the trusted host: the
whole ambient environment, the steward's `$HOME` with `~/.aws`, `~/.ssh`,
`~/.npmrc` and `~/.config/gh`, a reachable container socket and unrestricted
egress. PR-controlled code is what runs.

**Implementation.** `scripts/evidence/isolated_run.py` +
`scripts/evidence/isolated-run.sh` + `.github/trust/isolation.json`: a fresh
workspace from an exact git tree as the only mount; encoded network restriction
(`none`, or an internal network docker itself reports as internal); every
credential-shaped variable dropped before start; a sentinel probe that runs inside
the container and must prove the home, socket, credential and egress surfaces are
absent before a gate result is believed. Emits `isolated_local` evidence that is
review-only by construction.

**Control.** `scripts/test-evidence-isolation-policy.sh` — 29 hermetic controls:
the container argument vector carries no ambient authority; the environment
filter drops every credential shape and keeps `PATH`; a restricted-egress gate is
refused unless the declared network is a real internal network; an unencoded mode
and an empty plan are refused.

**Observed execution.** A real contained run against this tree
(`gov-infra/evidence/attestation/isolated-local.json`) with the probes reporting
`home/socket/credential sentinels absent`, `no ambient credential variables`,
`home directory is empty`, `no egress (network none)`; `merge_eligible: false`.

### Row 02 — off-lane reviews spoof release hygiene

The `hygiene` job id is the required context, and it reported green after
verifying nothing whenever the reviewed pull request was not in the release lane.
A review on a `staging` pull request therefore minted a `hygiene` success on that
head, which arrives with the same sha when the branch is promoted. Review events
also never inspected `review.state`, so a `changes_requested` review could satisfy
the context.

**Implementation.** `release-hygiene.yml` runs the job only where it is a
required context (a pull request into `premain`/`main`, or a dispatched
release-lane run) and a review event runs it only when `review.state == 'approved'`.

**Control.** `scripts/test-release-hygiene-policy.sh` (passes) and the semantic
`admits-events` check in `scripts/verify-release-pr-check-lane.sh`, which now
evaluates the job condition instead of searching it.

### Row 05 — privileged workflows execute arbitrary dispatch refs

`release-pr.yml` and `prerelease.yml` guard their job on the ref; `release.yml`
did not, so a `workflow_dispatch` from any ref produced a run that already held
that workflow's write permissions.

**Implementation.** job-level `if: github.ref == 'refs/heads/main'` on
`release.yml`'s `release-please` job.

**Residual (named).** `scripts/sync-release-pr-checks.sh` still dispatches
`release-hygiene.yml` at the unprotected `release-please--branches--*` head, so a
writer to that branch could ship a workflow whose `permissions:` block runs. The
durable fix is to dispatch at `main` and let the resolver bind the head; that
change moves the release lane's dispatch contract and is reported for its own
assignment rather than smuggled in here. The repository default token cap is
operator-owned GitHub state and is not claimed.

### Row 11 — lexical workflow checks allow a no-op release gate

`scripts/verify-release-pr-check-lane.sh` decided by searching the workflow text.
Replacing the whole job with one `echo` naming every gate, or neutralizing every
invocation behind `true # ...`, still printed PASS.

**Implementation.** `scripts/lib/release_lane_semantics.py` — a strict,
dependency-free parser over the workflow subset — plus a rewired guard: a job
"executes" a gate only when an enabled, reachable step runs it as a command;
comments, `echo`, `|| true`, `bash -c` strings and `continue-on-error` do not
count; the job condition is evaluated as a condition.

**Control.** Three new self-test cases, each paired with a stable reproduction of
the lexical rule, so the pairing reads *the lexical rule accepts it and this guard
refuses it*. Self-test: 25 cases, all passing.

### Row 12 — release-note projection reuses stale CI evidence

The committed record model carries no run, attempt, head or tree, and a
`source.digest` mismatch is only a label, so a record from any commit whose
in-scope bytes still match verifies — including after a revert.

**Implementation (bounded).** The record model is not rewritten. The attestation
layer binds run/attempt/head/tree/manifest exactly, and the migration boundary is
enforced: `attestation-gate.sh legacy` refuses a record that presents attestation
eligibility, and `attest.sh consume` refuses any legacy record as an attestation.

**Control.** `scripts/test-evidence-attestation-policy.sh` — 37 controls: head,
tree, attempt, manifest, verifier identity, verifier ancestry, protected ref,
event, credential, temporal and legacy mismatches each fail closed, while an
ordinary valid execution is merge-eligible and review-only evidence exits 3.

**Residual (named).** The pre-attestation records remain commit-independent by
design, so the *record* path still cannot distinguish two commits with identical
in-scope bytes. What changes is that such a record can never authorize a merge.

### Row 13 — PR heads replace release-hygiene authority

`release-hygiene.yml` executes every verifier from the pull request's own
checkout, and two of those verifiers are the guards that police the release lane.

**Implementation.** Two layers: (a) the protected attestation workflow runs its
verifier from the base sha, so no attestation decision comes from candidate code;
(b) `scripts/verify-protected-verifier-pin.sh` refuses a pull request that changes
any pinned evidence-trust verifier path, naming the two-step path. The release
lane runs it as its first check, gated on the lane decision.

**Control.** The pin guard's self-test proves both directions (7 controls), and it
refuses this very pull request — which is the contract-correct bootstrap answer.

**Residual (named).** The release-lane *guards*
(`verify-branch-release-supply-chain.sh`, `verify-release-pr-check-lane.sh`,
`release-hygiene.yml` itself) still run from the candidate tree. They are not in
the pinned set because pinning them would deadlock every legitimate guard change:
a promotion PR is the only path that changes `premain` content. The durable fix is
a `workflow_run` consumer that executes the guard from a protected ref, which is a
release-lane redesign, not an adoption change. Reported, not claimed closed.

### Row 14 — Pages gate authorizes integration publication

The Pages gate treated "reachable from an event that is not a pull request" as
publication authority: `push to main` counted as the trusted journey while `main`
cannot publish, a bare dispatch counted as authority regardless of its ref, and
`tags:` filters were invisible to the model.

**Implementation.** `.github/publication-lanes.json` declares each lane by event
and ref shape with the identity it publishes under. The checker loads it and asks
three separate questions — can a pull request reach the sink (candidate
authorization), does a lane authorize this ref (publication authority), does every
required lane the workflow serves still publish — and enforces declared identity
(protected environment plus the deploy permissions) where a declaration states it.

**Control.** `scripts/test-pages-publication-policy.sh` passes with new controls
for a tagless dispatch, a missing environment and missing permissions; the
fixtures that encoded "any push publishes" were re-authored, not deleted.

### Row 15 and Row 29 — staging publication identity, tagless dispatch

A `workflow_dispatch` from `refs/heads/staging` built the staging head and
published it to the documentation site under the latest stable version stamp: no
tag, no release, no release-lane gate. Publication authority was derived from "can
merge into staging", which is candidate authorization.

**Implementation.** Integration publication is now an explicit declared lane with
`identity: integration`; a dispatch is a stable release tag only, validated on
`GITHUB_REF_TYPE` before any build work; and the deploy job re-checks
`github.ref_type` itself instead of inheriting authority from the build step.

**Control.** The new checker refuses the pre-fix `pages.yml` with the exact
finding (`deploy job 'deploy' publishes for the 'dispatch on staging' context,
which no publication lane declares`) and accepts the fixed workflow.

### Row 39 — review events block valid pending-major promotions

**Not adopted. Diagnosed and deferred.** In a pending-major window the same sha
classifies differently by event: a review of the generated RC pull request is
classified `event=pr` with base `premain` and is allowed, while the lane's own
dispatch over `release-please--branches--premain` reaches the push arm of the
pending-major fence in `scripts/verify-go-semantic-import-version.sh` and fails,
so `sync-release-pr-checks.sh` refuses to re-dispatch around a red check and the
RC pull request stays draft. The fix is to classify a dispatched run at a
generated release-PR head by its resolved pull-request base — which means changing
the fence's context derivation and re-proving the whole release-lane suite.

That is a release-pipeline change with its own blast radius, and it cannot be
demonstrated here without a real pending-major cycle. It is reported rather than
half-implemented, per the convergence rule.

### Row 45 — post-synth gate ignores nested cloud assemblies

`verify-cdk-synth-runtimes.mjs` discovered templates with a non-recursive read of
one hard-coded `cdk.out`. A CDK `Stage` writes into a nested assembly, which was
never read.

**Implementation.** Discovery walks `manifest.json`, recurses into every
`cdk:cloud-assembly`, walks the tree as well (an undeclared assembly is a
finding), requires manifest and tree to agree in both directions, counts
`AWS::CloudFormation::Stack` resources against the nested templates actually
found, and requires at least one stack artifact. `examples/cdk-multilang` now
synthesizes the demo both directly and inside a `Stage`, so the real gate
exercises the nested path.

**Control.** Self-test grows from four controls to eleven. Measured on the real
example with a deprecated runtime injected into the nested assembly only: the
previous gate printed `PASS (5 functions across 1 template)`; this gate fails
naming all five declarations.

## Cross-language and runtime surfaces

No Go, TypeScript or Python library surface changed, so no contract scenario
changes. The affected cross-language surfaces are test suites, and they were run
at checkout-identical modes: Go unit with the race detector, TypeScript
(`npm run check`, integration, consumer install) and Python (unit, integration,
consumer install) all PASS in the re-collected records.

## Validation performed on this branch

- `make rubric` (the repo's all-gates check) and `scripts/verify-ci-rubric-enforced.sh`.
- Policy tests touched or added: evidence attestation (37 controls), evidence
  isolation (29), verifier pin (7), release-pr check lane self-test (25 cases),
  pages publication, release hygiene, release-pr postcondition, theorycloud
  publish.
- `scripts/verify-ci-toolchain.sh`, `verify-branch-release-supply-chain.sh`,
  `verify-branch-version-sync.sh`, `verify-release-cycle-state.sh`,
  `verify-doc-integrity.sh`.
- Evidence: all ten default-profile records re-executed on this tree; the five
  digest-pinned runtime-floor records could **not** be re-produced here because
  this host has no arm64 container runtime (`exec format error`, no arm64 colima
  profile), so they remain the previous cycle's records and are reported as stale
  rather than re-collected.
- The CDK example's own suite (`tsx --test`) and a real `cdk synth` of the staged
  app.

## Non-claims

- No row is claimed fixed in a deployed environment, a live AWS account or a
  hosted CI run.
- No GitHub setting was read or mutated: required-context enforcement, the
  `github-pages` environment policy and the default token cap are operator-owned
  and unobserved here.
- Row 39 is not implemented. Rows 05, 12 and 13 carry the named residuals above.
- The attestation layer's own first protected attestation cannot exist until it
  lands: the bootstrap state is recorded explicitly and is not merge-eligible.
