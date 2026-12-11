#!/usr/bin/env bash
# Local, no-AWS variant of the cdk-multilang demo.
#
# Proves the cross-language "no drift" property against the run's DynamoDB
# Local and the local KMS: the Go runtime writes one shared item with an
# encrypted secret, then the TypeScript and Python runtimes read it back,
# decrypt the secret through KMS, and assert the same shape and plaintext. It
# also drift-checks the committed generated CDK construct against dms/demo.yml.
#
# KMS_KEY_ARN must point at a key in the local KMS (the examples harness
# provisions one with scripts/local/cmd/examples-local-kms-key). The script
# never contacts AWS.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
LOCAL_DIR="${REPO_ROOT}/examples/cdk-multilang/local"

if [[ -z "${KMS_KEY_ARN:-}" ]]; then
  echo "KMS_KEY_ARN is required for the encrypted local variant" >&2
  exit 1
fi

export AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-dummy}"
export AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-dummy}"
export DEMO_TABLE_NAME="${DEMO_TABLE_NAME:-demo_multilang_local}"
export GOTOOLCHAIN="$(awk '/^toolchain /{print $2; exit}' "$REPO_ROOT/go.mod")"

echo "==> drift-checking generated CDK construct against dms/demo.yml"
generated="$(cd "$REPO_ROOT" && go run ./cmd/tabletheory gen --cdk examples/cdk-multilang/dms/demo.yml)"
if ! diff <(printf '%s\n' "$generated") "${LOCAL_DIR}/generated-table.ts" >/dev/null; then
  echo "FAIL: local/generated-table.ts is stale; regenerate with:" >&2
  echo "  tabletheory gen --cdk examples/cdk-multilang/dms/demo.yml > examples/cdk-multilang/local/generated-table.ts" >&2
  exit 1
fi

if [[ ! -x "${REPO_ROOT}/ts/node_modules/.bin/tsx" ]]; then
  echo "==> installing TypeScript runtime dev deps"
  npm --prefix "${REPO_ROOT}/ts" ci --ignore-scripts
fi

echo "==> using the DynamoDB Local this run declared"
# The backend is provided by whoever started the run: `make examples-local`
# provisions the checked-in profile, and a contained run receives it from the
# isolation policy. Starting a private instance here would require a container
# runtime, which the sandbox this row runs in does not have (and must not have).
# The row keeps its own table name, so a shared backend still holds nothing it
# did not write.
if [[ -z "${DYNAMODB_ENDPOINT:-}" && -n "${AWS_ENDPOINT_URL_DYNAMODB:-}" ]]; then
  DYNAMODB_ENDPOINT="${AWS_ENDPOINT_URL_DYNAMODB}"
fi
if [[ -z "${DYNAMODB_ENDPOINT:-}" ]]; then
  echo "DYNAMODB_ENDPOINT is required: this row runs against the backend its run declared" >&2
  exit 1
fi
export DYNAMODB_ENDPOINT
ENDPOINT="${DYNAMODB_ENDPOINT%/}"

echo "==> waiting for DynamoDB Local on ${ENDPOINT}"
ready=""
for _ in $(seq 1 60); do
  if curl -sS --max-time 2 -o /dev/null "$ENDPOINT"; then
    ready="yes"
    break
  fi
  sleep 1
done
if [[ -z "$ready" ]]; then
  echo "DynamoDB Local did not become ready on ${ENDPOINT}" >&2
  exit 1
fi

echo "==> go: create shared table and write item (encrypted secret)"
(cd "$REPO_ROOT" && go run ./examples/cdk-multilang/local/go)

echo "==> node: read the same item via the TypeScript runtime"
"${REPO_ROOT}/ts/node_modules/.bin/tsx" "${LOCAL_DIR}/read.mts"

echo "==> python: read the same item via the Python runtime"
uv --directory "${REPO_ROOT}/py" run python "${LOCAL_DIR}/read.py"

echo "LOCAL CROSS-LANGUAGE NO-DRIFT: PASS"
