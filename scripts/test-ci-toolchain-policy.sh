#!/usr/bin/env bash
set -euo pipefail

# ci-toolchain-guard: file-owns-npm-ci-fixtures
#
# The `npm ci` strings below are fixtures this test feeds to the guard, not
# installs it performs, so the guard skips this file. A regression here can
# still never turn the guard vacuous: cases 1 and 2 assert that a lockfile
# install without `--ignore-scripts` is rejected and that the same install with
# the flag passes.
#
# Policy test for the scripts/verify-ci-toolchain.sh guards added by the
# governance-conformance wave (rubric COM-2):
#
#   - every third-party action pinned to a full commit SHA
#   - every `npm ci` runs with `--ignore-scripts`
#   - the verify-only CI shape: a push trigger is a publish side effect only, no
#     workflow executes a gate from the tracked evidence registry, no workflow
#     runs any entry point that can write a record (every wrapper, and the
#     validation_evidence module behind them, however it is invoked), and the
#     record verifier runs on pull requests to staging and nowhere else
#   - the lint toolchain pin lives in the repository, because CI installs no
#     linter in a verify-only repository
#
# Each case builds a throwaway workflow tree, runs the real verifier inside it,
# and asserts both the exit status and the emitted message, so a guard cannot
# silently become vacuous or start rejecting conforming input.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
verifier="${repo_root}/scripts/verify-ci-toolchain.sh"

if [[ ! -f "${verifier}" ]]; then
  echo "ci-toolchain-policy: FAIL (missing ${verifier})"
  exit 1
fi

failures=0
controls=0
assertions=0

scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT

case_dir=""
output=""
status=0

begin_case() {
  controls=$((controls + 1))
  case_dir="$(mktemp -d "${scratch}/case.XXXXXX")"
  mkdir -p "${case_dir}/.github/workflows" "${case_dir}/scripts/evidence"
  printf 'module example.com/fixture\n\ngo 1.26\n\ntoolchain go1.26.6\n' >"${case_dir}/go.mod"
  # The guard reads the gate command list from the tracked registry, so every
  # case carries a minimal one. Its content only needs the one gate command the
  # gate-execution cases exercise.
  cat >"${case_dir}/scripts/evidence/validation-gates.json" <<'JSON'
{"schemaVersion": 1, "gates": {"unit": {"kind": "source", "commands": [{"id": "unit", "argv": ["bash", "scripts/verify-unit-tests.sh"]}]}}}
JSON
  # The local lint pin the guard requires of a verify-only repository.
  printf 'GOLANGCI_LINT_VERSION ?= v2.14.0\n' >"${case_dir}/Makefile"
  # Reads GOLANGCI_LINT_VERSION from the Makefile; never restates a version.
  printf '%s\n' 'pin="$(awk -F= /^GOLANGCI_LINT_VERSION/ {print $2} Makefile)"' \
    >"${case_dir}/scripts/ensure-go-lint.sh"
}

write_workflow() {
  cat >"${case_dir}/.github/workflows/$1"
}

run_verifier() {
  set +e
  output="$(cd "${case_dir}" && bash "${verifier}" 2>&1)"
  status=$?
  set -e
}

report_failure() {
  echo "ci-toolchain-policy: FAIL ($1)"
  printf '%s\n' "${output}" | sed 's/^/    /'
  failures=$((failures + 1))
}

expect_status() {
  local expected="$1" label="$2"
  assertions=$((assertions + 1))
  if [[ "${expected}" == PASS && "${status}" -ne 0 ]]; then
    report_failure "${label}: expected PASS, verifier exited ${status}"
  elif [[ "${expected}" == FAIL && "${status}" -eq 0 ]]; then
    report_failure "${label}: expected FAIL, verifier passed"
  fi
}

expect_message() {
  local needle="$1" label="$2"
  assertions=$((assertions + 1))
  grep -Fq -- "${needle}" <<< "${output}" || report_failure "${label}: missing message '${needle}'"
}

# 1. A lockfile install without --ignore-scripts is rejected.
begin_case
write_workflow ci.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: npm ci
YAML
run_verifier
expect_status FAIL "npm ci without --ignore-scripts"
expect_message "must pass --ignore-scripts" "npm ci without --ignore-scripts"

# 2. The same install with --ignore-scripts passes.
begin_case
write_workflow ci.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: npm --prefix ts ci --ignore-scripts
YAML
run_verifier
expect_status PASS "npm ci --ignore-scripts"

# 3. A mutable action tag is rejected.
begin_case
write_workflow ci.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
YAML
run_verifier
expect_status FAIL "unpinned action"
expect_message "is not pinned to a full commit SHA" "unpinned action"

# 4. A commit-SHA-pinned action passes.
begin_case
write_workflow ci.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
YAML
run_verifier
expect_status PASS "SHA-pinned action"

# 4b. A SHA hidden in a YAML comment does not pin the action: the executable ref
#     is the mutable tag, so the guard must reject it.
begin_case
write_workflow ci.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7 # @0123456789abcdef0123456789abcdef01234567
YAML
run_verifier
expect_status FAIL "comment-only SHA pin"
expect_message "is not pinned to a full commit SHA" "comment-only SHA pin"

# 5. A push trigger on a workflow that is not a publish workflow fails closed.
begin_case
write_workflow ci.yml <<'YAML'
name: fixture
on:
  push:
    branches: ["staging"]
  pull_request:
    branches: ["staging"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo build
YAML
run_verifier
expect_status FAIL "gate-class push trigger"
expect_message "declares a push trigger but is not a publish workflow" "gate-class push trigger"

# 6. The documented publish workflows keep their push trigger.
begin_case
write_workflow pages.yml <<'YAML'
name: fixture
on:
  push:
    branches: ["staging"]
  pull_request:
    branches: ["staging"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo build
YAML
run_verifier
expect_status PASS "publish workflow push trigger"

# 7. Executing a gate command from the registry in CI fails closed.
begin_case
write_workflow ci.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: bash scripts/verify-unit-tests.sh
YAML
run_verifier
expect_status FAIL "gate executed in CI"
expect_message "executes a recorded gate in CI" "gate executed in CI"

# 8. A record verifier on a promotion pull request fails closed.
begin_case
write_workflow verify.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["premain", "main"]
jobs:
  verify:
    runs-on: ubuntu-latest
    steps:
      - run: bash scripts/evidence/verify-gate.sh --gate unit
YAML
run_verifier
expect_status FAIL "record verification on a promotion pull request"
expect_message "verifies the evidence record on promotion pull requests" "record verification on a promotion pull request"

# 9. The same verifier on a pull request to staging passes, in both branch-list
#    forms.
begin_case
write_workflow verify.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: [staging]
jobs:
  verify:
    runs-on: ubuntu-latest
    steps:
      - run: bash scripts/evidence/verify-gate.sh --gate unit
YAML
run_verifier
expect_status PASS "record verification on staging, inline branch list"

begin_case
write_workflow verify.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches:
      - "staging"
jobs:
  verify:
    runs-on: ubuntu-latest
    steps:
      - run: bash scripts/evidence/verify-gate.sh --gate unit
YAML
run_verifier
expect_status PASS "record verification on staging, block branch list"

# 9b. A workflow that produces evidence in CI fails closed. A producer never
#     names a gate from the registry - it runs the contained path, which executes
#     every approved command - so the gate-command guard alone cannot see it. This
#     is the shape of the `Contained Evidence Producer` workflow removed on
#     2026-12-11 (added by #927 on 2026-12-09): a 180-minute pull request job that
#     re-ran the suite CI exists to read evidence for. Failing first on the shape
#     that preceded this control.
begin_case
write_workflow contained-evidence-producer.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  produce:
    runs-on: ubuntu-latest
    timeout-minutes: 180
    steps:
      - run: bash scripts/evidence/build-toolchains.sh
      - run: bash scripts/evidence/contained-collect.sh --profile linux-arm64 --skip-toolchains
YAML
run_verifier
expect_status FAIL "evidence produced in CI"
expect_message "produces evidence in CI by running scripts/evidence/contained-collect.sh" "evidence produced in CI"
expect_message "evidence is produced locally through the contained path and CI verifies only" "evidence produced in CI"

# 9c. Every entry point a workflow can use to write a record is refused by name,
#     not just the two wrappers the removed workflow happened to call. The record
#     writer is scripts/evidence/validation_evidence.py, the module every
#     producing wrapper execs, and a workflow can reach it without naming the
#     file: `python3 -m validation_evidence` after a `cd`, or an inline import.
#     The module needle is the reason both spellings are refused, so both are
#     controls, and the wrappers that reach the same writer are controls of their
#     own. Path spelling is not a control either: one fixture prefixes `./`, which
#     a path-shaped needle written without it would miss.
producer_fixtures=(
  "python3 scripts/evidence/validation_evidence.py collect --gate rubric --profile linux-arm64|scripts/evidence/validation_evidence.py"
  "python3 -m validation_evidence collect --gate rubric --profile linux-arm64|scripts/evidence/validation_evidence.py"
  "python3 -c 'import validation_evidence; raise SystemExit(validation_evidence.main([\"collect\"]))'|scripts/evidence/validation_evidence.py"
  "bash scripts/evidence/contained-collect.sh --profile linux-arm64|scripts/evidence/contained-collect.sh"
  "bash scripts/evidence/collect.sh --gate unit|scripts/evidence/collect.sh"
  "bash ./scripts/evidence/floor-run.sh --profile floor-node22|scripts/evidence/floor-run.sh"
  "bash scripts/evidence/build-toolchains.sh --check|scripts/evidence/build-toolchains.sh"
  "bash scripts/contained/isolated-run.sh --plan|scripts/contained/isolated-run.sh"
  "python3 scripts/contained/isolated_run.py plan|scripts/contained/isolated_run.py"
  "python3 -m isolated_run plan|scripts/contained/isolated_run.py"
)
for producer_fixture in "${producer_fixtures[@]}"; do
  producer_line="${producer_fixture%%|*}"
  producer_point="${producer_fixture#*|}"
  begin_case
  write_workflow evidence-producer.yml <<YAML
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  produce:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - run: ${producer_line}
YAML
  run_verifier
  expect_status FAIL "evidence produced by ${producer_point}"
  expect_message "produces evidence in CI by running ${producer_point}" "evidence produced by ${producer_point}"
done

# 9d. The verification entry points are not producers: they read a record and
#     execute no recorded command, so a workflow that names them is the shape CI
#     is supposed to have and must not be flagged. This is the control against a
#     needle wide enough to refuse the job that verifies the rubric.
begin_case
write_workflow verify-only.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  verify:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - run: bash scripts/evidence/verify-gate.sh --gate rubric --profile linux-arm64
      - run: bash scripts/evidence/verify.sh --gate unit --profile linux-arm64
      - run: bash scripts/evidence/reuse-if-recorded.sh unit
YAML
run_verifier
expect_status PASS "verification entry points are not producers"

# 9e. The verifier alone is the shape that passes: verification on the pull
#     request to staging, no producer, no gate command.
begin_case
write_workflow local-harness-evidence.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  verify:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - run: bash scripts/evidence/verify-gate.sh --gate examples-local --profile linux-arm64
YAML
run_verifier
expect_status PASS "verify-only local harness check"

# 10. The local lint pin must be tracked, and CI must not install a linter.
begin_case
write_workflow verify.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  verify:
    runs-on: ubuntu-latest
    steps:
      - run: bash scripts/evidence/verify-gate.sh --gate unit
YAML
printf 'lint:\n\t@echo lint\n' >"${case_dir}/Makefile"
run_verifier
expect_status FAIL "missing local lint pin"
expect_message "must declare GOLANGCI_LINT_VERSION" "missing local lint pin"

begin_case
write_workflow lint.yml <<'YAML'
name: fixture
on:
  pull_request:
    branches: ["staging"]
jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - run: go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0
YAML
run_verifier
expect_status FAIL "CI installs a linter"
expect_message "must not install a linter" "CI installs a linter"

if [[ "${failures}" -ne 0 ]]; then
  echo "ci-toolchain-policy: FAIL (${failures} issue(s))"
  exit 1
fi

echo "ci-toolchain-policy: PASS (${assertions} assertions in ${controls} controls; pinning, lockfile-install, verify-only shape and local lint pin guards are live)"
