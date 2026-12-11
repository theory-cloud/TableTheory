#!/usr/bin/env bash
set -euo pipefail

# Composition, not a second execution: when the rubric gate composes this
# gate's reviewed record, the record is verified against these exact inputs and
# this script exits without running its commands again. A record that does not
# apply (stale, missing, failed, or another profile) makes this a no-op and the
# real command below runs.
if bash scripts/evidence/reuse-if-recorded.sh unit; then
  echo "unit-tests: PASS (reused the reviewed evidence record)"
  exit 0
fi

# The root Go suite compiles this repository's TypeScript: the detached-work
# scanner loads the TypeScript compiler from ts/. That dependency tree is part of
# this gate's inputs, and it used to be ambient host state - a checkout where
# `npm ci` had run at some point. A contained run starts from a fresh clone, so the
# tree is installed here, by the same script the ts gate uses, before the suite that
# needs it runs.
if [[ -f "ts/package.json" && ! -d "ts/node_modules" ]]; then
  bash scripts/verify-typescript-deps.sh
fi

make test-unit

if [[ -f "ts/package.json" ]]; then
  npm --prefix ts run test:unit
fi

if [[ -f "py/pyproject.toml" ]]; then
  if [[ ! -d "py/.venv" ]]; then
    bash scripts/verify-python-deps.sh
  fi
  uv --directory py run pytest -q tests/unit
fi

echo "unit-tests: PASS"
