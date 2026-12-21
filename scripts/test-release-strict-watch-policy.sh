#!/usr/bin/env bash
# Purpose: prove the "require branches to be up to date" watchpoint reports the
# premain/main ruleset asymmetry as the design intends, and still fails closed on
# a real cycle finding in strict mode.
#
# premain and main receive changes only through staging, which is the branch that
# carries the required checks; repeating those checks on the destination branches
# is redundant by design (operator ruling, 2026-12-16). The watchpoint therefore
# reports the asymmetry as an INFO line and never as a finding, so `--strict`
# exits by the cycle's real state instead of blocking a release on a check the
# design never put there.
#
# The fixtures use a stubbed `gh`, so nothing here reaches GitHub, and they prove
# four outcomes: readable-and-strict passes, readable-and-not-strict is
# information, unreadable is information, and a real cycle finding (a staging
# manifest that disagrees with main) still fails the strict gate.
#
# Usage: bash scripts/test-release-strict-watch-policy.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

require_contains() {
  local output="$1"
  local expected="$2"
  local context="$3"
  if ! grep -Fq "${expected}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "strict-watch-policy: ${context}: expected output to contain: ${expected}" >&2
    exit 1
  fi
}

require_absent() {
  local output="$1"
  local unexpected="$2"
  local context="$3"
  if grep -Fq "${unexpected}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "strict-watch-policy: ${context}: unexpected output: ${unexpected}" >&2
    exit 1
  fi
}

# new_repo <name>: a repository whose three release branches carry one consistent
# stable release, so the only variable under test is the protection setting.
new_repo() {
  local name="$1"
  local root="${work}/${name}"
  mkdir -p "${root}"
  git -C "${root}" init -q
  git -C "${root}" config user.email fixture@example.test
  git -C "${root}" config user.name "Release Fixture"

  local branch
  for branch in main premain staging; do
    git -C "${root}" checkout -q -B "${branch}"
    mkdir -p "${root}/ts" "${root}/py/src/tabletheory_py" "${root}/examples/multi-tenant"
    printf '{".":"1.10.1"}\n' >"${root}/.release-please-manifest.json"
    printf '{"version":"1.10.1"}\n' >"${root}/ts/package.json"
    printf '{"version":"1.10.1","packages":{"":{"version":"1.10.1"}}}\n' >"${root}/ts/package-lock.json"
    printf '{"version":"1.10.1"}\n' >"${root}/py/src/tabletheory_py/version.json"
    printf 'module github.com/theory-cloud/tabletheory/v7\n\ntoolchain go1.26.5\n' >"${root}/go.mod"
    printf 'module example.test/multi-tenant\n\ntoolchain go1.26.5\n' >"${root}/examples/multi-tenant/go.mod"
    git -C "${root}" add -A
    git -C "${root}" commit -q --allow-empty -m "fixture ${branch}" >/dev/null
    git -C "${root}" update-ref "refs/remotes/origin/${branch}" HEAD
  done
  git -C "${root}" checkout -q main >/dev/null 2>&1
  printf '%s' "${root}"
}

# install_gh <bindir> <mode>: a stub `gh` that answers the read-only calls the
# watcher makes. mode=strict/loose/unreadable selects the protection payload.
install_gh() {
  local bindir="$1"
  local mode="$2"
  mkdir -p "${bindir}"
  cat >"${bindir}/gh" <<STUB
#!/usr/bin/env bash
set -u
case "\$1" in
  auth)
    exit 0
    ;;
  api)
    case "\$2" in
      *protection/required_status_checks)
        case "${mode}" in
          strict) printf '{"strict":true}\\n' ;;
          loose) printf '{"strict":false}\\n' ;;
          *) exit 1 ;;
        esac
        ;;
      *)
        printf '{}\\n'
        ;;
    esac
    ;;
  pr)
    exit 0
    ;;
  release)
    exit 1
    ;;
  *)
    exit 0
    ;;
esac
STUB
  chmod +x "${bindir}/gh"
}

run_watch() {
  local root="$1"
  local bindir="$2"
  shift 2
  PATH="${bindir}:${PATH}" bash "${repo_root}/scripts/watch-release-cycle.sh" \
    --repo-root "${root}" "$@" 2>&1
}

# Positive control: readable and strict passes the gate and says so.
strict_repo="$(new_repo strict)"
install_gh "${work}/bin-strict" strict
out="$(run_watch "${strict_repo}" "${work}/bin-strict" --strict)" || {
  printf '%s\n' "${out}"
  echo "strict-watch-policy: a readable, strict protection must pass" >&2
  exit 1
}
require_contains "${out}" \
  "PASS branch premain requires up-to-date (strict) status checks before merge" \
  "strict-positive"
require_contains "${out}" \
  "PASS branch main requires up-to-date (strict) status checks before merge" \
  "strict-positive"

# Readable and not strict is the design, not a finding: strict mode still exits 0
# and names the asymmetry as information.
loose_repo="$(new_repo loose)"
install_gh "${work}/bin-loose" loose
set +e
out="$(run_watch "${loose_repo}" "${work}/bin-loose" --strict)"
status=$?
set -e
if [[ "${status}" -ne 0 ]]; then
  printf '%s\n' "${out}"
  echo "strict-watch-policy: the premain/main ruleset asymmetry must not fail the strict gate" >&2
  exit 1
fi
require_contains "${out}" \
  "INFO branch premain does not repeat the up-to-date requirement (the check-bearing branch is staging, so this asymmetry is the intended design)" \
  "strict-asymmetry-info"
require_contains "${out}" \
  "INFO branch main does not repeat the up-to-date requirement (the check-bearing branch is staging, so this asymmetry is the intended design)" \
  "strict-asymmetry-info"
require_absent "${out}" \
  "FAIL branch main does not require up-to-date (strict) status checks" \
  "strict-asymmetry-info"

# Unreadable protection is also information on the destination branches, because
# the check-bearing branch is staging.
unreadable_repo="$(new_repo unreadable)"
install_gh "${work}/bin-unreadable" unreadable
for mode in --strict ""; do
  set +e
  if [[ -n "${mode}" ]]; then
    out="$(run_watch "${unreadable_repo}" "${work}/bin-unreadable" "${mode}")"
  else
    out="$(run_watch "${unreadable_repo}" "${work}/bin-unreadable")"
  fi
  status=$?
  set -e
  if [[ "${status}" -ne 0 ]]; then
    printf '%s\n' "${out}"
    echo "strict-watch-policy: an unreadable destination protection must not fail the gate (${mode:-observation})" >&2
    exit 1
  fi
  require_contains "${out}" \
    "INFO branch premain required status checks are not repeated here (the check-bearing branch is staging, so this asymmetry is the intended design)" \
    "unreadable-info"
  require_absent "${out}" \
    "FAIL branch premain required status checks are not readable" \
    "unreadable-info"
done

# The gate is not dead: a real cycle finding -- origin/staging carrying a manifest
# that disagrees with origin/main -- still fails strict mode.
divergent_repo="$(new_repo divergent)"
git -C "${divergent_repo}" checkout -q staging
printf '{".":"1.10.2"}\n' >"${divergent_repo}/.release-please-manifest.json"
git -C "${divergent_repo}" add -A
git -C "${divergent_repo}" commit -q -m "fixture staging divergence" >/dev/null
git -C "${divergent_repo}" update-ref refs/remotes/origin/staging HEAD
git -C "${divergent_repo}" checkout -q main >/dev/null 2>&1
install_gh "${work}/bin-strict" strict
set +e
out="$(run_watch "${divergent_repo}" "${work}/bin-strict" --strict)"
status=$?
set -e
if [[ "${status}" -eq 0 ]]; then
  printf '%s\n' "${out}"
  echo "strict-watch-policy: a divergent staging manifest must fail the strict gate" >&2
  exit 1
fi
require_contains "${out}" \
  "FAIL origin/staging single manifest 1.10.2 != origin/main 1.10.1" \
  "strict-real-finding"

echo "strict-watch-policy: PASS"
