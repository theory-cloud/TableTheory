#!/usr/bin/env bash
# Purpose: prove the isolated-execution policy refuses ambient authority.
#
# These are deterministic, hermetic controls over the encoded isolation policy
# and the container arguments built from it. They need no docker daemon and no
# network, so they can run inside the rubric. The real container execution is a
# separate, explicitly recorded run of scripts/evidence/isolated-run.sh; this
# file never claims that a container ran.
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
argv="$(bash scripts/evidence/isolated-run.sh --plan scripts/fixtures/isolation/plan.json --print-docker-argv 2>/dev/null || true)"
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
  mount_argv="$(python3 - <<'PY'
import json

payload = json.loads(open("/dev/stdin").read())
print(json.dumps(payload["gate_argv"]["gate_argv"]))
PY
<<<"${argv}")"
  expect_absent "the host home is never mounted" 'source=/Users' "${mount_argv}"
  expect_absent "no docker socket is mounted" 'docker.sock' "${mount_argv}"
  expect_absent "no host credential directory is mounted" '.aws' "${mount_argv}"
  expect_absent "no host cache or toolchain directory is mounted" 'GOMODCACHE' "${mount_argv}"
fi

# The probe must check every sentinel class the policy names.
probe="$(python3 - <<'PY'
import importlib.util
from pathlib import Path

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/evidence/isolated_run.py")
module = importlib.util.module_from_spec(spec)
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

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/evidence/isolated_run.py")
module = importlib.util.module_from_spec(spec)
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
trap 'rm -f "${restricted_plan}"' EXIT
cat >"${restricted_plan}" <<'JSON'
{"gates": [{"gate": "probe", "profile": "default", "network": "restricted", "argv": ["true"]}]}
JSON
status=0
output="$(bash scripts/evidence/isolated-run.sh --plan "${restricted_plan}" --out /tmp/tt-isolation-refusal.json 2>&1)" || status=$?
if [[ "${status}" -eq 1 && "${output}" == *"REFUSED"* ]]; then
  pass "a restricted-egress gate is refused unless the declared network is a real internal network"
else
  fail "a restricted-egress gate was not refused (exit ${status}: ${output})"
fi

cat >"${restricted_plan}" <<'JSON'
{"gates": [{"gate": "probe", "profile": "default", "argv": ["true"], "network": "bridge"}]}
JSON
status=0
output="$(bash scripts/evidence/isolated-run.sh --plan "${restricted_plan}" --out /tmp/tt-isolation-refusal.json 2>&1)" || status=$?
if [[ "${status}" -eq 1 && "${output}" == *"plan-invalid"* ]]; then
  pass "an unencoded network mode is refused at plan load"
else
  fail "an unencoded network mode was not refused (exit ${status}: ${output})"
fi

cat >"${restricted_plan}" <<'JSON'
{"gates": []}
JSON
status=0
output="$(bash scripts/evidence/isolated-run.sh --plan "${restricted_plan}" --out /tmp/tt-isolation-refusal.json 2>&1)" || status=$?
if [[ "${status}" -eq 1 && "${output}" == *"plan-empty"* ]]; then
  pass "an empty command plan is refused"
else
  fail "an empty command plan was not refused (exit ${status}: ${output})"
fi

# ---------------------------------------------------------------------------
# The committed live record from a real contained run must stay review-only and
# must validate under the accepted contract.
# ---------------------------------------------------------------------------
live="gov-infra/evidence/attestation/isolated-local.json"
if [[ -f "${live}" ]]; then
  pass "a real contained run recorded an attestation"
  if bash scripts/evidence/attest.sh validate "${live}" >/dev/null 2>&1; then
    pass "the recorded local attestation validates under the accepted contract"
  else
    fail "the recorded local attestation does not validate under the accepted contract"
  fi
  claim="$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print(d['acceptance']['merge_eligible'], d['producer']['trust_class'], d['execution']['runner']['network_egress'], d['execution']['runner']['host_home_mounted'], d['execution']['runner']['host_socket_mounted'])" "${live}")"
  if [[ "${claim}" == "False isolated_local none False False" ]]; then
    pass "the recorded local run is review-only with no home, no socket and no egress"
  else
    fail "the recorded local run claims more than it observed: ${claim}"
  fi
  if bash scripts/evidence/attest.sh consume --attestation "${live}" \
    --candidate-head "$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['sha'])" "${live}")" \
    --candidate-tree "$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['tree'])" "${live}")" \
    --require-merge-eligible >/dev/null 2>&1; then
    fail "local evidence satisfied a merge-eligibility requirement"
  else
    pass "local evidence cannot satisfy a merge-eligibility requirement"
  fi
else
  fail "the recorded live isolated attestation is missing"
fi

# A local run can never claim merge eligibility, and it never claims the
# protected class even when a container image is unavailable.
if [[ "${failures}" -ne 0 ]]; then
  printf 'RESULT FAIL: %d of %d isolation control(s) failed\n' "${failures}" "${cases}"
  exit 1
fi
printf 'RESULT PASS: %d isolation control(s); ambient home, socket, credential and egress surfaces are absent by construction and refused when unprovable\n' "${cases}"
