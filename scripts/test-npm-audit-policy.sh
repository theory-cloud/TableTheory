#!/usr/bin/env bash
set -euo pipefail

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

finding="NPM-AUDIT:examples/cdk-multilang:brace-expansion:GHSA-jxxr-4gwj-5jf2:node_modules/aws-cdk-lib/node_modules/brace-expansion"
checker="scripts/check-npm-audit-allowlist.mjs"

# Keep negative policy assertions deterministic when the SEC-2 CI job enables
# reviewed visible findings for the real scanner path.
unset NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS

cat >"${tmpdir}/audit.json" <<'JSON'
{
  "auditReportVersion": 2,
  "vulnerabilities": {
    "brace-expansion": {
      "name": "brace-expansion",
      "severity": "moderate",
      "via": [
        {
          "source": 1234567,
          "name": "brace-expansion",
          "dependency": "brace-expansion",
          "title": "brace-expansion: Large numeric range defeats documented max DoS protection",
          "url": "https://github.com/advisories/GHSA-jxxr-4gwj-5jf2"
        }
      ],
      "effects": [],
      "range": "5.0.2 - 5.0.5",
      "nodes": [
        "node_modules/aws-cdk-lib/node_modules/brace-expansion"
      ],
      "fixAvailable": true
    }
  }
}
JSON

cat >"${tmpdir}/visible.json" <<'JSON'
{
  "findings": [
    {
      "project": "examples/cdk-multilang",
      "package": "brace-expansion",
      "advisory": "GHSA-jxxr-4gwj-5jf2",
      "node": "node_modules/aws-cdk-lib/node_modules/brace-expansion",
      "visibility": "visible",
      "status": "upstream-bundled-pending-fix",
      "reviewed_on": "2026-06-18",
      "expires_on": "2099-12-31",
      "remove_when": "Remove when aws-cdk-lib bundles a fixed brace-expansion.",
      "justification": "Synthetic test fixture for visible npm audit policy handling."
    }
  ]
}
JSON

cp "${tmpdir}/visible.json" "${tmpdir}/expired-visible.json"
node - "${tmpdir}/expired-visible.json" <<'NODE'
const fs = require('node:fs');
const path = process.argv[2];
const policy = JSON.parse(fs.readFileSync(path, 'utf8'));
policy.findings[0].expires_on = '2000-01-01';
fs.writeFileSync(path, `${JSON.stringify(policy, null, 2)}\n`);
NODE

: >"${tmpdir}/empty-allowlist.txt"

expect_success_contains() {
  local expected="$1"
  shift

  local output
  if ! output="$("$@" 2>&1)"; then
    printf '%s\n' "${output}"
    echo "npm-audit-policy-test: expected command to succeed"
    exit 1
  fi
  if ! grep -Fq "${expected}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "npm-audit-policy-test: expected output to contain: ${expected}"
    exit 1
  fi
}

expect_failure_contains() {
  local expected="$1"
  shift

  local output
  if output="$("$@" 2>&1)"; then
    printf '%s\n' "${output}"
    echo "npm-audit-policy-test: expected command to fail"
    exit 1
  fi
  if ! grep -Fq "${expected}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "npm-audit-policy-test: expected failure output to contain: ${expected}"
    exit 1
  fi
}

expect_failure_contains \
  "visible unallowlisted finding(s)" \
  node "${checker}" "${tmpdir}/audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang "${tmpdir}/visible.json"

expect_success_contains \
  "visible unallowlisted finding(s)" \
  env NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS=true node "${checker}" "${tmpdir}/audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang "${tmpdir}/visible.json"

expect_failure_contains \
  "expires_on 2000-01-01 is expired" \
  env NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS=true node "${checker}" "${tmpdir}/audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang "${tmpdir}/expired-visible.json"

expect_failure_contains \
  "unallowlisted finding(s)" \
  node "${checker}" "${tmpdir}/audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang

printf '%s\n' "${finding}" >"${tmpdir}/allowlist.txt"
expect_success_contains \
  "allowlisted finding(s)" \
  node "${checker}" "${tmpdir}/audit.json" "${tmpdir}/allowlist.txt" examples/cdk-multilang

expect_failure_contains \
  "visible finding(s) cannot also be in the suppression allowlist" \
  node "${checker}" "${tmpdir}/audit.json" "${tmpdir}/allowlist.txt" examples/cdk-multilang "${tmpdir}/visible.json"

if grep -Fxq "${finding}" gov-infra/planning/theorydb-supply-chain-allowlist.txt; then
  echo "npm-audit-policy-test: THE-1757 brace-expansion finding must not be in the suppression allowlist"
  exit 1
fi

# Checker transport-failure negatives: a truncated report, a registry failure
# object, and an empty-but-parseable report must each fail closed instead of
# being read as "no findings".
cat >"${tmpdir}/malformed-audit.json" <<'JSON'
{ "auditReportVersion": 2, "vulnerabilities":
JSON
expect_failure_contains \
  "invalid JSON report" \
  node "${checker}" "${tmpdir}/malformed-audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang

cat >"${tmpdir}/transport-failure.json" <<'JSON'
{
  "error": {
    "code": "EAI_AGAIN",
    "summary": "request to https://registry.npmjs.org/-/npm/v1/security/audits/quick failed, reason: getaddrinfo EAI_AGAIN registry.npmjs.org"
  }
}
JSON
expect_failure_contains \
  "invalid audit report" \
  node "${checker}" "${tmpdir}/transport-failure.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang

cat >"${tmpdir}/empty-report.json" <<'JSON'
{ "auditReportVersion": 2, "vulnerabilities": {} }
JSON
expect_failure_contains \
  "reported no vulnerability findings" \
  node "${checker}" "${tmpdir}/empty-report.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang

# Positive fixed-graph guard for the retired AWS-bundled brace-expansion exception.
# examples/cdk-multilang now pins aws-cdk-lib 2.278.0, which bundles brace-expansion
# 5.0.13 (the fixed version for GHSA-q2hr-2g5m-vwhr / qhr7-859c-m2p7 / 6j4f-fj2g-mc7p).
# This guard keeps that state honest: it asserts the actual bundled graph, proves the
# bundled minimatch still accepts the bundled brace-expansion, refuses any vulnerable
# brace-expansion anywhere in the lockfile, and refuses any residual visible policy
# entry referencing the retired exception. It fails closed on every malformed input.
# It replaces the earlier pinned-vulnerable (5.0.9) coherence anchor: that anchor only
# existed to keep the retired exception honest while aws-cdk-lib was still vulnerable.
cat >"${tmpdir}/verify-bundled-brace-graph.mjs" <<'NODE'
import fs from 'node:fs';

const [lockPath, policyPath, label] = process.argv.slice(2);
if (!lockPath || !policyPath) {
  console.error('verify-bundled-brace-graph: usage: <lockfile> <policy> [label]');
  process.exit(2);
}
const tag = label ? `${label}: ` : '';

function fail(message) {
  console.error(`verify-bundled-brace-graph: ${tag}${message}`);
  process.exit(1);
}

function versionAtLeast(actual, minimum) {
  if (typeof actual !== 'string') return false;
  const actualParts = actual.split('.').map((part) => Number(part));
  const minimumParts = minimum.split('.').map((part) => Number(part));
  if (actualParts.length !== 3 || minimumParts.length !== 3 || actualParts.some(Number.isNaN)) {
    return false;
  }
  for (let i = 0; i < 3; i += 1) {
    if (actualParts[i] > minimumParts[i]) return true;
    if (actualParts[i] < minimumParts[i]) return false;
  }
  return true;
}

// Minimal declared-range check (no external semver dependency). Supports exactly
// five shapes npm writes into a bundled graph: caret ^X.Y.Z, tilde ~X.Y.Z,
// >=X.Y.Z, strict >X.Y.Z, and a bare exact X.Y.Z (string equality). Every other
// shape (including `<=`/`<`, `=`, compound, hyphen, `||`, or `*` ranges) fails
// closed instead of silently passing.
function satisfiesRange(actual, range) {
  if (typeof actual !== 'string' || typeof range !== 'string') return false;
  const trimmed = range.trim();

  const caret = trimmed.match(/^\^(\d+)\.(\d+)\.(\d+)$/);
  if (caret) {
    const [major, minor, patch] = caret.slice(1).map(Number);
    if (!versionAtLeast(actual, `${major}.${minor}.${patch}`)) return false;
    if (major > 0) return !versionAtLeast(actual, `${major + 1}.0.0`);
    if (minor > 0) return !versionAtLeast(actual, `0.${minor + 1}.0`);
    return !versionAtLeast(actual, `0.0.${patch + 1}`);
  }

  const tilde = trimmed.match(/^~(\d+)\.(\d+)\.(\d+)$/);
  if (tilde) {
    const [major, minor, patch] = tilde.slice(1).map(Number);
    if (!versionAtLeast(actual, `${major}.${minor}.${patch}`)) return false;
    return !versionAtLeast(actual, `${major}.${minor + 1}.0`);
  }

  if (/^\d+\.\d+\.\d+$/.test(trimmed)) return actual === trimmed;

  const comparator = trimmed.match(/^(>=|>)\s*(\d+\.\d+\.\d+)$/);
  if (comparator) {
    const [, operator, floor] = comparator;
    if (!versionAtLeast(actual, floor)) return false;
    if (operator === '>') return !versionAtLeast(floor, actual);
    return true;
  }

  fail(`unsupported declared range "${range}"`);
}

function readJson(path, description) {
  let raw;
  try {
    raw = fs.readFileSync(path, 'utf8');
  } catch (err) {
    fail(`${description} not readable: ${err instanceof Error ? err.message : String(err)}`);
  }
  try {
    return JSON.parse(raw);
  } catch (err) {
    fail(`${description} is not valid JSON: ${err instanceof Error ? err.message : String(err)}`);
  }
}

const lock = readJson(lockPath, 'lockfile');
const policy = readJson(policyPath, 'visible policy');

const packages = lock && typeof lock === 'object' && !Array.isArray(lock) ? lock.packages : null;
if (!packages || typeof packages !== 'object' || Array.isArray(packages)) {
  fail('lockfile has no packages map');
}

const CDK_LIB_PATH = 'node_modules/aws-cdk-lib';
const BRACE_PATH = 'node_modules/aws-cdk-lib/node_modules/brace-expansion';
const MINIMATCH_PATH = 'node_modules/aws-cdk-lib/node_modules/minimatch';
const CDK_LIB_FLOOR = '2.275.0';
const BRACE_FLOOR = '5.0.12';
const RETIRED_ADVISORIES = ['GHSA-q2hr-2g5m-vwhr', 'GHSA-qhr7-859c-m2p7', 'GHSA-6j4f-fj2g-mc7p'];

if (!BRACE_PATH.startsWith(`${CDK_LIB_PATH}/node_modules/`)) fail('internal: unexpected bundled brace path');
if (!MINIMATCH_PATH.startsWith(`${CDK_LIB_PATH}/node_modules/`)) fail('internal: unexpected bundled minimatch path');

function requireEntry(path) {
  const entry = packages[path];
  if (!entry || typeof entry !== 'object' || Array.isArray(entry)) {
    fail(`required lock entry ${path} is missing`);
  }
  return entry;
}

const cdkLib = requireEntry(CDK_LIB_PATH);
if (!versionAtLeast(cdkLib.version, CDK_LIB_FLOOR)) {
  fail(`aws-cdk-lib lock entry must be >= ${CDK_LIB_FLOOR}, got ${cdkLib.version ?? 'missing'}`);
}
if (typeof cdkLib.resolved !== 'string' || cdkLib.resolved.trim() === '') {
  fail('aws-cdk-lib lock entry is missing resolved');
}
if (typeof cdkLib.integrity !== 'string' || !/^sha512-/.test(cdkLib.integrity)) {
  fail('aws-cdk-lib lock entry is missing sha512 integrity');
}

const brace = requireEntry(BRACE_PATH);
if (brace.inBundle !== true) {
  fail(`${BRACE_PATH} must be inBundle:true`);
}
if (!versionAtLeast(brace.version, BRACE_FLOOR)) {
  fail(`bundled brace-expansion must be >= ${BRACE_FLOOR}, got ${brace.version ?? 'missing'}`);
}

const minimatch = requireEntry(MINIMATCH_PATH);
if (minimatch.inBundle !== true) {
  fail(`${MINIMATCH_PATH} must be inBundle:true`);
}
const declaredRange = minimatch.dependencies?.['brace-expansion'];
if (typeof declaredRange !== 'string' || declaredRange.trim() === '') {
  fail('bundled minimatch must declare a brace-expansion range');
}
if (!satisfiesRange(brace.version, declaredRange)) {
  fail(`bundled brace-expansion ${brace.version} does not satisfy bundled minimatch range ${declaredRange}`);
}

// No vulnerable brace-expansion may exist anywhere in the lockfile.
for (const [path, entry] of Object.entries(packages)) {
  if (!/(^|\/)brace-expansion$/.test(path)) continue;
  if (!versionAtLeast(entry?.version, BRACE_FLOOR)) {
    fail(`vulnerable brace-expansion ${entry?.version ?? 'missing'} at ${path}`);
  }
}

// Zero residual visible policy entries may reference the retired exception.
const findings = Array.isArray(policy?.findings) ? policy.findings : null;
if (!findings) {
  fail('visible policy is missing a findings array');
}
const residual = findings.filter((finding) => {
  if (!finding || typeof finding !== 'object' || Array.isArray(finding)) return false;
  const node = typeof finding.node === 'string' ? finding.node : '';
  const referencesBundledNode = node.includes('aws-cdk-lib/node_modules/brace-expansion');
  const isRetiredAdvisory = RETIRED_ADVISORIES.includes(finding.advisory);
  const isExampleBraceExpansion =
    finding.project === 'examples/cdk-multilang' && finding.package === 'brace-expansion';
  return referencesBundledNode || isRetiredAdvisory || isExampleBraceExpansion;
});
if (residual.length > 0) {
  fail(`${residual.length} residual visible policy entry(ies) still reference the retired examples/cdk-multilang brace-expansion exception`);
}

console.log(
  `verify-bundled-brace-graph: ${tag}PASS (aws-cdk-lib ${cdkLib.version}, bundled brace-expansion ${brace.version} via bundled minimatch ${minimatch.version} ${declaredRange})`,
);
NODE

cat >"${tmpdir}/make-bundled-brace-fixtures.mjs" <<'NODE'
import fs from 'node:fs';

const [, , lockPath, policyPath, outDir] = process.argv;
const lock = JSON.parse(fs.readFileSync(lockPath, 'utf8'));
const policy = JSON.parse(fs.readFileSync(policyPath, 'utf8'));
const clone = (value) => JSON.parse(JSON.stringify(value));

const CDK_LIB_PATH = 'node_modules/aws-cdk-lib';
const BRACE_PATH = 'node_modules/aws-cdk-lib/node_modules/brace-expansion';
const MINIMATCH_PATH = 'node_modules/aws-cdk-lib/node_modules/minimatch';

function writeJson(name, value) {
  fs.writeFileSync(`${outDir}/${name}`, `${JSON.stringify(value, null, 2)}\n`);
}

function visibleEntry(overrides) {
  return {
    project: 'examples/cdk-multilang',
    package: 'brace-expansion',
    advisory: 'GHSA-q2hr-2g5m-vwhr',
    node: BRACE_PATH,
    visibility: 'visible',
    status: 'upstream-bundled-pending-fix',
    reviewed_on: '2026-10-03',
    expires_on: '2099-12-31',
    remove_when: 'Remove when aws-cdk-lib bundles brace-expansion >= 5.0.12.',
    justification: 'Synthetic negative-control fixture for the bundled brace-expansion guard.',
    ...overrides,
  };
}

{
  const mutated = clone(lock);
  mutated.packages[BRACE_PATH].version = '5.0.9';
  writeJson('lock-old-5.0.9.json', mutated);
}
{
  const mutated = clone(lock);
  delete mutated.packages[BRACE_PATH];
  writeJson('lock-missing-brace.json', mutated);
}
{
  const mutated = clone(lock);
  delete mutated.packages[CDK_LIB_PATH];
  writeJson('lock-missing-cdk.json', mutated);
}
{
  const mutated = clone(lock);
  delete mutated.packages[CDK_LIB_PATH].integrity;
  writeJson('lock-no-integrity.json', mutated);
}
{
  const mutated = clone(lock);
  delete mutated.packages[CDK_LIB_PATH].resolved;
  writeJson('lock-no-resolved.json', mutated);
}
{
  const mutated = clone(lock);
  delete mutated.packages[MINIMATCH_PATH].inBundle;
  writeJson('lock-minimatch-not-bundled.json', mutated);
}
{
  const mutated = clone(lock);
  delete mutated.packages[BRACE_PATH].inBundle;
  writeJson('lock-brace-not-bundled.json', mutated);
}
{
  const mutated = clone(lock);
  mutated.packages[MINIMATCH_PATH].dependencies['brace-expansion'] = '^6.0.0';
  writeJson('lock-range-mismatch.json', mutated);
}
{
  const mutated = clone(lock);
  mutated.packages[MINIMATCH_PATH].dependencies['brace-expansion'] = '5.0.11';
  writeJson('lock-exact-pin-higher-actual.json', mutated);
}
{
  const mutated = clone(lock);
  // Pin the actual version so the strict-greater regression does not depend on
  // the bundled brace-expansion the current aws-cdk-lib release happens to ship.
  mutated.packages[BRACE_PATH].version = '5.0.12';
  mutated.packages[MINIMATCH_PATH].dependencies['brace-expansion'] = '>5.0.12';
  writeJson('lock-strict-gt-equal-actual.json', mutated);
}
{
  const mutated = clone(lock);
  mutated.packages['node_modules/brace-expansion'] = { version: '5.0.9', license: 'MIT' };
  writeJson('lock-root-vuln.json', mutated);
}
fs.writeFileSync(`${outDir}/lock-malformed.json`, '{\n  "packages": {\n');

writeJson('policy-bundled-entry.json', { ...policy, findings: [visibleEntry({})] });
writeJson('policy-wrong-package.json', {
  ...policy,
  findings: [
    visibleEntry({ package: 'minimatch', advisory: 'GHSA-qhr7-859c-m2p7', node: MINIMATCH_PATH }),
  ],
});
writeJson('policy-wrong-node.json', {
  ...policy,
  findings: [visibleEntry({ advisory: 'GHSA-aaaa-bbbb-cccc', node: 'node_modules/brace-expansion' })],
});
fs.writeFileSync(`${outDir}/policy-malformed.json`, '{ "findings": [ }\n');
NODE

graph_lock="examples/cdk-multilang/package-lock.json"
graph_policy="gov-infra/planning/theorydb-visible-npm-audit-findings.json"
graph_checker="${tmpdir}/verify-bundled-brace-graph.mjs"

# Positive: the committed fixed graph must satisfy the guard.
expect_success_contains \
  "verify-bundled-brace-graph: committed: PASS" \
  node "${graph_checker}" "${graph_lock}" "${graph_policy}" committed

node "${tmpdir}/make-bundled-brace-fixtures.mjs" "${graph_lock}" "${graph_policy}" "${tmpdir}"

# Negative: the guard must fail closed on every drift and malformed input.
expect_failure_contains \
  "bundled brace-expansion must be >= 5.0.12" \
  node "${graph_checker}" "${tmpdir}/lock-old-5.0.9.json" "${graph_policy}" negative
expect_failure_contains \
  "required lock entry node_modules/aws-cdk-lib/node_modules/brace-expansion is missing" \
  node "${graph_checker}" "${tmpdir}/lock-missing-brace.json" "${graph_policy}" negative
expect_failure_contains \
  "required lock entry node_modules/aws-cdk-lib is missing" \
  node "${graph_checker}" "${tmpdir}/lock-missing-cdk.json" "${graph_policy}" negative
expect_failure_contains \
  "aws-cdk-lib lock entry is missing sha512 integrity" \
  node "${graph_checker}" "${tmpdir}/lock-no-integrity.json" "${graph_policy}" negative
expect_failure_contains \
  "aws-cdk-lib lock entry is missing resolved" \
  node "${graph_checker}" "${tmpdir}/lock-no-resolved.json" "${graph_policy}" negative
expect_failure_contains \
  "node_modules/aws-cdk-lib/node_modules/minimatch must be inBundle:true" \
  node "${graph_checker}" "${tmpdir}/lock-minimatch-not-bundled.json" "${graph_policy}" negative
expect_failure_contains \
  "node_modules/aws-cdk-lib/node_modules/brace-expansion must be inBundle:true" \
  node "${graph_checker}" "${tmpdir}/lock-brace-not-bundled.json" "${graph_policy}" negative
expect_failure_contains \
  "does not satisfy bundled minimatch range ^6.0.0" \
  node "${graph_checker}" "${tmpdir}/lock-range-mismatch.json" "${graph_policy}" negative
# Exact-pin regression (ADV678-F1): a declared exact version must be honored as
# equality, so a higher actual version is rejected instead of silently accepted.
expect_failure_contains \
  "does not satisfy bundled minimatch range 5.0.11" \
  node "${graph_checker}" "${tmpdir}/lock-exact-pin-higher-actual.json" "${graph_policy}" negative
# Strict-greater regression (ADV678-F1): ">" must reject an actual version that
# only equals the declared floor rather than collapsing into ">=".
expect_failure_contains \
  "does not satisfy bundled minimatch range >5.0.12" \
  node "${graph_checker}" "${tmpdir}/lock-strict-gt-equal-actual.json" "${graph_policy}" negative
expect_failure_contains \
  "vulnerable brace-expansion 5.0.9 at node_modules/brace-expansion" \
  node "${graph_checker}" "${tmpdir}/lock-root-vuln.json" "${graph_policy}" negative
expect_failure_contains \
  "lockfile is not valid JSON" \
  node "${graph_checker}" "${tmpdir}/lock-malformed.json" "${graph_policy}" negative
expect_failure_contains \
  "residual visible policy entry" \
  node "${graph_checker}" "${graph_lock}" "${tmpdir}/policy-bundled-entry.json" negative
expect_failure_contains \
  "residual visible policy entry" \
  node "${graph_checker}" "${graph_lock}" "${tmpdir}/policy-wrong-package.json" negative
expect_failure_contains \
  "residual visible policy entry" \
  node "${graph_checker}" "${graph_lock}" "${tmpdir}/policy-wrong-node.json" negative
expect_failure_contains \
  "visible policy is not valid JSON" \
  node "${graph_checker}" "${graph_lock}" "${tmpdir}/policy-malformed.json" negative

# Fixed-graph guard for the AWS-bundled minimatch state.
# examples/cdk-multilang pins aws-cdk-lib 2.278.0, which bundles minimatch
# 11.0.9. The GHSA-g3hv-75wg-m249 exception is retired (fixed at 11.0.1), but
# GHSA-3924-r96c-gp9w covers 11.0.6 - 11.0.9, so the bundled copy needs one
# reviewed, expiring visible exception until AWS publishes a bundle at 11.0.10.
#
# Two constants, deliberately unequal, because they are two different contracts:
# the dev-tooling copies are ours to pin exactly, so `ts` must resolve minimatch
# at exactly TS_MINIMATCH_PIN; the bundled/runner copies are lower-bounded by the
# oldest version that is safe from the retired advisories, BUNDLED_MINIMATCH_FLOOR.
# Collapsing them would either accept a dev-tooling copy that is known vulnerable
# or fail an upstream bundle that is already fixed.
#
# This guard asserts the graph directly and fails closed on every drift: a
# vulnerable bundled or root copy, a missing CDK entry/integrity, a bundle that
# is not inBundle, an old ts override or lock, a vulnerable runners lock, a
# visible-policy entry outside the authorized pair, a missing or expired
# exception, an exception that outlived the bundle it covers, and malformed
# inputs.
cat >"${tmpdir}/verify-fixed-minimatch-graph.mjs" <<'NODE'
import fs from 'node:fs';

const [cdkLockPath, policyPath, tsLockPath, tsManifestPath, runnersLockPath, label] =
  process.argv.slice(2);
if (!cdkLockPath || !policyPath || !tsLockPath || !tsManifestPath || !runnersLockPath) {
  console.error(
    'verify-fixed-minimatch-graph: usage: <cdk-lock> <policy> <ts-lock> <ts-manifest> <runners-lock> [label]',
  );
  process.exit(2);
}
const tag = label ? `${label}: ` : '';

const CDK_LIB_PATH = 'node_modules/aws-cdk-lib';
const BUNDLED_PATH = 'node_modules/aws-cdk-lib/node_modules/minimatch';
const CDK_LIB_FLOOR = '2.278.0';
// Dev-tooling copies are exact: we own every copy the eslint toolchain resolves.
const TS_MINIMATCH_PIN = '11.0.10';
// Bundled and contract-test runner copies are lower-bounded: they are safe from
// the retired advisories at 11.0.1 and newer, and we do not own what AWS ships.
const BUNDLED_MINIMATCH_FLOOR = '11.0.1';
const PROJECT = 'examples/cdk-multilang';
const ADVISORY = 'GHSA-g3hv-75wg-m249';
const VISIBLE_ADVISORY = 'GHSA-3924-r96c-gp9w';
const VISIBLE_EXPIRY = '2026-12-14';
const VISIBLE_STATUS = 'upstream-bundled-pending-fix';

function fail(message) {
  console.error(`verify-fixed-minimatch-graph: ${tag}${message}`);
  process.exit(1);
}

function versionAtLeast(actual, minimum) {
  if (typeof actual !== 'string') return false;
  const actualParts = actual.split('.').map((part) => Number(part));
  const minimumParts = minimum.split('.').map((part) => Number(part));
  if (actualParts.length !== 3 || minimumParts.length !== 3 || actualParts.some(Number.isNaN)) {
    return false;
  }
  for (let i = 0; i < 3; i += 1) {
    if (actualParts[i] > minimumParts[i]) return true;
    if (actualParts[i] < minimumParts[i]) return false;
  }
  return true;
}

function readJson(path, description) {
  let raw;
  try {
    raw = fs.readFileSync(path, 'utf8');
  } catch (err) {
    fail(`${description} not readable: ${err instanceof Error ? err.message : String(err)}`);
  }
  try {
    return JSON.parse(raw);
  } catch (err) {
    fail(`${description} is not valid JSON: ${err instanceof Error ? err.message : String(err)}`);
  }
}

function requirePackages(lock, description) {
  const packages = lock && typeof lock === 'object' && !Array.isArray(lock) ? lock.packages : null;
  if (!packages || typeof packages !== 'object' || Array.isArray(packages)) {
    fail(`${description} has no packages map`);
  }
  return packages;
}

function minimatchEntries(packages) {
  return Object.entries(packages).filter(([path]) => /(^|\/)minimatch$/.test(path));
}

// 1. Dev tooling surfaces are fixed by upgrade, never by exception.
const tsManifest = readJson(tsManifestPath, 'ts manifest');
const tsOverride = tsManifest?.overrides?.minimatch;
if (tsOverride !== TS_MINIMATCH_PIN) {
  fail(`ts/package.json must override minimatch to exactly ${TS_MINIMATCH_PIN}, got ${String(tsOverride)}`);
}

const tsPackages = requirePackages(readJson(tsLockPath, 'ts lockfile'), 'ts lockfile');
const tsMinimatch = minimatchEntries(tsPackages);
if (tsMinimatch.length === 0) {
  fail('ts lockfile must resolve minimatch through the eslint toolchain');
}
for (const [path, entry] of tsMinimatch) {
  if (entry?.version !== TS_MINIMATCH_PIN) {
    fail(
      `ts lockfile minimatch at ${path} must be exactly ${TS_MINIMATCH_PIN}, got ${entry?.version ?? 'missing'}`,
    );
  }
}

const runnersPackages = requirePackages(
  readJson(runnersLockPath, 'contract-tests runners lockfile'),
  'contract-tests runners lockfile',
);
for (const [path, entry] of minimatchEntries(runnersPackages)) {
  if (!versionAtLeast(entry?.version, BUNDLED_MINIMATCH_FLOOR)) {
    fail(`vulnerable contract-tests runners minimatch ${entry?.version ?? 'missing'} at ${path}`);
  }
}

// 2. The aws-cdk-lib bundled copy must be the fixed bundle.
const cdkPackages = requirePackages(readJson(cdkLockPath, 'cdk lockfile'), 'cdk lockfile');
const cdkLib = cdkPackages[CDK_LIB_PATH];
if (!cdkLib || typeof cdkLib !== 'object' || Array.isArray(cdkLib)) {
  fail(`required lock entry ${CDK_LIB_PATH} is missing`);
}
if (!versionAtLeast(cdkLib.version, CDK_LIB_FLOOR)) {
  fail(`aws-cdk-lib lock entry must be >= ${CDK_LIB_FLOOR}, got ${cdkLib.version ?? 'missing'}`);
}
if (typeof cdkLib.resolved !== 'string' || cdkLib.resolved.trim() === '') {
  fail('aws-cdk-lib lock entry is missing resolved');
}
if (typeof cdkLib.integrity !== 'string' || !/^sha512-/.test(cdkLib.integrity)) {
  fail('aws-cdk-lib lock entry is missing sha512 integrity');
}

const bundled = cdkPackages[BUNDLED_PATH];
if (!bundled || typeof bundled !== 'object' || Array.isArray(bundled)) {
  fail(`required lock entry ${BUNDLED_PATH} is missing`);
}
if (bundled.inBundle !== true) {
  fail(`${BUNDLED_PATH} must be inBundle:true`);
}
if (!versionAtLeast(bundled.version, BUNDLED_MINIMATCH_FLOOR)) {
  fail(`bundled minimatch must be >= ${BUNDLED_MINIMATCH_FLOOR}, got ${bundled.version ?? 'missing'}`);
}
for (const [path, entry] of minimatchEntries(cdkPackages)) {
  if (path === BUNDLED_PATH) continue;
  if (!versionAtLeast(entry?.version, BUNDLED_MINIMATCH_FLOOR)) {
    fail(`vulnerable non-bundled minimatch ${entry?.version ?? 'missing'} at ${path}`);
  }
}

// 3. The visible policy must be exactly the reviewed, expiring exception set.
const policy = readJson(policyPath, 'visible policy');
const findings = Array.isArray(policy?.findings) ? policy.findings : null;
if (!findings) {
  fail('visible policy is missing a findings array');
}

// The authorized exception is one bundled minimatch copy, which npm reports as
// a leaf finding and as its derived aws-cdk-lib parent entry. Those two entries,
// and nothing else, may be visible.
const AUTHORIZED_VISIBLE_ENTRIES = [
  { package: 'minimatch', advisory: VISIBLE_ADVISORY, node: BUNDLED_PATH },
  { package: 'aws-cdk-lib', advisory: 'minimatch', node: CDK_LIB_PATH },
];
const entryKey = (finding) =>
  [finding.project, finding.package, finding.advisory, finding.node].join('|');
const authorizedKeys = new Set(
  AUTHORIZED_VISIBLE_ENTRIES.map((entry) => entryKey({ project: PROJECT, ...entry })),
);

function requireField(finding, index, field) {
  const value = finding?.[field];
  if (typeof value !== 'string' || value.trim() === '') {
    fail(`visible policy findings[${index}].${field} must be a non-empty string`);
  }
  return value.trim();
}

// A retired exception must stay retired no matter how the policy is shaped, so
// this check runs before the count and exact-set checks below.
for (const [index, finding] of findings.entries()) {
  if (!finding || typeof finding !== 'object' || Array.isArray(finding)) {
    fail(`visible policy findings[${index}] is not an object`);
  }
  const node = typeof finding.node === 'string' ? finding.node : '';
  if (
    finding.advisory === ADVISORY ||
    (finding.project === PROJECT &&
      (finding.package === 'brace-expansion' ||
        node.includes('aws-cdk-lib/node_modules/brace-expansion')))
  ) {
    fail(
      `residual visible policy entry(ies) still reference the retired ${PROJECT} ${ADVISORY} exception`,
    );
  }
}

// An exception may not outlive the bundle it covers. While AWS still ships a
// vulnerable bundled copy the policy must declare exactly the authorized pair;
// once the bundle reaches the fixed version the policy must declare nothing, so
// the removal condition is enforced rather than left to the expiry date alone.
const bundleIsFixed = versionAtLeast(bundled.version, TS_MINIMATCH_PIN);
const requiredEntries = bundleIsFixed ? [] : AUTHORIZED_VISIBLE_ENTRIES;
if (findings.length !== requiredEntries.length) {
  fail(
    bundleIsFixed
      ? `bundled minimatch ${bundled.version} is at or above the fixed ${TS_MINIMATCH_PIN}; visible policy must declare no findings, found ${findings.length}`
      : `visible policy must declare exactly ${requiredEntries.length} authorized ${PROJECT} entr(ies), found ${findings.length}`,
  );
}

const seenKeys = new Set();
for (const [index, finding] of findings.entries()) {
  const key = entryKey(finding);
  if (!authorizedKeys.has(key)) {
    fail(
      `visible policy findings[${index}] is not the authorized ${PROJECT} ${VISIBLE_ADVISORY} exception: ${key}`,
    );
  }
  if (seenKeys.has(key)) {
    fail(`visible policy findings[${index}] duplicates an authorized entry: ${key}`);
  }
  seenKeys.add(key);

  if (requireField(finding, index, 'visibility') !== 'visible') {
    fail(`visible policy findings[${index}].visibility must be "visible"`);
  }
  if (requireField(finding, index, 'status') !== VISIBLE_STATUS) {
    fail(`visible policy findings[${index}].status must be "${VISIBLE_STATUS}"`);
  }
  requireField(finding, index, 'reviewed_on');
  if (requireField(finding, index, 'expires_on') !== VISIBLE_EXPIRY) {
    fail(
      `visible policy findings[${index}].expires_on must be ${VISIBLE_EXPIRY}, got ${String(finding.expires_on)}`,
    );
  }
  requireField(finding, index, 'remove_when');
  requireField(finding, index, 'justification');
}
if (!bundleIsFixed) {
  for (const entry of requiredEntries) {
    const key = entryKey({ project: PROJECT, ...entry });
    if (!seenKeys.has(key)) {
      fail(`visible policy is missing the authorized ${PROJECT} ${VISIBLE_ADVISORY} entry: ${key}`);
    }
  }
}

console.log(
  `verify-fixed-minimatch-graph: ${tag}PASS (aws-cdk-lib ${cdkLib.version} bundles minimatch ${bundled.version} >= floor ${BUNDLED_MINIMATCH_FLOOR}; ts pins ${TS_MINIMATCH_PIN}; runners >= ${BUNDLED_MINIMATCH_FLOOR}; visible exception ${VISIBLE_ADVISORY} expires ${VISIBLE_EXPIRY})`,
);
NODE

cat >"${tmpdir}/make-fixed-minimatch-fixtures.mjs" <<'NODE'
import fs from 'node:fs';

const [cdkLockPath, tsLockPath, tsManifestPath, runnersLockPath, policyPath, outDir] =
  process.argv.slice(2);
const clone = (value) => JSON.parse(JSON.stringify(value));
const readJson = (path) => JSON.parse(fs.readFileSync(path, 'utf8'));
const writeJson = (name, value) => {
  fs.writeFileSync(`${outDir}/${name}`, `${JSON.stringify(value, null, 2)}\n`);
};

const CDK_LIB_PATH = 'node_modules/aws-cdk-lib';
const BUNDLED_PATH = 'node_modules/aws-cdk-lib/node_modules/minimatch';

const cdk = readJson(cdkLockPath);
const ts = readJson(tsLockPath);
const manifest = readJson(tsManifestPath);
const runners = readJson(runnersLockPath);

{
  const mutated = clone(cdk);
  mutated.packages[BUNDLED_PATH].version = '10.2.6';
  writeJson('mm-lock-bundled-old.json', mutated);
}
{
  const mutated = clone(cdk);
  delete mutated.packages[BUNDLED_PATH];
  writeJson('mm-lock-missing-bundled.json', mutated);
}
{
  const mutated = clone(cdk);
  delete mutated.packages[CDK_LIB_PATH];
  writeJson('mm-lock-missing-cdk.json', mutated);
}
{
  const mutated = clone(cdk);
  delete mutated.packages[CDK_LIB_PATH].integrity;
  writeJson('mm-lock-no-integrity.json', mutated);
}
{
  const mutated = clone(cdk);
  delete mutated.packages[BUNDLED_PATH].inBundle;
  writeJson('mm-lock-bundled-not-bundled.json', mutated);
}
{
  const mutated = clone(cdk);
  mutated.packages['node_modules/minimatch'] = { version: '10.2.6', license: 'BlueOak-1.0.0' };
  writeJson('mm-lock-root-vuln.json', mutated);
}
fs.writeFileSync(`${outDir}/mm-lock-malformed.json`, '{\n  "packages": {\n');

{
  const mutated = clone(ts);
  mutated.packages['node_modules/minimatch'].version = '10.2.6';
  writeJson('mm-ts-lock-old.json', mutated);
}
{
  const mutated = clone(manifest);
  delete mutated.overrides.minimatch;
  writeJson('mm-ts-manifest-no-override.json', mutated);
}
{
  const mutated = clone(manifest);
  mutated.overrides.minimatch = '^11.0.1';
  writeJson('mm-ts-manifest-wrong-override.json', mutated);
}
{
  // The retired dev-tooling pin must no longer satisfy the exact-pin contract:
  // 11.0.1 is safe from GHSA-g3hv-75wg-m249 but not from GHSA-3924-r96c-gp9w.
  const mutated = clone(manifest);
  mutated.overrides.minimatch = '11.0.1';
  writeJson('mm-ts-manifest-floor-override.json', mutated);
}
{
  const mutated = clone(ts);
  mutated.packages['node_modules/minimatch'].version = '11.0.1';
  writeJson('mm-ts-lock-previous-pin.json', mutated);
}
{
  const mutated = clone(runners);
  mutated.packages['node_modules/minimatch'] = { version: '10.2.6', license: 'BlueOak-1.0.0' };
  writeJson('mm-runners-lock-vuln.json', mutated);
}
{
  // The runners copy is lower-bounded, not exact: the floor must still accept it.
  const mutated = clone(runners);
  mutated.packages['node_modules/minimatch'] = { version: '11.0.1', license: 'BlueOak-1.0.0' };
  writeJson('mm-runners-lock-floor.json', mutated);
}
{
  const mutated = clone(cdk);
  mutated.packages[BUNDLED_PATH].version = '11.0.10';
  writeJson('mm-lock-bundled-fixed.json', mutated);
}

const VISIBLE_PROJECT = 'examples/cdk-multilang';
const VISIBLE_ADVISORY = 'GHSA-3924-r96c-gp9w';
const VISIBLE_NODE = BUNDLED_PATH;

function visibleEntry(overrides) {
  return {
    project: VISIBLE_PROJECT,
    package: 'minimatch',
    advisory: VISIBLE_ADVISORY,
    node: VISIBLE_NODE,
    visibility: 'visible',
    status: 'upstream-bundled-pending-fix',
    reviewed_on: '2026-12-07',
    expires_on: '2026-12-14',
    remove_when: 'Remove when aws-cdk-lib bundles minimatch >= 11.0.10.',
    justification: 'Synthetic negative-control fixture for the bundled minimatch guard.',
    ...overrides,
  };
}

function visiblePair(overrides = {}) {
  return [
    visibleEntry(overrides.leaf ?? {}),
    visibleEntry({
      package: 'aws-cdk-lib',
      advisory: 'minimatch',
      node: CDK_LIB_PATH,
      ...(overrides.parent ?? {}),
    }),
  ];
}

function retiredEntry(overrides) {
  return {
    project: VISIBLE_PROJECT,
    package: 'minimatch',
    advisory: 'GHSA-g3hv-75wg-m249',
    node: VISIBLE_NODE,
    ...overrides,
  };
}

writeJson('mm-policy-authorized.json', { findings: visiblePair() });
writeJson('mm-policy-cleared.json', { findings: [] });
writeJson('mm-policy-retired-leaf.json', { findings: [retiredEntry({})] });
writeJson('mm-policy-retired-parent.json', {
  findings: [retiredEntry({ package: 'aws-cdk-lib', advisory: 'minimatch', node: CDK_LIB_PATH })],
});
// The retired pair restored in full, which is the state the guard must refuse.
writeJson('mm-policy-retired-pair.json', {
  findings: [
    retiredEntry({}),
    retiredEntry({ package: 'aws-cdk-lib', advisory: 'minimatch', node: CDK_LIB_PATH }),
  ],
});
writeJson('mm-policy-brace-residual.json', {
  findings: [
    visibleEntry({
      package: 'brace-expansion',
      advisory: 'GHSA-aaaa-bbbb-cccc',
      node: BUNDLED_PATH,
    }),
  ],
});
writeJson('mm-policy-extra-entry.json', {
  findings: [
    ...visiblePair(),
    visibleEntry({ package: 'minimatch', advisory: 'GHSA-aaaa-bbbb-cccc' }),
  ],
});
writeJson('mm-policy-missing-parent.json', { findings: [visibleEntry({})] });
writeJson('mm-policy-wrong-expiry.json', { findings: visiblePair({ leaf: { expires_on: '2027-01-01' } }) });
writeJson('mm-policy-missing-expiry.json', {
  findings: visiblePair({ leaf: { expires_on: undefined } }),
});
writeJson('mm-policy-wrong-advisory.json', {
  findings: visiblePair({ leaf: { advisory: 'GHSA-c859-jr93-m5j4' } }),
});
writeJson('mm-policy-not-visible.json', { findings: visiblePair({ leaf: { visibility: 'suppressed' } }) });
fs.writeFileSync(`${outDir}/mm-policy-malformed.json`, '{ "findings": [ }\n');

// Synthetic audit reports for the real SEC-2 checker.
//
// mm-audit.json is the retired GHSA-g3hv-75wg-m249 pair: the committed policy
// must not clear it, with or without the acceptance switch.
//
// mm-visible-audit.json is the authorized GHSA-3924-r96c-gp9w pair as npm
// actually reports it today: the checker must accept it only with the switch
// and only because the reviewed entry exists.
//
// mm-visible-plus-foreign-audit.json adds an advisory the policy does not name,
// so a matching pair must never carry an unrelated finding through.
writeJson('mm-audit.json', {
  auditReportVersion: 2,
  vulnerabilities: {
    'aws-cdk-lib': {
      name: 'aws-cdk-lib',
      severity: 'moderate',
      via: ['minimatch'],
      nodes: [CDK_LIB_PATH],
    },
    minimatch: {
      name: 'minimatch',
      severity: 'moderate',
      via: [
        {
          source: 1244012,
          name: 'minimatch',
          dependency: 'minimatch',
          title: 'minimatch has potential denial of service via globparts amplification',
          url: 'https://github.com/advisories/GHSA-g3hv-75wg-m249',
        },
      ],
      nodes: [BUNDLED_PATH],
    },
  },
});

function bundledPairReport(extraVia) {
  return {
    auditReportVersion: 2,
    vulnerabilities: {
      'aws-cdk-lib': {
        name: 'aws-cdk-lib',
        severity: 'low',
        via: ['minimatch'],
        nodes: [CDK_LIB_PATH],
      },
      minimatch: {
        name: 'minimatch',
        severity: 'low',
        via: [
          {
            source: 1251593,
            name: 'minimatch',
            dependency: 'minimatch',
            title: 'minimatch: Proto Key Bypasses Cache-Key Weighting',
            url: 'https://github.com/advisories/GHSA-3924-r96c-gp9w',
          },
          ...(extraVia ?? []),
        ],
        nodes: [BUNDLED_PATH],
      },
    },
  };
}

writeJson('mm-visible-audit.json', bundledPairReport());
writeJson(
  'mm-visible-plus-foreign-audit.json',
  bundledPairReport([
    {
      source: 1251594,
      name: 'minimatch',
      dependency: 'minimatch',
      title: 'minimatch: unrelated advisory',
      url: 'https://github.com/advisories/GHSA-aaaa-bbbb-cccc',
    },
  ]),
);
NODE

mm_checker="${tmpdir}/verify-fixed-minimatch-graph.mjs"
mm_cdk_lock="examples/cdk-multilang/package-lock.json"
mm_policy="gov-infra/planning/theorydb-visible-npm-audit-findings.json"
mm_ts_lock="ts/package-lock.json"
mm_ts_manifest="ts/package.json"
mm_runners_lock="contract-tests/runners/ts/package-lock.json"

mm_check() {
  local cdk_lock="$1"
  local policy="$2"
  local ts_lock="$3"
  local ts_manifest="$4"
  local runners_lock="$5"
  local label="${6:-negative}"
  node "${mm_checker}" "${cdk_lock}" "${policy}" "${ts_lock}" "${ts_manifest}" "${runners_lock}" "${label}"
}

# Positive: the committed fixed bundle, the exact dev-tooling pin, the lockfiles
# and the reviewed visible exception must satisfy the guard.
expect_success_contains \
  "verify-fixed-minimatch-graph: committed: PASS" \
  mm_check "${mm_cdk_lock}" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}" committed

node "${tmpdir}/make-fixed-minimatch-fixtures.mjs" \
  "${mm_cdk_lock}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}" "${mm_policy}" "${tmpdir}"

# Positive control: the synthesized authorized pair must satisfy the guard, so
# the exact-set check accepts the reviewed shape and not only the committed file.
expect_success_contains \
  "verify-fixed-minimatch-graph: synthesized: PASS" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-authorized.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}" synthesized


# Negative: every drift and malformed input must fail closed.
expect_failure_contains \
  "bundled minimatch must be >= 11.0.1, got 10.2.6" \
  mm_check "${tmpdir}/mm-lock-bundled-old.json" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "required lock entry node_modules/aws-cdk-lib/node_modules/minimatch is missing" \
  mm_check "${tmpdir}/mm-lock-missing-bundled.json" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "required lock entry node_modules/aws-cdk-lib is missing" \
  mm_check "${tmpdir}/mm-lock-missing-cdk.json" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "aws-cdk-lib lock entry is missing sha512 integrity" \
  mm_check "${tmpdir}/mm-lock-no-integrity.json" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "node_modules/aws-cdk-lib/node_modules/minimatch must be inBundle:true" \
  mm_check "${tmpdir}/mm-lock-bundled-not-bundled.json" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "vulnerable non-bundled minimatch 10.2.6 at node_modules/minimatch" \
  mm_check "${tmpdir}/mm-lock-root-vuln.json" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "cdk lockfile is not valid JSON" \
  mm_check "${tmpdir}/mm-lock-malformed.json" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "ts lockfile minimatch at node_modules/minimatch must be exactly 11.0.10, got 10.2.6" \
  mm_check "${mm_cdk_lock}" "${mm_policy}" "${tmpdir}/mm-ts-lock-old.json" "${mm_ts_manifest}" "${mm_runners_lock}"
# The retired exact pin is not good enough: 11.0.1 clears GHSA-g3hv-75wg-m249
# but not GHSA-3924-r96c-gp9w, so both the manifest pin and the resolved lock
# copy must move to the new exact pin.
expect_failure_contains \
  "ts lockfile minimatch at node_modules/minimatch must be exactly 11.0.10, got 11.0.1" \
  mm_check "${mm_cdk_lock}" "${mm_policy}" "${tmpdir}/mm-ts-lock-previous-pin.json" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "ts/package.json must override minimatch to exactly 11.0.10, got undefined" \
  mm_check "${mm_cdk_lock}" "${mm_policy}" "${mm_ts_lock}" "${tmpdir}/mm-ts-manifest-no-override.json" "${mm_runners_lock}"
expect_failure_contains \
  "ts/package.json must override minimatch to exactly 11.0.10, got ^11.0.1" \
  mm_check "${mm_cdk_lock}" "${mm_policy}" "${mm_ts_lock}" "${tmpdir}/mm-ts-manifest-wrong-override.json" "${mm_runners_lock}"
expect_failure_contains \
  "ts/package.json must override minimatch to exactly 11.0.10, got 11.0.1" \
  mm_check "${mm_cdk_lock}" "${mm_policy}" "${mm_ts_lock}" "${tmpdir}/mm-ts-manifest-floor-override.json" "${mm_runners_lock}"
expect_failure_contains \
  "vulnerable contract-tests runners minimatch 10.2.6 at node_modules/minimatch" \
  mm_check "${mm_cdk_lock}" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${tmpdir}/mm-runners-lock-vuln.json"
# The bundled/runner contract is a floor, not an exact pin: a copy at the floor
# must still pass, or the split would reject an upstream bundle that is safe.
expect_success_contains \
  "verify-fixed-minimatch-graph: floor: PASS" \
  mm_check "${mm_cdk_lock}" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${tmpdir}/mm-runners-lock-floor.json" floor
# An exception must not outlive the bundle it covers: the fixed bundle with the
# exception still declared fails, and the fixed bundle with the policy cleared
# passes, so the removal condition is executable rather than advisory.
expect_failure_contains \
  "bundled minimatch 11.0.10 is at or above the fixed 11.0.10; visible policy must declare no findings, found 2" \
  mm_check "${tmpdir}/mm-lock-bundled-fixed.json" "${mm_policy}" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_success_contains \
  "verify-fixed-minimatch-graph: removed: PASS" \
  mm_check "${tmpdir}/mm-lock-bundled-fixed.json" "${tmpdir}/mm-policy-cleared.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}" removed
expect_failure_contains \
  "residual visible policy entry" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-retired-leaf.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
# npm's derived aws-cdk-lib parent entry alone cannot stand in for the pair.
expect_failure_contains \
  "visible policy must declare exactly 2 authorized examples/cdk-multilang entr(ies), found 1" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-retired-parent.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
# Restoring the retired pair must still fail as a retired reference.
expect_failure_contains \
  "residual visible policy entry" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-retired-pair.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "residual visible policy entry" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-brace-residual.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
# No second exception may ride along with the authorized pair.
expect_failure_contains \
  "visible policy must declare exactly 2 authorized examples/cdk-multilang entr(ies), found 3" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-extra-entry.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "visible policy must declare exactly 2 authorized examples/cdk-multilang entr(ies), found 1" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-missing-parent.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "visible policy findings[0].expires_on must be 2026-12-14, got 2027-01-01" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-wrong-expiry.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "visible policy findings[0].expires_on must be a non-empty string" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-missing-expiry.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "visible policy findings[0] is not the authorized examples/cdk-multilang GHSA-3924-r96c-gp9w exception" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-wrong-advisory.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  'visible policy findings[0].visibility must be "visible"' \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-not-visible.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"
expect_failure_contains \
  "visible policy is not valid JSON" \
  mm_check "${mm_cdk_lock}" "${tmpdir}/mm-policy-malformed.json" "${mm_ts_lock}" "${mm_ts_manifest}" "${mm_runners_lock}"

# The committed policy must clear exactly the authorized pair and nothing else:
# the real SEC-2 checker still reports the retired GHSA-g3hv-75wg-m249 pair as
# unallowlisted, with or without the acceptance switch.
expect_failure_contains \
  "unallowlisted finding(s)" \
  node "${checker}" "${tmpdir}/mm-audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang "${mm_policy}"
expect_failure_contains \
  "unallowlisted finding(s)" \
  env NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS=true node "${checker}" "${tmpdir}/mm-audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang "${mm_policy}"

# The authorized pair must pass only through the reviewed visible entry, only
# while SEC-2 enables acceptance, and the acceptance must stay visible.
expect_failure_contains \
  "visible unallowlisted finding(s)" \
  node "${checker}" "${tmpdir}/mm-visible-audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang "${mm_policy}"
expect_success_contains \
  "(accepted)" \
  env NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS=true node "${checker}" "${tmpdir}/mm-visible-audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang "${mm_policy}"
# A matching pair must never carry an unrelated advisory through the gate.
expect_failure_contains \
  "unallowlisted finding(s)" \
  env NPM_AUDIT_ACCEPT_VISIBLE_FINDINGS=true node "${checker}" "${tmpdir}/mm-visible-plus-foreign-audit.json" "${tmpdir}/empty-allowlist.txt" examples/cdk-multilang "${mm_policy}"

for finding_id in \
  "NPM-AUDIT:examples/cdk-multilang:minimatch:GHSA-g3hv-75wg-m249:node_modules/aws-cdk-lib/node_modules/minimatch" \
  "NPM-AUDIT:examples/cdk-multilang:aws-cdk-lib:minimatch:node_modules/aws-cdk-lib" \
  "NPM-AUDIT:examples/cdk-multilang:minimatch:GHSA-3924-r96c-gp9w:node_modules/aws-cdk-lib/node_modules/minimatch"; do
  if grep -Fxq "${finding_id}" gov-infra/planning/theorydb-supply-chain-allowlist.txt; then
    echo "npm-audit-policy-test: ${finding_id} must not be in the suppression allowlist"
    exit 1
  fi
done

# The bundled copy is held to the advisory's own behaviour, not to the version a
# lockfile claims. `npm audit` reads the lockfile, so a lockfile-only bump reports
# zero findings over a vulnerable tree; the behavioural control below reads the
# installed package and reproduces the advisory. Its own self-test proves the
# decision is not vacuous, and the synth gate must actually run it — a control that
# nothing invokes is a comment.
bundled_control="scripts/verify-cdk-bundled-minimatch.mjs"
if [[ ! -f "${bundled_control}" ]]; then
  echo "npm-audit-policy-test: ${bundled_control} is missing"
  exit 1
fi
if ! node "${bundled_control}" --self-test >"${tmpdir}/bundled-control.log" 2>&1; then
  cat "${tmpdir}/bundled-control.log"
  echo "npm-audit-policy-test: the bundled minimatch control self-test failed"
  exit 1
fi
required_invocations=(
  'node scripts/verify-cdk-bundled-minimatch.mjs --self-test'
  'node scripts/verify-cdk-bundled-minimatch.mjs "${app_dir}"'
)
for required_invocation in "${required_invocations[@]}"; do
  if ! grep -Fq -- "${required_invocation}" scripts/verify-cdk-synth.sh; then
    echo "npm-audit-policy-test: scripts/verify-cdk-synth.sh must invoke ${required_invocation}"
    exit 1
  fi
done

echo "npm-audit-policy-test: PASS"
