# TableTheory security scan triage — 2026-12-06 packet

- Milestone: Security, Observability & v2-Data Remediation Wave — M3-TT / THE-3762.
- Assignment: `asgn_20261206_tt_m3`; branch `tabletheory/security-remediation-m3-20261207`, based on exactly
  `staging@3044e155cc5b711302f37e74fd4d8cd947689e13`.
- Scan packet: `/tmp/factory-theory-cloud-TableTheory-security-2026-12-06/findings.json`
  (`theory_factory_security_packet.v1`, `retrieved_at 2026-12-06T15:10:48Z`, `list_total 47`, `complete true`,
  `digest sha256:fc9495353f2767fe12bdf3d95d8f11595c0f8c5f5c5bacfed24f0a071ffaa841`).
- Remediation packet: `/tmp/red-engagement/T2-FA-LAB-REMEDIATION-PACKET.md` (TT-1..TT-6, custom version lock, Part 2
  cross-cutting).
- Maturity: **tier1_emulation** throughout. Every disposition below is derived from local source inspection and local
  test/rubric runs. Nothing here is a claim about a deployed environment, a live AWS account, or a hosted CI run.

This artifact exists so the pull request can cite a single, joinable disposition for all 47 packet rows instead of a
47-line PR body. It is a triage record, not a re-scan: each row names the exact packet id, its packet location, and what
this wave did or did not do about it.

## Lanes

| lane | meaning |
| --- | --- |
| **closed here** | repaired on this branch, with a failing-first repro and a passing-after record. |
| **mitigated here** | the reachable path was hardened here without claiming the underlying hypothesis is closed. |
| **refuted — did not reproduce** | attempted reproduction against the base commit failed; positive evidence recorded. |
| **refuted — tested safe at base** | the remediation packet already recorded REFUTED_TESTED_SAFE; preserved unchanged here. |
| **already closed at base** | a prior wave already closed it; this branch keeps it closed (or tightens it). |
| **open backlog** | real but outside this wave's eight assigned finding ids. Named here so it is not silently dropped. |
| **out-of-scope lane** | explicitly assigned to another lane: M1-ADV, the CI/governance trust chain, or the pay-theory exemplar. |

## Totals

| disposition | count |
| --- | --- |
| closed here | 3 |
| mitigated here | 1 |
| refuted — did not reproduce | 1 |
| refuted — tested safe at base | 1 |
| already closed at base | 2 |
| open backlog | 23 |
| out-of-scope lane — M1-ADV | 1 |
| out-of-scope lane — CI/governance | 10 |
| out-of-scope lane — pay-theory exemplar | 5 |
| **total** | **47** |

## The 47 rows

| # | packet id | packet criticality | packet location | disposition |
| --- | --- | --- | --- | --- |
| 01 | `commit:a16bb12197f48191ba1607c0ddc52cf0` | critical | `docs/development/validation-evidence.md` | out-of-scope lane (M1-ADV) |
| 02 | `commit:1a73b445fbac8191b63a3669af1dde8f` | high | `github/workflows/release-hygiene.yml` | out-of-scope lane (CI/governance) |
| 03 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_12d43b3688ac4a3babbfd56f` | high | `examples/cdk-multilang/lib/multilang-demo-stack.ts` | open backlog |
| 04 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_1e1fd80fc9ec34dbfcf5f7fb` | high | `examples/blog/deployment/sam-template.yaml` | open backlog |
| 05 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_5ea6d35472f771ee9cd58b09` | high | `.github/workflows/release-pr.yml` | out-of-scope lane (CI/governance) |
| 06 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_6ad2461136360a44e80ea02f` | high | `examples/multi-tenant/handlers/router.go` | refuted — did not reproduce |
| 07 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_70058f31641bacc60714b2fd` | high | `examples/payment/lambda/process/handler.go` | out-of-scope lane (pay-theory exemplar) |
| 08 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_fc935479411a6f46cee464a7` | high | `pkg/schema/automigrate.go` | open backlog |
| 09 | `commit:97f2dd32ab7c81918d4e63db50d82eef` | medium | `pkg/transaction/lifecycle_batch.go` | open backlog |
| 10 | `commit:dc672aff347081918ca49a83cb850b12` | medium | `internal/theorydb/atomic.go` | open backlog |
| 11 | `commit:4bb85fe63bac819181832fae8263de45` | medium | `scripts/verify-release-pr-check-lane.sh` | out-of-scope lane (CI/governance) |
| 12 | `commit:9814476723d08191a23c2a716185e916` | medium | `scripts/evidence/validation-gates.json` | out-of-scope lane (CI/governance) |
| 13 | `commit:b2b45e3a26388191910db81cde47b3a5` | medium | `github/workflows/release-hygiene.yml` | out-of-scope lane (CI/governance) |
| 14 | `commit:1f7706a88b8c8191a15ffc875a631986` | medium | `scripts/test-pages-publication-policy.sh` | out-of-scope lane (CI/governance) |
| 15 | `commit:08c7c6e9bea081918637d8d3a4c148c7` | medium | `github/workflows/pages.yml` | out-of-scope lane (CI/governance) |
| 16 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_052d49887890ae1e21218e11` | medium | `pkg/releasestate/binding.go` | open backlog |
| 17 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_0e7d7f8ca45ea049b5a99d5b` | medium | `examples/multi-tenant/auth/token.go` | already closed at base |
| 18 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_10f8286a4dddbf393256c91c` | medium | `internal/encryption/service.go` | open backlog |
| 19 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_1f25cb07787b4ad0d8589647` | medium | `pkg/schema/migrate_encryption.go` | open backlog |
| 20 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_2becf6e168c4426e3f3d9f03` | medium | `pkg/protection/resource_limiter.go` | open backlog |
| 21 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_3e9dfed708aca26911d9cb9b` | medium | `py/src/tabletheory_py/dms.py` | open backlog |
| 22 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_4f8e1bc6633b286eb94fcbda` | medium | `cmd/tabletheory/init.go` | open backlog |
| 23 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_5f3d78162ff3976134bb0fb0` | medium | `examples/payment/utils/jwt.go` | out-of-scope lane (pay-theory exemplar) |
| 24 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_9f7868f3a9b3b04d719bf213` | medium | `examples/payment/models.go` | out-of-scope lane (pay-theory exemplar) |
| 25 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_ee3ff64f4586eddc26f73fb5` | medium | `examples/multi-tenant/handlers/apikeys.go` | already closed at base |
| 26 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_05c6313a5f33f2ee909451d0` | medium | `pkg/releasestate/transition.go` | closed here |
| 27 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_1897555c2f84c880fe467a10` | medium | `internal/encryption/service.go` | open backlog |
| 28 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_9c31ed4ed424374ffe5d60b9` | medium | `examples/payment/utils/jwt.go` | out-of-scope lane (pay-theory exemplar) |
| 29 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_acfb2314115fe6d681d50751` | medium | `.github/workflows/pages.yml` | out-of-scope lane (CI/governance) |
| 30 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_c51a94d5ce710987c72c23b0` | medium | `pkg/releasestate/transition.go` | open backlog |
| 31 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_ccb00a7bb4d7640cac8208fa` | medium | `ts/src/write-policy.ts` | open backlog |
| 32 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_de739b3b55ec73e669d002b0` | medium | `examples/blog/handlers/posts.go` | open backlog |
| 33 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_eb4c273bc871089abaf36875` | medium | `examples/payment/models.go` | out-of-scope lane (pay-theory exemplar) |
| 34 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_edf172548da93ea204534e60` | medium | `pkg/query/write_policy.go` | open backlog |
| 35 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_eedb645f3c04dd3b75b61352` | medium | `examples/multi-tenant/handlers/projects.go` | refuted — tested safe at base |
| 36 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_fe194033b5b9650a2d5a5bb9` | medium | `pkg/releasestate/transition.go` | open backlog |
| 37 | `commit:c1a6c2c23c00819195f4c6b5da6edaaf` | low | `examples/multi-tenant/README.md` | closed here |
| 38 | `rf_wfr_69b57d02c7d7a69330e3c2a75ab1abad0ad305dff87fc9d706a7c59fbb5a19a3:wfo_e1c82d8c5a20dd3ad1d54b15ed146bc382eb1c0549ab304f9782faf5e87d1440:occ_ddf3288011e9876a21e48b25` | low | `examples/multi-tenant/cmd/lambda/main.go` | mitigated here |
| 39 | `commit:9b69feba1bfc81919cc8653299aec71f` | informational | `github/workflows/release-hygiene.yml` | out-of-scope lane (CI/governance) |
| 40 | `commit:31add73b4b988191ab93cd4bf1551159` | informational | `contract-tests/runners/go/internal/scenario/scenario.go` | open backlog |
| 41 | `commit:1a19a9c9f8c48191900494ec9146879f` | informational | `examples/release-state/main.go` | open backlog |
| 42 | `commit:a1fb5049a3888191b18286b71884c347` | informational | `examples/initialization/main.go` | open backlog |
| 43 | `commit:18b626bef260819180a2b1dc3acecc21` | informational | `Makefile` | open backlog |
| 44 | `commit:e0a56958022881918afceeb38667b14d` | informational | `examples/multi-tenant/cmd/local/main.go` | closed here |
| 45 | `commit:822fd10bfbec8191a60d8bffa3489b26` | informational | `scripts/verify-cdk-synth-runtimes.mjs` | out-of-scope lane (CI/governance) |
| 46 | `commit:4f3d2cda7b288191b70a9e63eab69420` | informational | `pkg/marshal/preflight.go` | open backlog |
| 47 | `commit:8ecebdc6cc908191aaf1c0b4478dea72` | informational | `internal/encryption/binding.go` | open backlog |

## Row notes

- **01 out-of-scope lane (M1-ADV)** — ADV-CI-TABLETHEORY; assigned to the M1-ADV lane, no trust-chain remediation authorized in this wave.
- **02 out-of-scope lane (CI/governance)** — Release-workflow authority.
- **03 open backlog** — `examples/cdk-multilang` demo stack. Not an assigned finding id; the four examples-lint invariants are Go/API-handler shaped and do not inspect IaC. Next examples wave.
- **04 open backlog** — `examples/blog` header-derived identity. Not an assigned finding id, and explicitly **not** covered by the four examples-lint invariants. Next examples wave.
- **05 out-of-scope lane (CI/governance)** — Manual-dispatch ref authority for privileged workflows.
- **06 refuted — did not reproduce** — Role granting and administrative mutation are gated by `requireOrganizationRole(owner, admin)` (`handlers/authz.go:43`) on invitations, user update/delete, API-key create/update/delete, org settings, plan assignment, project creation; project update/delete add `canManageProject` (`handlers/projects.go:285,370`). Covered by `TestMemberCannotPerformAdministrativeMutations`, `TestAdminCannotGrantOwnerRole`. The nearest real gap here was owner suspension — closed as TT-5.
- **07 out-of-scope lane (pay-theory exemplar)** — `examples/payment` exemplar, excluded by scope.
- **08 open backlog** — Library: schema/backup fallback behaviour.
- **09 open backlog** — Library: batch lifecycle identity.
- **10 open backlog** — Library: atomic write-path mutation policy.
- **11 out-of-scope lane (CI/governance)** — Lexical release-gate verification.
- **12 out-of-scope lane (CI/governance)** — Evidence freshness projection.
- **13 out-of-scope lane (CI/governance)** — Release-hygiene authority.
- **14 out-of-scope lane (CI/governance)** — Pages publication policy test.
- **15 out-of-scope lane (CI/governance)** — Pages publication workflow.
- **16 open backlog** — Library: release-state numeric binding coercion — tracked with rows 30 and 36.
- **17 already closed at base** — Account status is enforced from the stored row, not from claims: `callerOrgUser` refuses a missing/inactive user (`handlers/authz.go:23-36`) and `requireActivePrincipal` gates every org route (`handlers/authz.go:55-84`); covered by `TestEveryOrgRouteRequiresActiveStoredPrincipal` and `TestPrincipalRouteMatrix`. Hardened further here by server-issued, revocable sessions (TT-1).
- **18 open backlog** — Library: encryption envelope nonce validation.
- **19 open backlog** — Library: migration encryption rebinding.
- **20 open backlog** — Library: request-timeout concurrency accounting.
- **21 open backlog** — Library: Python DMS YAML alias expansion.
- **22 open backlog** — Library: scaffold output anchoring.
- **23 out-of-scope lane (pay-theory exemplar)** — `examples/payment` exemplar, excluded by scope.
- **24 out-of-scope lane (pay-theory exemplar)** — `examples/payment` exemplar, excluded by scope.
- **25 already closed at base** — The API-key verifier is built once per cold start (`sync.OnceValues(apiKeyHandler)`); covered by `TestWarmWrongSecretsReuseTheCachedVerifier`. This wave additionally builds the usage limiter once per handler instance (`handlers/apikeys.go`).
- **26 closed here** — TT-SCAN-VERSION-LOCK: `pkg/releasestate/transition.go` now requires `ExpectedVersion`, refuses a model with no `theorydb:"version"` field, and always applies the version condition — Go, TypeScript and Python together.
- **27 open backlog** — Library: envelope replay binding.
- **28 out-of-scope lane (pay-theory exemplar)** — `examples/payment` exemplar, excluded by scope.
- **29 out-of-scope lane (CI/governance)** — Pages dispatch authority.
- **30 open backlog** — Library: outbox binding to authorizing state.
- **31 open backlog** — Library: TypeScript protected-field parsing.
- **32 open backlog** — `examples/blog` public surface. Not an assigned finding id. Next examples wave.
- **33 out-of-scope lane (pay-theory exemplar)** — `examples/payment` exemplar, excluded by scope.
- **34 open backlog** — Library: Go write-policy placeholder parsing.
- **35 refuted — tested safe at base** — Recorded REFUTED_TESTED_SAFE in the remediation packet: reads pass `canReadProject`/`canReadDirectoryEntry`, mutations pass `canManageProject` (`handlers/authz.go:99-125`); covered by `TestMemberCanOnlyReadAssignedProjects`, `TestProjectAndKeyAccessMatrix`, `TestDirectoryReadsAreAdminOrSelf`. Preserved unchanged — TT-2 tightened the organization listing, not project scoping.
- **36 open backlog** — Library: event/transition binding.
- **37 closed here** — TT-6 documentation parity: the README now states the three real boundaries (600/h per principal, 60/min per address, per-API-key plan limit), read metering and the bandwidth cap.
- **38 mitigated here** — The Lambda entrypoint resolves the principal from a stored session (`examples/multi-tenant/cmd/lambda/main.go`, `resolveSession`) and keeps API-key identity in request context; covered by `TestAPIGatewayRouteMatrix` and the authorizer refusal tests. The underlying gateway-context hypothesis has no tier1 reproduction and stays a lab-only hypothesis.
- **39 out-of-scope lane (CI/governance)** — Release-hygiene review events.
- **40 open backlog** — Contract-test runner expectations. Not a parity break: the TTL scenario passes in all three runtimes.
- **41 open backlog** — `examples/release-state` stale-version test masking — adjacent to TT-SCAN-VERSION-LOCK but a distinct test-hygiene defect; the example still passes with the required-version change.
- **42 open backlog** — `examples/initialization` round-trip default target.
- **43 open backlog** — Build: Makefile endpoint quoting.
- **44 closed here** — `examples/multi-tenant/cmd/local/main.go` refuses to bind off loopback (`resolveListenAddr`/`isLoopbackHost`) and fails closed without `JWT_SECRET`; covered by `TestResolveListenAddrRejectsNonLoopback` and the remaining local `main_test.go` controls (commit `c81f4377`).
- **45 out-of-scope lane (CI/governance)** — CDK synth gate scope.
- **46 open backlog** — Library: lifecycle preflight clock skew.
- **47 open backlog** — Library: encryption envelope version binding.

## The eight assigned finding ids

| finding | canon class | status | failing-first | passing-after |
| --- | --- | --- | --- | --- |
| TT-1 | `p2-tt-1` | closed — identity is a server-issued session, not a signature | `repro_tt1_before` | `repro_tt1_after`, `tt1_journey_after`, `tt1_auth_after` |
| TT-2 | `p2-tt-2` | closed — organization listing is membership-scoped | `repro_tt23456_before` | `repro_tt2_after` |
| TT-3 | `p2-tt-3` | closed — plans are assigned on the server after billing authority | `repro_tt23456_before` | `repro_tt3_after` |
| TT-4 | `p2-tt-4` | closed — invitations consume atomically, limits and middleware enforced | `repro_tt23456_before` | `repro_tt4_after`, `tt4_middleware_after` |
| TT-5 | `p2-tt-5` | closed — a plain admin cannot suspend the owner | `repro_tt23456_before` | `repro_tt5_after` |
| TT-6 | `p2-tt-6` | closed — API-key counting, read metering on both entrypoints' exact wiring, bandwidth cap | `repro_tt23456_before`, `repro_tt6_limiter_before` | `repro_tt6_after`, `tt6_controls_after`, `repro_tt6_entrypoint_wiring` |
| TT-SCAN-VERSION-LOCK | `p2-tt-version-lock` | closed — the expected version is required and the version condition always applies | `repro_version_lock_before` | `repro_version_lock_after` |
| EXAMPLES-LINT-TT | `p2-examples-lint` | closed — four shared invariants with positive and negative fixtures | `examples_lint_selftest` (policy probe against the pre-gate tree) | `examples_lint_after`, `examples_lint_selftest` |

Repro tests, by name:

- `examples/multi-tenant/cmd/local/security_repro_test.go`: `TestReproTT1ForgedTokenWithTheRetiredHarnessSecretIsRefused`.
- `examples/multi-tenant/cmd/local/metering_repro_test.go`:
  `TestReproTT6LocalEntrypointMetersAuthenticatedReads` — R3's exact-wiring reproduction. It drives a signed-in read
  through the handler `main` serves (`newLocalHandler`) and requires exactly one usage row with the caller's
  organization and user (and the API key, on a key-authenticated read). It fails at the R2 head — the read was served
  as `200` and nothing was billed — because the shared route table registered metering ahead of the entrypoint's
  authentication, and passes once each entrypoint applies metering itself after authentication. The public exchanges
  (no tenant identity yet) and a refused unauthenticated request are its non-applicable controls.
- `examples/multi-tenant/cmd/lambda/route_matrix_test.go`: `TestAPIGatewayMetersServedReads` — the Lambda entrypoint's
  half of the same pin, driven through `dispatch`, so moving metering into the entrypoints cannot drop it on either path.
- `examples/multi-tenant/handlers/security_repro_test.go`: `TestReproTT2OrganizationListingIsMembershipScoped`,
  `TestReproTT3PublicSignupCannotSelectAPaidPlan`, `TestReproTT4InvitationAcceptIsAtomic` (ten parallel accepts of one
  token; exactly one success), `TestReproTT4InvitationAcceptEnforcesUserLimit`,
  `TestReproTT5AdminCannotSuspendOwner`, `TestReproTT6RateLimitCountsAPIKeyUsage`,
  `TestReproTT6BandwidthUsageIsBounded`, `TestReproTT6ReadsAreMetered`.
- `pkg/releasestate/version_lock_repro_test.go`: `TestReproVersionLockRequiresExpectedVersion`,
  `TestReproVersionLockRejectsUntaggedCustomVersionField`.

## Non-claims

- No row is claimed fixed in a deployed environment. Every disposition is local/tier1_emulation.
- Rows 01–47 are dispositions of a *scan packet*, not independent audits. Packet severity is reproduced as given.
- The rows marked **open backlog** remain real defects; this artifact does not weaken them, and no rubric gate or
  verifier was softened to accommodate any of them.
- The pay-theory exemplar rows are excluded by this wave's scope, not judged safe.
- ADV-CI-TABLETHEORY (row 01, `commit:a16bb12197f48191ba1607c0ddc52cf0`) stays in the M1-ADV lane.
