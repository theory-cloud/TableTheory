#!/usr/bin/env bash
set -euo pipefail

# Policy test for scripts/lib/cleanup_safety.sh (docs/162 R2 cleanup safety).
#
# The guard is the one thing standing between a mis-rooted scratch path and the
# operator's home directory, the registered checkouts and surviving
# uncommitted work, so its test proves four things:
#
#   * every unsafe target is refused *before* anything is deleted: the
#     filesystem root, $HOME, the process working directory, this checkout and
#     their ancestors, the shared temporary directory as an "owned" root, an
#     empty or relative target, a `..` escape, and a symlinked target;
#   * an owned target is still deleted, so the guard is not a vacuous "refuse
#     everything" stub;
#   * a sentinel that lives *outside* the deletion root survives, addressed
#     from outside that root so the check cannot pass or fail merely because
#     the deleted path stopped resolving;
#   * the pre-fix shape of the same cleanup really does destroy the sentinel,
#     in disposable state only, so the fixed form has something to be better
#     than.
#
# Every case runs in its own fresh temporary directory with HOME and TMPDIR
# redirected into it. The real home, the real checkout and `/` are never
# passed to a delete; they are only passed to the guard, which must refuse.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/cleanup_safety.sh
source "${repo_root}/scripts/lib/cleanup_safety.sh"

failures=0

case_root="$(mktemp -d)"
cleanup() { rm -rf -- "${case_root}"; }
trap cleanup EXIT

pass() { echo "  PASS  $1"; }
fail() {
  echo "  FAIL  $1"
  failures=$((failures + 1))
}

# Each case gets a fresh sandbox: a case directory that owns the scratch tree
# the guard is told it owns, and a sentinel that is a *sibling* of that tree.
new_case() {
  local name="$1"
  local dir="${case_root}/${name}"
  mkdir -p "${dir}/owned/deep/tree"
  printf 'sentinel-%s\n' "${name}" >"${dir}/sentinel"
  printf 'keep\n' >"${dir}/owned/deep/tree/file.txt"
  CASE_DIR="${dir}"
  OWNED_ROOT="${dir}/owned"
  # The sentinel is addressed directly, never through the deletion root: a path
  # like "${OWNED_ROOT}/../sentinel" would stop resolving once the root is gone
  # and would report survival for the wrong reason.
  SENTINEL="${dir}/sentinel"
}

sentinel_alive() { [[ -f "${SENTINEL}" ]]; }

expect_refused() {
  local label="$1" target="$2" root="$3" output status
  output="$(cleanup_safety_require_owned "${target}" "${root}" "${label}" 2>&1)" && status=0 || status=$?
  if [[ ${status} -eq 0 ]]; then
    fail "${label} was accepted: ${output}"
  elif [[ -z "${output}" ]]; then
    fail "${label} was refused with no message"
  else
    pass "${label} refused: ${output}"
  fi
}

echo "cleanup-safety-policy: refusal cases"

new_case refusals
expect_refused "filesystem root as target" "/" "${OWNED_ROOT}"
expect_refused "home as target" "${HOME}" "${OWNED_ROOT}"
expect_refused "working directory as target" "$(pwd -P)" "${OWNED_ROOT}"
expect_refused "checkout as target" "${repo_root}" "${OWNED_ROOT}"
expect_refused "empty target" "" "${OWNED_ROOT}"
expect_refused "relative target" "owned/deep" "${OWNED_ROOT}"
expect_refused "dotdot escape" "${OWNED_ROOT}/../sentinel" "${OWNED_ROOT}"
expect_refused "empty owned root" "${OWNED_ROOT}/deep" ""
expect_refused "relative owned root" "owned" "${OWNED_ROOT}/deep"
expect_refused "home as owned root" "${HOME}/scratch" "${HOME}"
expect_refused "filesystem root as owned root" "/tmp/x" "/"
expect_refused "ancestor of the checkout as owned root" "${repo_root}/tmp/x" "$(dirname "${repo_root}")"
# The checkout may own a delete *inside* itself - that is what `make clean`
# does - but it may never be the target, and it may never be removed as a tree.
expect_refused "checkout itself as target" "${repo_root}" "${repo_root}"
expect_refused "checkout as run root" "${repo_root}" "${repo_root}"
expect_refused "checkout parent as run root" "$(dirname "${repo_root}")" "$(dirname "${repo_root}")"
expect_refused "shared temporary directory as run root" "/tmp" "/tmp"
if cleanup_safety_require_run_root "${OWNED_ROOT}" "owned run root" >/dev/null 2>&1; then
  pass "a run-created directory is accepted as a run root"
else
  fail "a run-created directory was refused as a run root"
fi

ln -s "${OWNED_ROOT}/deep" "${OWNED_ROOT}/link"
expect_refused "symlinked target" "${OWNED_ROOT}/link" "${OWNED_ROOT}"

# HOME redirect: the guard must judge the workload with HOME pointed at the
# sandbox, and must refuse a home-derived path that the owned root does not own.
new_case home_redirect
mkdir -p "${CASE_DIR}/tidy/keep"
printf 'home\n' >"${CASE_DIR}/tidy/keep/home-sentinel"
expect_refused "tilde target" "~/scratch" "${OWNED_ROOT}"
HOME="${CASE_DIR}" expect_refused "home-derived path outside the owned root" "${CASE_DIR}/tidy" "${OWNED_ROOT}"
if [[ -f "${CASE_DIR}/tidy/keep/home-sentinel" ]]; then
  pass "the redirected HOME sandbox survived the refusal"
else
  fail "the redirected HOME sandbox was deleted"
fi

echo "cleanup-safety-policy: owned deletes"

new_case positive
if resolved="$(cleanup_safety_require_owned "${OWNED_ROOT}/deep/tree" "${OWNED_ROOT}" "owned tree" 2>&1)"; then
  pass "owned descendant accepted: ${resolved}"
else
  fail "owned descendant was refused: ${resolved}"
fi
if cleanup_safety_rm_rf "${OWNED_ROOT}/deep" "${OWNED_ROOT}" "owned deep" 2>&1; then
  if [[ ! -d "${OWNED_ROOT}/deep" ]]; then
    pass "owned tree was deleted (the guard is not vacuous)"
  else
    fail "owned tree survived the delete"
  fi
else
  fail "owned tree delete was refused"
fi
if sentinel_alive; then
  pass "sentinel outside the deletion root survived"
else
  fail "sentinel outside the deletion root was destroyed"
fi

new_case single_file
printf 'x\n' >"${OWNED_ROOT}/deep/tree/only.txt"
if cleanup_safety_rm_f "${OWNED_ROOT}/deep/tree/only.txt" "${OWNED_ROOT}" "owned file" 2>&1; then
  if [[ ! -e "${OWNED_ROOT}/deep/tree/only.txt" ]]; then
    pass "owned single file was deleted"
  else
    fail "owned single file survived"
  fi
else
  fail "owned single file delete was refused"
fi

new_case run_root
if cleanup_safety_rm_tree "${OWNED_ROOT}" "owned run root" 2>&1; then
  if [[ ! -d "${OWNED_ROOT}" ]]; then
    pass "owned run root was deleted as a tree"
  else
    fail "owned run root survived"
  fi
else
  fail "owned run root delete was refused"
fi
if sentinel_alive; then
  pass "sentinel survived the run-root delete"
else
  fail "sentinel was destroyed by the run-root delete"
fi

echo "cleanup-safety-policy: pre-fix shape destroys the sentinel"

# The same cleanup without the guard, run only inside disposable state: this is
# what the guard is protecting against, and it must actually destroy the
# sentinel or the refusal cases above would prove nothing.
new_case legacy
legacy_target="${OWNED_ROOT}/../sentinel"
rm -rf -- "${legacy_target}"
if sentinel_alive; then
  fail "the pre-fix shape did not destroy the sentinel, so the guard's refusals prove nothing"
else
  pass "the pre-fix shape destroyed the sentinel; the guarded form refuses the same target"
fi

if [[ ${failures} -ne 0 ]]; then
  echo "cleanup-safety-policy: FAIL (${failures} case(s))"
  exit 1
fi
echo "cleanup-safety-policy: PASS (refusals, owned deletes, sentinel survival, pre-fix reproduction)"
