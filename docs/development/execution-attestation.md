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

- **R3-3a** declared `consumerEnabled: false`: the workflow ran the whole protected
  verification and recorded exactly what it observed, but the result was review-only.
- **R3-3b (this phase)** flips the policy and lands the consumer, in a change judged
  by the verifier R3-3a established.

Both phases are ordinary reviewed changes. Neither is a code path that infers its
own authority, and a candidate-side copy of the policy is never read.

## The consumer decides eligibility, and it authenticates rather than reads

`attestation.verification.verified` and `acceptance.merge_eligible` are **claims**.
A claim is only as good as the readback behind it, so the consumer re-derives
everything it needs from outside the document:

| what the consumer re-reads | from | refused reason on disagreement |
| --- | --- | --- |
| run head, tree, attempt, event, conclusion | `GET /repos/{repo}/actions/runs/{id}` | `authenticated-*-mismatch` |
| the workflow that ran | `run.path` plus the workflow content at the attested head **and** at the verifier checkout | `authenticated-workflow-mismatch`, `authenticated-workflow-content-mismatch`, `authenticated-workflow-unreadable` |
| the artifact manifest | a checkout that this consumer holds, re-digested (the candidate for a pull request, the released commit for a release) | `candidate-manifest-mismatch`, `released-manifest-mismatch`, `artifact-manifest-unbound` |
| verifier ancestry in the protected ref | `GET /repos/{repo}/compare/{verifier}...{protected}` | `authenticated-ancestry-mismatch` |
| that the candidate checkout is the attested content | `git rev-parse HEAD` / `^{tree}` in the candidate checkout | `candidate-checkout-mismatch` |

Every readback reference is a commit sha or a branch head. That is deliberate and it
is the fix for a defect that refused **every** real release: a `pull_request` run
executes the workflow content at `refs/pull/<n>/merge`, and GitHub deletes that ref
when the pull request merges, so a release — which by construction authenticates
after the merge — could not read back the exact thing it was asked to compare and
refused as `run-readback-unavailable`. The two permanent copies answer the same
question: when the attested head and the verifier checkout carry the same workflow
content, the merge ref of a file neither side changed is that content, so what ran is
known; when they differ, only the candidate's own copy can explain it and the
difference is attributed to that copy or refused
(`authenticated-workflow-content-unattributable`). A readback that names no workflow
content, or only one of the two copies, is refused (`authenticated-workflow-unreadable`)
rather than skipped.

The artifact manifest is the one statement about *what content* a document describes,
and the live readback cannot supply it. It is therefore bound by re-digesting a
checkout the consumer holds. A decision that rests on no comparison is refused
(`artifact-manifest-unbound`) instead of being reported as checked.

A document that claims eligibility and cannot be authenticated is **refused**, not
downgraded: `unauthenticated-eligible-claim`. That is the difference between the
pre-adoption consumer, which accepted a fully forged but contract-valid document,
and this one.

The workflow-content row has exactly one review-only reading, because a
`pull_request` run executes the candidate's own copy of the workflow definition. When
the run executed *exactly* the candidate checkout's copy, the document is review-only
evidence from the protected producer, and nothing in it claims eligibility, the
consumer authenticates every other field, returns review-only, and names the change
(`workflow-changed=True`). The difference is never tolerated for an eligibility
claim, for a document the protected producer did not emit, or when the candidate
checkout does not carry the content that ran — those stay
`authenticated-workflow-content-mismatch`. Treating the difference as a refusal
instead refused every honest pull request that touched that one file (a dependency
pin bump, a step fix) while adding nothing against a candidate that rewrites the
file, because such a candidate can simply delete the consumer step and be green.

The offline stand-in (`--api-fixture`) exists for the controls only. It requires
`--offline-test` and is refused when `GITHUB_ACTIONS=true`, exactly like the
producer's `--readback`. A hosted run must read the run back from the API, and a live
readback that fails is a named refusal (`run-readback-unavailable`) rather than a
downgrade: review-only is a verdict about evidence the consumer could read and agree
with, so an unreadable API is never reported as review-only.

## The producer derives its own diff base

The producer needs one answer: *does this candidate change the verifier that is
judging it?* Answering it with a caller-supplied base makes the answer controllable
— passing the candidate head as its own base empties the diff, so every
verifier-changing pull request would look unchanged. The base is therefore derived
from the candidate checkout's own view of the protected branch (`git merge-base`
against `origin/<base>`), and a caller-supplied base that equals the candidate head
is refused by name (`self-referential-base`). The candidate's copy of the pinned
workflow must also equal the protected copy, so the pipeline that produces the
verdict cannot be rewritten by the pull request it judges.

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
  current verifier, then let the next pull request run under the new one). It is a
  lane in `release-hygiene.yml` (before the lane's own verdicts, comparing the pull
  request base with its head) and its `--self-test` also refuses the enforcement
  surfaces — `quality-gates.yml`, `release-hygiene.yml` and the consumer — so a
  candidate cannot remove the check that judges it;
- a pull request that changes a pinned path is not refused evidence. It is judged by
  the protected verifier, its evidence is review-only, and the consumer says so —
  including, for the one pinned path that is the workflow executing the run, which
  content changed. What such a pull request cannot have is a merge decision for
  itself;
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
# (`--api` authenticates against GitHub; without it an eligibility claim is refused)
bash scripts/attestation/attestation_gate.py consume --attestation <doc> \
  --candidate-head <sha> --candidate-tree <sha> --candidate-root <dir> \
  --api --require-merge-eligible

# report a candidate that changes the verifier judging it
bash scripts/verify-protected-verifier-pin.sh --base <sha> --head <sha>

# sweep the committed evidence tree for the migration boundary
python3 scripts/attestation/attestation_gate.py legacy --evidence-root gov-infra/evidence

# bind release evidence to the content being released (rows 12/13)
bash scripts/attestation/release-evidence.sh --release-commit <sha>
```

## Contained collection: what produces a validation record

A validation record is only worth what its execution was worth, so the collector
does not execute anything itself. `scripts/evidence/validation_evidence.py`
delegates every approved command to `scripts/attestation/isolated_run.py`, and there
is no host fallback: a caller with no runner is refused by name.

The run is split into two declared phases that share one topology
(`.github/trust/isolation.json`):

| | capture (provisioning) | execute (evidence) |
| --- | --- | --- |
| gate network | internal + egress | **internal only** |
| authority network | internal + egress | **internal only** |
| writes a record | no | yes |

A gate container is never attached to anything but the internal network it shares
with the declared services, and the internal network has no route off the host. The
only process that can reach an origin is the replay authority
(`scripts/evidence/mirror/server.py`), and only during capture. That is how a gate
set that installs packages and reads advisory data can execute with no egress:

* **package traffic** — Go modules, npm packages and Python distributions are
  fetched, during capture, either through the authority (Go modules, npm, PyPI) or
  into run-scoped caches that the execute phase reuses. The authority serves a
  closed set of six declared origins (`scripts/evidence/mirror/upstreams.json`) and
  rewrites absolute artifact URLs onto itself, so a client that follows a wheel or
  tarball link stays on the host it can reach.
* **absolute URLs a lock file pins** — `py/uv.lock` names its artifacts by full
  URL (`https://files.pythonhosted.org/...`), and `uv sync --frozen` follows the
  lock rather than the index, so rewriting the served pages is not enough: the
  request arrives with the bare artifact path and names its origin only in its
  `Host` header. The authority maps that host onto the declared origin it serves
  (`serves` in the upstream declaration), keys the request by that canonical
  spelling so both ways of addressing one artifact are one closure entry, and the
  runner pins every served host at the authority's address in both phases. The
  name therefore resolves to the process that holds the closure, never to a public
  answer, and the isolation probe asserts exactly that. Because the scheme decides
  the port, the authority also answers https on the port the declaration names
  (`tlsPort`), with a certificate it mints into the run's own closure on first use
  — no key material is committed, every run gets its own — and the client is told
  to trust that one host by name (`UV_INSECURE_HOST`). A host the declaration does
  not name is refused by name in both phases.
* **advisory traffic** — `npm audit`, `pip-audit` and `govulncheck` read the same
  authority (`npm_config_registry`, `PIP_AUDIT_OSV_URL`, `GOVULNDB`), so their
  data is captured in the provisioning phase and replayed, byte-identically, from
  the checksum-pinned closure. A request the closure does not hold fails closed
  rather than reaching the network.
* **the closure stays closed while capturing** — the set of six declared origins
  binds the capture phase, not just the replay phase, and that is a property of the
  connection rather than of the request. The authority opens its upstream
  connection to the origin the declaration names, so the only thing a request
  contributes is the path it asked for; a remainder that spells a scheme or an
  authority is refused by name (`request-address`) instead of being handed to a
  connection. A redirect is followed by the authority rather than by the client,
  and only onto another origin the same declaration names — an index handing its
  artifacts to the file host it also declares is followed, and an answer that
  points anywhere else is refused (`redirect-origin`) before anything is fetched.
  Both rules are exercised by `scripts/test-contained-collection-policy.sh` against
  a declared origin and one deliberately undeclared origin whose hit count has to
  stay empty. The listener that serves https names a TLS 1.2 floor rather than
  taking whatever a library default still permits.
* **the backend** — DynamoDB Local runs as a service container on the internal
  network, so a suite reaches it by name and never asks the gate for a socket.
* **a service is reached by the pin, never by the runtime resolver** — a gate is
  handed one hosts entry per declared name, pointing at the address the runner read
  back from the runtime, and the closed resolver answers nothing else. Readiness is
  observed the same way, from a container that carries the same pin, so "the
  service is up" is a statement about the address the gate will use rather than
  about a name service that happens to answer on one machine and not another.

The closure is pinned: `mirror finalize` writes a manifest of every request it
answered against the sha256 of the body it served, and an execute phase refuses a
closure that was never finalized (`closure-not-provisioned`).

The toolchain is pinned the same way (`scripts/evidence/toolchain-lock.json`):
base images by index digest, the Go release the repository declares by sha256,
Node and Python from their pinned images, `uv` and the linters at the versions the
rubric pins. `scripts/evidence/build-toolchains.sh` builds one image per proof
profile and stamps the lock's digest into a label; the runner refuses an image whose
label is not the lock in force (`image-lock-mismatch`).

Two consequences worth stating plainly:

* the recorded `environment` is the **container's own probe**, so a record cannot
  be produced for a platform it did not run on: every gate is produced by a
  digest-pinned image of its own profile, and a floor cannot be relabelled by
  asking for it on the wrong host;
* **no gate declares host execution.** The last one that did, `examples-local`,
  ran its harness as a child process of the trusted host and started a container
  runtime from inside it. It is now an ordinary contained gate: the harness runs
  in the toolchain image, its four backends are service containers on the run's
  internal network, and the Lambda handlers execute under the runtime interface
  emulator extracted from the pinned runtime images. `CONTAINED_RUNNERS` in
  `scripts/evidence/validation_evidence.py` accepts only `isolated`, and a gate
  that declares any other runner is refused by name rather than executed.

Operator surface:

```bash
# build (or verify) the pinned toolchain family
bash scripts/evidence/build-toolchains.sh
bash scripts/evidence/build-toolchains.sh --check

# produce a profile's records: capture, execute with no egress, verify
bash scripts/evidence/contained-collect.sh --profile linux-arm64
bash scripts/evidence/contained-collect.sh --profile floor-node22 --run <dir>

# inspect the phases without running a gate
python3 scripts/evidence/validation_evidence.py probe --profile floor-py3.12
```

Policy tests: `scripts/test-contained-collection-policy.sh` (encoded assertions
always; runtime assertions against a stubbed or real runtime, reported by name) and
`scripts/test-evidence-isolation-policy.sh` (39 controls over the container argument
vector, the environment filter and the refusal paths).

## Release evidence is bound to the released content

A release note cites evidence, and a pre-attestation record describes a tree only by
label. `release.yml` and `prerelease.yml` therefore bind the release to the
protected attestation of the pull request that produced the released commit, and
require that attestation to name the released commit's **tree** and to still read
back (run, attempt, head, tree, manifest, ancestry). Merge eligibility is not the
question there — a promotion head legitimately carries the verifier it is
promoting, and demanding eligibility would deadlock every promotion. A legacy
record, a missing artifact, a failed or unverified run, or evidence for other
content refuses the release with its own reason.

Two readbacks ask a different question in this lane than in a pull request, because
a release runs *after* the merge:

* **The protected branch has moved.** A pull request is judged while its base is
  expected to stand still, so any movement refuses
  (`authenticated-protected-head-mismatch`). A release cannot demand that, and
  never could: the merge it releases is the movement. It asks the direction instead
  — the protected head must be at the head recorded at produce time or past it —
  and refuses a head that no longer contains the recorded commit
  (`authenticated-protected-head-not-descendant`) or that cannot be read
  (`authenticated-protected-head-unreadable`).
* **The artifact manifest.** The live readback names no manifest, so the lane binds
  it by re-digesting the checkout of the released commit and comparing it with the
  document's `inputs.manifest_sha256` (`released-manifest-mismatch`), and requires
  the checkout's tree to be the released tree (`released-checkout-tree-mismatch`).
  A release that binds no manifest at all is refused (`artifact-manifest-unbound`).

Policy tests: `scripts/test-evidence-attestation-policy.sh`,
`scripts/test-evidence-isolation-policy.sh`, and
`scripts/verify-protected-verifier-pin.sh --self-test`. All three are hermetic — no
network, no cloud credentials, no docker daemon, no operator-set environment
variable — and they execute in the required `Quality Gates (10/10 Rubric)` job as
well as in `make rubric`.
