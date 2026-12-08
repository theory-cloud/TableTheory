#!/usr/bin/env bash
# Purpose: prove the example-integration lane guard is not vacuous.
#
# THE-3822 was an omission, not a failure: examples/multi-tenant's DynamoDB-backed
# suites existed, passed, and never ran in the standard integration target. A
# guard against that has to fail on the omission itself, so every case below is
# exercised twice - the offending fixture must be rejected with its own message,
# and the good fixture must be accepted. The real tree is checked last, which is
# what makes this a guard on the lane list rather than a unit test of a script.
#
# Usage: bash scripts/test-example-integration-lane-policy.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

# Every log this test writes lives in a directory this run created. A fixed
# /tmp/<name>.$$ path is world-writable and guessable: a planted symlink there
# would make the redirect truncate an arbitrary file and the later delete remove
# the link, leaving no record of what was destroyed.
workdir="$(mktemp -d)"
cleanup() { rm -rf -- "${workdir}"; }
trap cleanup EXIT
good_log="${workdir}/good.log"
bad_log="${workdir}/bad.log"

python="${PYTHON:-python3}"
fixtures="scripts/fixtures/example-integration-lanes"

fail() {
  echo "example-integration-lane-policy: FAIL: $*" >&2
  exit 1
}

# The fixtures carry .fixture manifests and .fixture test files so no fixture is a
# tracked go.mod (which the dependabot-coverage guard would then require an update
# entry for) and no fixture is compiled by `go build ./...`.
run_fixture_guard() {
  local name="$1"
  (
    cd "${repo_root}/${fixtures}/${name}"
    "${python}" "${repo_root}/scripts/example_integration_lanes.py" \
      --root "${repo_root}/${fixtures}/${name}" \
      --lanes lanes.txt \
      --exemptions exemptions.txt \
      --manifest-name go.mod.fixture \
      --test-suffix _test.go.fixture
  )
}

# The good fixture must be accepted.
if ! run_fixture_guard good >"${good_log}" 2>&1; then
  cat "${good_log}" >&2 || true
  fail "the good fixture was rejected"
fi
grep -q "PASS" "${good_log}" || {
  cat "${good_log}" >&2 || true
  fail "the good fixture did not report a pass"
}
grep -q "examples/example-live" "${good_log}" || {
  cat "${good_log}" >&2 || true
  fail "the good fixture did not name the lane it accepted"
}

# Each hostile fixture must be rejected, and the rejection must name the reason.
check_bad() {
  local fixture="$1"
  local expected="$2"
  local label="$3"

  if run_fixture_guard "${fixture}" >"${bad_log}" 2>&1; then
    cat "${bad_log}" >&2 || true
    fail "${label}: the hostile fixture was accepted"
  fi
  if ! grep -q "${expected}" "${bad_log}"; then
    cat "${bad_log}" >&2 || true
    fail "${label}: the rejection did not name '${expected}'"
  fi
  echo "example-integration-lane-policy: PASS rejects ${label}"
}

check_bad unlisted-module "no integration lane runs" \
  "a DynamoDB-backed example module that no lane runs"
check_bad marker-free "no integration lane runs" \
  "a module that reaches DynamoDB without naming an endpoint marker"
check_bad dead-lane "claims integration coverage it does not provide" \
  "a lane whose module has no DynamoDB-backed test"
check_bad missing-lane "declares no example module" \
  "a lane that names a module which does not exist"
check_bad exemption-without-reason "carries no reason" \
  "an exemption with no written reason"
check_bad empty-lanes "the lane list is empty" \
  "an empty lane list that would prove nothing"

# The in-memory shapes must keep needing no lane. Detecting construction must not
# turn into "any test that mentions a handle is live", because then every example
# would demand a lane it does not need and the guard would be noise.
if ! run_fixture_guard fake-client >"${good_log}" 2>&1; then
  cat "${good_log}" >&2 || true
  fail "the in-memory fixture (a TableTheory handle bound to the shared fake) was rejected"
fi
grep -q "PASS" "${good_log}" || {
  cat "${good_log}" >&2 || true
  fail "the in-memory fixture did not report a pass"
}
echo "example-integration-lane-policy: PASS accepts a handle bound to the shared fake"

# The real tree must pass, and it must actually be running the example this
# assignment was filed about: a guard that passed on an empty lane list would be
# the same silent omission it exists to catch.
if ! "${python}" scripts/example_integration_lanes.py >"${good_log}" 2>&1; then
  cat "${good_log}" >&2 || true
  fail "the real example tree was rejected"
fi
grep -q "examples/multi-tenant" "${good_log}" || {
  cat "${good_log}" >&2 || true
  fail "the real tree does not run examples/multi-tenant in an integration lane"
}

# The standard integration target must actually invoke the lane. A lane file and a
# guard are not coverage: the target has to run them. The integration evidence
# record executes `bash scripts/verify-integration-tests.sh`, which runs `make
# integration`, so the recipe of `integration` is where the lane has to appear.
integration_recipe="$(awk '/^integration:/{found=1} found{print} /^$/{if(found) exit}' Makefile)"
if [[ -z "${integration_recipe}" ]]; then
  fail "the Makefile has no integration target"
fi
if ! grep -q "verify-example-integration.sh" <<<"${integration_recipe}"; then
  fail "the integration target does not invoke scripts/verify-example-integration.sh"
fi

echo "example-integration-lane-policy: PASS"
