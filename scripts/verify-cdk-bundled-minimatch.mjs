#!/usr/bin/env node
// Purpose: hold the aws-cdk-lib bundled minimatch copy to the advisory's own
// behaviour, rather than to a version string a lockfile can claim.
//
// GHSA-3924-r96c-gp9w ("Proto Key Bypasses Cache-Key Weighting in minimatch's
// Shared Matcher Cache") covers 11.0.6 - 11.0.9 and is fixed at 11.0.10. The copy
// that matters here is the one inside the aws-cdk-lib tarball, which npm cannot
// replace: an override cannot reach a bundled dependency, `npm ci` reinstalls the
// bundle, and `npm install` rewrites a hand-patched lock entry back to the bundled
// version. `npm audit` reads the *lockfile*, so a lockfile-only bump reports zero
// findings while `node_modules` still contains the vulnerable copy.
//
// That is the case this check exists to make impossible. It reads the installed
// package, reproduces the advisory's proof against it, and then requires the
// reviewed npm-audit exception to match what it actually observed:
//
//   * defect reproduces  -> exactly the reviewed, unexpired exception pair must
//                           exist, so the exception is bound to a real defect
//   * defect is absent   -> no exception may remain, so it retires itself
//
// Either way a lockfile that disagrees with the tree fails, in one direction or
// the other. Ordinary matching is asserted in both states: an exception may only
// cover the advisory's specific defect, never a broken matcher.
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

const FIXED_VERSION = '11.0.10';
const ADVISORY = 'GHSA-3924-r96c-gp9w';
const PROJECT = 'examples/cdk-multilang';
const BUNDLED_PATH = 'node_modules/aws-cdk-lib/node_modules/minimatch';
const CDK_LIB_PATH = 'node_modules/aws-cdk-lib';

// The two entries npm reports for one bundled copy: the leaf finding and the
// derived parent finding (package = aws-cdk-lib, advisory = the dependency name).
const REQUIRED_ENTRIES = [
  { package: 'minimatch', advisory: ADVISORY, node: BUNDLED_PATH },
  { package: 'aws-cdk-lib', advisory: 'minimatch', node: CDK_LIB_PATH },
];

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

/**
 * Load the installed bundled copy and observe its real behaviour.
 *
 * The advisory's proof: a caller passes options whose `__proto__` is an own key
 * (what JSON.parse produces). `copyOptions` assigns it through the setter instead
 * of defining it, so the cached matcher is re-parented, and `optionsKey` scores
 * that key the same as no options at all — so a later, independent call with the
 * same pattern and no options retrieves the poisoned matcher.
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
  if (typeof minimatch !== 'function') {
    throw new Error(`${BUNDLED_PATH} does not export a minimatch function`);
  }

  const observations = {
    version: String(manifest.version ?? ''),
    // Ordinary matching must work in every state: case sensitivity is the default
    // and `nocase` is the documented opt-out.
    ordinaryCaseSensitive: minimatch('FOO.txt', 'foo.txt') === false,
    ordinaryNocase: minimatch('FOO.txt', 'foo.txt', { nocase: true }) === true,
    poisoned: false,
  };

  // The pattern string is shared between the poisoned call and the independent
  // one, because the cache is keyed by it. The smuggled options are exactly the
  // shape the advisory uses.
  const pattern = 'foo-....txt';
  const smuggled = JSON.parse('{"__proto__":{"nocase":true}}');
  minimatch('FOO-....TXT', pattern, smuggled);
  observations.poisoned = minimatch('FOO-....TXT', pattern) === true;

  return observations;
}

function exceptionEntries(policy) {
  const findings = Array.isArray(policy?.findings) ? policy.findings : [];
  return findings.filter(
    (finding) =>
      finding &&
      typeof finding === 'object' &&
      finding.project === PROJECT &&
      (finding.advisory === ADVISORY ||
        finding.advisory === 'minimatch' ||
        finding.package === 'minimatch' ||
        finding.package === 'aws-cdk-lib'),
  );
}

/**
 * Decide from an observation and the reviewed policy, without touching the tree.
 *
 * Split out so `--self-test` can prove each outcome fires; the real run only ever
 * supplies the observation read from the installed copy.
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

  const present = exceptionEntries(policy);
  const key = (entry) => [entry.project, entry.package, entry.advisory, entry.node].join('|');
  const required = REQUIRED_ENTRIES.map((entry) => key({ project: PROJECT, ...entry }));
  const found = new Set(present.map(key));

  if (observation.poisoned) {
    // The defect reproduces, so the copy is vulnerable whatever a lockfile says.
    for (const wanted of required) {
      if (!found.has(wanted)) {
        problems.push(
          `${tag}the advisory reproduces but the reviewed exception is missing entry ${wanted}`,
        );
      }
    }
    for (const entry of present) {
      const expires = typeof entry.expires_on === 'string' ? entry.expires_on : '';
      if (!/^\d{4}-\d{2}-\d{2}$/.test(expires)) {
        problems.push(`${tag}exception entry ${key(entry)} has no reviewable expiry`);
      } else if (expires < today) {
        problems.push(`${tag}exception entry ${key(entry)} expired on ${expires}`);
      }
      if (entry.visibility !== 'visible') {
        problems.push(`${tag}exception entry ${key(entry)} must stay visible, not suppressed`);
      }
    }
    if (versionAtLeast(observation.version, FIXED_VERSION)) {
      problems.push(
        `${tag}reports ${FIXED_VERSION} or newer yet still poisons the shared cache: ` +
          'the recorded version and the installed code disagree',
      );
    }
  } else if (present.length > 0) {
    // The defect is gone, so the exception that covered it must retire.
    for (const entry of present) {
      problems.push(`${tag}still excepted (${key(entry)}) although the defect no longer reproduces`);
    }
  }

  return { ok: problems.length === 0, problems };
}

function selfTest() {
  const validPolicy = {
    findings: REQUIRED_ENTRIES.map((entry) => ({
      project: PROJECT,
      ...entry,
      visibility: 'visible',
      status: 'upstream-bundled-pending-fix',
      expires_on: '2099-01-01',
    })),
  };
  const poisoned = {
    version: '11.0.9',
    ordinaryCaseSensitive: true,
    ordinaryNocase: true,
    poisoned: true,
  };
  const clean = { ...poisoned, version: FIXED_VERSION, poisoned: false };

  const cases = [
    ['a reproduced defect with the reviewed exception passes', decide(poisoned, validPolicy).ok, true],
    ['ordinary matching is asserted alongside', decide({ ...poisoned, ordinaryNocase: false }, validPolicy).ok, false],
    ['a reproduced defect with no exception fails', decide(poisoned, { findings: [] }).ok, false],
    [
      'a reproduced defect with an expired exception fails',
      decide(poisoned, {
        findings: validPolicy.findings.map((entry) => ({ ...entry, expires_on: '2000-01-01' })),
      }).ok,
      false,
    ],
    [
      'a reproduced defect with a hidden exception fails',
      decide(poisoned, {
        findings: validPolicy.findings.map((entry) => ({ ...entry, visibility: 'suppressed' })),
      }).ok,
      false,
    ],
    ['a clean copy with no exception passes', decide(clean, { findings: [] }).ok, true],
    ['a clean copy that is still excepted fails', decide(clean, validPolicy).ok, false],
    [
      'a claim of the fixed version that still poisons fails',
      decide({ ...poisoned, version: FIXED_VERSION }, validPolicy).ok,
      false,
    ],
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
  const [appDir, policyPath] = argv;
  if (!appDir || !policyPath) {
    return fail('', 'usage: <app-dir> <visible-policy.json> | --self-test');
  }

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

  const { ok, problems } = decide(observation, policy);
  if (!ok) {
    for (const problem of problems) {
      console.error(`verify-cdk-bundled-minimatch: FAIL (${problem})`);
    }
    return 1;
  }

  const state = observation.poisoned
    ? `the advisory reproduces and the reviewed exception covers it (expires ${exceptionEntries(policy)
        .map((entry) => entry.expires_on)
        .join(', ')})`
    : 'the advisory does not reproduce and no exception is recorded';
  console.log(
    `verify-cdk-bundled-minimatch: PASS (bundled minimatch ${observation.version}; ` +
      `ordinary match ok; ${state})`,
  );
  return 0;
}

process.exit(main(process.argv.slice(2)));
