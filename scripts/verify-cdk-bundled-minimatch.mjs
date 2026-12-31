#!/usr/bin/env node
// Purpose: hold the aws-cdk-lib bundled minimatch copy to each advisory's own
// behaviour, rather than to a version string a lockfile can claim.
//
// Two advisories are tracked behaviourally on the copy inside the aws-cdk-lib
// tarball, which npm cannot replace: an override cannot reach a bundled
// dependency, `npm ci` reinstalls the bundle, and `npm install` rewrites a
// hand-patched lock entry back to the bundled version. `npm audit` reads the
// *lockfile*, so a lockfile-only bump reports zero findings while `node_modules`
// still contains the vulnerable copy.
//
//   GHSA-3924-r96c-gp9w  proto key bypasses the shared matcher cache's key
//                        weighting. Covers 11.0.6 - 11.0.9, fixed at 11.0.10.
//                        RETIRED: every published bundle that carries this copy
//                        is past the fix, so no exception may remain and the
//                        defect must stay absent.
//
//   GHSA-p9q2-3w37-w9wr  superlinear compile-time CPU DoS: mergeRows() re-keys
//                        the whole row matrix after each merged portion.
//                        Covers 11.0.0 - 11.0.24, fixed at 11.0.25. ACTIVE: no
//                        published aws-cdk-lib release bundles a fixed copy, so
//                        the reviewed, expiring visible exception must exist.
//
// Three further advisories published later are decided by the version the pinned
// tarball bundles, because each is a memory-retention defect that cannot be
// observed without a memory or wall-clock threshold and this guard never asserts
// on a threshold. A bundled copy cannot be replaced by npm, so the bundled
// version *is* the reproduction fact, and the same two-way rule applies: inside
// the affected range the reviewed visible exception must exist, at or above the
// first fixed version (or with the bundled node gone) it must retire.
//
//   GHSA-69rp-mmxg-f33g  DFA cache eviction bypass retains memory for fixed
//                        patterns. Covers minimatch 11.0.0 - 11.0.22 (fixed at
//                        11.0.23) and the bundled
//                        @isaacs/nonrecursive-glob-match 1.0.1 - 1.1.10 (fixed at
//                        1.1.11). ACTIVE for both bundled copies.
//
//   GHSA-x3pc-7mcg-p4r2  match-cache weight ignores optimizationLevel:2 row
//                        expansion. Covers minimatch 11.0.8 - 11.0.13, fixed at
//                        11.0.14. ACTIVE: the bundle is 11.0.12.
//
// Neither the behaviour-decided nor the version-decided exceptions may cover a
// non-bundled copy, another advisory, or another node.
//
// The check exists to make lockfile/tree disagreement impossible. It reads the
// installed package, observes each advisory's defect against it, and then
// requires the reviewed npm-audit exceptions to match what it actually observed:
//
//   * defect reproduces  -> exactly the reviewed, unexpired entries for that
//                           advisory must exist, so an exception is bound to a
//                           real defect
//   * defect is absent   -> no exception for it may remain, so it retires itself
//
// Either way a lockfile that disagrees with the tree fails, in one direction or
// the other. Ordinary matching and correct row merging are asserted in both
// states: an exception may only cover the advisory's specific defect, never a
// broken matcher.
//
// Usage:
//   node scripts/verify-cdk-bundled-minimatch.mjs examples/cdk-multilang \
//     gov-infra/planning/theorydb-visible-npm-audit-findings.json
//   node scripts/verify-cdk-bundled-minimatch.mjs --self-test
//
// Exit codes: 0 the installed copy and the reviewed exception agree; 1 they do not.

import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const PROJECT = 'examples/cdk-multilang';
const BUNDLED_PATH = 'node_modules/aws-cdk-lib/node_modules/minimatch';
const BUNDLED_NONRECURSIVE_PATH =
  'node_modules/aws-cdk-lib/node_modules/@isaacs/nonrecursive-glob-match';
const CDK_LIB_PATH = 'node_modules/aws-cdk-lib';
const DEFAULT_POLICY = 'gov-infra/planning/theorydb-visible-npm-audit-findings.json';

// npm reports one leaf finding per advisory per bundled node, plus one derived
// parent finding whose `via` is the dependency name alone. The parent entry is
// therefore shared by every advisory on this copy: it is required whenever any
// of them reproduces, it is never required on its own, and it may not stand in
// for a leaf entry that is missing.
const PARENT_ENTRY = {
  project: PROJECT,
  package: 'aws-cdk-lib',
  advisory: 'minimatch',
  node: CDK_LIB_PATH,
};

// One record per bundled minimatch advisory this guard knows about. Each is
// observed and decided independently, so one advisory's exception can never
// cover another's.
const ADVISORIES = [
  {
    id: 'GHSA-3924-r96c-gp9w',
    affects: '11.0.6 - 11.0.9',
    fixed: '11.0.10',
    defect: 'the proto-key cache bypass',
    observation: 'protoCachePoisoned',
  },
  {
    id: 'GHSA-p9q2-3w37-w9wr',
    affects: '11.0.0 - 11.0.24',
    fixed: '11.0.25',
    defect: 'the unbounded mergeRows() re-keying',
    observation: 'mergeRowsUnbounded',
  },
];

// Advisories decided by the version the pinned tarball bundles rather than by a
// behavioural probe. Each is a memory-retention defect; observing one would need
// a heap or wall-clock threshold, and this guard asserts on neither. A bundled
// copy cannot be replaced by npm, so the installed version is the reproduction
// fact: `affectsFrom <= version < fixed` means the advisory reproduces and the
// reviewed visible exception is required; at or above `fixed`, or with the node
// gone, the exception must retire (the removal probe below).
//
// `versionField` names the observation the copy's installed version is read
// from, so the two bundled copies are decided independently.
const VERSION_ADVISORIES = [
  {
    id: 'GHSA-69rp-mmxg-f33g',
    package: 'minimatch',
    node: BUNDLED_PATH,
    affects: '11.0.0 - 11.0.22',
    affectsFrom: '11.0.0',
    fixed: '11.0.23',
    defect: 'the DFA-cache eviction bypass that retains memory for fixed patterns',
    versionField: 'version',
  },
  {
    id: 'GHSA-x3pc-7mcg-p4r2',
    package: 'minimatch',
    node: BUNDLED_PATH,
    affects: '11.0.8 - 11.0.13',
    affectsFrom: '11.0.8',
    fixed: '11.0.14',
    defect: 'the match-cache weight that ignores optimizationLevel:2 row expansion',
    versionField: 'version',
  },
  {
    id: 'GHSA-69rp-mmxg-f33g',
    package: '@isaacs/nonrecursive-glob-match',
    node: BUNDLED_NONRECURSIVE_PATH,
    affects: '1.0.1 - 1.1.10',
    affectsFrom: '1.0.1',
    fixed: '1.1.11',
    defect: 'the same DFA-cache eviction bypass in the matcher the bundle carries beside minimatch',
    versionField: 'nonrecursiveGlobMatchVersion',
  },
];

// A visible exception is a short, self-expiring acceptance. A date that can be
// pushed forward forever without review is not one, so the reviewed window is
// bounded here and the expiry is re-decided by a person, not by a clock.
const MAX_EXCEPTION_WINDOW_DAYS = 30;

// The cascaded pattern the upstream fix uses to pin its pass budget. Depths are
// small enough to compile in milliseconds on either side of the fix, so this
// observation is a behavioural assertion and never a timing threshold.
const CASCADE_DEPTH = 40;
const CASCADE_MIN_DEPTH = 2;

function fail(tag, message) {
  console.error(`verify-cdk-bundled-minimatch: ${tag}${message}`);
  return 1;
}

function versionAtLeast(candidate, floor) {
  const parse = (value) =>
    String(value ?? '')
      .split('-')[0]
      .split('.')
      .map((part) => Number.parseInt(part, 10))
      .map((part) => (Number.isFinite(part) ? part : 0));
  const left = parse(candidate);
  const right = parse(floor);
  for (let index = 0; index < Math.max(left.length, right.length); index += 1) {
    const a = left[index] ?? 0;
    const b = right[index] ?? 0;
    if (a !== b) return a > b;
  }
  return true;
}

function parseIsoDate(value) {
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return null;
  const parsed = new Date(`${value}T00:00:00Z`);
  if (Number.isNaN(parsed.getTime())) return null;
  if (value !== parsed.toISOString().slice(0, 10)) return null;
  return parsed;
}

/**
 * A pattern in which each pass over the rows lets one more pair merge, so the
 * number of passes is what separates the fixed mergeRows() from the pre-fix one.
 */
function cascadeChainPattern(depth) {
  let prefix = 'x0*';
  let suffix = '@(y0*|y1*)';
  const alternatives = ['x0*/y0*', 'x0*/y1*'];
  for (let index = 1; index <= depth; index += 1) {
    alternatives.push(`x${index}*/${suffix}`);
    prefix = `@(${prefix}|x${index}*)`;
    alternatives.push(`${prefix}/y${index + 1}*`);
    suffix = `@(${suffix}|y${index + 1}*)`;
  }
  return `{${alternatives.join(',')}}`;
}

/**
 * Load the installed bundled copy and observe its real behaviour.
 *
 * GHSA-3924-r96c-gp9w: a caller passes options whose `__proto__` is an own key
 * (what JSON.parse produces). `copyOptions` assigns it through the setter instead
 * of defining it, so the cached matcher is re-parented, and `optionsKey` scores
 * that key the same as no options at all -- so a later, independent call with the
 * same pattern and no options retrieves the poisoned matcher.
 *
 * GHSA-p9q2-3w37-w9wr: `mergeRows()` re-keys every row after each portion that
 * merged, and the fix both re-keys only the merged row and bounds the passes to
 * about four times the row count. A cascaded chain that merges one more pair per
 * pass therefore ends as a single row pre-fix and as a partial row set once the
 * budget applies -- a deterministic difference in the compiled glob set, with no
 * wall-clock threshold anywhere in this observation.
 */
function observeBundledCopy(appDir) {
  const packageDir = path.resolve(appDir, BUNDLED_PATH);
  const manifestPath = path.join(packageDir, 'package.json');
  if (!fs.existsSync(manifestPath)) {
    throw new Error(`the installed bundled copy is missing at ${BUNDLED_PATH}`);
  }
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  const require = createRequire(path.join(packageDir, 'package.json'));
  const loaded = require('minimatch');
  const minimatch = loaded.minimatch ?? loaded;
  const { Minimatch } = loaded;
  if (typeof minimatch !== 'function' || typeof Minimatch !== 'function') {
    throw new Error(`${BUNDLED_PATH} does not export a minimatch function and Minimatch`);
  }

  const observations = {
    version: String(manifest.version ?? ''),
    // The second bundled copy the pinned tarball carries. `null` means the node
    // is gone from the tree: the advisory cannot reproduce there any more, so
    // any exception naming it must retire.
    nonrecursiveGlobMatchVersion: (() => {
      const otherManifest = path.join(
        path.resolve(appDir, BUNDLED_NONRECURSIVE_PATH),
        'package.json',
      );
      if (!fs.existsSync(otherManifest)) return null;
      const parsed = JSON.parse(fs.readFileSync(otherManifest, 'utf8'));
      const version = String(parsed.version ?? '');
      return version === '' ? null : version;
    })(),
    // Ordinary matching must work in every state: case sensitivity is the default
    // and `nocase` is the documented opt-out.
    ordinaryCaseSensitive: minimatch('FOO.txt', 'foo.txt') === false,
    ordinaryNocase: minimatch('FOO.txt', 'foo.txt', { nocase: true }) === true,
    protoCachePoisoned: false,
    mergeRowsUnbounded: false,
    mergeRowsCorrect: false,
  };

  // The pattern string is shared between the poisoned call and the independent
  // one, because the cache is keyed by it. The smuggled options are exactly the
  // shape the advisory uses.
  const pattern = 'foo-....txt';
  const smuggled = JSON.parse('{"__proto__":{"nocase":true}}');
  minimatch('FOO-....TXT', pattern, smuggled);
  observations.protoCachePoisoned = minimatch('FOO-....TXT', pattern) === true;

  // Merging must produce the same glob set and the same verdicts on either side
  // of the fix; only the pass budget may differ.
  const cascaded = new Minimatch(cascadeChainPattern(CASCADE_DEPTH));
  observations.mergeRowsUnbounded = cascaded.set.length === 1;
  observations.mergeRowsCorrect =
    new Minimatch(cascadeChainPattern(CASCADE_MIN_DEPTH)).set.length === 1 &&
    JSON.stringify(new Minimatch('{a*/c*,b*/c*,@(a*|b*)/d*}').globParts) ===
      JSON.stringify([['@(a*|b*)', '@(c*|d*)']]) &&
    cascaded.match('x40a/y41b') === true &&
    cascaded.match('x40a/z') === false;

  return observations;
}

function keyOf(entry) {
  return [entry.project, entry.package, entry.advisory, entry.node].join('|');
}

/**
 * The entries that must exist for the advisories that actually reproduce.
 *
 * A leaf entry is named for its advisory, on the exact bundled node it was
 * observed on. The derived parent entry is required whenever anything on the
 * bundled minimatch copy reproduces -- npm derives it from the vulnerable
 * minimatch node alone -- and never on its own, so the pair accounting is
 * explicit rather than inferred from loose name matching.
 */
function requiredEntries(behavioural, versioned) {
  const entries = behavioural.map((advisory) => ({
    project: PROJECT,
    package: 'minimatch',
    advisory: advisory.id,
    node: BUNDLED_PATH,
  }));
  for (const advisory of versioned) {
    entries.push({
      project: PROJECT,
      package: advisory.package,
      advisory: advisory.id,
      node: advisory.node,
    });
  }
  const minimatchReproduces =
    behavioural.length > 0 || versioned.some((advisory) => advisory.package === 'minimatch');
  if (minimatchReproduces) {
    entries.push({ ...PARENT_ENTRY });
  }
  return entries;
}

/**
 * The policy entries this guard is responsible for: anything in this project
 * that could make an `npm audit` finding about the bundled copy pass, plus
 * anything that names this copy, this package or a tracked advisory. Matching
 * loosely here is deliberate -- it widens what is *refused*, never what is
 * accepted, so an unrelated advisory cannot ride along on a matching name and a
 * non-bundled copy can never be excepted.
 */
function guardEntries(policy) {
  const findings = Array.isArray(policy?.findings) ? policy.findings : [];
  return findings.filter((finding) => {
    if (!finding || typeof finding !== 'object' || Array.isArray(finding)) return false;
    if (finding.project !== PROJECT) return false;
    const node = typeof finding.node === 'string' ? finding.node : '';
    const packageName = typeof finding.package === 'string' ? finding.package : '';
    const advisory = typeof finding.advisory === 'string' ? finding.advisory : '';
    return (
      node === BUNDLED_PATH ||
      node === BUNDLED_NONRECURSIVE_PATH ||
      node === CDK_LIB_PATH ||
      packageName === 'minimatch' ||
      packageName === '@isaacs/nonrecursive-glob-match' ||
      advisory === 'minimatch' ||
      ADVISORIES.some((candidate) => candidate.id === advisory) ||
      VERSION_ADVISORIES.some((candidate) => candidate.id === advisory)
    );
  });
}

/**
 * A version-decided advisory reproduces only while the bundled copy sits inside
 * its affected range. An absent copy (`null`) cannot carry the defect, so any
 * exception naming it is a retirement that has already happened.
 */
function versionAdvisoryActive(advisory, observation) {
  const version = observation[advisory.versionField];
  if (typeof version !== 'string' || version === '') return false;
  if (!versionAtLeast(version, advisory.affectsFrom)) return false;
  return !versionAtLeast(version, advisory.fixed);
}

/** The version-decided advisory a leaf entry is named for, if any. */
function versionAdvisoryFor(entry) {
  return (
    VERSION_ADVISORIES.find(
      (candidate) =>
        candidate.id === entry.advisory &&
        candidate.package === entry.package &&
        candidate.node === entry.node,
    ) ?? null
  );
}

/**
 * Decide from an observation and the reviewed policy, without touching the tree.
 *
 * Split out so `--self-test` can prove each outcome fires; the real run only ever
 * supplies the observation read from the installed copy. `today` is a parameter
 * for the same reason: the self-test pins a fixed date so its cases cannot rot.
 */
function decide(observation, policy, today = new Date().toISOString().slice(0, 10)) {
  const problems = [];
  const tag = `minimatch ${observation.version}: `;

  if (!observation.ordinaryCaseSensitive) {
    problems.push(`${tag}a case-sensitive match must not match a differently cased name`);
  }
  if (!observation.ordinaryNocase) {
    problems.push(`${tag}an explicit nocase match must still match`);
  }
  if (!observation.mergeRowsCorrect) {
    problems.push(`${tag}rows must still merge to the correct glob set and match`);
  }

  const active = [];
  for (const advisory of ADVISORIES) {
    if (observation[advisory.observation] !== true) continue;
    active.push(advisory);
    if (versionAtLeast(observation.version, advisory.fixed)) {
      problems.push(
        `${tag}reports ${advisory.fixed} or newer yet still reproduces ${advisory.id}: ` +
          'the recorded version and the installed code disagree',
      );
    }
  }

  const activeVersion = VERSION_ADVISORIES.filter((advisory) =>
    versionAdvisoryActive(advisory, observation),
  );

  const required = requiredEntries(active, activeVersion);
  const requiredKeys = new Set(required.map(keyOf));
  const present = guardEntries(policy);
  const presentKeys = new Set(present.map(keyOf));

  if (presentKeys.size !== present.length) {
    problems.push(
      `${tag}the visible policy declares ${present.length} bundled-copy entries but only ` +
        `${presentKeys.size} distinct ones`,
    );
  }

  // A reproducing defect must be covered, entry for entry.
  for (const entry of required) {
    if (presentKeys.has(keyOf(entry))) continue;
    const advisory = ADVISORIES.find((candidate) => candidate.id === entry.advisory);
    const versionAdvisory = versionAdvisoryFor(entry);
    const what = advisory
      ? `${advisory.id} reproduces (${advisory.defect})`
      : versionAdvisory
        ? `${versionAdvisory.id} reproduces on bundled ${versionAdvisory.package} ` +
          `${observation[versionAdvisory.versionField]} (${versionAdvisory.defect})`
        : `a bundled minimatch advisory reproduces, so npm's derived ${entry.package} parent finding is required`;
    problems.push(`${tag}${what} but the reviewed exception is missing entry ${keyOf(entry)}`);
  }

  // An acceptance with nothing left to accept must retire, and nothing may be
  // accepted that this observation does not require. The removal probe lives
  // here: every invocation re-reads the installed bundled copies, so a bundle
  // that reaches a fixed version fails closed until its exception is removed.
  for (const entry of present) {
    const key = keyOf(entry);
    if (!requiredKeys.has(key)) {
      const advisory = ADVISORIES.find((candidate) => candidate.id === entry.advisory);
      const versionAdvisory = versionAdvisoryFor(entry);
      let why;
      if (advisory && !active.includes(advisory)) {
        why = `although ${advisory.id} no longer reproduces`;
      } else if (versionAdvisory && !activeVersion.includes(versionAdvisory)) {
        const version = observation[versionAdvisory.versionField];
        why =
          typeof version === 'string' && version !== ''
            ? `although the removal condition is met: the bundled ${versionAdvisory.package} is ` +
              `${version} and ${versionAdvisory.id} is fixed at ${versionAdvisory.fixed}`
            : `although the removal condition is met: the bundled ${versionAdvisory.package} node ` +
              `${versionAdvisory.node} is no longer present`;
      } else {
        why = 'although it is not an authorized acceptance for the bundled copy';
      }
      problems.push(`${tag}still excepted (${key}) ${why}`);
      continue;
    }

    const reviewedOn = parseIsoDate(entry.reviewed_on);
    const expiresOn = parseIsoDate(entry.expires_on);
    if (!expiresOn) {
      problems.push(`${tag}exception entry ${key} has no reviewable expiry`);
    } else {
      // `expires_on` is the FIRST invalid UTC day: valid while
      // `today < expires_on`, expired from `expires_on`T00:00:00Z onward. An
      // entry declaring `2027-01-06` therefore fails closed on `2027-01-06`.
      if (entry.expires_on <= today) {
        problems.push(`${tag}exception entry ${key} expired on ${entry.expires_on}`);
      }
      if (!reviewedOn) {
        problems.push(`${tag}exception entry ${key} has no reviewable reviewed_on date`);
      } else if (expiresOn < reviewedOn) {
        problems.push(`${tag}exception entry ${key} expires before the date it was reviewed`);
      } else {
        const windowDays = (expiresOn.getTime() - reviewedOn.getTime()) / 86_400_000;
        if (windowDays > MAX_EXCEPTION_WINDOW_DAYS) {
          problems.push(
            `${tag}exception entry ${key} is accepted for ${windowDays} days, beyond the ` +
              `${MAX_EXCEPTION_WINDOW_DAYS}-day visible-exception window`,
          );
        }
      }
    }
    if (entry.visibility !== 'visible') {
      problems.push(`${tag}exception entry ${key} must stay visible, not suppressed`);
    }
    for (const field of ['status', 'remove_when', 'justification']) {
      const value = entry[field];
      if (typeof value !== 'string' || value.trim() === '') {
        problems.push(`${tag}exception entry ${key} must record ${field}`);
      }
    }
  }

  return { ok: problems.length === 0, problems, active, activeVersion };
}

function selfTest() {
  // Pinned so the self-test cases never expire, rot or drift with the calendar.
  const TODAY = '2026-12-30';

  const clean = {
    version: '11.0.25',
    nonrecursiveGlobMatchVersion: '1.1.11',
    ordinaryCaseSensitive: true,
    ordinaryNocase: true,
    mergeRowsCorrect: true,
    protoCachePoisoned: false,
    mergeRowsUnbounded: false,
  };
  // The state of a bundle that still carries GHSA-p9q2-3w37-w9wr, GHSA-69rp-mmxg-f33g
  // and GHSA-x3pc-7mcg-p4r2 on minimatch 11.0.12, and GHSA-69rp-mmxg-f33g on the
  // @isaacs/nonrecursive-glob-match 1.1.0 copy beside it.
  const unbounded = {
    ...clean,
    version: '11.0.12',
    nonrecursiveGlobMatchVersion: '1.1.0',
    mergeRowsUnbounded: true,
  };
  // The state of a bundle that still carried the retired GHSA-3924-r96c-gp9w.
  const poisoned = { ...clean, version: '11.0.9', protoCachePoisoned: true };
  const both = { ...unbounded, version: '11.0.9', protoCachePoisoned: true };

  const entry = (overrides) => ({
    project: PROJECT,
    package: 'minimatch',
    advisory: 'GHSA-p9q2-3w37-w9wr',
    node: BUNDLED_PATH,
    visibility: 'visible',
    status: 'upstream-bundled-pending-fix',
    reviewed_on: '2026-12-30',
    expires_on: '2027-01-06',
    remove_when: 'Remove when aws-cdk-lib bundles minimatch >= 11.0.25.',
    justification: 'Synthetic self-test fixture, never the committed policy.',
    ...overrides,
  });
  const newLeaf = entry({});
  const parent = entry({ package: 'aws-cdk-lib', advisory: 'minimatch', node: CDK_LIB_PATH });
  const oldLeaf = entry({ advisory: 'GHSA-3924-r96c-gp9w' });
  // The version-decided leaves: two advisories on the bundled minimatch copy and
  // one on the bundled @isaacs/nonrecursive-glob-match copy beside it.
  const dfaLeaf = entry({ advisory: 'GHSA-69rp-mmxg-f33g' });
  const weightLeaf = entry({ advisory: 'GHSA-x3pc-7mcg-p4r2' });
  const dfaMatcherLeaf = entry({
    advisory: 'GHSA-69rp-mmxg-f33g',
    package: '@isaacs/nonrecursive-glob-match',
    node: BUNDLED_NONRECURSIVE_PATH,
  });
  // The exact exception set the committed tree requires: one derived parent for
  // the bundled minimatch copy, plus one leaf per reproducing advisory.
  const all = (leafOverrides = {}) => [
    entry(leafOverrides),
    dfaLeaf,
    weightLeaf,
    dfaMatcherLeaf,
    parent,
  ];
  const policy = (...findings) => ({ findings });
  const check = (observation, ...findings) => decide(observation, policy(...findings), TODAY).ok;
  // The same decision at an exact UTC instant, deriving the day the way the real
  // run derives it from the clock, so the boundary is pinned to the instant and
  // not only to a date the fixture happens to name.
  const utcDay = (instant) => new Date(instant).toISOString().slice(0, 10);
  const checkAt = (instant, observation, ...findings) =>
    decide(observation, policy(...findings), utcDay(instant)).ok;

  const cases = [
    // GHSA-p9q2-3w37-w9wr: the active advisory, decided entry by entry.
    ['the reproducing advisory with the exact reviewed set passes', check(unbounded, ...all()), true],
    ['the reproducing advisory without the leaf entry fails', check(unbounded, dfaLeaf, weightLeaf, dfaMatcherLeaf, parent), false],
    ['the reproducing advisory without the parent entry fails', check(unbounded, entry({}), dfaLeaf, weightLeaf, dfaMatcherLeaf), false],
    ['the reproducing advisory with a third entry fails', check(unbounded, ...all(), oldLeaf), false],
    ['the reproducing advisory with a duplicated entry fails', check(unbounded, ...all(), parent), false],
    ['the reproducing advisory with an unrelated advisory leaf fails', check(unbounded, ...all(), entry({ advisory: 'GHSA-aaaa-bbbb-cccc' })), false],
    ['the reproducing advisory with a non-bundled node entry fails', check(unbounded, ...all(), entry({ node: 'node_modules/minimatch' })), false],
    ['an expired exception fails', check(unbounded, ...all({ expires_on: '2026-12-29' })), false],
    // `expires_on` is the FIRST invalid UTC day: it is still valid the day
    // before, and it fails closed on the day it names.
    ['the day before the expiry is still accepted', check(unbounded, ...all({ expires_on: '2026-12-31' })), true],
    ['an exception that expires today is refused', check(unbounded, ...all({ expires_on: '2026-12-30' })), false],
    ['an exception is still valid one second before its expiry day starts', checkAt('2027-01-05T23:59:59Z', unbounded, ...all({ expires_on: '2027-01-06' })), true],
    ['an exception fails closed the instant its expiry day starts', checkAt('2027-01-06T00:00:00Z', unbounded, ...all({ expires_on: '2027-01-06' })), false],
    ['an exception fails closed at midday on its expiry day', checkAt('2027-01-06T12:00:00Z', unbounded, ...all({ expires_on: '2027-01-06' })), false],
    ['an exception fails closed at the last second of its expiry day', checkAt('2027-01-06T23:59:59Z', unbounded, ...all({ expires_on: '2027-01-06' })), false],
    ['a hidden exception fails', check(unbounded, ...all({ visibility: 'suppressed' })), false],
    ['an exception window beyond the reviewed bound fails', check(unbounded, ...all({ expires_on: '2027-02-28' })), false],
    ['a malformed expiry fails', check(unbounded, ...all({ expires_on: '' })), false],
    ['a missing review date fails', check(unbounded, ...all({ reviewed_on: undefined })), false],
    ['an entry without remove_when fails', check(unbounded, ...all({ remove_when: '   ' })), false],
    ['an entry without a justification fails', check(unbounded, ...all({ justification: undefined })), false],

    // Retirement: no exception may outlive the defect it covers.
    ['a clean copy with no exception passes', check(clean), true],
    ['a clean copy with the leftover reviewed set fails', check(clean, ...all()), false],
    ['a clean copy with a leftover leaf only fails', check(clean, entry({})), false],
    ['a clean copy with a leftover retired leaf fails', check(clean, oldLeaf), false],
    ['a copy that claims the fixed version yet reproduces fails', check({ ...unbounded, version: '11.0.25' }, ...all()), false],

    // GHSA-3924-r96c-gp9w stays decided on its own terms.
    ['the retired advisory reproducing with its own set passes', check(poisoned, oldLeaf, dfaLeaf, weightLeaf, parent), true],
    ['the retired advisory reproducing without its leaf fails', check(poisoned, dfaLeaf, weightLeaf, parent), false],
    ['the retired advisory reproducing without the version-decided leaves fails', check(poisoned, oldLeaf, parent), false],

    // Both at once: one shared parent covers every leaf, and nothing else does.
    ['both advisories reproducing with every leaf and one parent passes', check(both, oldLeaf, ...all()), true],
    ['both advisories reproducing without the new leaf fails', check(both, oldLeaf, dfaLeaf, weightLeaf, dfaMatcherLeaf, parent), false],

    // GHSA-69rp-mmxg-f33g / GHSA-x3pc-7mcg-p4r2 are decided by the bundled
    // version, and each retires on its own first fixed version.
    ['the version-decided leaves are required while the bundle is in range', check(unbounded, entry({}), parent), false],
    ['a bundle at the DFA-cache fix retires only that leaf', check({ ...unbounded, version: '11.0.23' }, entry({}), dfaMatcherLeaf, parent), true],
    ['a bundle at the DFA-cache fix with its leaf still declared fails', check({ ...unbounded, version: '11.0.23' }, ...all()), false],
    ['a bundle at the cache-weight fix retires only that leaf', check({ ...unbounded, version: '11.0.14' }, entry({}), dfaLeaf, dfaMatcherLeaf, parent), true],
    ['a bundle at the cache-weight fix with its leaf still declared fails', check({ ...unbounded, version: '11.0.14' }, ...all()), false],
    ['a bundle below the cache-weight range is never asked for that leaf', check({ ...unbounded, version: '11.0.6' }, entry({}), dfaLeaf, dfaMatcherLeaf, parent), true],
    ['a bundle below the cache-weight range still refuses its leaf', check({ ...unbounded, version: '11.0.6' }, ...all()), false],
    ['the bundled matcher at its fix retires its own leaf alone', check({ ...unbounded, nonrecursiveGlobMatchVersion: '1.1.11' }, entry({}), dfaLeaf, weightLeaf, parent), true],
    ['the bundled matcher at its fix with its leaf still declared fails', check({ ...unbounded, nonrecursiveGlobMatchVersion: '1.1.11' }, ...all()), false],
    ['a bundled matcher node that is gone retires its own leaf', check({ ...unbounded, nonrecursiveGlobMatchVersion: null }, entry({}), dfaLeaf, weightLeaf, parent), true],
    ['a bundled matcher node that is gone still refuses its leaf', check({ ...unbounded, nonrecursiveGlobMatchVersion: null }, ...all()), false],
    // A non-bundled copy of the second package is never excepted, whatever its
    // version: only the bundled node may be accepted.
    ['a non-bundled matcher copy is never excepted', check(unbounded, ...all(), entry({ advisory: 'GHSA-69rp-mmxg-f33g', package: '@isaacs/nonrecursive-glob-match', node: 'node_modules/@isaacs/nonrecursive-glob-match' })), false],
    // The second package's leaf carries its own expiry decision.
    ['an expired matcher exception fails', check(unbounded, entry({}), dfaLeaf, weightLeaf, entry({ advisory: 'GHSA-69rp-mmxg-f33g', package: '@isaacs/nonrecursive-glob-match', node: BUNDLED_NONRECURSIVE_PATH, expires_on: '2026-12-29' }), parent), false],

    // Ordinary matching and correct merging are asserted in every state.
    ['ordinary case sensitivity is asserted', check({ ...unbounded, ordinaryCaseSensitive: false }, ...all()), false],
    ['ordinary nocase matching is asserted', check({ ...unbounded, ordinaryNocase: false }, ...all()), false],
    ['row merging correctness is asserted', check({ ...unbounded, mergeRowsCorrect: false }, ...all()), false],
  ];

  let failures = 0;
  for (const [label, actual, expected] of cases) {
    if (actual !== expected) {
      console.error(`verify-cdk-bundled-minimatch: self-test FAIL (${label})`);
      failures += 1;
    }
  }
  if (failures > 0) {
    console.error(`verify-cdk-bundled-minimatch: self-test FAIL (${failures} case(s))`);
    return 1;
  }
  console.log(`verify-cdk-bundled-minimatch: self-test PASS (${cases.length} cases)`);
  return 0;
}

function main(argv) {
  if (argv[0] === '--self-test') {
    return selfTest();
  }
  const [appDir, policyArg] = argv;
  if (!appDir) {
    return fail('', 'usage: <app-dir> [visible-policy.json] | --self-test');
  }
  const policyPath = policyArg ?? path.resolve(DEFAULT_POLICY);

  let observation;
  try {
    observation = observeBundledCopy(appDir);
  } catch (error) {
    return fail('', `${error.message}`);
  }

  let policy;
  try {
    policy = JSON.parse(fs.readFileSync(policyPath, 'utf8'));
  } catch (error) {
    return fail('', `cannot read the visible npm audit policy: ${error.message}`);
  }

  const { ok, problems, active, activeVersion } = decide(observation, policy);
  if (!ok) {
    for (const problem of problems) {
      console.error(`verify-cdk-bundled-minimatch: FAIL (${problem})`);
    }
    return 1;
  }

  const expiries = guardEntries(policy)
    .map((entry) => entry.expires_on)
    .filter((value, index, all) => all.indexOf(value) === index)
    .join(', ');
  const reproduced = [
    ...active.map((advisory) => `${advisory.id} (bundled minimatch, observed behaviour)`),
    ...activeVersion.map(
      (advisory) =>
        `${advisory.id} (bundled ${advisory.package} ${observation[advisory.versionField]})`,
    ),
  ];
  const state =
    reproduced.length > 0
      ? `reproducing ${reproduced.join(' + ')}, covered by the ` +
        `reviewed visible exception until ${expiries}`
      : 'no tracked advisory reproduces and no exception is recorded';
  console.log(
    `verify-cdk-bundled-minimatch: PASS (bundled minimatch ${observation.version}; ` +
      `bundled @isaacs/nonrecursive-glob-match ` +
      `${observation.nonrecursiveGlobMatchVersion ?? 'absent'}; ` +
      `ordinary match ok; rows merge correctly; ${state})`,
  );
  return 0;
}

process.exit(main(process.argv.slice(2)));
