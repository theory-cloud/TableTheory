#!/usr/bin/env bash
# Purpose: prove the examples-lint gate is not vacuous.
#
# Every rule is exercised twice: a fixture that violates it must be rejected
# with that rule's id, and the good fixture must be accepted. A checker that
# silently stopped detecting one invariant fails here before it can pass the
# real example trees.
#
# Usage: bash scripts/test-examples-lint-policy.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

# Every log this test writes lives in a directory this run created. A fixed
# /tmp/<name>.$$ path is world-writable and guessable: a planted symlink there
# would make the redirect truncate an arbitrary file and the later delete
# remove the link, leaving no record of what was destroyed.
workdir="$(mktemp -d)"
cleanup() { rm -rf -- "${workdir}"; }
trap cleanup EXIT
good_log="${workdir}/good.log"
bad_log="${workdir}/bad.log"

python="${PYTHON:-python3}"
lint="${python} scripts/examples/lint_examples.py"
fixtures="scripts/examples/fixtures"

fail() {
  echo "examples-lint-policy: FAIL: $*" >&2
  exit 1
}

run_lint() {
  local root="$1"
  set +e
  "${python}" scripts/examples/lint_examples.py --root "${root}" --suffix ".go.fixture"
  local status=$?
  set -e
  return "${status}"
}

# The good fixture must pass every rule.
if ! run_lint "${fixtures}/good" >"${good_log}" 2>&1; then
  cat "${good_log}" >&2 || true
    fail "the good fixture was rejected"
fi
grep -q "violations=0" "${good_log}" || {
  cat "${good_log}" >&2 || true
    fail "the good fixture reported violations"
}

# Each hostile fixture must be rejected with its own rule id.
check_bad() {
  local fixture="$1"
  local rule="$2"
  local label="$3"

  if run_lint "${fixtures}/${fixture}" >"${bad_log}" 2>&1; then
    cat "${bad_log}" >&2 || true
      fail "${label}: the hostile fixture was accepted"
  fi
  if ! grep -q "${rule} " "${bad_log}"; then
    cat "${bad_log}" >&2 || true
      fail "${label}: the rejection did not name ${rule}"
  fi
  echo "examples-lint-policy: PASS ${rule} rejects ${label}"
}

check_bad bad-unauth-mutation EXL-1 "an unauthenticated mutation route"
check_bad bad-authority-field EXL-1 "a public mutation honouring a caller-supplied plan"
check_bad bad-test-seam EXL-2 "a shipped test identity header"
check_bad bad-middleware-bypass EXL-3 "a path-literal middleware bypass"
check_bad bad-hardcoded-guard EXL-4 "an always-allowing authorization helper"

# The real example trees are checked by scripts/verify-examples-lint.sh; the
# self-test above proves each rule still fires, so that gate cannot pass by
# having gone blind.
echo "examples-lint-policy: PASS"
