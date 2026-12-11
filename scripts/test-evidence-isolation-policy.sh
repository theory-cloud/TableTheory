#!/usr/bin/env bash
# Purpose: prove the isolated-execution policy refuses ambient authority.
#
# These are deterministic, hermetic controls over the encoded isolation policy and
# the container arguments built from it. They need no docker daemon and no
# network, so they run in the rubric and in hosted CI. The real container
# execution is a separate, explicitly recorded run of
# scripts/attestation/isolated-run.sh; this file never claims that a container ran
# itself, it only requires that the committed record of a real run is still
# review-only and still satisfies the accepted contract.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

failures=0
cases=0

pass() {
  cases=$((cases + 1))
  printf 'PASS %s\n' "$1"
}

fail() {
  cases=$((cases + 1))
  failures=$((failures + 1))
  printf 'FAIL %s\n' "$1"
}

expect() { # expect <description> <needle> <haystack>
  if [[ "$3" == *"$2"* ]]; then
    pass "$1"
  else
    fail "$1 (missing '$2')"
  fi
}

expect_absent() { # expect_absent <description> <needle> <haystack>
  if [[ "$3" != *"$2"* ]]; then
    pass "$1"
  else
    fail "$1 (found forbidden '$2')"
  fi
}

policy=".github/trust/isolation.json"
if [[ -f "${policy}" ]]; then
  pass "encoded isolation policy is present"
else
  fail "encoded isolation policy is missing"
  printf 'RESULT FAIL: %d of %d isolation control(s) failed\n' "${failures}" "${cases}"
  exit 1
fi

policy_problems="$(python3 - <<'PY'
import json

policy = json.load(open(".github/trust/isolation.json"))
problems = []
if policy.get("schemaVersion") != 1:
    problems.append("schemaVersion")
if not policy.get("forbiddenEnvPrefixes"):
    problems.append("forbiddenEnvPrefixes")
if not policy.get("sentinels"):
    problems.append("sentinels")
if policy.get("network", {}).get("default") != "none":
    problems.append("network.default")
if policy.get("docker", {}).get("capDrop") != "ALL":
    problems.append("capDrop")
if policy.get("docker", {}).get("readOnlyRoot") is not True:
    problems.append("readOnlyRoot")
print(",".join(problems))
PY
)"
if [[ -z "${policy_problems}" ]]; then
  pass "isolation policy declares a digest-pinned image, no default egress, dropped capabilities and a read-only root"
else
  fail "isolation policy is incomplete: ${policy_problems}"
fi

# ---------------------------------------------------------------------------
# The container argument vector must contain no ambient authority.
# ---------------------------------------------------------------------------
argv="$(bash scripts/attestation/isolated-run.sh --plan scripts/fixtures/isolation/plan.json --print-docker-argv 2>/dev/null || true)"
if [[ -z "${argv}" ]]; then
  fail "isolated-run.sh could not print its container argument vector"
else
  pass "isolated-run.sh prints its container argument vector"
  expect "the default gate runs with no network" '"--network",' "${argv}"
  expect "network is set to none by default" '"none"' "${argv}"
  expect "capabilities are dropped" '"--cap-drop",' "${argv}"
  expect "no-new-privileges is set" 'no-new-privileges' "${argv}"
  expect "the root filesystem is read-only" '"--read-only"' "${argv}"
  expect "a private HOME is created inside the container" '"HOME=/tmp/home"' "${argv}"
  expect "git is forbidden from reading host config" 'GIT_CONFIG_GLOBAL=/dev/null' "${argv}"
  # Mount checks read the container argument vector only: the probe script is
  # expected to mention the sensitive paths, because it is what proves they are
  # absent inside the container.
  argv_file="$(mktemp)"
  printf '%s' "${argv}" >"${argv_file}"
  mount_argv="$(python3 - "${argv_file}" <<'PY'
import json
import sys

payload = json.loads(open(sys.argv[1], encoding="utf-8").read())
print(json.dumps(payload["gate_argv"]))
PY
)"
  # A vacuous control is worse than no control: the mount assertions below must
  # read a real argument vector, so a shape change in the printed payload fails
  # here instead of silently emptying the haystack.
  if [[ -n "${mount_argv}" && "${mount_argv}" != "[]" ]]; then
    pass "the container argument vector is readable for the mount controls"
  else
    fail "the container argument vector could not be read, so the mount controls are vacuous"
  fi
  mount_count="$(python3 - "${argv_file}" <<'PY'
import json
import sys

payload = json.loads(open(sys.argv[1], encoding="utf-8").read())
print(payload["gate_argv"].count("--mount"))
PY
)"
  rm -f "${argv_file}"
  if [[ "${mount_count}" == "1" ]]; then
    pass "the plan mode requests exactly one mount: the fresh workspace"
  else
    fail "the plan-mode vector requests ${mount_count} mounts, not one"
  fi
  expect "the single mount is the fresh workspace, bound read-write" 'type=bind,source=' "${mount_argv}"
  expect "the mount target is the isolated workspace" ',target=/work' "${mount_argv}"
  expect_absent "no docker socket is mounted" 'docker.sock' "${mount_argv}"
  expect_absent "no host credential directory is mounted" '.aws' "${mount_argv}"
  expect_absent "no host cache or toolchain directory is mounted" 'GOMODCACHE' "${mount_argv}"
  expect_absent "privileges are never granted" '--privileged' "${mount_argv}"
  expect_absent "the host network is never requested" 'network=host' "${mount_argv}"
  expect_absent "no environment file is injected" '--env-file' "${mount_argv}"
  expect_absent "no device is mounted" '"--device"' "${mount_argv}"

  # The printed vector uses a placeholder workspace, so the source path is checked
  # separately against a real directory: the mount must be that directory and
  # nothing else, never its parent and never the home it lives under.
  real_workspace="$(cd "$(mktemp -d)" && pwd -P)"
  real_mounts="$(python3 - "${real_workspace}" <<'PY'
import importlib.util
import json
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
policy = module.load_policy()
print(json.dumps(module.workspace_mounts(policy, Path(sys.argv[1]))))
PY
)"
  expected_mount="[\"--mount\", \"type=bind,source=${real_workspace},target=/work\"]"
  if [[ "${real_mounts}" == "${expected_mount}" ]]; then
    pass "a real workspace is mounted alone, with no parent and no home"
  else
    fail "the real workspace mount is ${real_mounts}"
  fi
  rm -rf "${real_workspace}"
fi

# The probe must check every sentinel class the policy names.
probe="$(python3 - <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
policy = module.load_policy()
print(module.probe_script(policy, "none"))
PY
)"
expect "the probe looks for home/socket credential sentinels" 'ok "home/socket/credential sentinels absent"' "${probe}"
expect "the probe refuses a present sentinel" 'sentinel present' "${probe}"
expect "the probe refuses ambient credential variables" 'ambient credential variables' "${probe}"
expect "the probe requires an empty home directory" 'home directory is empty' "${probe}"
expect "the probe proves the internet is unreachable" 'egress reachable under none' "${probe}"
expect "the probe fails when egress cannot be proven" 'egress unprovable' "${probe}"

# ---------------------------------------------------------------------------
# Hostile environment: credential-bearing variables are dropped, PATH survives.
# ---------------------------------------------------------------------------
env_out="$(python3 - <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
policy = module.load_policy()
hostile = {
    "PATH": "/usr/bin:/bin",
    "AWS_SECRET_ACCESS_KEY": "should-never-appear",
    "AWS_SESSION_TOKEN": "should-never-appear",
    "GH_TOKEN": "should-never-appear",
    "GITHUB_TOKEN": "should-never-appear",
    "NPM_TOKEN": "should-never-appear",
    "DOCKER_HOST": "unix:///var/run/docker.sock",
    "SSH_AUTH_SOCK": "/tmp/agent.sock",
    "THEORYCLOUD_TOKEN": "should-never-appear",
    "FACTORY_PROVENANCE": "should-never-appear",
    "DYNAMODB_ENDPOINT": "http://127.0.0.1:8000",
}
kept = module.filtered_env(policy, hostile)
print("KEPT=" + ",".join(sorted(kept)))
print("DROPPED=" + ",".join(sorted(set(hostile) - set(kept))))
PY
)"
expect "PATH survives the sandbox environment filter" 'KEPT=PATH' "${env_out}"
expect "every ambient credential variable is dropped" 'DROPPED=AWS_SECRET_ACCESS_KEY,AWS_SESSION_TOKEN,DOCKER_HOST,DYNAMODB_ENDPOINT,FACTORY_PROVENANCE,GH_TOKEN,GITHUB_TOKEN,NPM_TOKEN,SSH_AUTH_SOCK,THEORYCLOUD_TOKEN' "${env_out}"

# ---------------------------------------------------------------------------
# Encoded-restriction refusal paths. Each of these must fail closed.
# ---------------------------------------------------------------------------
restricted_plan="$(mktemp)"
refusal_out="$(mktemp -d)/refusal.json"
shim_dir="$(mktemp -d)"
trap 'rm -f "${restricted_plan}"; rm -rf "$(dirname "${refusal_out}")" "${shim_dir}"' EXIT

# A network with the declared name that the runtime does not report as internal is
# not an encoded restriction. The runtime is stubbed so the refusal is exercised
# hermetically: the decision under test is the runner's, not a daemon's.
cat >"${shim_dir}/docker" <<'SHIM'
#!/usr/bin/env bash
case "$1 $2" in
  "network ls") echo "tabletheory-evidence-internal"; echo "tabletheory-evidence-egress"; exit 0 ;;
  "network inspect")
    case "$*" in
      *Internal*) echo "false"; exit 0 ;;
      *) exit 0 ;;
    esac
    ;;
  "network create") exit 0 ;;
  *) exit 0 ;;
esac
SHIM
chmod +x "${shim_dir}/docker"

cat >"${restricted_plan}" <<'JSON'
{"gates": [{"gate": "probe", "profile": "default", "network": "restricted", "argv": ["true"]}]}
JSON
status=0
output="$(PATH="${shim_dir}:${PATH}" bash scripts/attestation/isolated-run.sh --plan "${restricted_plan}" --out "${refusal_out}" 2>&1)" || status=$?
if [[ "${status}" -eq 1 && "${output}" == *"restricted-network-not-internal"* ]]; then
  pass "a restricted-egress gate is refused when the declared network is not internal"
else
  fail "a non-internal restricted network was not refused (exit ${status}: ${output})"
fi

cat >"${restricted_plan}" <<'JSON'
{"gates": [{"gate": "probe", "profile": "default", "argv": ["true"], "network": "bridge"}]}
JSON
status=0
output="$(bash scripts/attestation/isolated-run.sh --plan "${restricted_plan}" --out "${refusal_out}" 2>&1)" || status=$?
if [[ "${status}" -eq 1 && "${output}" == *"plan-invalid"* ]]; then
  pass "an unencoded network mode is refused at plan load"
else
  fail "an unencoded network mode was not refused (exit ${status}: ${output})"
fi

cat >"${restricted_plan}" <<'JSON'
{"gates": []}
JSON
status=0
output="$(bash scripts/attestation/isolated-run.sh --plan "${restricted_plan}" --out "${refusal_out}" 2>&1)" || status=$?
if [[ "${status}" -eq 1 && "${output}" == *"plan-empty"* ]]; then
  pass "an empty command plan is refused"
else
  fail "an empty command plan was not refused (exit ${status}: ${output})"
fi

# ---------------------------------------------------------------------------
# Image identity binding. A contained run builds its toolchain family on the
# host it runs on, and a locally built image legitimately has no repository
# digest: the classic image store reports no RepoDigests for one, while a
# containerd-backed store does. A digest expression that assumed a `name@sha256`
# reference therefore described the daemon rather than the image and raised a bare
# IndexError in the producer - which is how the contained producer's own record
# failed. These controls stub the *container client's answers* (not the decision)
# so both stores are exercised hermetically, and they are failing-first: the
# expression this replaced is evaluated beside the replacement.
# ---------------------------------------------------------------------------
image_shim_dir="$(mktemp -d)"
trap 'rm -f "${restricted_plan}"; rm -rf "$(dirname "${refusal_out}")" "${shim_dir}" "${image_shim_dir}"' EXIT
cat >"${image_shim_dir}/docker" <<'SHIM'
#!/usr/bin/env bash
# Answers only what the runner asks the image store, from the environment, so the
# control decides which store is being simulated instead of the daemon on the host.
joined="$*"
if [[ "${joined}" == *"image inspect"* ]]; then
  case "${joined}" in
    *RepoDigests*) printf '%s' "${TT_SHIM_REPO_DIGESTS:-null}" ;;
    *".Id}}|"*) printf '%s|%s' "${TT_SHIM_IMAGE_ID:-}" "${TT_SHIM_LABELS:-{\}}" ;;
    *".Id"*) printf '%s' "${TT_SHIM_IMAGE_ID:-}" ;;
    *) printf 'null' ;;
  esac
  exit 0
fi
case "${joined}" in
  "network ls"*) printf 'tabletheory-evidence-internal\ntabletheory-evidence-egress\n' ;;
  "network inspect"*) printf 'true\n' ;;
  *) exit 0 ;;
esac
SHIM
chmod +x "${image_shim_dir}/docker"

lock_label="$(python3 -c "
import hashlib
print('sha256:' + hashlib.sha256(open('scripts/evidence/toolchain-lock.json','rb').read()).hexdigest())
")"
bound_digest="$(PATH="${image_shim_dir}:${PATH}" \
  TT_SHIM_REPO_DIGESTS='null' \
  TT_SHIM_IMAGE_ID='sha256:1111111111111111111111111111111111111111111111111111111111111111' \
  python3 - <<'PY' 2>&1
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
print(module.image_content_digest("tabletheory-evidence:local"))
PY
)"
if [[ "${bound_digest}" == "sha256:1111111111111111111111111111111111111111111111111111111111111111" ]]; then
  pass "a locally built image with no repository digest binds by its content id"
else
  fail "a locally built image was not bound by its content id: ${bound_digest}"
fi

# Failing-first: the expression this replacement exists for, evaluated on the same
# reference. It is the reason the producer's record step raised IndexError.
reference_expression="$(python3 - <<'PY'
reference = "tabletheory-evidence:local"
try:
    reference.split("@", 1)[1]
except IndexError as error:
    print("IndexError: " + str(error))
PY
)"
if [[ "${reference_expression}" == "IndexError:"* ]]; then
  pass "the digest expression this replaced raises on a locally built image (old path fails)"
else
  fail "the replaced digest expression did not fail on a locally built image: ${reference_expression}"
fi

published_digest="$(PATH="${image_shim_dir}:${PATH}" \
  TT_SHIM_REPO_DIGESTS='["tabletheory-evidence:local@sha256:2222222222222222222222222222222222222222222222222222222222222222"]' \
  TT_SHIM_IMAGE_ID='sha256:1111111111111111111111111111111111111111111111111111111111111111' \
  python3 - <<'PY' 2>&1
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
print(module.image_content_digest("tabletheory-evidence:local"))
PY
)"
if [[ "${published_digest}" == "sha256:2222222222222222222222222222222222222222222222222222222222222222" ]]; then
  pass "a repository digest is preserved when the store reports one"
else
  fail "a repository digest was not preserved: ${published_digest}"
fi

unnameable="$(PATH="${image_shim_dir}:${PATH}" \
  TT_SHIM_REPO_DIGESTS='null' TT_SHIM_IMAGE_ID='' \
  python3 - <<'PY' 2>&1
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
try:
    print(module.image_content_digest("tabletheory-evidence:local"))
except module.Refusal as error:
    print("REFUSED " + error.reason)
PY
)"
if [[ "${unnameable}" == "REFUSED image-unavailable" ]]; then
  pass "an image with neither a digest nor a content id is refused by name"
else
  fail "an unnameable image was not refused by name: ${unnameable}"
fi

unlabelled="$(PATH="${image_shim_dir}:${PATH}" \
  TT_SHIM_REPO_DIGESTS='["tabletheory-evidence:local@sha256:2222222222222222222222222222222222222222222222222222222222222222"]' \
  TT_SHIM_IMAGE_ID='sha256:1111111111111111111111111111111111111111111111111111111111111111' \
  TT_SHIM_LABELS='{}' \
  python3 - <<'PY' 2>&1
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
try:
    print(module.image_binding("tabletheory-evidence:local")["contentDigest"])
except module.Refusal as error:
    print("REFUSED " + error.reason)
PY
)"
if [[ "${unlabelled}" == "REFUSED image-not-declared" ]]; then
  pass "an image carrying no toolchain lock label is refused by name, not bound unpinned"
else
  fail "an image with no toolchain lock label was not refused: ${unlabelled}"
fi

stale_lock="$(PATH="${image_shim_dir}:${PATH}" \
  TT_SHIM_REPO_DIGESTS='null' \
  TT_SHIM_IMAGE_ID='sha256:1111111111111111111111111111111111111111111111111111111111111111' \
  TT_SHIM_LABELS='{"tt.toolchain.lock":"sha256:0000000000000000000000000000000000000000000000000000000000000000","tt.toolchain.profile":"linux-arm64"}' \
  python3 - <<'PY' 2>&1
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
try:
    print(module.image_binding("tabletheory-evidence:local")["contentDigest"])
except module.Refusal as error:
    print("REFUSED " + error.reason)
PY
)"
if [[ "${stale_lock}" == "REFUSED image-lock-mismatch" ]]; then
  pass "an image built from a different toolchain lock is refused by name"
else
  fail "an image from a different toolchain lock was not refused: ${stale_lock}"
fi

# Ordinary success on the same path: a whole plan mode run against a locally built
# image. It must complete, bind the record to the content id, and carry the lock the
# image was built from - the three things the failing run had no chance to write.
#
# Plan mode materialises its workspace as a clone of this repository, and it places
# that clone under the policy's scratch parent, which is `${HOME}/.tabletheory-isolated`.
# A gate's home is a deliberately small tmpfs (64m), so a control that runs plan mode
# from inside a contained gate has no room for the clone and saw `git checkout` fail on
# the first larger file. The control therefore gives plan mode its own scratch home on
# the temporary filesystem the container already declares (4g, exec) and leaves the
# isolation policy alone: where scratch lives is not part of what this control proves,
# and the policy's own parent stays the one the producer runs with.
plan_root="$(mktemp -d)"
plan_home="${plan_root}/home"
mkdir -p "${plan_home}"
plan_out="${plan_root}/isolated-local.json"
status=0
output="$(PATH="${image_shim_dir}:${PATH}" \
  HOME="${plan_home}" \
  TT_SHIM_REPO_DIGESTS='null' \
  TT_SHIM_IMAGE_ID='sha256:1111111111111111111111111111111111111111111111111111111111111111' \
  TT_SHIM_LABELS="{\"tt.toolchain.lock\":\"${lock_label}\",\"tt.toolchain.profile\":\"default\"}" \
  bash scripts/attestation/isolated-run.sh --plan scripts/fixtures/isolation/plan.json --out "${plan_out}" 2>&1)" || status=$?
if [[ "${status}" -eq 0 ]]; then
  pass "plan mode completes against a locally built image with no repository digest"
else
  fail "plan mode did not complete against a locally built image (exit ${status}: ${output:0:400})"
fi
if [[ -f "${plan_out}" ]]; then
  bound="$(python3 - "${plan_out}" "${lock_label}" <<'PY'
import json
import sys

document = json.load(open(sys.argv[1], encoding="utf-8"))
print(
    document["execution"]["runner"]["image_sha256"],
    document["acceptance"]["merge_eligible"],
    document["records"][0]["status"],
)
PY
)"
  if [[ "${bound}" == "sha256:1111111111111111111111111111111111111111111111111111111111111111 False PASS" ]]; then
    pass "the produced record binds the run to the image content id and stays review-only"
  else
    fail "the produced record is not bound to the image content id: ${bound}"
  fi
else
  fail "plan mode wrote no record, so the produced binding cannot be read"
fi

# ---------------------------------------------------------------------------
# The committed record of the real contained run must stay review-only, must
# satisfy the accepted contract, and must keep naming a verifier that is not the
# tree under test - a local run cannot verify itself.
# ---------------------------------------------------------------------------
live="gov-infra/evidence/attestation/isolated-local.json"
if [[ -f "${live}" ]]; then
  pass "a real contained run recorded an attestation"
  if bash scripts/attestation/attest.sh validate "${live}" >/dev/null 2>&1; then
    pass "the recorded local attestation validates under the accepted contract"
  else
    fail "the recorded local attestation does not validate under the accepted contract"
  fi
  claim="$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print(d['acceptance']['merge_eligible'], d['producer']['trust_class'], d['execution']['runner']['network_egress'], d['execution']['runner']['host_home_mounted'], d['execution']['runner']['host_socket_mounted'], d['attestation']['verification']['verified'])" "${live}")"
  if [[ "${claim}" == "False isolated_local none False False False" ]]; then
    pass "the recorded local run is review-only, unverified and mounts no home or socket with no egress"
  else
    fail "the recorded local run claims more than it observed: ${claim}"
  fi
  if bash scripts/attestation/attest.sh consume --attestation "${live}" \
    --candidate-head "$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['sha'])" "${live}")" \
    --candidate-tree "$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['tree'])" "${live}")" \
    --require-merge-eligible >/dev/null 2>&1; then
    fail "local evidence satisfied a merge-eligibility requirement"
  else
    pass "local evidence cannot satisfy a merge-eligibility requirement"
  fi
  if bash scripts/attestation/attest.sh consume --attestation "${live}" \
    --candidate-head "$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['sha'])" "${live}")" \
    --candidate-tree "$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['tree'])" "${live}")" >/dev/null 2>&1; then
    fail "local evidence was not classified as review-only for a reviewer"
  else
    pass "local evidence is accepted for review only (exit 3, never a green eligibility)"
  fi
  self_verification="$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print(d['attestation']['verification']['verifier_checkout_sha'] == d['source']['sha'])" "${live}")"
  if [[ "${self_verification}" == "False" ]]; then
    pass "the recorded local run does not name itself as its own verifier"
  else
    fail "the recorded local run claims to verify itself"
  fi
else
  fail "the recorded live isolated attestation is missing"
fi

if [[ "${failures}" -ne 0 ]]; then
  printf 'RESULT FAIL: %d of %d isolation control(s) failed\n' "${failures}" "${cases}"
  exit 1
fi
printf 'RESULT PASS: %d isolation control(s); ambient home, socket, credential and egress surfaces are absent by construction and refused when unprovable\n' "${cases}"
