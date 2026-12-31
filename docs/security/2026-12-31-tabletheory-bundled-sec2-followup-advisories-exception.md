# TableTheory visible, expiring exception for the two follow-up bundled advisories — GHSA-69rp-mmxg-f33g and GHSA-x3pc-7mcg-p4r2

- Branch: `aws/dep-consolidated-milestone-20261231`; pull request #1011 into `staging`.
- Maturity: **lab-bound source and local measurement**. Every statement below comes
  from the installed tree, a real `npm audit --package-lock-only --json` run against
  the committed lockfile, the committed policy file, and the repository's own local
  gates. Nothing here claims a hosted result, a merge, a dismissed alert or a green
  GitHub check.
- Scope: three added entries in `gov-infra/planning/theorydb-visible-npm-audit-findings.json`,
  the version-decided advisory control that binds them to the installed bundled copies
  (`scripts/verify-cdk-bundled-minimatch.mjs`), the lockfile-level guard and its
  fixtures (`scripts/test-npm-audit-policy.sh`), and this record. No product runtime
  code, no published package's dependency graph, no workflow file, no
  `gov-infra/planning/theorydb-supply-chain-allowlist.txt` line, no GitHub alert state,
  no lockfile bytes, no npm suppression configuration.
- Follows `docs/security/2026-12-30-tabletheory-minimatch-ghsa-p9q2-visible-exception.md`,
  which stays in force and unedited. This record extends that exception set; it does
  not renew, widen or replace it.

## 1. The operator ruling (verbatim)

> Operator ruling, 2026-12-31:
> **"if we cannot resolve a vulnerability because of AWS bundling we make an exception"**

Recorded in the Factory receipt commit `b742adac`, file
`factory-receipts/2026-12-30/sec2-bundled-unresolvable-ruling-20261231.md` on Factory
branch `factory/aws-infrastructure-onboarding`. Verify it offline, without `gh` and
without any network call:

```bash
git -C /Users/theorycloud/AgentSpace/factory show \
  b742adac:factory-receipts/2026-12-30/sec2-bundled-unresolvable-ruling-20261231.md
```

That receipt reaffirms the standing SEC-2 rule (`"if a vulnerable dependency is
bundled in AWS we make an exception until its updated there"`, 2026-10-03) and extends
the 2026-12-30 Option A ruling recorded in
`docs/security/2026-12-30-tabletheory-minimatch-ghsa-p9q2-visible-exception.md` to
newly published bundled advisories that no lockfile edit, npm override or current
`aws-cdk-lib` release can resolve. Its binding guardrails are honoured here item for
item:

1. Scoped to the exact advisory ID, the exact package name, the exact bundled version,
   the exact `node_modules/aws-cdk-lib/node_modules/...` path and the exact parent
   propagation shape, across only the reviewed lockfile set.
2. Self-expiring with hard boundary **2027-01-06** — the **first invalid UTC day**:
   the entries are valid through `2027-01-05` UTC and fail closed from
   `2027-01-06T00:00:00Z` onward. The date may never be moved later; a renewal is a
   fresh operator review.
3. A lockfile-local removal probe runs on **every** invocation, so an exception fails
   the moment the pinned tarball bundles a fixed copy.
4. Findings stay **printed** in SEC-2 and rubric evidence; zero suppression allowlist
   lines and zero npm audit configuration overrides; GitHub Dependabot alerts stay
   **open and undismissed**.
5. Everything goes through a normal signed commit on the owning pull request's existing
   branch, with full negative tests, then paired review on the final head.

## 2. What is measured, and why it cannot be resolved in this repository

Real `npm --prefix examples/cdk-multilang audit --package-lock-only --audit-level=low --json`
at this tree reports three moderate vulnerabilities, which
`scripts/check-npm-audit-allowlist.mjs` expands into five exact findings:

| npm vulnerability key | `via` | bundled node | findings |
|---|---|---|---|
| `@isaacs/nonrecursive-glob-match` | `GHSA-69rp-mmxg-f33g` | `node_modules/aws-cdk-lib/node_modules/@isaacs/nonrecursive-glob-match` | 1 leaf |
| `minimatch` | `GHSA-p9q2-3w37-w9wr` (already covered), `GHSA-69rp-mmxg-f33g`, `GHSA-x3pc-7mcg-p4r2` | `node_modules/aws-cdk-lib/node_modules/minimatch` | 3 leaves |
| `aws-cdk-lib` | the dependency name `minimatch` alone | `node_modules/aws-cdk-lib` | 1 derived parent |

Bundled versions, read from the installed tree and the committed lockfile
(`examples/cdk-multilang`, `aws-cdk-lib` **2.279.0**, `inBundle: true`):

```
node_modules/aws-cdk-lib                         2.279.0
node_modules/aws-cdk-lib/node_modules/minimatch  11.0.12
node_modules/aws-cdk-lib/node_modules/@isaacs/nonrecursive-glob-match  1.1.0
```

The two newly tracked advisories:

- **`GHSA-69rp-mmxg-f33g`** — "minimatch: DFA cache eviction bypass causes excessive
  memory retention in minimatch with fixed patterns". Covers `minimatch`
  `>= 11.0.0 <= 11.0.22` (fixed at **11.0.23**) and
  `@isaacs/nonrecursive-glob-match` `>= 1.0.1 <= 1.1.10` (fixed at **1.1.11**).
  Both bundled copies sit inside those ranges: `11.0.12` and `1.1.0`.
- **`GHSA-x3pc-7mcg-p4r2`** — "minimatch cache weight ignores optimizationLevel:2 row
  expansion, retaining about 50 MB per 144-byte pattern and exhausting the Node.js
  heap". Covers `minimatch` `>= 11.0.8 < 11.0.14` (fixed at **11.0.14**). The bundled
  copy is `11.0.12`.

Why neither can be fixed here: both copies are **bundled inside the `aws-cdk-lib`
tarball** (`inBundle: true`), so an npm override cannot reach them, `npm ci`
reinstalls the bundle, and `npm install` rewrites a hand-patched lock entry back to the
bundled version. `npm audit` reads the lockfile, so a lockfile-only bump would report
zero findings over a vulnerable tree. No published `aws-cdk-lib` release bundles a
fixed copy: the newest measured (`2.280.1`) still bundles `minimatch` `11.0.22`, inside
`GHSA-69rp-mmxg-f33g`'s `<= 11.0.22` range (see the 2026-12-30 record for that
measurement). A downgrade path does not exist either, because the advisories cover
whole version lines.

## 3. The exception set added

Three entries in `gov-infra/planning/theorydb-visible-npm-audit-findings.json`, all
`visibility: "visible"`, `status: "upstream-bundled-pending-fix"`,
`reviewed_on: "2026-12-31"`, `expires_on: "2027-01-06"`:

| package | advisory | bundled node | bundled version |
|---|---|---|---|
| `minimatch` | `GHSA-69rp-mmxg-f33g` | `node_modules/aws-cdk-lib/node_modules/minimatch` | `11.0.12` |
| `minimatch` | `GHSA-x3pc-7mcg-p4r2` | `node_modules/aws-cdk-lib/node_modules/minimatch` | `11.0.12` |
| `@isaacs/nonrecursive-glob-match` | `GHSA-69rp-mmxg-f33g` | `node_modules/aws-cdk-lib/node_modules/@isaacs/nonrecursive-glob-match` | `1.1.0` |

The derived parent row already in the file —
`examples/cdk-multilang | aws-cdk-lib | minimatch | node_modules/aws-cdk-lib` — now
carries all four bundled minimatch advisories. It is still the same single bundled
copy, so its `remove_when` now names the point at which the whole set retires
(`minimatch >= 11.0.25`), and its reviewed date and expiry are unchanged
(`2026-12-30`, `2027-01-06`). The 2026-12-30 `GHSA-p9q2-3w37-w9wr` leaf entry is
unedited.

Covered parent propagation rows (exact, matching the audit `via` shape): only
`aws-cdk-lib` with `via: ["minimatch"]` on `node_modules/aws-cdk-lib`. The
`@isaacs/nonrecursive-glob-match` leaf has `effects: []` in the real audit, so it
propagates no parent row and none is declared for it.

No row is declared for `ts`, `contract-tests/runners/ts`, or any other project: their
`npm audit --package-lock-only` reports zero vulnerabilities at this tree
(`{"moderate":0,"total":0}` for both), so a speculative entry would be an unbacked
acceptance.

## 4. The removal probe

`scripts/verify-cdk-bundled-minimatch.mjs` already decided the two behaviourally
observed advisories (`GHSA-3924-r96c-gp9w`, retired; `GHSA-p9q2-3w37-w9wr`, active)
against the installed copy. It now also decides the follow-ups by the bundled version,
because each is a memory-retention defect that cannot be observed without a heap or
wall-clock threshold and this guard asserts on neither. A bundled copy cannot be
replaced by npm, so the installed bundled version *is* the reproduction fact, and the
probe reads it on **every** invocation:

- reproduced while `affectsFrom <= bundled version < fixed`;
- retired — failure text `removal condition met` — at or above `fixed`, or when the
  bundled node is gone from the tree.

Per-advisory floors (each advisory's own first fixed version, which the probe uses so
an exception cannot outlive its advisory), and the operator's combined removal floors:

```
GHSA-69rp-mmxg-f33g on minimatch                                    11.0.23
GHSA-x3pc-7mcg-p4r2 on minimatch                                    11.0.14
GHSA-69rp-mmxg-f33g on @isaacs/nonrecursive-glob-match              1.1.11
operator removal floor, minimatch (all three minimatch advisories)  11.0.25
operator removal floor, @isaacs/nonrecursive-glob-match             1.1.11
```

Measured on the installed tree by temporarily patching the bundled manifests to the
operator floors and restoring them:

```
verify-cdk-bundled-minimatch: FAIL (minimatch 11.0.25: still excepted
  (examples/cdk-multilang|minimatch|GHSA-69rp-mmxg-f33g|node_modules/aws-cdk-lib/node_modules/minimatch)
  although the removal condition is met: the bundled minimatch is 11.0.25 and
  GHSA-69rp-mmxg-f33g is fixed at 11.0.23)
verify-cdk-bundled-minimatch: FAIL (minimatch 11.0.25: still excepted
  (examples/cdk-multilang|minimatch|GHSA-x3pc-7mcg-p4r2|node_modules/aws-cdk-lib/node_modules/minimatch)
  although the removal condition is met: the bundled minimatch is 11.0.25 and
  GHSA-x3pc-7mcg-p4r2 is fixed at 11.0.14)
verify-cdk-bundled-minimatch: FAIL (minimatch 11.0.25: still excepted
  (examples/cdk-multilang|@isaacs/nonrecursive-glob-match|GHSA-69rp-mmxg-f33g|
  node_modules/aws-cdk-lib/node_modules/@isaacs/nonrecursive-glob-match)
  although the removal condition is met: the bundled @isaacs/nonrecursive-glob-match
  is 1.1.11 and GHSA-69rp-mmxg-f33g is fixed at 1.1.11)
```

The lockfile-level guard inside `scripts/test-npm-audit-policy.sh` carries the same
probe against the lockfile, per advisory, and the same two-way rule: the lockfile
decides the expected exception set, and the policy file never decides whether a
finding is acceptable. It also requires the bundled
`@isaacs/nonrecursive-glob-match` entry to exist and to be `inBundle: true`, refuses a
non-bundled copy of that package at a vulnerable version, and refuses a non-bundled
`minimatch` at the bundled version — an exception may only ever name a **bundled**
node.

## 5. What is refused, and what this record does not claim

- Non-bundled `minimatch` stays pinned to the fixed `11.0.25`; a non-bundled
  `@isaacs/nonrecursive-glob-match` must clear `1.1.11`. Neither can be excepted.
- A fourth advisory on the same bundled node, an altered package name, an altered
  node path, an altered version, an altered `via` shape, or a sixth policy entry all
  fail the gate. Dropping any one of the five reviewed entries fails the gate.
- `visibility` must be `visible`, `status` must be `upstream-bundled-pending-fix`,
  `expires_on` must be `2027-01-06`, and `reviewed_on` must be the date each entry was
  reviewed (`2026-12-30` for the first pair, `2026-12-31` for the follow-ups).
- `gov-infra/planning/theorydb-supply-chain-allowlist.txt` is **untouched**: the
  findings are printed by `scripts/sec-npm-audit.sh` into SEC-2 evidence, never
  suppressed.
- **No GitHub Dependabot alert is dismissed, closed or otherwise touched** by this
  change. The bundled alerts stay open and undismissed; they close by fixed dependency
  state after a future `aws-cdk-lib` release.
- Security Hub is untouched. No AWS API call, no KMS call, no deploy.
- Exposure boundary: both bundled copies are used by CDK tooling while compiling
  patterns at build/synth time from this repository's own stack sources. They are not
  shipped in the runtime Lambda packages, and no public, caller-supplied pattern
  reaches them. Both advisories are memory-retention defects on fixed or
  `optimizationLevel: 2` patterns, not code execution, credential or data-exposure
  primitives.
- This is not a renewal: the 2026-12-30 record and its `GHSA-p9q2-3w37-w9wr` entry stay
  exactly as they are, and the retired `GHSA-3924-r96c-gp9w` and
  `GHSA-g3hv-75wg-m249` acceptances stay refused.

## 6. Local evidence

```
bash scripts/test-npm-audit-policy.sh
  npm-audit-policy-test: PASS

node scripts/verify-cdk-bundled-minimatch.mjs --self-test
  verify-cdk-bundled-minimatch: self-test PASS (46 cases)

node scripts/verify-cdk-bundled-minimatch.mjs examples/cdk-multilang \
  gov-infra/planning/theorydb-visible-npm-audit-findings.json
  verify-cdk-bundled-minimatch: PASS (bundled minimatch 11.0.12;
  bundled @isaacs/nonrecursive-glob-match 1.1.0; ordinary match ok;
  rows merge correctly; reproducing GHSA-p9q2-3w37-w9wr (bundled minimatch,
  observed behaviour) + GHSA-69rp-mmxg-f33g (bundled minimatch 11.0.12) +
  GHSA-x3pc-7mcg-p4r2 (bundled minimatch 11.0.12) +
  GHSA-69rp-mmxg-f33g (bundled @isaacs/nonrecursive-glob-match 1.1.0),
  covered by the reviewed visible exception until 2027-01-06)

NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS=true node scripts/check-npm-audit-allowlist.mjs \
  <real audit json> gov-infra/planning/theorydb-supply-chain-allowlist.txt \
  examples/cdk-multilang gov-infra/planning/theorydb-visible-npm-audit-findings.json
  npm-audit: 5 visible unallowlisted finding(s) in examples/cdk-multilang (accepted)
  npm-audit: visible findings remain in SEC-2 evidence and are not supply-chain
  allowlist suppressions
    NPM-AUDIT:examples/cdk-multilang:@isaacs/nonrecursive-glob-match:GHSA-69rp-mmxg-f33g:node_modules/aws-cdk-lib/node_modules/@isaacs/nonrecursive-glob-match
    NPM-AUDIT:examples/cdk-multilang:aws-cdk-lib:minimatch:node_modules/aws-cdk-lib
    NPM-AUDIT:examples/cdk-multilang:minimatch:GHSA-p9q2-3w37-w9wr:node_modules/aws-cdk-lib/node_modules/minimatch
    NPM-AUDIT:examples/cdk-multilang:minimatch:GHSA-69rp-mmxg-f33g:node_modules/aws-cdk-lib/node_modules/minimatch
    NPM-AUDIT:examples/cdk-multilang:minimatch:GHSA-x3pc-7mcg-p4r2:node_modules/aws-cdk-lib/node_modules/minimatch
```

The same audit is refused without the acceptance switch
(`npm-audit: 5 visible unallowlisted finding(s) in examples/cdk-multilang (not accepted)`),
which is what keeps the acceptance an explicit, reviewed CI context rather than a
silent suppression.
