#!/usr/bin/env bash
# Purpose: prove a shell metacharacter in DYNAMODB_ENDPOINT cannot reach a recipe.
#
# The Makefile interpolates DYNAMODB_ENDPOINT into `if` condition lists
# (`DDB_LOCAL_PROBE ... -endpoint $(DYNAMODB_ENDPOINT)`) and into `echo` lines, so
# `make docker-up DYNAMODB_ENDPOINT='http://localhost:8000; <command>'` ran the
# second command as part of the shell's condition list — a command injection in the
# repository's own operator surface (scan row 43, `commit:18b626be`).
#
# The value is now validated as a plain http(s) URL and single-quoted wherever it
# is expanded. This test proves the refusal, proves a valid endpoint still expands,
# and proves the quoting by removing the dry run's shell: `make -n` output must show
# the quoted argument.
#
# Limitation kept explicit: make expands `$(shell ...)` inside a command-line
# variable assignment itself, before any recipe or this guard exists. No Makefile
# can prevent that; it is make's own evaluation order, not an interpolation defect.
#
# Usage: bash scripts/test-makefile-endpoint-injection-policy.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

fail() {
  echo "makefile-endpoint-policy: FAIL ($1)" >&2
  exit 1
}

# Positive control: the documented default keeps working, and the probe argument
# is quoted so a shell would see one word.
# The variable is removed from the environment for this case: a contained run
# declares DYNAMODB_ENDPOINT for the gate, and make prefers an environment value to
# the Makefile's own default, which would test the declaration rather than the
# default this control is about.
valid="$(env -u DYNAMODB_ENDPOINT make -n docker-up 2>&1)" || {
  printf '%s\n' "${valid}"
  fail "the default endpoint must still expand"
}
grep -Fq -- "-endpoint 'http://localhost:8000'" <<<"${valid}" \
  || fail "the probe endpoint must be single-quoted"

# A non-default but plain URL is still accepted.
valid_custom="$(make -n docker-up DYNAMODB_ENDPOINT='http://127.0.0.1:9555' 2>&1)" || {
  printf '%s\n' "${valid_custom}"
  fail "a plain non-default endpoint must still expand"
}
grep -Fq -- "-endpoint 'http://127.0.0.1:9555'" <<<"${valid_custom}" \
  || fail "a plain non-default endpoint must be single-quoted"

# Negative controls: each metacharacter is refused before a recipe could run, and
# the refusal names the offending value.
marker="$(mktemp)"
rm -f "${marker}"
for hostile in \
  "http://localhost:8000; touch ${marker}" \
  "http://localhost:8000 && touch ${marker}" \
  "http://localhost:8000|touch ${marker}" \
  "http://localhost:8000\`touch ${marker}\`" \
  "http://localhost:8000'; touch ${marker}; echo '"; do
  set +e
  output="$(make -n docker-up DYNAMODB_ENDPOINT="${hostile}" 2>&1)"
  status=$?
  set -e
  if [[ "${status}" -eq 0 ]]; then
    printf '%s\n' "${output}"
    fail "an endpoint carrying a shell metacharacter was accepted: ${hostile}"
  fi
  grep -Fq "DYNAMODB_ENDPOINT must be a plain http(s) URL" <<<"${output}" \
    || fail "the refusal did not name the endpoint rule for: ${hostile}"
  if [[ -e "${marker}" ]]; then
    rm -f "${marker}"
    fail "a refused endpoint still executed its payload: ${hostile}"
  fi
done

# `$(shell ...)` is make's own expansion and runs before this guard, so the payload
# has already executed by the time the value is validated: that is make's evaluation
# order, not an interpolation defect, and no Makefile can prevent it. The refusal is
# still asserted so the run does not proceed with the hostile value.
set +e
output="$(make -n docker-up DYNAMODB_ENDPOINT='x$(shell touch '"${marker}"')' 2>&1)"
status=$?
set -e
[[ "${status}" -ne 0 ]] || fail "a \$(shell ...) endpoint must be refused"
grep -Fq "DYNAMODB_ENDPOINT must" <<<"${output}" \
  || fail "the $(shell ...) refusal did not name the endpoint rule"
rm -f "${marker}"

# The rule applies to every target that expands the endpoint, not just docker-up.
set +e
output="$(make -n integration DYNAMODB_ENDPOINT='http://localhost:8000; touch '"${marker}" 2>&1)"
status=$?
set -e
[[ "${status}" -ne 0 ]] || fail "a swallowing target accepted a hostile endpoint"
[[ ! -e "${marker}" ]] || {
  rm -f "${marker}"
  fail "a swallowing target executed the payload"
}

echo "makefile-endpoint-policy: PASS"
