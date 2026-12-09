#!/usr/bin/env bash
# Purpose: prove a floor record is produced from clean host state by default.
#
# Architecture-bound dependency trees and build outputs from the default macOS
# host must never answer a Linux floor gate: a record produced from a reused tree
# would claim a proof the host did not produce (the residual recorded after #910 as
# "floor evidence requires forced, clean-host-state production").
#
# The test copies the real helper into a throwaway tree with the arch-bound trees
# present, stubs `docker` (nothing runs a container), and asserts:
#   * the default removes ts/node_modules, ts/dist, ts/coverage, py/.venv,
#     py/build and py/dist, and reports host-state=clean;
#   * --keep-host-state is the only opt-out, keeps the trees, and says so.
#
# Usage: bash scripts/test-floor-clean-state-policy.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

fail() {
  echo "floor-clean-state-policy: FAIL ($1)" >&2
  exit 1
}

# The helper used to build its container setup from a quoted here-document inside a
# command substitution, which Bash 3.2 (the macOS default) does not honour: it ended
# the substitution early and ran the rest of the body as host code, so this test
# skipped under Bash 4 rather than pretend to cover it. That construction is gone —
# the setup is a function whose here-document is a plain redirection — so the helper
# is exercised under the OLDEST bash on the host, which is the shell that used to
# fail. Nothing is skipped here: a regression must fail this test on the machine that
# can actually reproduce it.
shells=()
for candidate in /bin/bash /usr/bin/bash /usr/local/bin/bash /opt/homebrew/bin/bash "$(command -v bash)"; do
  [[ -n "${candidate}" && -x "${candidate}" ]] || continue
  duplicate=""
  for seen in "${shells[@]+"${shells[@]}"}"; do
    [[ "$(readlink -f "${seen}" 2>/dev/null || printf '%s' "${seen}")" == \
       "$(readlink -f "${candidate}" 2>/dev/null || printf '%s' "${candidate}")" ]] && duplicate="1"
  done
  [[ -n "${duplicate}" ]] || shells+=("${candidate}")
done
[[ ${#shells[@]} -gt 0 ]] || fail "no bash interpreter is available to exercise the helper"

# Oldest first: the portability claim is about the oldest shell, not the newest.
helper_shell=""
helper_major=""
for candidate in "${shells[@]}"; do
  major="$("${candidate}" -c 'printf %s "${BASH_VERSINFO[0]}"')"
  if [[ -z "${helper_major}" || "${major}" -lt "${helper_major}" ]]; then
    helper_shell="${candidate}"
    helper_major="${major}"
  fi
done

prepare_tree() {
  local name="$1"
  local root="${work}/${name}"
  mkdir -p "${root}/scripts/evidence"
  cp "${repo_root}/scripts/evidence/floor-run.sh" "${root}/scripts/evidence/floor-run.sh"
  local path
  for path in ts/node_modules py/.venv py/build py/dist ts/dist ts/coverage; do
    mkdir -p "${root}/${path}"
    : >"${root}/${path}/arch-bound-marker"
  done
  printf '%s' "${root}"
}

# A `docker` that records its invocation and succeeds, so no container runs.
stub_dir="${work}/bin"
mkdir -p "${stub_dir}"
cat >"${stub_dir}/docker" <<'STUB'
#!/usr/bin/env bash
if [[ -n "${STUB_LOG:-}" ]]; then
  printf '%s\n' "$@" >>"${STUB_LOG}"
fi
exit 0
STUB
chmod +x "${stub_dir}/docker"

markers_present() {
  local root="$1"
  local path
  for path in ts/node_modules py/.venv py/build py/dist ts/dist ts/coverage; do
    [[ -e "${root}/${path}/arch-bound-marker" ]] || return 1
  done
  return 0
}

# Positive control: the default is clean host state.
clean_root="$(prepare_tree default)"
clean_log="${work}/clean-argv.log"
: >"${clean_log}"
set +e
output="$(STUB_LOG="${clean_log}" PATH="${stub_dir}:${PATH}" "${helper_shell}" "${clean_root}/scripts/evidence/floor-run.sh" \
  --profile floor-py3.12 --gate py 2>&1)"
status=$?
set -e
[[ "${status}" -eq 0 ]] || {
  printf '%s\n' "${output}"
  fail "the default run must succeed against the docker stub"
}
grep -Fq "host-state=clean" <<<"${output}" || {
  printf '%s\n' "${output}"
  fail "the default run must report host-state=clean"
}
if markers_present "${clean_root}"; then
  fail "the default run must remove the architecture-bound trees"
fi
# A clean container has nothing to reuse, so its collector must be told to
# execute every command: a reused command would claim a proof this run did not
# produce.
grep -Fq -- "--force" "${clean_log}" || {
  fail "a clean-host-state run must force the collector to execute its commands"
}

# The exception is explicit and says so.
kept_root="$(prepare_tree kept)"
kept_log="${work}/kept-argv.log"
: >"${kept_log}"
set +e
output="$(STUB_LOG="${kept_log}" PATH="${stub_dir}:${PATH}" "${helper_shell}" "${kept_root}/scripts/evidence/floor-run.sh" \
  --profile floor-py3.12 --gate py --keep-host-state 2>&1)"
status=$?
set -e
[[ "${status}" -eq 0 ]] || {
  printf '%s\n' "${output}"
  fail "the opt-out run must succeed against the docker stub"
}
grep -Fq "host-state=kept" <<<"${output}" || {
  printf '%s\n' "${output}"
  fail "the opt-out run must report host-state=kept"
}
markers_present "${kept_root}" || fail "--keep-host-state must keep the trees"
grep -Fq -- "--force" "${kept_log}" \
  && fail "the explicit kept-state exception must not force execution on its own"

# The helper must not offer a second, silent way to reuse a tree: the retired
# opt-in spelling is gone, so a caller cannot believe it requested a clean run
# while reusing one.
grep -Fq -- "--clean-host-state" "${repo_root}/scripts/evidence/floor-run.sh" \
  && fail "--clean-host-state is the default and must not remain a flag"

# The Bash 3 portability regression has one signature: a here-document inside a
# command substitution. Bash 3.2 does not scan the body for the closing paren, so
# the substitution ends early and the rest of the body runs as host code. A plain
# here-document (as in the setup function) is a redirection and is safe on every
# shell, so the presence of this construct alone reintroduces the defect. Comment
# lines are stripped first: prose may name the construct, code may not use it.
if grep -v '^[[:space:]]*#' "${repo_root}/scripts/evidence/floor-run.sh" \
  | grep -Eq '\$\([[:space:]]*cat[[:space:]]+<<'; then
  fail "floor-run.sh wraps a here-document in a command substitution, which Bash 3.2 mis-parses"
fi

echo "floor-clean-state-policy: PASS (exercised under bash ${helper_major}.x at ${helper_shell}; ${#shells[@]} interpreter(s) found, no skip)"
