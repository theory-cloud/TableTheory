#!/usr/bin/env bash
# Purpose: refuse a pull request that changes the evidence-trust verifier it is
# judged by.
#
# Contract invariant 6: "Changing the verifier or trust policy in a candidate PR
# does not make that new policy trusted for the same PR." The protected
# attestation workflow already runs its verifier from the protected base sha, so
# a candidate cannot supply the decision. This guard makes the same rule visible
# where a candidate *can* still execute its own code (a release-lane run checks
# out the pull request head), and it names the two-step path explicitly instead
# of leaving a reviewer to notice.
#
# Fail-closed: if the pinned set cannot be read, or the two commits cannot be
# compared, the run fails rather than assuming the candidate is clean.
#
# Phase: R3-3a verifier bootstrap. This guard is landed with its self-test only.
# Wiring it as a lane is the adopting phase's change: a pull request that lands the
# guard necessarily touches pinned paths, so making it gate that same pull request
# would refuse the bootstrap it is meant to protect.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  cat <<'USAGE'
Usage: bash scripts/verify-protected-verifier-pin.sh --base <sha> --head <sha> [--root <dir>]
       bash scripts/verify-protected-verifier-pin.sh --changed-file <path>...
       bash scripts/verify-protected-verifier-pin.sh --self-test

Prints the pinned paths this change touches. Exit 0 when the change touches none
of them, 1 when it does, 2 on unusable input.
USAGE
}

base=""
head=""
root="${repo_root}"
self_test=false
changed_files=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base) base="${2:-}"; shift 2 ;;
    --head) head="${2:-}"; shift 2 ;;
    --root) root="${2:-}"; shift 2 ;;
    --changed-file) changed_files+=("${2:-}"); shift 2 ;;
    --self-test) self_test=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "verifier-pin: FAIL (unknown argument: $1)" >&2; usage >&2; exit 2 ;;
  esac
done

pin="${root}/.github/trust/verifier-pin.json"
if [[ ! -f "${pin}" ]]; then
  echo "verifier-pin: FAIL (missing ${pin}; the pinned set is part of the trust decision)" >&2
  exit 2
fi

pinned_paths() {
  python3 - "${pin}" <<'PY'
import json
import sys

document = json.load(open(sys.argv[1], encoding="utf-8"))
paths = document.get("pinnedPaths")
if not isinstance(paths, list) or not paths:
    raise SystemExit("verifier-pin: pinnedPaths must be a non-empty list")
for path in paths:
    print(path)
PY
}

if [[ "${self_test}" == "true" ]]; then
  failures=0
  cases=0
  check() { # check <description> <expected-exit> <args...>
    local description="$1" want="$2"
    shift 2
    cases=$((cases + 1))
    local got=0
    bash "${BASH_SOURCE[0]}" --root "${root}" "$@" >/dev/null 2>&1 || got=$?
    if [[ "${got}" -eq "${want}" ]]; then
      printf 'PASS %s (exit %s)\n' "${description}" "${got}"
    else
      failures=$((failures + 1))
      printf 'FAIL %s (wanted exit %s, got %s)\n' "${description}" "${want}" "${got}"
    fi
  }
  check "a change outside the pinned set is allowed" 0 --changed-file docs/development/validation-evidence.md
  check "a change to the attestation producer is refused" 1 --changed-file scripts/attestation/attest.py
  check "a change to the common attestation wrapper is refused" 1 --changed-file scripts/attestation/attest.sh
  check "a change to the vendored schema is refused" 1 --changed-file gov-infra/contracts/gov-evidence/execution-attestation/v0.1/schema.json
  check "a change to the pin itself is refused" 1 --changed-file .github/trust/verifier-pin.json
  check "a change to the isolation policy is refused" 1 --changed-file .github/trust/isolation.json
  check "a change to the phase policy that decides eligibility is refused" 1 --changed-file .github/trust/attestation-phase.json
  check "a change to the protected attestation workflow is refused" 1 --changed-file .github/workflows/protected-evidence-attestation.yml
  check "a change to the required gate that executes the trust tests is refused" 1 --changed-file .github/workflows/quality-gates.yml
  check "a change to the release-lane enforcement surface is refused" 1 --changed-file .github/workflows/release-hygiene.yml
  check "a change to the attestation consumer is refused" 1 --changed-file scripts/attestation/attestation_gate.py
  check "a mixed change is refused" 1 --changed-file README.md --changed-file scripts/attestation/attest.py
  check "several pinned paths are all refused" 1 --changed-file scripts/attestation/attest.py --changed-file scripts/attestation/isolated_run.py
  if [[ "${failures}" -ne 0 ]]; then
    printf 'RESULT FAIL: %d of %d verifier-pin control(s) failed\n' "${failures}" "${cases}"
    exit 1
  fi
  printf 'RESULT PASS: %d verifier-pin control(s); a candidate cannot change the verifier that judges it\n' "${cases}"
  exit 0
fi

if [[ "${#changed_files[@]}" -eq 0 ]]; then
  if [[ -z "${base}" || -z "${head}" ]]; then
    echo "verifier-pin: FAIL (needs --base and --head, or --changed-file entries)" >&2
    exit 2
  fi
  if ! command -v git >/dev/null 2>&1; then
    echo "verifier-pin: FAIL (git is unavailable, so the change cannot be compared)" >&2
    exit 2
  fi
  if ! diff_output="$(git -C "${root}" diff --name-only "${base}"..."${head}" 2>/dev/null)"; then
    echo "verifier-pin: FAIL (cannot compare ${base}...${head}; fetch the base commit or the change is unverified)" >&2
    exit 2
  fi
  while IFS= read -r path; do
    [[ -n "${path}" ]] && changed_files+=("${path}")
  done <<<"${diff_output}"
fi

touched=()
while IFS= read -r path; do
  for changed in "${changed_files[@]}"; do
    if [[ "${changed}" == "${path}" ]]; then
      touched+=("${path}")
    fi
  done
done < <(pinned_paths)

if [[ "${#touched[@]}" -gt 0 ]]; then
  echo "verifier-pin: FAIL (this change modifies the evidence-trust verifier that would judge it):" >&2
  for path in "${touched[@]}"; do
    echo "  ${path}" >&2
  done
  cat >&2 <<'EOF'
The trust decision for a pull request must come from a protected ref, so a change
to the pinned set cannot be trusted for the same pull request. Land the verifier
change through a pull request that is judged by the current verifier, then let the
next pull request run under the new one. The protected attestation workflow
already runs its verifier from the base sha, so no attestation is produced for
this pull request either.
EOF
  exit 1
fi

echo "verifier-pin: PASS (the change touches none of the pinned evidence-trust verifier paths)"
