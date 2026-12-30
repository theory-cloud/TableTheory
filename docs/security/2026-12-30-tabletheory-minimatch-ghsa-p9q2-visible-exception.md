# TableTheory visible, expiring exception for GHSA-p9q2-3w37-w9wr on the aws-cdk-lib bundled minimatch — P-THE-129

- Milestone: Factory P-THE-129 continuous security folding. Branch
  `steward/sec-dep-folding-20261230`; base `staging@4c222fce011a1d9f377326c074758864779db16a`.
- Maturity: **lab-bound source and local measurement**. Every statement below comes
  from the installed tree, a real `npm audit` run, a real download of the published
  `aws-cdk-lib` tarball, and the repository's own local gates. Nothing here claims a
  hosted result, a merge, a dismissed alert or a green GitHub check.
- Scope: two entries in `gov-infra/planning/theorydb-visible-npm-audit-findings.json`,
  the behavioural control that binds them to the installed copy
  (`scripts/verify-cdk-bundled-minimatch.mjs`), the lockfile-level guard and its
  fixtures (`scripts/test-npm-audit-policy.sh`), and this record. No product runtime
  code, no published package's dependency graph, no workflow file, no
  `gov-infra/planning/theorydb-supply-chain-allowlist.txt` line, no GitHub alert state,
  no lockfile bytes.

## 1. The operator ruling (verbatim, Factory P-THE-129 session 2026-12-30, Decision 1)

**Option selected:** `Option A: 7-day visible exception (Recommended)`

> Operator ruling (also satisfies AppTheory SEC-2 operator-ruling requirement): allow
> ONLY exact GHSA-p9q2-3w37-w9wr on the bundled aws-cdk-lib minimatch path via each
> repo's existing visible/self-expiring mechanism, expires 2027-01-06, removal when
> aws-cdk-lib bundles minimatch >= 11.0.25. Findings stay printed in SEC-2 evidence;
> suppression allowlists untouched; GitHub Dependabot alerts stay open/undismissed;
> full integrity/pin guards otherwise preserved; changes go through normal paired
> review.

Scope note carried with the ruling: it applies to the bundled copy inside
`aws-cdk-lib` on that exact GHSA only. Non-bundled `minimatch` copies must still be
upgraded to `>= 11.0.25`, no other advisory is covered, and no suppression allowlist or
GitHub alert is touched.

## 2. What is not being renewed, and the precedent it is contrasted with

`549fef88` ("fix(security): govern the expiring aws-cdk-lib minimatch exception",
2026-12-07) created the repository's first visible expiring entry, for
`GHSA-3924-r96c-gp9w`, from the Option A R2 operator decision recorded at
`factory-receipts/waves/2026-12-06-remediation-wave/m3-tt-operator-decision-r2.md`,
with expiry `2026-12-14` and removal at an `aws-cdk-lib` bundle `>= 11.0.10`. That
decision was honoured in the direction it was written: `630f1cf1`
("fix(gov-infra): retire the bundled-minimatch exception", 2026-12-13) removed the
entries once `aws-cdk-lib` 2.279.0 bundled `minimatch` 11.0.12, and the retirement is
recorded in `docs/security/2026-12-13-tabletheory-cdk-2790-minimatch-retirement.md`.

This record is **not** a renewal of that retired exception and not a generalisation of
it. It is a fresh operator decision of 2026-12-30, for a **different** advisory that
was published the same day, with its own expiry and its own removal condition. The
retired advisory stays retired: `GHSA-3924-r96c-gp9w` remains refused in both the
behavioural control and the lockfile guard, and no entry referencing it can exist.

## 3. The advisory, and why this one is excepted rather than fixed

`GHSA-p9q2-3w37-w9wr` / `CVE-2026-162207` — "minimatch: Superlinear Compile-Time CPU
DoS in mergeRows via Repeated #mergeKeys Recomputation" (CWE-407, CVSS 3.1 5.9,
`AV:N/AC:H/PR:N/UI:N/S:U/C:N/I:N/A:H`). Covers `minimatch` `11.0.0` - `11.0.24`, fixed
at **`11.0.25`**, published 2026-12-30T00:40:10Z. The fix is upstream commit
`c26ff0e034068e8172fc4380be9f72ac48145e8f` ("Do not key all the rows again after each
merged portion"): `mergeRows()` re-keyed the whole row matrix via `#mergeKeys()` after
every portion that merged, and the fix re-keys only the merged row and bounds the
merge passes to about four times the row count.

The copy that matters is the one inside the `aws-cdk-lib` tarball, which npm cannot
replace: an override cannot reach a bundled dependency, `npm ci` reinstalls the bundle,
and `npm install` rewrites a hand-patched lock entry back to the bundled version.
`npm audit` reads the *lockfile*, so a lockfile-only bump would report zero findings
over a vulnerable tree.

Why it cannot be fixed inside this repository's pin:

```
registry record (npm view aws-cdk-lib version)      latest = 2.280.1
downloaded tarball, measured 2026-12-30             npm pack aws-cdk-lib@2.280.1
  tar -xzOf aws-cdk-lib-2.280.1.tgz package/node_modules/minimatch/package.json
  version                                           11.0.22   (< 11.0.25)
installed bundled copy at the pinned 2.279.0        11.0.12   (< 11.0.25)
```

No published `aws-cdk-lib` release bundles a fixed `minimatch`. The advisory covers
every version from `11.0.0`, so the repository has no downgrade path either, and the
`2.278.0` downgrade that npm offers is refused by the repository's own
`CDK_LIB_FLOOR = 2.279.0` guard and re-opens the retired `GHSA-3924-r96c-gp9w`. The
only remedy that stays inside the ruling is one reviewed, visible, expiring entry
until AWS publishes a bundle at `11.0.25`.

Exposure boundary, stated plainly: the bundled copy is used by CDK tooling to compile
patterns at build/synth time from this repository's own stack sources. It is not on a
public runtime HTTP input path. The defect is a compile-time CPU denial of service
that requires an attacker-controlled pattern, and this repository compiles its own. That
is what makes a 7-day visible exception proportionate rather than a suppression.

## 4. The entries, exactly

`npm --prefix examples/cdk-multilang audit --package-lock-only --audit-level=low --json`
at this tree reports `metadata.vulnerabilities`: `moderate: 2`, `total: 2`. One risk,
reported twice — the bundled leaf and npm's derived parent whose `via` is only the
dependency name. Both are declared, and nothing else is:

| # | project | package | advisory | node |
| --- | --- | --- | --- | --- |
| 1 | `examples/cdk-multilang` | `minimatch` | `GHSA-p9q2-3w37-w9wr` | `node_modules/aws-cdk-lib/node_modules/minimatch` |
| 2 | `examples/cdk-multilang` | `aws-cdk-lib` | `minimatch` | `node_modules/aws-cdk-lib` |

Both carry `visibility: "visible"`, `status: "upstream-bundled-pending-fix"`,
`reviewed_on: "2026-12-30"`, `expires_on: "2027-01-06"` (7 days), a `remove_when` naming
the removal condition, and a `justification` citing the ruling. Entry 2 names no
advisory of its own, so it is only ever accepted beside entry 1.

`expires_on: "2027-01-06"` is the operator's own date and it is the **first invalid UTC
day**, not the last valid one. The acceptance holds while `today < expires_on` — through
`2027-01-05T23:59:59Z` — and fails closed from `2027-01-06T00:00:00Z` onward. That is the
convention the Factory review packet's definition of done pins and the one the sibling
framework expiry gates use (`today >= expires` refuses), so `2027-01-06` reads as
"expires on January 6", never as "covers all of January 6".

The finding identifiers the checker derives from those fields, and which SEC-2 now
prints:

```
NPM-AUDIT:examples/cdk-multilang:minimatch:GHSA-p9q2-3w37-w9wr:node_modules/aws-cdk-lib/node_modules/minimatch
NPM-AUDIT:examples/cdk-multilang:aws-cdk-lib:minimatch:node_modules/aws-cdk-lib
```

Neither identifier is in `gov-infra/planning/theorydb-supply-chain-allowlist.txt`; the
checker fails closed if a finding is in both. No GitHub Dependabot alert was dismissed,
and the two Dependabot PRs that carry this dependency state were left untouched.

## 5. The guards, and why the exception cannot be widened

`scripts/verify-cdk-bundled-minimatch.mjs` was rebuilt around two advisories decided
independently, because its previous `exceptionEntries()` filter
(`advisory === GHSA-3924… || advisory === 'minimatch' || package === 'minimatch' ||
package === 'aws-cdk-lib'`) would have misclassified any new entry as "still excepted
although the defect no longer reproduces".

- **The retired advisory stays decided on its own terms.** The `__proto__` cache
  poisoning proof still runs against the installed copy and must **not** reproduce,
  and no entry may reference `GHSA-3924-r96c-gp9w` or `GHSA-g3hv-75wg-m249`.
- **The live advisory is observed deterministically, with no wall-clock threshold.**
  The upstream fix pins its pass budget with a cascaded pattern in which each pass lets
  one more pair merge (upstream `test/merge-rows.ts`, "merging stops when it takes too
  many passes"). Against the installed `11.0.12`, `new Minimatch(cascadeChainPattern(40))`
  merges completely — `set.length === 1`; once the 11.0.25 budget applies, the same
  pattern stops with `set.length > 1`. Both sides compile in milliseconds, so the
  observation is a difference in the compiled glob set and never a timing assertion.
  Ordinary case-sensitive / `nocase` matching and correct row merging (the
  `{a*/c*,b*/c*,@(a*|b*)/d*}` re-merge case and both verdicts) are asserted in every
  state, so an exception may only cover the advisory's defect, never a broken matcher.
- **The required entry set is derived, not declared.** `requiredEntries(active)` is
  exactly one leaf per reproducing advisory plus the shared parent entry when any of
  them reproduces; a third entry, a duplicate, a foreign advisory on the same node, a
  non-bundled node, or a leaf with no parent each fail. Any entry this guard is
  responsible for that is not required fails as "still excepted".
- **The expiry is bounded by review, not by a clock.** `reviewed_on` and `expires_on`
  must be real calendar dates with `today < expires_on` — the declared day is the first
  invalid UTC day, so the acceptance is live through the second before it and expired
  from `expires_on`T00:00:00Z onward — and the reviewed window may not exceed 30 days, so
  the acceptance cannot be pushed to `2099-…` by editing the policy file alone.
  `visibility` must be `visible`; `status`, `remove_when` and `justification` must be
  present. `scripts/check-npm-audit-allowlist.mjs` applies the identical rule when it
  loads the policy for SEC-2 (`expiresOn <= todayUtc()` fails closed), so both readers
  of the file agree on the boundary.
- **`--self-test` grew from 8 to 33 cases**, all against a pinned `today` of
  `2026-12-30` so the cases cannot rot with the calendar: a reproduced defect with the
  exact pair passes; missing leaf, missing parent, a third entry, a duplicate, a foreign
  advisory, a non-bundled node, an expired entry, a hidden entry, an over-long window, a
  malformed or missing date, and a missing
  `remove_when`/`justification` each fail; a clean copy with no entry passes and with
  the leftover pair or either leaf fails; a fixed-version claim that still reproduces
  fails; the retired advisory keeps its own pass/fail pair; both advisories reproducing
  at once need both leaves and exactly one parent; and the three ordinary-matching
  assertions each fail when violated. The boundary itself is pinned both by day and by
  exact UTC instant: expiring the day before is accepted, expiring today is refused, an
  entry is still valid at `2027-01-05T23:59:59Z` and fails closed at
  `2027-01-06T00:00:00Z`, `12:00:00Z` and `23:59:59Z`.
  `scripts/test-npm-audit-policy.sh` pins the same boundary on the SEC-2 checker, using
  the current UTC date so its fixtures cannot rot: expiring today and expiring yesterday
  both fail closed with `NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS=true`, expiring tomorrow is
  still accepted.

`scripts/test-npm-audit-policy.sh`'s `verify-fixed-minimatch-graph.mjs` guard no longer
hardcodes "the policy must declare nothing". The bundle decides the expected state and
the guard asserts the committed file is in it:

- bundled copy **below** `11.0.25` → the policy must declare **exactly** the reviewed
  pair, field for field (`visibility`, `status`, `reviewed_on=2026-12-30`,
  `expires_on=2027-01-06`, non-empty `remove_when`/`justification`), with no third entry
  and no duplicate;
- bundled copy **at or above** `11.0.25` → the policy must declare nothing at all.

The constants were split accordingly rather than collapsed: `TS_MINIMATCH_PIN 11.0.25`
(exact, copies we own), `BUNDLED_MINIMATCH_FLOOR 11.0.25` (lower bound for **non**-bundled
copies, raised with the live advisory), `BUNDLED_MINIMATCH_RETIRED_FIXED 11.0.10` (what
the bundled copy must clear for the retired advisory) and `BUNDLED_MINIMATCH_FIXED
11.0.25` (the state boundary above). `examples/cdk-multilang`'s only `minimatch` entry is
the `inBundle: true` copy at `11.0.12`, which is upstream-bundled reality and is left
exactly as the tarball installs it; every non-bundled copy in the three lockfiles is
held to `>= 11.0.25`.

New negative and positive coverage, all against the committed policy where it matters:

- the committed bundle + committed policy → **PASS**; the `11.0.24` boundary lockfile +
  committed policy → **PASS**; the `11.0.25` lockfile + cleared policy → **PASS**;
- the `11.0.25` lockfile + committed policy → **FAIL** (`visible policy must declare no
  findings, found 2`); the committed bundle + cleared policy → **FAIL** (missing
  reviewed entry);
- a root copy at `11.0.12` and a runner copy at `11.0.24` → **FAIL** as vulnerable
  non-bundled copies; a runner copy at `11.0.25` → **PASS** (the floor is still a floor,
  not an exact pin);
- half a pair, a third entry, a duplicate, a drifted expiry (`2099-12-31`), a foreign
  status, a suppressed visibility and a blank justification → **FAIL**, each named;
- against the **real** committed policy, the real audit shape for the live advisory is
  accepted with `NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS=true` and refused without it; a
  second `minimatch` advisory on the same bundled node is **unallowlisted** even with
  the switch on (the shared parent entry cannot carry a foreign advisory through); an
  unrelated advisory attributed to the derived `aws-cdk-lib` node is **unallowlisted**;
  and the retired `GHSA-3924-r96c-gp9w` and `GHSA-g3hv-75wg-m249` reports are still
  unallowlisted with and without the switch.

## 6. Commands run, and what they said

```
node scripts/verify-cdk-bundled-minimatch.mjs --self-test
  verify-cdk-bundled-minimatch: self-test PASS (33 cases)
node scripts/verify-cdk-bundled-minimatch.mjs examples/cdk-multilang \
  gov-infra/planning/theorydb-visible-npm-audit-findings.json
  verify-cdk-bundled-minimatch: PASS (bundled minimatch 11.0.12; ordinary match ok;
  rows merge correctly; reproducing GHSA-p9q2-3w37-w9wr, covered by the reviewed
  visible exception until 2027-01-06)
bash scripts/test-npm-audit-policy.sh
  npm-audit-policy-test: PASS
bash scripts/sec-npm-audit.sh
  npm-audit: PASS (ts)
  npm-audit: PASS (contract-tests/runners/ts)
  npm-audit: 2 visible unallowlisted finding(s) in examples/cdk-multilang (accepted)
  npm-audit: visible findings remain in SEC-2 evidence and are not supply-chain
  allowlist suppressions
    NPM-AUDIT:examples/cdk-multilang:aws-cdk-lib:minimatch:node_modules/aws-cdk-lib
    NPM-AUDIT:examples/cdk-multilang:minimatch:GHSA-p9q2-3w37-w9wr:node_modules/aws-cdk-lib/node_modules/minimatch
  npm-audit: PASS (examples/cdk-multilang; findings handled by repo policy)
  npm-audit: PASS
bash scripts/sec-dependency-scans.sh
  dependency-scans: PASS
```

Both halves of the visible-acceptance contract are exercised on the committed policy:
`check-npm-audit-allowlist.mjs` returns `0` for the real audit report only with
`NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS=true` (`2 visible unallowlisted finding(s) in
examples/cdk-multilang (accepted)`) and `1` without it (`… (not accepted)`), so the
finding is printed into SEC-2 evidence rather than suppressed.

## 7. What retires this, and what is not claimed

- **Removal condition:** a pinned `aws-cdk-lib` release bundles `minimatch >= 11.0.25`.
  Both entries are removed under their own `remove_when` in the same change that moves
  the pin, and the bundle's own `11.0.25` state then requires the policy to declare
  nothing.
- **Re-review by `2027-01-06`.** The acceptance fails closed at `2027-01-06T00:00:00Z`
  — that date is the first invalid UTC day, so it is live only through
  `2027-01-05T23:59:59Z`. If no such release exists by then, renewing is a fresh
  operator decision with a new date. The date is not moved automatically, and the
  guard's 30-day reviewed-window bound is there to make a silent extension fail.
- Dependabot alert #117 was not dismissed and its state was not edited here; the
  GitHub alerts for this advisory stay open and undismissed, as the ruling requires.
  The eleven folded Dependabot PRs and their alert states were left untouched.
- No published package's dependency graph changes. The pin lives in an example; `ts/`,
  `py/` and the Go module are untouched by this change, and their `minimatch` copies
  stay at the exact `11.0.25` pin.
- No hosted result is claimed here. The CI leg verifies committed evidence records;
  this record is a local measurement of the tree it describes.
