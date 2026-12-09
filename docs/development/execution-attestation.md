# Execution attestation (local adoption of `theorycloud_execution_attestation` v0.1)

This repository adopts the accepted cross-repo evidence contract
`contracts/gov-evidence/execution-attestation/v0.1/`. The contract is vendored
byte-identically from the Factory source; every rule below is enforced locally by
`scripts/validate-execution-attestation-v0_1-fixtures.py` and the TableTheory
producer/consumer built on it.

The purpose is narrow and worth stating plainly: **a green evidence gate should
mean that a gate really ran against the candidate's exact source and inputs, not
that a PASS-shaped record was committed.** A local run cannot establish that on
its own, and neither can a record that does not name the run it came from.

## Two generations of evidence, one boundary

| | pre-attestation record | execution attestation |
| --- | --- | --- |
| where | `gov-infra/evidence/validation/<gate>/<profile>.json` | any v0.1 document |
| identity | content-addressed: the digest of the gate's scoped inputs | content-addressed **and** bound to run id, run attempt, head sha, tree sha and artifact manifest |
| verifies | that the gate's scope still applies to this tree | that, plus who produced it, from where, for which pull request |
| can authorize a merge | **never** | only as a protected `pull_request` attestation |
| gate | `scripts/evidence/verify.sh --gate <id>` (unchanged) | `scripts/evidence/attestation-gate.sh consume` |

The record model is deliberately commit-independent: two commits with identical
in-scope bytes are indistinguishable to it, and it carries no `headSha`,
`treeSha`, `runId` or `runAttempt` at all. That is not a defect to patch in place
— rewriting it would move every published record and every consumer's
expectation at once. It is instead **bounded**:

- `scripts/evidence/attestation-gate.sh legacy` refuses a committed document
  that mixes the two generations: one that names the contract must satisfy it,
  and a record that presents attestation eligibility (`acceptance.merge_eligible`
  or a `trust_class`) is refused outright.
- `scripts/evidence/attest.sh consume` refuses any legacy record as an
  attestation, by name: `legacy-evidence-not-an-attestation`.
- a legacy record keeps working exactly as before for the gate it belongs to.

So the migration is explicit and one-way: old evidence stays valid *as evidence*
and never becomes an attestation.

## Trust classes

**`isolated_local`** — produced by `scripts/evidence/isolated-run.sh`, review-only.
`acceptance.merge_eligible` is false by construction and no failure mode in the
runner can set it. Use it for fast local feedback and reviewer reproduction.

```bash
bash scripts/evidence/isolated-run.sh --plan scripts/fixtures/isolation/plan.json \
  --out gov-infra/evidence/attestation/isolated-local.json
```

The run is contained, not merely labelled:

- a fresh workspace materialized from an exact git tree, and the only mount;
- no host home, no container socket, no ambient credential — `.github/trust/isolation.json`
  is the encoded policy, and every credential-shaped variable is dropped before
  the container starts;
- encoded network restriction: `none`, or an internal docker network the policy
  names and docker itself reports as internal;
- a sentinel probe that runs *inside* the container and must prove the home,
  socket, credential and egress surfaces are absent before any gate result is
  believed.

**`protected_attestation_workflow`** — produced by
`.github/workflows/protected-evidence-attestation.yml`. This is the only class
that can make a candidate merge-eligible. The workflow reads the candidate by
exact head sha into `candidate/`, checks the **base** (a protected ref) into
`verifier/`, and runs the verifier from `verifier/`. It then reads the run id,
attempt, head, tree and artifact manifest back from the GitHub API and requires
them to equal the candidate exactly, proves the verifier checkout is an ancestor
of the protected ref and is not the candidate, and refuses a candidate that
changes the pinned verifier set.

### Bootstrap

The first pull request that introduces this layer cannot be judged by it: the
protected base does not carry the verifier yet. The workflow records that state
explicitly (`bootstrap: true`, `merge_eligible: false`) instead of manufacturing
an attestation from candidate-controlled code, and exits successfully so the
state is visible rather than red. A protected-ref re-run after the layer lands is
what produces the first real attestation.

## Verifier pinning

`.github/trust/verifier-pin.json` names every file that decides whether evidence
is merge-eligible. Contract invariant 6 says a candidate cannot change the policy
that judges it, so:

- the protected workflow runs from the base sha, so a candidate cannot supply the
  decision;
- `scripts/verify-protected-verifier-pin.sh` refuses a pull request that changes
  any pinned path, and names the two-step path (land the verifier change under
  the current verifier, then let the next pull request run under the new one);
- `isolated_run.py` records the pinned verifier *revision* in force rather than
  its own tree, because a candidate cannot verify itself.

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
bash scripts/evidence/attest.sh validate <attestation.json>

# decide a candidate: exit 0 eligible, 3 review-only, 1 refused
bash scripts/evidence/attestation-gate.sh consume --attestation <doc> \
  --candidate-head <sha> --candidate-tree <sha> --require-merge-eligible

# refuse a candidate that changes the verifier judging it
bash scripts/verify-protected-verifier-pin.sh --base <sha> --head <sha>
```

Policy tests: `scripts/test-evidence-attestation-policy.sh`,
`scripts/test-evidence-isolation-policy.sh`, and
`scripts/verify-protected-verifier-pin.sh --self-test`.
