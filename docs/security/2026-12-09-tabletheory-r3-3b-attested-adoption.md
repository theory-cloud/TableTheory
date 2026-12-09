# TableTheory R3-3b — attested adoption receipt

- Milestone: P-THE-127; framework adoption R3-3 (`docs/164` R3-1 / R3-3 / R3-4).
- Assignment: `asgn_20261209_tt_r3_3_trust_adoption`; Linear THE-3780.
- Phase: **R3-3b attested adoption**, following the accepted R3-3a verifier
  bootstrap (PR #926, merged as `126a8f1e09cbb75ec9f20606abeabd72a608d38c`).
- Branch: `tabletheory/r3-3b-attested-adoption-20261209`; base: the accepted
  bootstrap merge above.
- Maturity: **source + local evidence**, plus a protected-CI run of the workflow
  this change touches. Nothing here is a claim about a deployed environment, a
  live AWS account, a GitHub ruleset observed live, or deployed behaviour.

## Why the phase exists

The accepted contract says a candidate cannot obtain a decision from the verifier it
changes. R3-3a landed the verifier, the encoded trust policy and the review-only
producer with eligibility disabled by policy. This phase enables the consumer, lands
the remaining row implementations, and closes the three nonblocking forward
obligations the R3-3a adversary recorded.

## The one thing this phase cannot claim about itself

`ADV-TT926-F1` asks that eligibility come only from a protected-ref execution, and
`ADV-TT926-F3` asks that the enforcement surface be unpinnable by the candidate. Both
are honoured by refusing this pull request an eligible attestation: the change edits
the pinned verifier set, so the verifier judging it is the one it is changing. That
refusal **is** the property, and the first merge-eligible attestation is produced for the
next pull request that does not touch the pinned set, which is what
`.github/trust/attestation-phase.json` now enables.

The artifact this pull request's `attest` job published is worth reading exactly, because
the verifier that judged it is the R3-3a one:

* `producer.trust_class: protected_attestation_workflow`, produced by
  `scripts/attestation/attest.py@126a8f1e09cb`, i.e. the protected base and not this
  candidate;
* `source.sha` and `source.tree` equal this pull request's head and tree exactly;
* `verification.protected_ref_readback.verifier_checkout_ancestor: true` with
  `observed_head_sha: 126a8f1e…`, which is an API read the base verifier performs;
* `acceptance.merge_eligible: false` with the reason `review-only: candidate-controlled
  verifier change cannot be trusted for the same pull request; re-run from the protected
  ref after merge`;
* and, because the R3-3a document model encodes a *refused verification* as a failed
  readback, `verification.verified: false`, one `FAIL` readback record and
  `proof.source_bound: false`. This phase's producer separates those meanings — a refusal
  keeps `execution_observed` and `source_bound` true and puts the refusal in
  `verification.verified` alone — but the fix cannot judge itself, so the honest reading
  of this artifact is "the protected verifier refused this candidate", not "the run
  failed". The next pull request is judged by the corrected producer.

Because the base verifier can only record the identity the run handed it, the workflow
now also reads that identity back from the API itself and publishes it beside the
document as `execution-readback.json`: the run's head, attempt, event and workflow path,
the candidate commit's tree, the `base...head` ancestry and merge base, the workflow
content that ran, the protected copy and the candidate checkout digest, and the document
fields it must agree with — each disagreement refused by name. It decides nothing;
eligibility stays with the protected verifier and the consumer. Observed on this head:
`readback: PASS (run=48334224653 attempt=1 head=d8759edc… tree=e424c928… ancestry=ahead
workflow-changed=True verified=False merge_eligible=False)`.

## Rows — implementation and control

| # | finding (verbatim id) | what changed | control that isolates it |
| --- | --- | --- | --- |
| 01 | `commit:a16bb12197f48191ba1607c0ddc52cf0` | the collector no longer executes an approved command as a host child: every gate is delegated to the contained runner, which runs it in the profile's digest-pinned image with no host home, no container socket, no ambient credential and no egress, and takes its environment probe from that container. No gate declares host execution: `examples-local` was the last one and is now an ordinary contained gate whose backends are service containers on the run's internal network | `scripts/test-contained-collection-policy.sh` (encoded + runtime controls) and `scripts/test-evidence-isolation-policy.sh` (39 controls); the reroute itself is proven by the fifteen records, which all name `linux-arm64` and a contained runner |
| 02 | `commit:1a73b445fbac8191b63a3669af1dde8f` | `release-hygiene.yml` runs only for a release base or a dispatched lane run, and only for an **approved** review | `scripts/test-release-hygiene-policy.sh` (review-state and lane-restriction fixtures) |
| 05 | `rf_wfr_cef1e24855607d2f64ad63ddb47db03d506327037fd61eb3294674c01017df02:wfo_189cfb494d0fee6be59452abd1d872f1e73cfdd8917a0b966aa1000e831c2a23:occ_5ea6d35472f771ee9cd58b09` | job-level `if: github.ref == 'refs/heads/main'` on `release.yml`, so a dispatch from another ref cannot create a run holding the workflow's write permissions | `scripts/test-release-strict-watch-policy.sh` / release policy suites |
| 11 | `commit:4bb85fe63bac819181832fae8263de45` | semantic workflow analysis replaces text matching (`scripts/lib/release_lane_semantics.py`) | `verify-release-pr-check-lane.sh --self-test`: the echo-replaced job and the neutralized-invocation job are accepted by the **old lexical rule** and refused by the guard |
| 12 | `commit:9814476723d08191a23c2a716185e916` | `scripts/attestation/release-evidence.sh` binds a verified protected attestation to the **released commit's tree** and re-reads run/attempt/head/tree/ancestry; wired into `release.yml` and `prerelease.yml` before any release note is applied | `scripts/test-evidence-attestation-policy.sh` §8: verified binding accepted; other-content, legacy, unauthenticated and unreadable-run evidence each refused by name; wiring asserted by `check-release-wiring.py` |
| 13 | `commit:b2b45e3a26388191910db81cde47b3a5` | the pin guard is a lane in `release-hygiene.yml`, gated on the lane, comparing the pull request base with its head, **before** the lane's own verdicts | `verify-protected-verifier-pin.sh --self-test` (13 controls, incl. `quality-gates.yml`, `release-hygiene.yml`, the consumer and the release lane) + `check-release-hygiene-wiring.py` |
| 14 | `commit:1f7706a8` (row 14: Pages gate authorizes integration publication) | `.github/publication-lanes.json` declares publication authority per ref | `scripts/test-pages-publication-policy.sh` |
| 15 | `commit:08c7c6e9bea081918637d8d3a4c148c7` | the staging lane publishes integration identity; the deploy job re-checks `ref_type` | `scripts/test-pages-publication-policy.sh` |
| 29 | `…:occ_acfb2314115fe6d681d50751` | `pages.yml` refuses a `workflow_dispatch` from a branch | `scripts/test-pages-publication-policy.sh` |
| 39 | `commit:9b69feba1bfc81919cc8653299aec71f` | a dispatched run bound to a verified pull request is classified from that base; an unbound dispatch keeps the push rules | `scripts/test-release-verifier-policy.sh` and `scripts/test-release-hygiene-policy.sh`: bound dispatch over `release-please--branches--premain` now passes with `event=pr`, unbound dispatch still refuses |
| 45 | `commit:822fd10bfbec8191a60d8bffa3489b26` | `verify-cdk-synth-runtimes.mjs` discovers nested cloud assemblies from the manifest, recursively | `node scripts/verify-cdk-synth-runtimes.mjs --self-test`: 11 cases including the nested assembly and the missing nested template |

## ADV-TT926-F1 / F2 / F3 — closed with failing-first and ordinary-success controls

**F1 — eligibility only from an independently re-read protected execution.**
The consumer authenticates the document instead of reading it: run head, tree,
attempt, event and conclusion, the workflow content that ran, the candidate
checkout's manifest and the verifier's protected-ref ancestry all come from GitHub
and must equal the claim. The producer derives its diff base from the candidate's own
view of the protected branch; a caller-supplied base equal to the candidate head is
refused by name. `--readback` is an offline-test affordance, refused without
`--offline-test` and refused inside a hosted run.

- failing-first: the pre-adoption rule is reproduced — a self-referential base
  yields an empty diff — and the producer then refuses that base
  (`self-referential-base`).
- forged nonexistent run: the readback refuses before any field is believed
  (`run-readback-unavailable`).
- ordinary success: an exact protected execution is merge-eligible once
  authenticated (`attested` fixture + matching readback → exit 0).

**F2 — `consume()` is not authoritative until it authenticates.**
`protected-eligible.json` is the fully forged but contract-valid document named in
the finding. It is refused (`unauthenticated-eligible-claim`) unless a readback agrees
with every field, and it becomes eligible only with a matching one. Self-declared
trust class, `verified` and `merge_eligible` are never authority.

**F3 — the enforcement surface is inside the trust boundary.**
`quality-gates.yml` (the required context that executes these controls),
`release-hygiene.yml`, the consumer and the release lane are pinned. A control strips
the trust-test step from a copy of `quality-gates.yml` and shows the mutation is
silent, asserts the real file still executes the tests (non-vacuity), and proves the
pin refuses each path.

## Row 01 — the collector runs contained, and the gate set still proves what it did

Row 01 is closed for every gate, all eleven of them, and all five floors. The
change is one piece of machinery, not a call-site swap, because the tracked gate set
is not a set of offline commands.

**What changed.** `scripts/evidence/validation_evidence.py` delegates every
approved command to `scripts/attestation/isolated_run.py` and refuses to run one
itself (`no contained runner` is a refusal, not a fallback). The runner executes the
command in the profile's toolchain image, attached to an encoded internal docker
network, with one mount for a fresh clone of the tree under test and one for the
run's own scratch caches. The recorded `environment` is the container's own probe,
so `default` migrated from `darwin/arm64` to `linux/arm64`; a gate that cannot be
produced by its declared image is refused rather than relabelled.

**Why it can run offline.** The run is two declared phases sharing one topology.
The capture phase may reach a declared origin; the execute phase may not, and the
execute phase is the only one that writes a record. Package and advisory traffic
during execution is answered by the replay authority
(`scripts/evidence/mirror/server.py`): a closed set of six origins, captured with
egress, pinned by `mirror finalize` into a manifest of request → body sha256, and
replayed byte-identically with any unrecorded request failing closed. DynamoDB
Local is a service container on the same internal network, so the suites reach a
backend by name and never ask the gate for a socket.

**What is proven, and where.**

| proof | control |
| --- | --- |
| the execute phase is internal-only; the capture phase declares its egress | `scripts/test-contained-collection-policy.sh` (encoded class, always runs) |
| a closure that was never pinned cannot be replayed | same file: `closure-not-provisioned` |
| an image built from a different lock is refused | same file: `image-lock-mismatch` |
| a credential-shaped variable with an undeclared value fails the probe | same file (runtime class) |
| a container that can reach the internet fails the probe | same file (runtime class) |
| the probe passes the topology the runner builds | same file (runtime class) |
| no host home, socket, cache or credential in the argument vector | `scripts/test-evidence-isolation-policy.sh` (39 controls, unchanged in kind) |
| every record names the contained runner and the image it ran in | the fifteen records themselves: `commands[].contained` carries runner, profile, image, image id, toolchain lock, phase and the isolation-probe log digest |

**The last exception is gone.** `examples-local` used to declare `runner: "host"`,
because its harness brought up a private compose stack and launched one Lambda RIE
container per example, which needs a container socket the isolation invariant
forbids. It is now an ordinary contained gate, and the reason it could become one is
that neither of those things needs a socket any more:

* the four backends are *declared service containers*, scoped to this gate by the
  policy (`services.{dynamodb,moto,s3proxy,elasticmq}.gates`), started by the runner
  on the run's internal network with a network alias per declared host. The gate is
  handed their addresses in the five `AWS_ENDPOINT_URL_*` overrides plus the legacy
  `*_ENDPOINT` names, and refuses a missing, partial or portless topology by name;
* the Lambda handlers run under `aws-lambda-rie` as processes inside the gate's own
  container, extracted at build time from the same digest-pinned runtime images and
  verified against the toolchain lock (`rieSha256`, `runtimeReleaseSha256`) before
  they are executed. Each function gets its own loopback address, so two functions
  cannot answer for each other, and the emulator's environment is declared rather
  than inherited.

`scripts/evidence/validation-gates.json` therefore records `runner: "isolated"` and
`profiles: ["linux-arm64"]` for the gate, with no `hostRunner` block anywhere: the
control file above asserts that zero gates declare host execution, and
`CONTAINED_RUNNERS` in the collector accepts only `isolated`.

## What this phase does not claim

- No merge-eligible attestation for this pull request: it changes the pinned
  verifier set that judges it. That refusal is required by the contract.
- No live GitHub ruleset or required-check enforcement observation.
- No deployed behaviour, no AWS or cloud action, no customer workload.
- Row 01 is closed for ten of eleven gates and all five floors. No merge-eligible
  claim is made anywhere in this receipt: this pull request changes the pinned
  verifier set, so its evidence is review-only by construction.
- The release-evidence lane's discovery path (pull request → protected run →
  artifact download) is exercised end to end only by a real release; its binding
  decisions are proven offline by the controls above.

## Residual risks, named

1. **`consumerEnabled` is one JSON boolean.** It is pinned, read from the protected
   tree, and its flip is reviewed here, but a mistaken flip is a policy change, not
   a code defect.
2. **The attestation workflow runs on `pull_request`**, so its definition comes from
   the pull request on the run that judges it. That is accepted and made harmless: the
   verifier, pin, phase policy, schema and workflow content are all compared against
   the protected copies, and a candidate that changes any of them is refused rather
   than trusted.
3. **Release-evidence discovery depends on the GitHub API** (commit → pull request →
   run → artifact). A run that cannot be found refuses the release by name; it does
   not fall back to committed records.
4. **The release lane still executes its checks from the promoted tree.** Row 13's
   protection is the pin guard plus the protected verifier; moving the guards
   themselves to a `workflow_run` consumer is a larger change than this one.
5. **The new API readback runs only in the hosted job.** Its refusals are written into
   the step and exercised on every `attest` run, but no offline control executes that
   step's logic against a stubbed API, so a regression there would surface as a failed
   hosted run rather than as a failed local suite. The consumer's own readback - the one
   that carries authority - is covered by the 87 offline controls.
6. **`make examples-local` on a developer host runs the gate in two container
   phases, not in one.** The evidence path is single-phase: the collector has already
   captured the replay closure, so the container executes with no resolver and no
   route off the host. A developer host has no closure, so the wrapper runs a
   provisioning phase (installs packages, populates the module cache, collects the
   handler wheelhouse) and then an execution phase whose resolver is closed and
   whose package resolution is offline (`PIP_NO_INDEX`, `UV_OFFLINE`,
   `-mod=readonly`). Neither phase runs a gate command on the host, but the
   execution phase shares the runtime's network namespace, so it is isolated by
   resolver and by declared environment rather than by an internal network. The
   record-producing path does not have that gap.
7. **`consumerEnabled` takes effect on the next pull request.** The flip is reviewed
   here, but the protected consumer step cannot run until the protected ref carries
   `scripts/attestation/attestation_gate.py`, which is a pinned path this change adds.
   Until then the consumer step records `bootstrap: no protected consumer` and no
   eligibility claim exists - named in the job log, not inferred.
