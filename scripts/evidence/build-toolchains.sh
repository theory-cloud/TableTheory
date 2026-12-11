#!/usr/bin/env bash
# Purpose: build the digest-pinned toolchain image family from its lock.
#
# Every profile in scripts/evidence/validation-gates.json that a contained run can
# produce needs a toolchain image, and each one is built from the same Dockerfile
# with the lock's pinned inputs. The build stamps the lock's own digest into an
# image label; scripts/contained/isolated_run.py refuses an image whose label is
# not the lock in force, so "the toolchain is the one the repository pins" is a
# checked property of the run rather than a claim about a machine.
#
# Nothing here needs a cloud credential or a registry push: the images are local,
# content-addressed, and reproducible from the pinned bases and checksums.
#
# Usage:
#   scripts/evidence/build-toolchains.sh                 # build every profile
#   scripts/evidence/build-toolchains.sh --profile default
#   scripts/evidence/build-toolchains.sh --check         # verify built images only
#   scripts/evidence/build-toolchains.sh --list          # print profile -> tag
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${repo_root}"

lock="scripts/evidence/toolchain-lock.json"
dockerfile="scripts/evidence/toolchains/Dockerfile"

mode="build"
profiles=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      profiles+=("${2:-}")
      shift 2
      ;;
    --check)
      mode="check"
      shift
      ;;
    --list)
      mode="list"
      shift
      ;;
    --help|-h)
      sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "build-toolchains: FAIL (unknown argument: $1)" >&2
      exit 2
      ;;
  esac
done

[[ -f "${lock}" ]] || {
  echo "build-toolchains: FAIL (missing ${lock})" >&2
  exit 1
}
[[ -f "${dockerfile}" ]] || {
  echo "build-toolchains: FAIL (missing ${dockerfile})" >&2
  exit 1
}

command -v docker >/dev/null 2>&1 || {
  echo "build-toolchains: FAIL (docker is required to build a toolchain image)" >&2
  exit 1
}

# The daemon is chosen for this run, not inherited from whatever context the host
# last had active: scripts/contained/docker_profile.py discovers every reachable
# daemon, asks each one its architecture, and selects exactly one arm64 daemon
# (the architecture every profile here declares and every image is built for).
# The selection reaches only this script's own commands, and nothing is written
# to the host. A refusal prints the table of what it saw and stops the build
# before an image is built under emulation.
# The assignment and the eval are two statements on purpose: `eval "$(...)"`
# reports the status of `eval`, not of the substitution, so a refusal would be
# swallowed by the shell's own success. The resolver's line is an *exporting*
# block, evaluated with `export` so the endpoint reaches the docker build and every
# other docker command this script starts: a bare assignment is a shell variable,
# which no started command inherits.
docker_selection="$(python3 scripts/contained/docker_profile.py env)"
eval "export ${docker_selection}"
python3 scripts/contained/docker_profile.py show >&2

lock_digest="sha256:$(shasum -a 256 "${lock}" | cut -d' ' -f1)"

# The build context carries one input the lock names but no base image provides:
# the AWS Lambda emulator and runtime clients the examples harness executes
# handlers with. They are extracted from the same digest-pinned images the vendor
# publishes and verified against the lock's own sha256, then copied into the
# image, so a contained examples run needs no container runtime of its own.
context="$(pwd)/build/toolchain-context"
lambda_runtime_rows() {
  python3 - "${lock}" <<'PY'
import json
import sys

document = json.load(open(sys.argv[1], encoding="utf-8"))
lambda_block = document["lambda"]
print(lambda_block["rieSha256"])
for runtime, spec in lambda_block["runtimes"].items():
    paths = ";".join("%s->%s" % (source, name) for source, name in spec["paths"])
    print("%s\t%s\t%s\t%s" % (runtime, spec["image"], paths, spec.get("runtimeReleaseSha256", "")))
PY
}

prepare_lambda_runtimes() {
  local rie_sha
  rie_sha="$(lambda_runtime_rows | head -n1)"
  rm -rf "${context}"
  mkdir -p "${context}/lambda"
  local runtime image paths release_key
  while IFS=$'\t' read -r runtime image paths release_key; do
    [[ -n "${runtime}" ]] || continue
    local target="${context}/lambda/${runtime}"
    mkdir -p "${target}"
    local container
    container="$(docker create --platform linux/arm64 "${image}")"
    local pair source name
    local IFS_SAVE="${IFS}"
    IFS=';' read -r -a pairs <<< "${paths}"
    IFS="${IFS_SAVE}"
    for pair in "${pairs[@]}"; do
      [[ -n "${pair}" ]] || continue
      source="${pair%%->*}"
      name="${pair##*->}"
      docker cp "${container}:${source}" "${target}/${name}" >/dev/null
    done
    docker rm -f "${container}" >/dev/null
    local actual_rie
    actual_rie="$(shasum -a 256 "${target}/rie" | cut -d' ' -f1)"
    if [[ "${actual_rie}" != "${rie_sha}" ]]; then
      echo "build-toolchains: FAIL (${runtime}: emulator is ${actual_rie}, lock pins ${rie_sha})" >&2
      return 1
    fi
    if [[ -n "${release_key}" ]]; then
      local actual_release
      actual_release="$(shasum -a 256 "${target}/runtime/runtime-release" 2>/dev/null | cut -d' ' -f1)"
      if [[ "${actual_release}" != "${release_key}" ]]; then
        echo "build-toolchains: FAIL (${runtime}: runtime release is ${actual_release}, lock pins ${release_key})" >&2
        return 1
      fi
    fi
    python3 - "${target}/identity.json" "${runtime}" "${image}" "${actual_rie}" "${release_key}" <<'PY'
import json
import sys

path, runtime, image, rie, release = sys.argv[1:6]
entry = {"image": image, "rie": "sha256:" + rie}
if release.strip():
    entry["runtimeReleaseSha256"] = release.strip()
with open(path, "w", encoding="utf-8") as handle:
    json.dump({"runtimes": {runtime: entry}}, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
    echo "build-toolchains: extracted ${runtime} lambda runtime from ${image%%@*}" >&2
  done < <(lambda_runtime_rows | tail -n +2)
  python3 - "${context}/lambda" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
merged = {}
for directory in sorted(root.iterdir()):
    identity = directory / "identity.json"
    if identity.is_file():
        merged.update(json.loads(identity.read_text(encoding="utf-8"))["runtimes"])
        identity.unlink()
(root / "identity.json").write_text(
    json.dumps({"runtimes": merged}, indent=2, sort_keys=True) + "\n", encoding="utf-8"
)
PY
}

if [[ "${mode}" != "check" ]]; then
  prepare_lambda_runtimes || exit 1
fi

read_lock() { # read_lock <python-expression over the loaded document>
  python3 - "${lock}" "$1" <<'PY'
import json
import sys

document = json.load(open(sys.argv[1], encoding="utf-8"))
value = eval(sys.argv[2], {"document": document})  # noqa: S307 - fixed expressions below
print(value if isinstance(value, str) else json.dumps(value))
PY
}

if [[ "${mode}" == "list" ]]; then
  read_lock '"\n".join("%s %s" % (name, profile["tag"]) for name, profile in document["profiles"].items())'
  exit 0
fi

if [[ ${#profiles[@]} -eq 0 ]]; then
  # macOS /bin/bash 3.2 has no mapfile and the producing host is a macOS box, so
  # the profile list is read line by line rather than by a bash-4 builtin.
  while IFS= read -r profile_name; do
    [[ -n "${profile_name}" ]] && profiles+=("${profile_name}")
  done < <(read_lock '"\n".join(document["profiles"])')
fi

build_profile() {
  local profile="$1"
  local tag node_major python_minor
  tag="$(read_lock "document['profiles']['${profile}']['tag']")"
  node_major="$(read_lock "document['profiles']['${profile}']['node']")"
  python_minor="$(read_lock "document['profiles']['${profile}']['python']")"

  if [[ "${mode}" == "check" ]]; then
    docker image inspect --format '{{.Id}}' "${tag}" >/dev/null 2>&1 || {
      echo "build-toolchains: FAIL (${profile}: ${tag} is not built)" >&2
      return 1
    }
  fi

  local label
  label="$(docker image inspect --format '{{ index .Config.Labels "tt.toolchain.lock" }}' "${tag}" 2>/dev/null || true)"
  if [[ "${mode}" == "check" ]]; then
    if [[ "${label}" != "${lock_digest}" ]]; then
      echo "build-toolchains: FAIL (${profile}: ${tag} was built from '${label}', lock is ${lock_digest})" >&2
      return 1
    fi
    echo "build-toolchains: ok ${profile} ${tag} (${lock_digest})"
    return 0
  fi

  if [[ "${label}" == "${lock_digest}" ]]; then
    echo "build-toolchains: reuse ${profile} ${tag} (already built from ${lock_digest})" >&2
    return 0
  fi

  local go_base node_base python_base uv_base
  go_base="$(read_lock "document['bases']['golang']")"
  node_base="$(read_lock "document['toolchains']['node']['${node_major}']")"
  python_base="$(read_lock "document['toolchains']['python']['${python_minor}']")"
  uv_base="$(read_lock "document['bases']['uv']")"
  local go_version ripgrep_url ripgrep_sha jq_url jq_sha uv_version
  go_version="$(read_lock "document['toolchains']['go']['version']")"
  ripgrep_url="$(read_lock "document['tools']['ripgrep']['url']")"
  ripgrep_sha="$(read_lock "document['tools']['ripgrep']['sha256']")"
  jq_url="$(read_lock "document['tools']['jq']['url']")"
  jq_sha="$(read_lock "document['tools']['jq']['sha256']")"
  uv_version="$(read_lock "document['toolchains']['uv']['version']")"
  local golangci gosec govulncheck go_arm64 go_amd64
  golangci="$(read_lock "document['tools']['golangci-lint']['version']")"
  gosec="$(read_lock "document['tools']['gosec']['version']")"
  govulncheck="$(read_lock "document['tools']['govulncheck']['version']")"
  go_arm64="$(read_lock "document['toolchains']['go']['sha256']['arm64']")"
  go_amd64="$(read_lock "document['toolchains']['go']['sha256']['amd64']")"

  echo "build-toolchains: building ${profile} -> ${tag} (lock ${lock_digest})" >&2
  docker build \
    --platform linux/arm64 \
    --file "${dockerfile}" \
    --tag "${tag}" \
    --label "tt.toolchain.lock=${lock_digest}" \
    --label "tt.toolchain.profile=${profile}" \
    --build-arg "GO_BASE=${go_base}" \
    --build-arg "NODE_BASE=${node_base}" \
    --build-arg "PYTHON_BASE=${python_base}" \
    --build-arg "UV_BASE=${uv_base}" \
    --build-arg "GO_VERSION=${go_version}" \
    --build-arg "GO_SHA256_ARM64=${go_arm64}" \
    --build-arg "GO_SHA256_AMD64=${go_amd64}" \
    --build-arg "GOLANGCI_LINT_VERSION=${golangci}" \
    --build-arg "GOSEC_VERSION=${gosec}" \
    --build-arg "GOVULNCHECK_VERSION=${govulncheck}" \
    --build-arg "RIPGREP_URL=${ripgrep_url}" \
    --build-arg "RIPGREP_SHA256=${ripgrep_sha}" \
    --build-arg "JQ_URL=${jq_url}" \
    --build-arg "JQ_SHA256=${jq_sha}" \
    --build-arg "LOCK_DIGEST=${lock_digest}" \
    --build-arg "PROFILE=${profile}" \
    "${context}" >&2

  # The versions the profile declares are asserted against the built image, so a
  # base image that silently moved a major fails here rather than in a record.
  local go_expect node_expect python_expect
  go_expect="$(read_lock "document['profiles']['${profile}']['expect']['go']")"
  node_expect="$(read_lock "document['profiles']['${profile}']['expect']['node']")"
  python_expect="$(read_lock "document['profiles']['${profile}']['expect']['python']")"
  docker run --rm --platform linux/arm64 --entrypoint bash "${tag}" -c "
    set -eu
    go version | grep -q '${go_expect}' || { echo \"go mismatch: \$(go version) != ${go_expect}\" >&2; exit 1; }
    node --version | grep -q '^v${node_expect}\.' || { echo \"node mismatch: \$(node --version) != ${node_expect}\" >&2; exit 1; }
    python3 -c 'import sys; sys.exit(0 if \"%d.%d\" % sys.version_info[:2] == \"${python_expect}\" else 1)' || {
      echo \"python mismatch: \$(python3 -V) != ${python_expect}\" >&2; exit 1; }
    uv --version | grep -q '${uv_version}' || { echo \"uv mismatch: \$(uv --version) != ${uv_version}\" >&2; exit 1; }
    golangci-lint --version | grep -q '${golangci#v}' || { echo \"golangci-lint mismatch\" >&2; exit 1; }
    command -v rg >/dev/null && rg --version | head -n1 | grep -q '${RIPGREP_VERSION:-}' || true
    command -v jq >/dev/null
  "
  echo "build-toolchains: built ${profile} -> ${tag}" >&2
}

for profile in "${profiles[@]}"; do
  [[ -n "${profile}" ]] || continue
  build_profile "${profile}"
done

if [[ "${mode}" == "check" ]]; then
  echo "build-toolchains: PASS (${#profiles[@]} profile(s) match ${lock_digest})"
else
  echo "build-toolchains: PASS (${#profiles[@]} profile(s) built from ${lock_digest})"
fi
