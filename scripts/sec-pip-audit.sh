#!/usr/bin/env bash
set -euo pipefail

if [[ ! -f "py/pyproject.toml" ]]; then
  echo "pip-audit: SKIP (py/pyproject.toml not found)"
  exit 0
fi

if [[ ! -d "py/.venv" ]]; then
  bash scripts/verify-python-deps.sh
fi

requirements_file="$(mktemp)"
trap 'rm -f "${requirements_file}"' EXIT

# Audit the project lock through an exported requirements view instead of
# installing pip-audit into the project environment. This keeps scanner tooling
# out of py/uv.lock so Dependabot tracks TableTheory dependencies rather than
# the audit tool's own pip/pip-api implementation details.
# The export keeps the lock's hashes. They are what lets pip-audit audit the
# pinned closure without a resolver - `--disable-pip` accepts only a hashed
# requirements file or a `--no-deps` audit that would ignore the transitive set -
# so the audited rows are the artifacts `py/uv.lock` names, not a re-resolution.
uv --directory py export \
  --all-extras \
  --frozen \
  --no-emit-project \
  --output-file "${requirements_file}" >/dev/null

source scripts/lib/retry.sh

# Fail on any known vulnerability (no green-by-severity). pip-audit resolves
# every pinned requirement against pypi.org, which intermittently returns 5xx
# (observed 2026-09-28: a pypi 503 failed a gating SEC-2 run). Absorb that
# bounded transient window with backoff; a sustained outage or a real finding
# still fails the gate after the retries.
# The advisory origin and the resolution path are passed explicitly, because
# pip-audit has no environment variable for either:
#
#   * PIP_AUDIT_OSV_URL, when the caller declares one, is the OSV endpoint to
#     query. A contained run pins it at its replay authority, where the advisory
#     answers were captured and hashed during provisioning, so the execution phase
#     reads them with no egress;
#   * --disable-pip audits the exported lock as pins. Resolving the requirements
#     again would build a throwaway virtual environment - which fails outright in
#     an image whose Python has no bundled ensurepip - and would put a resolver
#     between the lock and the audit.
audit_args=(--disable-pip)
if [[ -n "${PIP_AUDIT_OSV_URL:-}" ]]; then
  audit_args+=(--vulnerability-service osv --osv-url "${PIP_AUDIT_OSV_URL}")
fi

theorydb_retry_bounded 3 5 "pip-audit" -- \
  uv tool run --from pip-audit==2.10.0 pip-audit \
  "${audit_args[@]}" \
  --requirement "${requirements_file}"

echo "pip-audit: PASS"
