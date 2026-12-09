# Contract Definition: `theorycloud_execution_attestation` v0.1

**Status: DRAFT FOR R3 PLAN GATE.** This package is a proposed cross-repo evidence contract, not an implemented trust service or proof that any repository has migrated.

## Purpose

This contract binds a claimed gate result to exact source, inputs, execution, artifacts and independent provenance verification. It closes the distinction between executing a gate and merely committing a PASS-shaped record.

A result is merge-eligible only when an isolated execution is attested by a separately trusted producer that reads back the actual run, attempt, head and artifact manifest. An isolated local run is useful developer evidence but is never independently merge-eligible under this version.

## Producers / consumers

| Role | Surface | Responsibility |
| --- | --- | --- |
| Isolated execution producer | Credential-free fresh CI container or contained local runner | Execute the declared command plan and emit logs, records and an artifact manifest without host-home, socket or ambient cloud authority. |
| Trusted attestation producer | Protected workflow and pinned verifier from a protected ref | Read back the exact run/attempt/head/artifacts and issue an attestation. The untrusted change cannot modify the verifier or trust policy used for its own acceptance. |
| Repository consumer | AppTheory, Autheory, TheoryMCP, TheoryCloud.ai, FaceTheory, TableTheory CI | Reject missing, stale, mismatched, self-attested or unverifiable evidence. |
| Factory reviewers | Paired Adversary/Sanity and Factory | Verify binding and independently reproduce security-critical controls before merge. |
| Contract steward | Factory | Own versioning, fixtures and migration coordination. |

Product plane: software-repository governance and release evidence. This contract grants no deployment, cloud, signing or production authority.

## Schema and invariants

The JSON Schema is [`schema.json`](schema.json). Semantic requirements enforced by the fixture validator are:

1. Source SHA, tree, ref and event are explicit. The protected verifier's readback head must equal the claimed source SHA.
2. Run attempt, source tree and artifact manifest digest must match across execution, attestation and readback. Re-running a job creates a new attempt; old evidence cannot be silently reused.
3. Every declared gate/profile has exactly one record with a real exit code and log digest. PASS requires exit code zero; FAIL/BLOCKED is never merge-eligible.
4. Untrusted execution uses a fresh isolated workspace, no host home, no container socket, no ambient credentials and restricted or no egress. Any future bounded lease requires a governed lease reference and is outside the initial merge lane. An inert lease_ref when credentials are `none` is refused.
5. Every verified protected attestation producer must include an explicit protected-ref ancestry readback, not only merge-eligible records. Merge-eligible attestation uses `protected_attestation_workflow`, a protected verifier ref and `verification.verified: true`. Only a `pull_request` event with a `refs/pull/<number>/head` source ref can authorize a candidate merge; dispatch/push evidence is review-only and post-merge rechecks carry `merge_eligible: false`. The verifier checkout must differ from the candidate and have an explicit protected-ref readback proving its ancestry. Local source events or local-container execution can never become merge-eligible by claiming the protected class.
6. `isolated_local` evidence must set `merge_eligible: false`. It can support developer feedback and reviewer reproduction, not self-attested PR acceptance.
7. Evidence contains pointers and digests, not bearer tokens, private keys, raw environment dumps or personal emails. A broad heuristic refuses common credential formats but is not exhaustive; exact digest binding and protected-producer verification remain the real controls. Synthetic canaries remain synthetic and are used only to prove refusal.
8. Timestamps must be real calendar dates in execution order: start ≤ completion ≤ verification ≤ record creation. Producer run IDs are positive integer strings.
9. The contract does not prove deployed behavior, customer workloads, live GitHub ruleset enforcement, cloud configuration or red-team results. Those require their own observations.
10. The validator executes the package's JSON Schema offline using only the Python standard library, rejects unknown schema keywords instead of silently ignoring them, then checks semantic invariants and intended-reason fixture refusals. Required-gate completeness and live producer signatures/ancestry are outside offline proof and must be observed independently.

## Valid fixtures

- [`fixtures/valid/protected-ci-attested-pass.json`](fixtures/valid/protected-ci-attested-pass.json) — isolated CI execution with matching protected-producer run readback and merge-eligible attestation.
- [`fixtures/valid/isolated-local-review-only.json`](fixtures/valid/isolated-local-review-only.json) — valid local execution evidence explicitly ineligible for independent merge acceptance.

## Invalid fixtures

- [`fixtures/invalid/self-attested-pass.json`](fixtures/invalid/self-attested-pass.json) — local PASS incorrectly marked merge-eligible.
- [`fixtures/invalid/head-mismatch.json`](fixtures/invalid/head-mismatch.json) — protected readback names a different source head.
- [`fixtures/invalid/stale-attempt.json`](fixtures/invalid/stale-attempt.json) — attestation and readback attempts differ.
- [`fixtures/invalid/ambient-authority.json`](fixtures/invalid/ambient-authority.json) — host home/socket or ambient authority enters execution.
- [`fixtures/invalid/candidate-controls-verifier.json`](fixtures/invalid/candidate-controls-verifier.json) — verifier checkout equals the candidate and is not a protected ref.
- [`fixtures/invalid/fail-marked-eligible.json`](fixtures/invalid/fail-marked-eligible.json) — failed gate marked eligible.
- [`fixtures/invalid/raw-credential.json`](fixtures/invalid/raw-credential.json) — raw credential-shaped content is refused.
- [`fixtures/invalid/claimed-protected-local.json`](fixtures/invalid/claimed-protected-local.json) — local evidence falsely claiming protected producer status is refused.
- [`fixtures/invalid/credential-variants.json`](fixtures/invalid/credential-variants.json) — common GitHub, Slack, AWS-session and API-key shapes are refused.
- [`fixtures/invalid/unprotected-verifier-lineage.json`](fixtures/invalid/unprotected-verifier-lineage.json) — a named protected ref without verified verifier ancestry is refused.
- [`fixtures/invalid/dispatch-event-eligible.json`](fixtures/invalid/dispatch-event-eligible.json) — dispatch evidence cannot authorize an unreviewed ref.
- [`fixtures/invalid/candidate-verifier-checkout.json`](fixtures/invalid/candidate-verifier-checkout.json) — the semantic self-verification contradiction is isolated and refused.
- [`fixtures/invalid/credential-variant-matrix.json`](fixtures/invalid/credential-variant-matrix.json) — additional GitHub, GitLab, package-registry, AWS-session and generic API-key shapes are refused.
- [`fixtures/invalid/temporal-inversion.json`](fixtures/invalid/temporal-inversion.json) — attestation before execution completion is refused.
- [`fixtures/invalid/invalid-run-id.json`](fixtures/invalid/invalid-run-id.json) — zero producer run ID is refused.
- [`fixtures/invalid/impossible-date.json`](fixtures/invalid/impossible-date.json) — an impossible calendar date is refused.
- [`fixtures/invalid/inert-lease-and-google-key.json`](fixtures/invalid/inert-lease-and-google-key.json) — an inert lease reference and Google-style API-key shape are refused.
- [`fixtures/invalid/pull-request-ref-mismatch.json`](fixtures/invalid/pull-request-ref-mismatch.json) — a branch-shaped source ref with a pull_request event is refused.
- [`fixtures/invalid/review-only-protected-missing-lineage.json`](fixtures/invalid/review-only-protected-missing-lineage.json) — a verified protected producer without lineage readback is refused even when review-only.

## Validation

```bash
PYTHONDONTWRITEBYTECODE=1 python3 scripts/validate-execution-attestation-v0_1-fixtures.py
```

Validation is local, deterministic, credential-free and uses only the Python standard library. It proves the contract fixtures, not any repository's adoption.

## Unproven / planned surfaces

- Protected attestation workflows, artifact readback, verifier pinning and migration are not implemented by this package.
- Existing repo evidence formats require explicit migrations; v0.1 does not declare old records valid.
- Live GitHub ruleset/check enforcement requires a separate read-only observation.
- Keeper ExternalId, dependency parsing, condition parsing, SSM scrubbing, concurrency caps and file-mode fixes are repo implementation assignments, not claims made here.

## Unsafe interpretations blocked

Do not interpret this package as permission to trust a committed PASS, execute PR-controlled code with steward/cloud credentials, let a candidate change its own verifier, waive paired review, bypass signing, deploy, mutate GitHub settings or suppress a failing gate. A valid attestation proves only the bound execution and artifacts, not universal correctness or deployed behavior.
