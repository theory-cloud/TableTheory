#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixtures_dir="${repo_root}/scripts/fixtures/release-policy"
tmpdirs=()

cleanup() {
  local tmpdir
  for tmpdir in "${tmpdirs[@]}"; do
    rm -rf "${tmpdir}"
  done
}
trap cleanup EXIT

expect_contains() {
  local output="$1"
  local expected="$2"
  local context="$3"
  if [[ -n "${expected}" ]] && ! grep -Fq "${expected}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "release-verifier-policy-test: ${context}: expected output to contain: ${expected}"
    exit 1
  fi
}

expect_absent() {
  local output="$1"
  local unexpected="$2"
  local context="$3"
  if [[ -n "${unexpected}" ]] && grep -Fq "${unexpected}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "release-verifier-policy-test: ${context}: unexpected output: ${unexpected}"
    exit 1
  fi
}

write_version_files() {
  local root="$1"
  local stable="$2"
  local _retired_premain="$3"
  local ts="$4"
  local py="$5"
  local toolchain="${6:-go1.26.5}"
  local py_path_mode="${7:-canonical}"
  local go_major module_path

  mkdir -p \
    "${root}/ts" \
    "${root}/scripts" \
    "${root}/.github/workflows" \
    "${root}/examples/multi-tenant"

  printf '{".":"%s"}\n' "${stable}" >"${root}/.release-please-manifest.json"
  printf '{"version":"%s"}\n' "${ts}" >"${root}/ts/package.json"
  printf '{"version":"%s","packages":{"":{"version":"%s"}}}\n' "${ts}" "${ts}" >"${root}/ts/package-lock.json"
  case "${py_path_mode}" in
    canonical)
      mkdir -p "${root}/py/src/tabletheory_py"
      printf '{"version":"%s"}\n' "${py}" >"${root}/py/src/tabletheory_py/version.json"
      ;;
    legacy)
      mkdir -p "${root}/py/src/theorydb_py"
      printf '{"version":"%s"}\n' "${py}" >"${root}/py/src/theorydb_py/version.json"
      ;;
    missing)
      ;;
    malformed-canonical)
      mkdir -p "${root}/py/src/tabletheory_py"
      printf '{"version":' >"${root}/py/src/tabletheory_py/version.json"
      ;;
    malformed-legacy)
      mkdir -p "${root}/py/src/theorydb_py"
      printf '{"version":' >"${root}/py/src/theorydb_py/version.json"
      ;;
    *)
      echo "release-verifier-policy-test: unknown py_path_mode ${py_path_mode}"
      exit 1
      ;;
  esac
  go_major="${stable#v}"
  go_major="${go_major%%.*}"
  module_path="github.com/theory-cloud/tabletheory"
  if [[ "${go_major}" =~ ^[0-9]+$ && "${go_major}" -ge 2 ]]; then
    module_path="${module_path}/v${go_major}"
  fi
  printf 'module %s\n\ngo 1.26\ntoolchain %s\n' "${module_path}" "${toolchain}" >"${root}/go.mod"
  printf 'module fixture/example\n\ngo 1.26\ntoolchain %s\n' "${toolchain}" >"${root}/examples/multi-tenant/go.mod"

  cat >"${root}/scripts/prepare-release-package-versions.py" <<'STUB'
#!/usr/bin/env python3
print("release-package-versions: PASS (fixture)")
STUB
  cat >"${root}/scripts/verify-release-package-version-assets.py" <<'STUB'
#!/usr/bin/env python3
print("release-package-version-assets: PASS (fixture)")
STUB
  cat >"${root}/scripts/verify-go-semantic-import-version.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "go-semantic-import: PASS (fixture stub)"
STUB
  cat >"${root}/scripts/watch-release-cycle.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "watch-release-cycle: PASS (fixture stub)"
STUB
  : >"${root}/.github/workflows/release.yml"
}

load_fixture() {
  local fixture="$1"
  # shellcheck disable=SC1090
  source "${fixture}/fixture.env"
}

run_cycle_fixture() {
  local fixture="$1"
  unset kind branch head_ref pending_env stable premain ts py expected_exit expected_text premain_rc_repair staging_rc_followup main_stable
  load_fixture "${fixture}"

  local work output status
  work="$(mktemp -d)"
  tmpdirs+=("${work}")
  if [[ "${staging_rc_followup:-false}" == "true" ]]; then
    git -C "${work}" init -q
    git -C "${work}" config user.email fixture@example.com
    git -C "${work}" config user.name "Release Fixture"

    write_version_files "${work}" "${main_stable}" "" "${ts}" "${py}"
    git -C "${work}" add .
    git -C "${work}" commit -q -m "fixture main"
    git -C "${work}" update-ref refs/remotes/origin/main HEAD
    git -C "${work}" branch -M staging

    write_version_files "${work}" "${stable}" "${premain}" "${ts}" "${py}"
    git -C "${work}" add .
    git -C "${work}" commit -q -m "fixture accepted staging rc"
    git -C "${work}" update-ref refs/remotes/origin/staging HEAD

    git -C "${work}" checkout -q -b fixture/from-staging
    git -C "${work}" commit -q --allow-empty -m "fixture staging rc follow-up repair"
  elif [[ "${premain_rc_repair:-false}" == "true" ]]; then
    git -C "${work}" init -q
    git -C "${work}" config user.email fixture@example.com
    git -C "${work}" config user.name "Release Fixture"

    write_version_files "${work}" "${main_stable}" "" "${ts}" "${py}"
    git -C "${work}" add .
    git -C "${work}" commit -q -m "fixture main"
    git -C "${work}" update-ref refs/remotes/origin/main HEAD
    git -C "${work}" branch -M staging
    git -C "${work}" update-ref refs/remotes/origin/staging HEAD

    write_version_files "${work}" "${stable}" "${premain}" "${ts}" "${py}"
    git -C "${work}" add .
    git -C "${work}" commit -q -m "fixture premain rc"
    git -C "${work}" update-ref refs/remotes/origin/premain HEAD

    git -C "${work}" checkout -q -b fixture/from-premain
    git -C "${work}" commit -q --allow-empty -m "fixture premain rc repair"
  else
    write_version_files "${work}" "${stable}" "${premain}" "${ts}" "${py}"
  fi

  set +e
  output="$(
    GITHUB_REF_NAME="${branch}" \
    GITHUB_HEAD_REF="${head_ref}" \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION="${pending_env}" \
      bash "${repo_root}/scripts/verify-release-cycle-state.sh" --repo-root "${work}" 2>&1
  )"
  status=$?
  set -e

  if [[ "${status}" -ne "${expected_exit}" ]]; then
    printf '%s\n' "${output}"
    echo "release-verifier-policy-test: $(basename "${fixture}"): expected exit ${expected_exit}, got ${status}"
    exit 1
  fi
  expect_contains "${output}" "${expected_text}" "$(basename "${fixture}")"
}

commit_watch_branch() {
  local repo="$1"
  local branch="$2"
  local stable="$3"
  local premain="$4"
  local ts="$5"
  local py="$6"
  local toolchain="$7"
  local py_path_mode="${8:-canonical}"

  # The fixture repo is created by this script under its own mktemp root, so
  # the working tree is disposable; the reset itself is not optional. A masked
  # failure would leave the previous branch's files staged, and the commit below
  # would then pass its assertion for the wrong reason.
  if ! git -C "${repo}" rm -r --quiet --ignore-unmatch . >/dev/null 2>&1; then
    echo "release-verifier-policy: FAIL (fixture reset failed for ${branch})" >&2
    exit 1
  fi
  write_version_files "${repo}" "${stable}" "${premain}" "${ts}" "${py}" "${toolchain}" "${py_path_mode}"
  git -C "${repo}" add .
  git -C "${repo}" commit -q --allow-empty -m "fixture ${branch}"
  git -C "${repo}" update-ref "refs/remotes/origin/${branch}" HEAD
}

run_watch_fixture() {
  local fixture="$1"
  unset kind strict main_stable main_premain main_ts main_py main_py_path_mode premain_stable premain_prerelease premain_py_path_mode staging_stable staging_py_path_mode toolchain expected_exit expected_pass expected_warn expected_fail
  load_fixture "${fixture}"

  local work output status strict_args=()
  work="$(mktemp -d)"
  tmpdirs+=("${work}")
  git -C "${work}" init -q
  git -C "${work}" config user.email fixture@example.com
  git -C "${work}" config user.name "Release Fixture"

  commit_watch_branch "${work}" main "${main_stable}" "${main_premain}" "${main_ts}" "${main_py}" "${toolchain}" "${main_py_path_mode:-canonical}"
  commit_watch_branch "${work}" premain "${premain_prerelease}" "" "${main_ts}" "${main_py}" "${toolchain}" "${premain_py_path_mode:-canonical}"
  commit_watch_branch "${work}" staging "${staging_stable}" "${staging_stable}" "${staging_stable}" "${staging_stable}" "${toolchain}" "${staging_py_path_mode:-canonical}"

  if [[ "${strict}" == "true" ]]; then
    strict_args=(--strict)
  fi

  set +e
  output="$(bash "${repo_root}/scripts/watch-release-cycle.sh" --repo-root "${work}" --skip-github "${strict_args[@]}" 2>&1)"
  status=$?
  set -e

  if [[ "${status}" -ne "${expected_exit}" ]]; then
    printf '%s\n' "${output}"
    echo "release-verifier-policy-test: $(basename "${fixture}"): expected exit ${expected_exit}, got ${status}"
    exit 1
  fi
  expect_contains "${output}" "${expected_pass}" "$(basename "${fixture}")"
  expect_contains "${output}" "${expected_warn}" "$(basename "${fixture}")"
  expect_contains "${output}" "${expected_fail}" "$(basename "${fixture}")"
  expect_absent "${output}" "Traceback" "$(basename "${fixture}")"
  expect_absent "${output}" "JSONDecodeError" "$(basename "${fixture}")"
  if [[ -z "${expected_fail}" ]]; then
    expect_absent "${output}" "watch-release-cycle: FAIL" "$(basename "${fixture}")"
  fi
}

run_branch_version_sync_fixture() {
  local candidate_version="$1"
  local expected_status="$2"
  local expected_output="$3"

  local work remote output status
  work="$(mktemp -d)"
  remote="$(mktemp -d)"
  tmpdirs+=("${work}" "${remote}")

  git -C "${remote}" init --bare -q
  git -C "${work}" init -q
  git -C "${work}" config user.email fixture@example.com
  git -C "${work}" config user.name "Release Fixture"

  write_version_files "${work}" "1.10.1" "" "1.10.0" "1.10.0"
  git -C "${work}" add .
  git -C "${work}" commit -q -m "fixture main"
  git -C "${work}" branch -M main
  git -C "${work}" remote add origin "${remote}"
  git -C "${remote}" fetch -q "${work}" HEAD:refs/heads/main

  write_version_files "${work}" "${candidate_version}" "" "1.10.0" "1.10.0"
  git -C "${work}" add .
  git -C "${work}" commit -q -m "fixture premain"

  set +e
  output="$(
    GIT_FETCH_RETRIES=1 \
    GITHUB_REF_NAME=premain \
      bash "${repo_root}/scripts/verify-branch-version-sync.sh" --repo-root "${work}" 2>&1
  )"
  status=$?
  set -e

  if [[ "${status}" -ne "${expected_status}" ]]; then
    printf '%s\n' "${output}"
    echo "release-verifier-policy-test: branch-version-sync fixture ${candidate_version}: expected ${expected_status}, got ${status}"
    exit 1
  fi
  expect_contains \
    "${output}" \
    "${expected_output}" \
    "branch-version-sync fixture ${candidate_version}"
  expect_absent "${output}" "JSONDecodeError" "branch-version-sync fixture"
}

run_branch_version_sync_fixture \
  "1.10.1-rc" \
  0 \
  "branch-version-sync: PASS (main=1.10.1, candidate=1.10.1-rc, mode=premain)"

run_branch_version_sync_fixture \
  "1.10.1-rc.1" \
  0 \
  "branch-version-sync: PASS (main=1.10.1, candidate=1.10.1-rc.1, mode=premain)"

run_branch_version_sync_fixture \
  "1.10.1-beta.1" \
  1 \
  "branch-version-sync: FAIL (checked-out .release-please-manifest.json has invalid version '1.10.1-beta.1')"

run_branch_version_sync_fixture \
  "1.10.1-rc." \
  1 \
  "branch-version-sync: FAIL (checked-out .release-please-manifest.json has invalid version '1.10.1-rc.')"

run_go_semantic_import_fixture() {
  local manifest="$1"
  local module_path="$2"
  local expected_status="$3"
  local expected_output="$4"

  local work output status
  work="$(mktemp -d)"
  tmpdirs+=("${work}")
  mkdir -p "${work}"
  printf '{".":"%s"}\n' "${manifest}" >"${work}/.release-please-manifest.json"
  printf 'module %s\n\ngo 1.26\n' "${module_path}" >"${work}/go.mod"

  set +e
  output="$(bash "${repo_root}/scripts/verify-go-semantic-import-version.sh" --repo-root "${work}" 2>&1)"
  status=$?
  set -e

  if [[ "${status}" -ne "${expected_status}" ]]; then
    printf '%s\n' "${output}"
    echo "release-verifier-policy-test: go-semantic-import fixture ${manifest}/${module_path}: expected ${expected_status}, got ${status}"
    exit 1
  fi
  expect_contains "${output}" "${expected_output}" "go-semantic-import fixture"
}

run_go_pending_semantic_import_fixture() {
  local branch="$1"
  local with_evidence="$2"
  local expected_status="$3"
  local expected_output="$4"

  local work output status
  work="$(mktemp -d)"
  tmpdirs+=("${work}")
  printf '{".":"2.0.6"}\n' >"${work}/.release-please-manifest.json"
  printf 'module github.com/theory-cloud/tabletheory/v3\n\ngo 1.26\n' >"${work}/go.mod"
  if [[ "${with_evidence}" == "true" ]]; then
    mkdir -p "${work}/docs/migration"
    cat >"${work}/CHANGELOG.md" <<'EOF'
# Changelog

## [Unreleased]

### Breaking Changes

* **contract:** advance to DMS v0.2.
EOF
    printf '# TableTheory v3 migration\n' >"${work}/docs/migration/v3.md"
  fi

  set +e
  output="$(
    GITHUB_BASE_REF="${branch}" \
      bash "${repo_root}/scripts/verify-go-semantic-import-version.sh" --repo-root "${work}" 2>&1
  )"
  status=$?
  set -e

  if [[ "${status}" -ne "${expected_status}" ]]; then
    printf '%s\n' "${output}"
    echo "release-verifier-policy-test: pending semantic import fixture ${branch}/${with_evidence}: expected ${expected_status}, got ${status}"
    exit 1
  fi
  expect_contains "${output}" "${expected_output}" "pending semantic import fixture"
}

write_go_pending_v7_semantic_fixture() {
  local work="$1"

  printf '{".":"6.6.0"}\n' >"${work}/.release-please-manifest.json"
  printf 'module github.com/theory-cloud/tabletheory/v7\n\ngo 1.27\n' >"${work}/go.mod"
  mkdir -p "${work}/docs/migration"
  cat >"${work}/CHANGELOG.md" <<'EOF_CHANGELOG'
# Changelog

## [Unreleased]

### Breaking Changes

* **module:** advance the module path to v7.
EOF_CHANGELOG
  printf '# TableTheory v7 migration\n' >"${work}/docs/migration/v7.md"
}

# Release Hygiene's `pull_request_review` path - the one eligible event a
# generated release PR can reach without a credential - carries no
# GITHUB_BASE_REF and exposes only the synthetic `<number>/merge` ref. The
# workflow resolves the pull request base, provenance-verifies it, and passes it
# as RELEASE_CYCLE_PR_BASE_REF. These fixtures pin that the classifier reads that
# base on pull request events, and that a review run without it still fails
# closed on the merge ref.
run_go_semantic_import_review_fixture() {
  local base_ref="$1"
  local event_name="$2"
  local ref_name="$3"
  local expected_status="$4"
  shift 4

  local work output status expected label
  work="$(mktemp -d)"
  tmpdirs+=("${work}")
  write_go_pending_v7_semantic_fixture "${work}"

  local -a env_unset=(-u GITHUB_BASE_REF)
  local -a env_set=(
    GITHUB_EVENT_NAME="${event_name}"
    GITHUB_REF_NAME="${ref_name}"
    "GITHUB_WORKFLOW_REF=theory-cloud/TableTheory/.github/workflows/release-hygiene.yml@refs/pull/882/merge"
  )
  if [[ -n "${base_ref}" ]]; then
    env_set+=(RELEASE_CYCLE_PR_BASE_REF="${base_ref}")
  else
    env_unset+=(-u RELEASE_CYCLE_PR_BASE_REF)
  fi

  set +e
  output="$(
    env "${env_unset[@]}" "${env_set[@]}" \
      bash "${repo_root}/scripts/verify-go-semantic-import-version.sh" --repo-root "${work}" 2>&1
  )"
  status=$?
  set -e

  label="review fixture base=${base_ref:-<unset>} event=${event_name} ref=${ref_name}"
  if [[ "${status}" -ne "${expected_status}" ]]; then
    printf '%s\n' "${output}"
    echo "release-verifier-policy-test: ${label}: expected ${expected_status}, got ${status}"
    exit 1
  fi
  for expected in "$@"; do
    expect_contains "${output}" "${expected}" "${label}"
  done
}

run_go_pending_semantic_import_push_fixture() {
  local branch="$1"
  local pending_context="$2"
  local workflow_ref="$3"
  local expected_status="$4"
  local expected_output="$5"

  local work output status
  work="$(mktemp -d)"
  tmpdirs+=("${work}")
  printf '{".":"2.0.6"}\n' >"${work}/.release-please-manifest.json"
  printf 'module github.com/theory-cloud/tabletheory/v3\n\ngo 1.26\n' >"${work}/go.mod"
  mkdir -p "${work}/docs/migration"
  cat >"${work}/CHANGELOG.md" <<'EOF'
# Changelog

## [Unreleased]

### Breaking Changes

* **contract:** advance to DMS v0.2.
EOF
  printf '# TableTheory v3 migration\n' >"${work}/docs/migration/v3.md"

  set +e
  output="$(
    GITHUB_REF_NAME="${branch}" \
    GITHUB_WORKFLOW_REF="${workflow_ref}" \
    TABLETHEORY_PENDING_MAJOR_PREMAIN_CONTEXT="${pending_context}" \
      bash "${repo_root}/scripts/verify-go-semantic-import-version.sh" --repo-root "${work}" 2>&1
  )"
  status=$?
  set -e

  if [[ "${status}" -ne "${expected_status}" ]]; then
    printf '%s\n' "${output}"
    echo "release-verifier-policy-test: pending semantic import push fixture ${branch}/${pending_context}: expected ${expected_status}, got ${status}"
    exit 1
  fi
  expect_contains "${output}" "${expected_output}" "pending semantic import push fixture"
}

run_go_semantic_import_fixture \
  "2.0.1" \
  "github.com/theory-cloud/tabletheory/v2" \
  0 \
  "go-semantic-import: PASS"

run_go_semantic_import_fixture \
  "3.0.0-rc.1" \
  "github.com/theory-cloud/tabletheory/v3" \
  0 \
  "go-semantic-import: PASS"

run_go_semantic_import_fixture \
  "2.0.1" \
  "github.com/theory-cloud/tabletheory" \
  1 \
  "manifest 2.0.1 requires module github.com/theory-cloud/tabletheory/v2"

run_go_semantic_import_fixture \
  "1.10.1" \
  "github.com/theory-cloud/tabletheory/v2" \
  1 \
  "manifest 1.10.1 requires module github.com/theory-cloud/tabletheory"

run_go_semantic_import_fixture \
  "2.0.6" \
  "github.com/theory-cloud/tabletheory/v7" \
  1 \
  "manifest 2.0.6 requires module github.com/theory-cloud/tabletheory/v2"

run_go_pending_semantic_import_fixture \
  "staging" \
  "true" \
  0 \
  "pending-major-transition=2->3"

run_go_pending_semantic_import_fixture \
  "premain" \
  "true" \
  0 \
  "pending-major-transition=2->3"

run_go_pending_semantic_import_fixture \
  "main" \
  "true" \
  1 \
  "pending v3 semantic import transition is not allowed on main"

run_go_pending_semantic_import_fixture \
  "develop" \
  "true" \
  1 \
  "allowed only on PRs targeting staging or premain"

run_go_pending_semantic_import_fixture \
  "staging" \
  "false" \
  1 \
  "pending v3 transition requires CHANGELOG.md"

run_go_pending_semantic_import_push_fixture \
  "staging" \
  "" \
  "theory-cloud/TableTheory/.github/workflows/quality-gates.yml@refs/heads/staging" \
  0 \
  "pending-major-transition=2->3"

run_go_pending_semantic_import_push_fixture \
  "premain" \
  "" \
  "theory-cloud/TableTheory/.github/workflows/prerelease.yml@refs/heads/premain" \
  1 \
  "premain push cannot publish until the manifest is v3-numbered"

run_go_pending_semantic_import_push_fixture \
  "premain" \
  "publication-skip" \
  "theory-cloud/TableTheory/.github/workflows/prerelease-pr.yml@refs/heads/premain" \
  1 \
  "requires workflow /.github/workflows/prerelease.yml@"

run_go_pending_semantic_import_push_fixture \
  "premain" \
  "publication-skip" \
  "theory-cloud/TableTheory/.github/workflows/prerelease.yml@refs/heads/premain" \
  0 \
  "context=publication-skip"

run_go_pending_semantic_import_push_fixture \
  "premain" \
  "rc-pr-generation" \
  "theory-cloud/TableTheory/.github/workflows/prerelease-pr.yml@refs/heads/premain" \
  0 \
  "context=rc-pr-generation"

# The defect these fixtures pin: on one head SHA, the `pull_request` run of
# Release Hygiene passed while the code-owner approval's `pull_request_review`
# run failed, because a review event carries no GITHUB_BASE_REF and the
# classifier fell through to the push rules on `<number>/merge`. The verified
# base the workflow already resolves must classify the run as a PR.
run_go_semantic_import_review_fixture \
  "premain" \
  "pull_request_review" \
  "882/merge" \
  0 \
  "pending-major-transition=6->7" \
  "target=premain" \
  "event=pr"

run_go_semantic_import_review_fixture \
  "staging" \
  "pull_request_review" \
  "882/merge" \
  0 \
  "target=staging" \
  "event=pr"

run_go_semantic_import_review_fixture \
  "main" \
  "pull_request_review" \
  "882/merge" \
  1 \
  "pending v7 semantic import transition is not allowed on main"

run_go_semantic_import_review_fixture \
  "develop" \
  "pull_request_review" \
  "882/merge" \
  1 \
  "pending v7 semantic import transition is allowed only on PRs targeting staging or premain"

# No verified base: the synthetic merge ref must still fail closed.
run_go_semantic_import_review_fixture \
  "" \
  "pull_request_review" \
  "882/merge" \
  1 \
  "pending v7 semantic import transition is not allowed on push ref 882/merge"

# A resolved input that is itself a merge ref is not a branch; fail closed.
run_go_semantic_import_review_fixture \
  "882/merge" \
  "pull_request_review" \
  "882/merge" \
  1 \
  "is not a branch; pending v7 classification must use the pull request base"

# THE-3780 row 39. A dispatched run that the release lane bound to a generated
# release pull request is classified from that verified base, so a pending-major
# transition no longer blocks the RC pull request it is meant to release.
run_go_semantic_import_review_fixture \
  "premain" \
  "workflow_dispatch" \
  "release-please--branches--premain" \
  0 \
  "target=premain, event=pr"

run_go_semantic_import_review_fixture \
  "premain" \
  "workflow_dispatch" \
  "premain" \
  0 \
  "target=premain, event=pr"

# The dispatch ref alone is still never authorization: without a resolved,
# verified pull request base the run falls back to the push rules, which refuse
# an arbitrary dispatched ref exactly as before.
run_go_semantic_import_review_fixture \
  "" \
  "workflow_dispatch" \
  "release-please--branches--premain" \
  1 \
  "pending v7 semantic import transition is not allowed on push ref release-please--branches--premain"

run_go_semantic_import_review_fixture \
  "" \
  "workflow_dispatch" \
  "premain" \
  1 \
  "premain push cannot publish until the manifest is v7-numbered"

# A resolved base that contradicts a GitHub-supplied one must fail closed
# instead of the classifier silently picking either.
disagreement_fixture="$(mktemp -d)"
tmpdirs+=("${disagreement_fixture}")
write_go_pending_v7_semantic_fixture "${disagreement_fixture}"
set +e
disagreement_output="$(
  GITHUB_BASE_REF=staging \
  GITHUB_EVENT_NAME=pull_request_review \
  GITHUB_REF_NAME=882/merge \
  RELEASE_CYCLE_PR_BASE_REF=premain \
    bash "${repo_root}/scripts/verify-go-semantic-import-version.sh" --repo-root "${disagreement_fixture}" 2>&1
)"
disagreement_status=$?
set -e
if [[ "${disagreement_status}" -eq 0 ]]; then
  printf '%s\n' "${disagreement_output}"
  echo "release-verifier-policy-test: review fixture with a contradicting resolved base must fail"
  exit 1
fi
expect_contains \
  "${disagreement_output}" \
  "disagrees with the resolved pull request base premain" \
  "review fixture contradicting resolved base"

grep -Fq "TABLETHEORY_PENDING_MAJOR_PREMAIN_CONTEXT=publication-skip" \
  "${repo_root}/.github/workflows/prerelease.yml" || {
  echo "release-verifier-policy-test: prerelease publication workflow must classify pending-major state as skip-only"
  exit 1
}
pending_major_fence_count="$(
  grep -Fc "steps.cycle.outputs.pending_major_transition != 'true'" \
    "${repo_root}/.github/workflows/prerelease.yml" || true
)"
if [[ "${pending_major_fence_count}" -lt 2 ]]; then
  echo "release-verifier-policy-test: prerelease publication action must be fenced from pending-major state"
  exit 1
fi
grep -Fq "TABLETHEORY_PENDING_MAJOR_PREMAIN_CONTEXT=rc-pr-generation" \
  "${repo_root}/.github/workflows/prerelease-pr.yml" || {
  echo "release-verifier-policy-test: prerelease PR workflow must use the RC-PR-only pending-major context"
  exit 1
}

for fixture in "${fixtures_dir}"/cycle-*; do
  run_cycle_fixture "${fixture}"
done

for fixture in "${fixtures_dir}"/watch-*; do
  run_watch_fixture "${fixture}"
done

echo "release-verifier-policy-test: PASS"
