#!/usr/bin/env bash
# Purpose: enforce the four shared examples invariants on this repository's
# example trees.
#
# The examples are the reference curriculum: whatever ships there is a pattern
# adopters copy, so the invariants are checked mechanically rather than by
# review. The rules and their rationale live in scripts/examples/lint_examples.py
# (EXL-1 unauthenticated mutation seam, EXL-2 public test seam, EXL-3 middleware
# bypass, EXL-4 hardcoded authorized guard).
#
# Usage: bash scripts/verify-examples-lint.sh [--quiet]
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

python="${PYTHON:-python3}"

"${python}" scripts/examples/lint_examples.py --root examples "$@"
echo "examples-lint: PASS (EXL-1..EXL-4 hold for examples/)"
