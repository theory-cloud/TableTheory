#!/usr/bin/env bash
# Purpose: entry point for scripts/evidence/attestation-gate.py.
#
# Thin wrapper only: resolve the repository root from this file's location and
# hand every argument to the Python implementation. Keeping the shell surface
# trivial means the behaviour lives in one reviewed place.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${repo_root}"

exec python3 "scripts/evidence/attestation-gate.py" "$@"
