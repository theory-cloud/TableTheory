# Changelog — `theorycloud_execution_attestation`

## v0.1 — 2026-12-08 (draft for R3 plan gate)

- Initial cross-repo contract for exact source/input/execution/artifact binding and independent protected-producer verification.
- Separates merge-eligible protected-CI attestation from review-only isolated local evidence.
- Requires fresh isolated execution without host home, sockets or ambient credentials; adds run-attempt, head and artifact-manifest readback.
- Defines valid and invalid fixtures plus deterministic semantic validation. No repository migration or deployed trust service is claimed.
- R1 plan-gate correction: refuse local evidence that falsely claims protected producer status; bind source tree and protected-ref ancestry readback; broaden credential-pattern refusal; execute the package schema offline and require intended-reason refusals for all 10 invalid fixtures.
- R2 plan-gate correction: bind merge eligibility to pull_request events, isolate semantic self-verification refusal, expand credential coverage, require real ordered timestamps and positive run IDs, and require intended-reason refusals for all 16 invalid fixtures. The Sanity R1 attempt is unaccepted because target integrity changed during review.
- R3 plan-gate correction: require lineage readback for every verified protected producer, reject inert lease refs and event/ref mismatches, reject unknown schema keywords, expand credential coverage, and require intended-reason refusals for all 19 invalid fixtures. The reported TableTheory identifier mismatch was disproved by direct document/ledger comparison; the identifier itself was not edited.
