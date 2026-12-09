#!/usr/bin/env bash
# Purpose: run the example modules whose suites need a live DynamoDB, inside the
# standard integration target.
#
# examples/multi-tenant is a separate Go module. Its DynamoDB-backed suites
# provision the example's real tables against DynamoDB Local, and the root
# module's `go list ./tests/integration/...` cannot reach them: before this lane
# existed, `make integration` reported success while those suites had never run
# (THE-3822). Every module listed in scripts/example-integration-lanes.txt is
# built, vetted and tested here instead.
#
# Containment:
#   * The endpoint is the one the integration target already started
#     (DYNAMODB_ENDPOINT, defaulting to the shared localhost:8000 convention).
#     The suites themselves refuse a non-loopback endpoint, so this lane cannot
#     reach hosted AWS.
#   * Packages run one at a time (-p 1), which is the cheapest scheduling against
#     one shared local backend. Correctness no longer depends on it: each package
#     declares its own table namespace in TestMain, so the packages create and
#     delete different tables and even a bare `go test ./...` cannot cross-delete.
#   * A package deletes only the tables it created (internal/testdb provisions
#     them through the framework's create identity); a table that already existed
#     is adopted and never deleted.
#
# Omission is guarded statically by scripts/example_integration_lanes.py, which
# `make rubric` runs through scripts/test-example-integration-lane-policy.sh.
#
# Usage: bash scripts/verify-example-integration.sh [--module DIR]...
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

lanes_file="scripts/example-integration-lanes.txt"
endpoint="${DYNAMODB_ENDPOINT:-http://localhost:8000}"

skip="${SKIP_INTEGRATION:-}"
if [[ "${skip}" == "1" || "${skip}" == "true" ]]; then
  echo "example-integration: SKIP (SKIP_INTEGRATION=${skip})"
  exit 0
fi

modules=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --module)
      modules+=("${2:-}")
      shift 2
      ;;
    *)
      echo "example-integration: unknown argument $1" >&2
      exit 2
      ;;
  esac
done

if [[ ${#modules[@]} -eq 0 ]]; then
  if [[ ! -f "${lanes_file}" ]]; then
    echo "example-integration: FAIL (the lane list ${lanes_file} is missing)" >&2
    exit 1
  fi
  while IFS= read -r line; do
    line="${line%%#*}"
    line="$(printf '%s' "${line}" | tr -d '[:space:]')"
    [[ -z "${line}" ]] && continue
    modules+=("${line}")
  done <"${lanes_file}"
fi

if [[ ${#modules[@]} -eq 0 ]]; then
  echo "example-integration: FAIL (${lanes_file} lists no module, so this lane would prove nothing)" >&2
  exit 1
fi

# The suites refuse a non-local endpoint on their own; this is the lane's own
# refusal, so a mispointed run never starts a build at all. Local means the
# loopback interface or the gateway of the container this lane runs in - the same
# definition the example's internal/testdb.IsLocalEndpoint applies, which is how a
# Linux floor proof reaches the local backend without ever naming a hosted one.
#
# A contained evidence run (scripts/attestation/isolated_run.py) starts the pinned
# backend as a service on an internal docker network and names it, so the endpoint
# is a single-label service name rather than loopback. That spelling is local for a
# stronger reason than loopback: a single-label name has no public resolution path,
# and the run it is used in has no route off the host, so the name can only resolve
# to a container on the run's own network. The allowance is therefore gated on the
# run declaring itself contained rather than granted to every caller.
contained_backend() {
  [[ "${TABLE_THEORY_EVIDENCE_CONTAINED:-}" == "isolated" ]] || return 1
  local host
  host="$(printf '%s' "${endpoint}" \
    | sed -e 's|^[a-z]*://||' -e 's|[:/].*$||')"
  [[ -n "${host}" && "${host}" != *.* && "${host}" != "localhost" ]]
}

case "${endpoint}" in
  http://localhost:*|http://127.*|http://0.0.0.0:*|http://\[::1\]:*|\
  http://host.docker.internal:*|http://gateway.docker.internal:*|\
  https://localhost:*|https://127.*|https://\[::1\]:*|\
  https://host.docker.internal:*|https://gateway.docker.internal:*)
    ;;
  *)
    if contained_backend; then
      echo "example-integration: contained backend '${endpoint}' (single-label service on the run's internal network)"
    else
      echo "example-integration: FAIL (DYNAMODB_ENDPOINT must name a local backend - loopback, the container gateway, or a contained run's service name - got '${endpoint}')" >&2
      exit 1
    fi
    ;;
esac

for module in "${modules[@]}"; do
  if [[ ! -f "${module}/go.mod" ]]; then
    echo "example-integration: FAIL (${module} is not a Go module: ${module}/go.mod is missing)" >&2
    exit 1
  fi

  echo "example-integration: ${module}: build"
  ( cd "${module}" && go build ./... )

  echo "example-integration: ${module}: vet"
  ( cd "${module}" && go vet ./... )

  echo "example-integration: ${module}: test"
  (
    cd "${module}"
    # Placeholder credentials: every fixture refuses a non-loopback endpoint, and
    # the SDK needs *some* credential source to sign a local request.
    AWS_ACCESS_KEY_ID=dummy \
      AWS_SECRET_ACCESS_KEY=dummy \
      AWS_REGION=us-east-1 \
      DYNAMODB_ENDPOINT="${endpoint}" \
      go test -p 1 -count=1 ./...
  )
done

echo "example-integration: PASS (${#modules[@]} module(s) built, vetted and tested)"
