# Execution attestation (TableTheory adoption of `theorycloud_execution_attestation` v0.1)

This repository adopts the accepted cross-repo evidence contract
`contracts/gov-evidence/execution-attestation/v0.1`. The package is vendored
byte-identically at `gov-infra/contracts/gov-evidence/execution-attestation/v0.1/`
and every rule below is enforced locally by
`scripts/validate-execution-attestation-v0_1-fixtures.py` and the TableTheory
producer/consumer built on it.

The purpose is narrow and worth stating plainly: **a green evidence gate should
mean that a gate really ran against the candidate's exact source and inputs, not
that a PASS-shaped record was committed.** A local run cannot establish that on
its own, and neither can a record that does not name the run it came from.

## Where the package lives, and why that path

The Factory source lives at `contracts/gov-evidence/execution-attestation/v0.1/`.
TableTheory vendors it at `gov-infra/contracts/…` instead, because `gov-infra/` is
declared non-product in `scripts/evidence/validation-gates.json`:

- adding a new non-product root would have to be declared in that registry, and
  the registry itself is inside every gate's input scope, so the declaration
  invalidates all eleven records at once — including the five digest-pinned Linux
  arm64 runtime-floor records, which can only be re-produced on an arm64 host;
- `gov-infra/` is the governance root that owns the evidence this contract
  describes, so the vendored copy sits with its own consumers.

The package files (schema, README, changelog, 2 valid and 19 invalid fixtures) are
byte-identical to the accepted source. The only difference anywhere is one line in
the local validator and one path constant in `scripts/attestation/attest.py`, both
naming the vendored root.

## Two generations of evidence, one boundary

| | pre-attestation record | execution attestation |
| --- | --- | --- |
| where | `gov-infra/evidence/validation/<gate>/<profile>.json` | any v0.1 document |
| identity | content-addressed: the digest of the gate's scoped inputs | content-addressed **and** bound to run id, run attempt, head sha, tree sha and artifact manifest |
| verifies | that the gate's scope still applies to this tree | that, plus who produced it, from where, for which pull request |
| can authorize a merge | **never** | only as a protected `pull_request` attestation, and only when the encoded phase policy enables the consumer |
| gate | `scripts/evidence/verify.sh --gate <id>` (unchanged) | `scripts/attestation/attest.sh consume` |

The record model is deliberately commit-independent: two commits with identical
in-scope bytes are indistinguishable to it, and it carries no `headSha`,
`treeSha`, `runId` or `runAttempt` at all. That is not a defect to patch in place
— rewriting it would move every published record and every consumer's expectation
at once. It is instead **bounded**:

- `scripts/attestation/attest.sh consume` refuses any legacy record as an
  attestation, by name: `legacy-evidence-not-an-attestation`;
- a legacy record keeps working exactly as before for the gate it belongs to.

So the migration is explicit and one-way: old evidence stays valid *as evidence*
and never becomes an attestation.

## Trust classes

**`isolated_local`** — produced by `scripts/attestation/isolated-run.sh`,
review-only. `acceptance.merge_eligible` is false by construction and no failure
mode in the runner can set it. Use it for fast local feedback and reviewer
reproduction.

```bash
bash scripts/attestation/isolated-run.sh --plan scripts/fixtures/isolation/plan.json \
  --out gov-infra/evidence/attestation/isolated-local.json
```

The run is contained, not merely labelled:

- a fresh workspace materialized from an exact git tree, and the only mount;
- no host home, no container socket, no ambient credential —
  `.github/trust/isolation.json` is the encoded policy, and every credential-shaped
  variable is dropped before the container starts;
- encoded network restriction: `none`, or an internal docker network the policy
  names and docker itself reports as internal;
- a sentinel probe that runs *inside* the container and must prove the home,
  socket, credential and egress surfaces are absent before any gate result is
  believed.

**`protected_attestation_workflow`** — produced by
`.github/workflows/protected-evidence-attestation.yml`. It reads the candidate by
exact head sha into `candidate/`, checks the **base** (a protected ref) into
`verifier/`, and runs the verifier from `verifier/`. It then reads the run id,
attempt, head, tree and artifact manifest back from the GitHub API and requires
them to equal the candidate exactly, proves the verifier checkout is an ancestor
of the protected ref and is not the candidate, and refuses a candidate that
changes the pinned verifier set.

## Phases: `consumerEnabled` is a protected policy, not a code path

`.github/trust/attestation-phase.json` decides whether a protected producer may set
`acceptance.merge_eligible`. The producer reads it **from its own tree** — in the
workflow that is the protected base checkout — so a candidate can never enable its
own eligibility, and a candidate-side copy of the policy is simply never read.

- **R3-3a (this phase)** declares `consumerEnabled: false`. The workflow still runs
  the whole protected verification and records exactly what it observed
  (`verification.verified`, run/attempt/head/tree/manifest readback, verifier
  ancestry), but the result is review-only and says which phase it belongs to.
- **R3-3b** flips the policy and adds the consumer step, in a change judged by this
  verifier. That is the only way to obtain an eligible attestation, and it is a
  reviewed one-line policy change rather than an inference.

### Bootstrap

The first pull request that introduces this layer cannot be judged by it: the
protected base does not carry the verifier yet. The workflow records that state
explicitly (`bootstrap: true`, `merge_eligible: false`), refuses to run
candidate-controlled verification code, and exits successfully so the state is
visible rather than red. A protected-ref re-run after the layer lands is what
produces the first real attestation.

## Verifier pinning

`.github/trust/verifier-pin.json` names every file that decides whether evidence is
merge-eligible. Contract invariant 6 says a candidate cannot change the policy that
judges it, so:

- the protected workflow runs from the base sha, so a candidate cannot supply the
  decision;
- `scripts/verify-protected-verifier-pin.sh` reports a pull request that changes any
  pinned path and names the two-step path (land the verifier change under the
  current verifier, then let the next pull request run under the new one). In this
  phase the guard ships with its self-test only; making it a lane is the adopting
  phase's change, because a pull request that lands the guard necessarily touches
  pinned paths and would otherwise refuse the bootstrap it protects;
- `isolated_run.py` records the pinned verifier *revision* in force rather than its
  own tree, because a candidate cannot verify itself.

## What a valid attestation does not prove

`proof.does_not_prove` is mandatory and enumerates: deployed behaviour, customer
workloads, live GitHub ruleset enforcement, cloud configuration and red-team
results. Those need their own observations. An attestation binds one execution to
one tree; it is not a correctness claim about the software.

## Operator surface

```bash
# validate the contract fixtures offline (no network, no credentials)
python3 scripts/validate-execution-attestation-v0_1-fixtures.py

# validate one attestation document
bash scripts/attestation/attest.sh validate <attestation.json>

# decide a candidate: exit 0 eligible, 3 review-only, 1 refused
bash scripts/attestation/attest.sh consume --attestation <doc> \
  --candidate-head <sha> --candidate-tree <sha> --require-merge-eligible

# report a candidate that changes the verifier judging it
bash scripts/verify-protected-verifier-pin.sh --base <sha> --head <sha>
```

Policy tests: `scripts/test-evidence-attestation-policy.sh`,
`scripts/test-evidence-isolation-policy.sh`, and
`scripts/verify-protected-verifier-pin.sh --self-test`. All three are hermetic — no
network, no cloud credentials, no docker daemon, no operator-set environment
variable — and they execute in the required `Quality Gates (10/10 Rubric)` job as
well as in `make rubric`.
