# TableTheory R3-3a — protected verifier bootstrap receipt

> **Superseded in part, 2026-12-11.** The Protected Evidence Attestation this
> receipt bootstrapped — the protected producer, the consumer that read its
> document, the eligibility policy, the verifier pin and the vendored
> execution-attestation contract — has been removed, because a second trust
> mechanism that decides merge eligibility exists in no other repository in the
> stack. What this receipt also landed and what remains is the contained evidence
> path: every approved gate command runs inside the profile's digest-pinned image
> with a declared environment and no host home, socket, credential or egress
> (`scripts/contained/isolated_run.py`, exercised by
> `scripts/test-evidence-isolation-policy.sh`). The model the repository follows
> now is stated in `docs/development/validation-evidence.md`; this receipt stays as
> the dated record of what was accepted on 2026-12-09 and is not rewritten.

- Milestone: P-THE-127; framework adoption R3-3 (`docs/164` R3-1 / R3-3 / R3-4).
- Assignment: `asgn_20261209_tt_r3_3_trust_adoption`; Linear THE-3780.
- Phase: **R3-3a verifier bootstrap**. Branch
  `tabletheory/r3-3a-verifier-bootstrap-20261209`; base
  `staging@674ad7b30a4d48a673cf34f8dc51ed858a5cf574`.
- Accepted sources: `docs/164-ci-evidence-trust-remediation-roadmap-2026-12-08.md`
  (R3-1 / R3-3 / R3-4), `contracts/gov-evidence/execution-attestation/v0.1/`
  (vendored here byte-identically), and the accepted residual analysis
  `docs/security/2026-12-08-tabletheory-residual-r2.md`, which routed all eleven
  rows below to THE-3780 by exact id.
- Maturity: **source + local evidence**, plus a protected-CI review-only run of the
  workflow this phase adds. Nothing here is a claim about a deployed environment, a
  live AWS account, a GitHub ruleset observed live, or merge-eligible attestation.

## Why this phase exists

The accepted contract says a candidate cannot obtain a decision from changes it
makes to the verifier that judges it. A single pull request that both introduces
that verifier and consumes it would therefore be asking to be trusted on its own
word. The bootstrap phase separates the two: this change lands the protected
verifier, the encoded trust policy, the isolated runner and the review-only
producer with eligibility **disabled by policy**; the adopting phase enables the
consumer in a change judged by this verifier.

## What this phase establishes

| capability | where | observable control |
| --- | --- | --- |
| Contract vendored byte-identically | `gov-infra/contracts/gov-evidence/execution-attestation/v0.1/` | 2 valid fixtures accepted, 19 invalid fixtures refused for intended reasons, offline and credential-free |
| Protected producer reads the candidate by exact head and runs the verifier from the protected base | `.github/workflows/protected-evidence-attestation.yml`, `scripts/attestation/attest.py` | checkout equality is proved before the verifier runs; both checkouts are asserted against the SHAs the run names |
| Exact run/attempt/head/tree/manifest readback | `scripts/attestation/attest.py` | readback head, tree and attempt mismatches each fail closed with their own reason; a matching readback is recorded in the document and re-checked by the readback step |
| Protected-ref verifier ancestry | `scripts/attestation/attest.py` | the verifier checkout must be an ancestor of the protected ref and must not equal the candidate; both are asserted |
| Candidate-controlled verifier changes do not become trusted | `.github/trust/verifier-pin.json`, `scripts/verify-protected-verifier-pin.sh` | a candidate diff touching any pinned path is refused, and the guard's self-test proves the pin covers every trust decision file |
| Eligibility is a policy, not an inference | `.github/trust/attestation-phase.json` | a candidate-side copy of the policy cannot enable eligibility, a producer without the policy refuses to emit, and the same exact run becomes eligible when the protected policy enables it |
| Isolated execution with no host home, socket or ambient credential | `.github/trust/isolation.json`, `scripts/attestation/isolated_run.py` | the container argument vector carries exactly one mount (the fresh workspace), drops capabilities, sets `no-new-privileges`, and drops every credential-shaped variable; the in-container probe must pass before a gate result is believed |
| Encoded network restriction | `.github/trust/isolation.json` | `none` by default; `restricted` is refused unless docker reports the declared network as internal; the probe refuses to pass when egress cannot be proven |
| Explicit migration, fail-closed legacy behaviour | `scripts/attestation/attest.py` | a legacy validation record is refused as an attestation by name, and the legacy model is shown to carry no run/attempt/head/tree binding at all |

## What this phase does not claim

- **No merge-eligible attestation.** `.github/trust/attestation-phase.json`
  declares `consumerEnabled: false`; the producer records what it observed
  (`verification.verified`) and states the phase in `acceptance.reason`. The
  consumer is not a lane and no required check depends on the attestation.
- **No row is closed.** The ten CI/governance rows and M1-ADV row 01's collector
  rerouting remain the adopting phase's work (below). This phase adds the trust
  capability those rows will consume; it does not yet change the lanes they are
  about.
- **No live enforcement observation.** The staging ruleset, the required-check set
  and GitHub's own enforcement of it are operator-owned and were not read or
  changed here.
- **No arm64 floor re-production.** None of this phase's paths are inside a
  digest-pinned gate scope, so the five Linux arm64 floor records remain valid
  rather than being re-produced on a host that cannot run them.

## Row dispositions — bootstrap state

| # | row | bootstrap state | remaining work (adopting phase) |
| --- | --- | --- | --- |
| 01 | collector executes PR code on a trusted host | **capability added, not yet routed**: a contained runner and its encoded policy exist and a real contained run is recorded; the existing collector still executes gate commands on the host | reroute gate collection through the isolated runner and retire host-executed collection |
| 02 | off-lane reviews spoof release hygiene | not started in this phase | restrict `release-hygiene.yml` to its required bases and read `review.state` |
| 05 | privileged workflows execute arbitrary dispatch refs | not started | job-level ref guard on `release.yml` |
| 11 | lexical workflow checks allow a no-op release gate | not started | replace lexical check-lane matching with semantic execution |
| 12 | release-note projection reuses stale CI evidence | **trust layer added**: a legacy record can never be read as an attestation, and an attestation binds run/attempt/head/tree/manifest | bind the release-note projection to an eligible attestation instead of the record |
| 13 | PR heads replace release-hygiene authority | **trust layer added**: the pin names the decision files, the producer runs from the base ref, and the workflow proves both checkouts | wire the pin guard as a lane and move the remaining release-lane guards off the candidate tree |
| 14 | Pages gate authorizes integration publication | not started | declare publication authority instead of inferring it from events |
| 15 | staging publishes production docs/package index | not started | make the staging gate refuse production publication |
| 29 | tagless Pages dispatch publishes an arbitrary branch | not started | bind a dispatched publication to a tag and a reviewed ref |
| 39 | review events block valid pending-major promotions | not adopted (diagnosed in the recovery branch: a dispatch over `release-please--branches--premain` hits the push arm of the pending-major fence while the same sha passes as a pull request) | decide and implement the fence ordering |
| 45 | post-synth gate ignores nested cloud assemblies | not started | manifest-driven nested-assembly discovery with positive and negative controls |

## Evidence observed in this phase

All three policy suites are hermetic — standard library Python, no network, no
cloud credential, no docker daemon, no operator-set variable — and they execute in
both `make rubric` and the required `Quality Gates (10/10 Rubric)` job:

- `scripts/test-evidence-attestation-policy.sh` — **52 controls**. The contract
  fixtures validate offline; an ordinary protected execution is eligible; 18
  forged, stale, mismatched, dispatch, local-claiming, credential-shaped,
  temporal and legacy mutants are each refused for their own reason; review-only
  evidence is accepted for review and refused for acceptance. The producer
  controls run the real two-checkout topology against a controlled readback:
  an exact run is `verified: true` but review-only in this phase, each readback
  mismatch fails closed with its own field named, a candidate that edits a pinned
  path is refused, a candidate-side phase policy cannot enable eligibility, and
  an enabled protected phase makes the same run eligible and contract-valid.
- `scripts/test-evidence-isolation-policy.sh` — **39 controls**. Exactly one mount
  (the fresh workspace, verified against a real directory so the control is not
  vacuous), no privileged/host-network/env-file/device surface, every
  credential-shaped variable dropped while `PATH` survives, the probe's sentinel,
  credential, empty-home and egress checks present and fail-closed, and the
  restricted-egress, unencoded-network and empty-plan refusals.
- `scripts/verify-protected-verifier-pin.sh --self-test` — **10 controls** proving
  the pin covers every trust decision file and refuses each of them.

### Real contained run

`gov-infra/evidence/attestation/isolated-local.json` is the record of a real
container run against this branch's tree (`source.sha`
`335b65944011cb3e328a7f50caa33c193d7a7960`), not a committed assertion:

- image `sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e`
  (digest-pinned `debian:bookworm-slim`), `network_egress: none`,
  `credentials: none`, `host_home_mounted: false`, `host_socket_mounted: false`,
  `fresh_workspace: true`;
- in-container probe: `home/socket/credential sentinels absent`,
  `no ambient credential variables`, `home directory is empty`,
  `no egress (network none)`;
- gate command executed and passed inside the container;
- `acceptance.merge_eligible: false`, `verification.verified: false`, and the
  recorded verifier is the protected baseline revision
  `834226a8…` — not the tree under test, because a local run cannot verify itself.

## Deviations from the recovery branch, and why

The preserved recovery branch (`tabletheory/r3-3-trust-adoption-20261209`, PR #925)
placed the trust layer under `scripts/evidence/` and vendored the contract under
`contracts/`. Both are inside the product gate scopes:

- `scripts/evidence/` is named in every gate's `paths`, so adding files there
  rewrites every gate's scope digest;
- `contracts/` is not declared non-product, so it had to be added to
  `scripts/evidence/validation-gates.json`, which is itself inside every gate's
  scope.

Either change invalidates all eleven records, including the five digest-pinned
Linux arm64 floor records, and this host has no arm64 container runtime
(`docker run --platform linux/arm64` ⇒ `exec format error`). The result was a
required check that could not be made green without fabricating or excluding
evidence.

This phase therefore keeps every new path outside those scopes — `gov-infra/`
(for the vendored contract), `.github/` (trust policy and workflow), and
`scripts/attestation/` plus new `scripts/test-*` and `scripts/verify-*` files that
no narrow gate names — so the only record this change invalidates is the rubric's
own `**` record, which this host can re-produce. That is the difference between a
bootstrap that can be reviewed on green evidence and one that cannot.

The recovery branch, its commits and its receipts are preserved unmerged and
unmodified.

## Residual risks, named

1. **The producer is exercised on the bootstrap PR only as the bootstrap state.**
   Its full path is proven by offline controls here and by the first protected-ref
   re-run after merge; that re-run is the adopting phase's gate.
2. **`consumerEnabled` is one JSON boolean.** It is pinned, it is read from the
   protected tree, and its flip is reviewed — but a mistaken flip would be a policy
   change, not a code defect, so the adopting phase must flip it together with the
   consumer step.
3. **Row 01 remains open.** The contained runner exists and is proven; the host
   collector that the rubric still uses is unchanged, so "collector executes PR
   code on a trusted host" is not closed by this phase.
4. **Rows 02/05/11/14/15/29/39/45 remain open** and are the adopting phase's
   implementation work, with their own controls.
5. **The attestation workflow runs on `pull_request`.** Its definition therefore
   comes from the candidate on the run that judges the candidate. The design
   accepts that and makes it harmless rather than pretending otherwise: the
   verifier, pin, phase policy and schema are all read from the protected base, and
   a candidate that changes any of them is refused rather than trusted.
