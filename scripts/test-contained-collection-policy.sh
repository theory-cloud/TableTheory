#!/usr/bin/env bash
# Purpose: prove the contained-collection path refuses ambient authority and
# fabricable proof, and that its two phases differ only in egress.
#
# Two classes of assertion, both reported by name:
#
# * encoded — read from `.github/trust/isolation.json`, the toolchain lock, the
#   gate registry and the runner's own argument builders. These always run: they
#   need no container runtime, no network and no credential, so they also hold
#   inside a contained gate (where `make rubric` executes this file).
# * runtime — exercised against a container runtime when one is reachable. They
#   are skipped, by name and with the reason, only when the environment has no
#   runtime at all (a contained gate has none by construction); the encoded class
#   is what guarantees they cannot quietly stop existing.
#
# The runtime class uses a small public image rather than the toolchain family, so
# it exercises the refusal logic on any architecture and cannot pass merely because
# the family happens to be built on this host.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

failures=0
cases=0

pass() { cases=$((cases + 1)); printf 'PASS %s\n' "$1"; }
fail() { cases=$((cases + 1)); failures=$((failures + 1)); printf 'FAIL %s\n' "$1"; }
skip() { cases=$((cases + 1)); printf 'SKIP %s\n' "$1"; }

# ---------------------------------------------------------------------------
# Encoded class
# ---------------------------------------------------------------------------
policy_report="$(python3 - <<'PY'
import json

policy = json.load(open(".github/trust/isolation.json", encoding="utf-8"))
lock = json.load(open("scripts/evidence/toolchain-lock.json", encoding="utf-8"))
registry = json.load(open("scripts/evidence/validation-gates.json", encoding="utf-8"))

problems = []
phases = policy.get("phases") or {}
if sorted(phases) != ["capture", "execute"]:
    problems.append("phases")
if phases.get("execute", {}).get("gateNetworks") != ["internal"]:
    problems.append("execute.gateNetworks")
if "egress" in (phases.get("execute", {}).get("mirrorNetworks") or []):
    problems.append("execute.mirrorNetworks")
if "egress" not in (phases.get("capture", {}).get("mirrorNetworks") or []):
    problems.append("capture.mirrorNetworks")
if "dynamodb" not in (policy.get("services") or {}):
    problems.append("services.dynamodb")
if "mirror" not in (policy.get("services") or {}):
    problems.append("services.mirror")
for name, service in (policy.get("services") or {}).items():
    for phase, networks in (service.get("networks") or {}).items():
        if "egress" in networks and name != "mirror":
            problems.append("service %s asks for egress in %s" % (name, phase))
    if service.get("closurePath") and not service.get("imageProfile"):
        problems.append("service %s mounts the closure without a declared image" % name)
base = policy.get("environment") or {}
if base.get("DYNAMODB_ENDPOINT") != "http://{dynamodb}:8000":
    problems.append("environment.DYNAMODB_ENDPOINT")
if base.get("npm_config_registry") != "http://{mirror}:8731/npm":
    problems.append("environment.npm_config_registry")
if base.get("GOVULNDB") != "http://{mirror}:8731/vulndb":
    problems.append("environment.GOVULNDB")
if base.get("PIP_AUDIT_OSV_URL") != "http://{mirror}:8731/osv/v1/query":
    problems.append("environment.PIP_AUDIT_OSV_URL")
if base.get("GOPROXY", "").find("{mirror}") < 0:
    problems.append("environment.GOPROXY")
host_runner = [gate for gate, entry in registry["gates"].items() if entry.get("runner") == "host"]
for gate in host_runner:
    problems.append("gate %s still declares host execution" % gate)
for gate, entry in registry["gates"].items():
    if str(entry.get("runner", "isolated")) != "isolated":
        problems.append("gate %s declares an unapproved runner" % gate)
# A gate-scoped service must be a service the runner can start: a pinned image, a
# port, and at least the internal network. A scope naming a gate the registry does
# not declare would silently start nothing.
for name, service in (policy.get("services") or {}).items():
    pinned = str(service.get("image", "")).count("@sha256:") or (
        service.get("imageProfile") in (lock.get("profiles") or {})
    )
    if not pinned:
        problems.append("service %s is not pinned by digest" % name)
    if not int(service.get("port", 0)) > 0:
        problems.append("service %s declares no port" % name)
    if "internal" not in ((service.get("networks") or {}).get("execute") or []):
        problems.append("service %s is not on the internal network in execute" % name)
    for gate in service.get("gates") or []:
        if gate not in registry["gates"]:
            problems.append("service %s names unknown gate %s" % (name, gate))
# The gate that runs candidate handlers must be handed a topology of its own: the
# five AWS-standard overrides, each naming a declared service.
examples = (policy.get("gateEnvironment") or {}).get("examples-local") or {}
for service, variable in (
    ("dynamodb", "AWS_ENDPOINT_URL_DYNAMODB"),
    ("moto", "AWS_ENDPOINT_URL_KMS"),
    ("moto", "AWS_ENDPOINT_URL_STS"),
    ("s3proxy", "AWS_ENDPOINT_URL_S3"),
    ("elasticmq", "AWS_ENDPOINT_URL_SQS"),
):
    if examples.get(variable) != "http://{%s}:%s" % (
        service,
        (policy.get("services") or {}).get(service, {}).get("port"),
    ):
        problems.append("gateEnvironment.examples-local.%s" % variable)
for service in ("moto", "s3proxy", "elasticmq"):
    if examples.get("AWS_ENDPOINT_URL_" + {"moto": "KMS", "s3proxy": "S3", "elasticmq": "SQS"}[service]) and not (
        policy.get("services") or {}
    ).get(service):
        problems.append("gateEnvironment names undeclared service %s" % service)
# The resolver must be a closed address, and the name it must not answer for is
# declared data rather than a literal in the runner.
if not (policy.get("network") or {}).get("dns"):
    problems.append("network.dns")
if not (policy.get("network") or {}).get("hostnameProbe"):
    problems.append("network.hostnameProbe")
lambda_lock = lock.get("lambda") or {}
for runtime, spec in (lambda_lock.get("runtimes") or {}).items():
    if not str(spec.get("image", "")).count("@sha256:"):
        problems.append("lambda runtime %s is not pinned by digest" % runtime)
    if not spec.get("paths"):
        problems.append("lambda runtime %s declares no paths" % runtime)
if not lambda_lock.get("rieSha256"):
    problems.append("lambda.rieSha256")
for profile, entry in lock["profiles"].items():
    for key in ("tag", "node", "python", "expect"):
        if key not in entry:
            problems.append("lock profile %s missing %s" % (profile, key))
    for kind in ("node", "python"):
        if str(entry[kind]) not in lock["toolchains"][kind]:
            problems.append("lock profile %s references an unpinned %s" % (profile, kind))
if not str(lock["bases"]["golang"]).count("@sha256:") == 1:
    problems.append("lock.bases.golang")
print(",".join(sorted(set(problems))))
PY
)"
if [[ -z "${policy_report}" ]]; then
  pass "the policy declares two phases, internal-only execution, a service backend and a pinned toolchain lock"
else
  fail "the contained-collection policy is incomplete: ${policy_report}"
fi

host_gate_count="$(python3 - <<'PY'
import json

registry = json.load(open("scripts/evidence/validation-gates.json", encoding="utf-8"))
host = sorted(gate for gate, entry in registry["gates"].items() if entry.get("runner") == "host")
print(len(host))
PY
)"
if [[ "${host_gate_count}" == "0" ]]; then
  pass "no gate declares host execution: every approved command runs in the contained runner"
else
  fail "${host_gate_count} gate(s) still declare host execution; the contained path is not universal"
fi

# The gate container must never be attached to the egress network during the
# phase that writes records: that is the whole difference between the phases.
gate_argv_report="$(python3 - <<'PY'
import importlib.util
import json
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)

policy = module.load_policy()
networks = {"internal": "tabletheory-evidence-internal", "egress": "tabletheory-evidence-egress"}
print(json.dumps({
    "execute": module.gate_networks(policy, "execute", networks),
    "capture": module.gate_networks(policy, "capture", networks),
    "execute_env": module.declared_environment(policy, "execute", "linux-arm64"),
    "hostile_env": module.filtered_env(policy, {"PATH": "/usr/bin", "AWS_SECRET_ACCESS_KEY": "x"}),
}))
PY
)"
if [[ "${gate_argv_report}" == *'"execute": ["tabletheory-evidence-internal"]'* ]]; then
  pass "an execute-phase gate is attached to the internal network only"
else
  fail "an execute-phase gate is not internal-only: ${gate_argv_report}"
fi
if [[ "${gate_argv_report}" == *'"capture": ["tabletheory-evidence-internal", "tabletheory-evidence-egress"]'* ]]; then
  pass "a capture-phase gate is attached to the declared egress network as well"
else
  fail "a capture-phase gate does not declare its egress attachment: ${gate_argv_report}"
fi
if [[ "${gate_argv_report}" == *'TABLE_THEORY_EVIDENCE_CONTAINED'* ]]; then
  pass "the declared environment carries the contained-run marker the locality rules read"
else
  fail "the declared environment does not carry the contained-run marker: ${gate_argv_report}"
fi
if [[ "${gate_argv_report}" == *'"hostile_env": {"PATH": "/usr/bin"}'* ]]; then
  pass "a credential-shaped host variable is dropped before the container is built"
else
  fail "a credential-shaped host variable survived the sandbox filter: ${gate_argv_report}"
fi

# A gate's topology is what it declares: a service scoped to another gate is not
# started for this one, and the gate that runs candidate handlers is handed exactly
# the overrides naming its own services.
topology_report="$(python3 - <<'PY'
import importlib.util
import json
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)

policy = module.load_policy()
print(json.dumps({
    "examples": sorted(module.gate_services(policy, "examples-local")),
    "unit": sorted(module.gate_services(policy, "unit")),
    "examples_env": module.declared_environment(policy, "execute", "linux-arm64", "examples-local"),
    "unit_env": module.declared_environment(policy, "execute", "linux-arm64", "unit"),
}))
PY
)"
if [[ "${topology_report}" == *'"examples": ["dynamodb", "elasticmq", "mirror", "moto", "s3proxy"]'* ]]; then
  pass "the examples gate is given the backends it declares, and only those"
else
  fail "the examples gate topology is not the declared one: ${topology_report}"
fi
if [[ "${topology_report}" == *'"unit": ["dynamodb", "mirror"]'* ]]; then
  pass "a gate that declares no backends is not handed one (service scoping is data)"
else
  fail "service scoping leaked a backend into a gate that does not declare it: ${topology_report}"
fi
if [[ "${topology_report}" == *'"AWS_ENDPOINT_URL_DYNAMODB": "http://evidence-dynamodb:8000"'* ]] \
  && [[ "${topology_report}" == *'"AWS_ENDPOINT_URL_S3": "http://examples-s3proxy:80"'* ]] \
  && [[ "${topology_report}" == *'"TABLETHEORY_LAMBDA_RUNTIMES": "/opt/lambda"'* ]]; then
  pass "the examples gate is handed the five standard overrides and the pinned runtime tree"
else
  fail "the examples gate was not handed its declared topology: ${topology_report}"
fi
unit_env="$(python3 - <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
print("\n".join(sorted(module.declared_environment(module.load_policy(), "execute", "linux-arm64", "unit"))))
PY
)"
if [[ "${unit_env}" != *"AWS_ENDPOINT_URL_S3"* ]]; then
  pass "a gate that declares no topology is handed no endpoint override"
else
  fail "an endpoint override reached a gate that declares no such service: ${unit_env}"
fi

# The resolver is closed, and the probe proves both halves of that claim: the
# declared service names resolve, and a real AWS endpoint name does not.
resolver_probe="$(python3 - <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
print(module.probe_script(module.load_policy(), "restricted", "examples-local", True))
PY
)"
if [[ "${resolver_probe}" == *'every declared service name resolves'* ]] \
  && [[ "${resolver_probe}" == *'a real AWS endpoint name does not resolve'* ]]; then
  pass "the probe proves the closed resolver answers for the declared services and nothing else"
else
  fail "the probe does not prove the closed resolver"
fi

# The probe must blame a credential-shaped variable that is present with an
# undeclared value, and must still fail closed when a restriction is unprovable.
probe="$(python3 - <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
print(module.probe_script(module.load_policy(), "restricted"))
PY
)"
for needle in \
  'ok "home/socket/credential sentinels absent"' \
  'ok "no container socket"' \
  'ambient credential variables' \
  'home directory is empty' \
  'egress reachable under restricted' \
  'egress unprovable'
do
  if [[ "${probe}" == *"${needle}"* ]]; then
    pass "the probe asserts: ${needle}"
  else
    fail "the probe no longer asserts: ${needle}"
  fi
done

# A closure that was never pinned must not be replayed.
# Container runtimes only share some host directories with their daemon, so the
# control scratch space lives under the repository's own isolated root rather than
# the system temporary directory.
control_root="${HOME}/.tabletheory-isolated/controls"
mkdir -p "${control_root}"

unpinned="$(cd "$(mktemp -d "${control_root}/unpinned.XXXXXX")" && pwd -P)/closure"
mkdir -p "${unpinned}/mirror"
state_dir="$(cd "$(mktemp -d "${control_root}/state.XXXXXX")" && pwd -P)"
python3 - "${state_dir}" "${unpinned}" <<'PY'
import json
import sys
from pathlib import Path

state = Path(sys.argv[1]) / "state.json"
state.write_text(json.dumps({
    "id": "control",
    "profile": "default",
    "workspace": sys.argv[1],
    "closure": sys.argv[2],
    "phase": "execute",
}, indent=2), encoding="utf-8")
PY
status=0
output="$(python3 scripts/attestation/isolated_run.py exec --state "${state_dir}" --gate control \
  --phase execute --argv '["true"]' 2>&1)" || status=$?
if [[ "${status}" -eq 1 && "${output}" == *"closure-not-provisioned"* ]]; then
  pass "an execute phase refuses to run from a closure that was never pinned"
else
  fail "an execute phase ran from an unpinned closure (exit ${status}: ${output})"
fi
rm -rf "${state_dir}" "$(dirname "${unpinned}")"

# An image built from other inputs must be refused rather than used.
scratch="$(cd "$(mktemp -d "${control_root}/scratch.XXXXXX")" && pwd -P)"
mkdir -p "${scratch}/scripts/attestation" "${scratch}/scripts/evidence" "${scratch}/.github/trust"
cp scripts/attestation/isolated_run.py "${scratch}/scripts/attestation/isolated_run.py"
cp scripts/evidence/toolchain-lock.json "${scratch}/scripts/evidence/toolchain-lock.json"
python3 - "${scratch}" <<'PY'
import importlib.util
import json
import sys
from pathlib import Path

scratch = Path(sys.argv[1])
# A policy whose image tag exists but whose lock differs from the one the image
# was stamped with: the runner must refuse rather than accept an image built from
# other inputs.
policy = json.loads(Path(".github/trust/isolation.json").read_text(encoding="utf-8"))
lock = json.loads(Path("scripts/evidence/toolchain-lock.json").read_text(encoding="utf-8"))
lock["pinnedNote"] = "a lock the built image was not stamped with"
(scratch / "scripts/evidence/toolchain-lock.json").write_text(json.dumps(lock), encoding="utf-8")
(scratch / ".github/trust/isolation.json").write_text(json.dumps(policy), encoding="utf-8")
PY
status=0
output="$(python3 "${scratch}/scripts/attestation/isolated_run.py" prepare --profile linux-arm64 \
  --state "${scratch}/state" 2>&1)" || status=$?
if [[ "${status}" -eq 1 && ( "${output}" == *"image-lock-mismatch"* || "${output}" == *"image-not-declared"* || "${output}" == *"image-unavailable"* || "${output}" == *"container-runtime-unavailable"* ) ]]; then
  # Inside a contained gate there is no container runtime to interrogate, so the
  # refusal arrives one step earlier. That is still a refusal, and the decision
  # itself is controlled hermetically below, so the encoded class does not depend
  # on a runtime being present.
  pass "an image whose toolchain lock is not the one in force is refused (${output:0:80})"
else
  fail "an image built from other inputs was accepted (exit ${status}: ${output:0:200})"
fi
rm -rf "${scratch}"

# The decision the control above exercises through a runtime is also a pure
# comparison, and that is what is asserted here: an image record whose lock digest
# differs from the lock in force is refused by name, before any workspace is
# materialized and with no runtime involved.
lock_report="$(python3 - <<'PY'
import argparse
import importlib.util
import json
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)

policy = module.load_policy()
image = module.profile_image(policy, "linux-arm64")
lock_digest = module.toolchain_lock_digest()
original = module.image_record
results = {}


def record_with(digest):
    def fake(ref):
        return {"ref": ref, "id": "sha256:" + "0" * 64, "lockDigest": digest, "profile": "linux-arm64"}

    return fake


args = argparse.Namespace(profile="linux-arm64", state="/tmp/does-not-matter", closure=None, tree="HEAD", phase="capture")
for label, digest in (("mismatch", lock_digest + "-other"), ("match", lock_digest)):
    module.image_record = record_with(digest)
    try:
        module.prepare(args)
        results[label] = "accepted"
    except module.Refusal as error:
        results[label] = error.reason
    except Exception as error:  # noqa: BLE001 - the control reports what it saw
        results[label] = type(error).__name__
    finally:
        module.image_record = original
print(json.dumps(results))
PY
)" || lock_report=""
if [[ "${lock_report}" == *'"mismatch": "image-lock-mismatch"'* ]]; then
  pass "the lock comparison itself refuses an image built from other inputs, with no runtime involved"
else
  fail "the lock comparison did not refuse a mismatched image record: ${lock_report}"
fi
if [[ "${lock_report}" == *'"match":'* && "${lock_report}" != *'"match": "image-lock-mismatch"'* ]]; then
  pass "a matching lock digest is not refused for a lock mismatch (the guard is not unconditional)"
else
  fail "a matching lock digest was refused as a mismatch: ${lock_report}"
fi

# ---------------------------------------------------------------------------
# The replay authority is the origin of last resort for an absolute artifact URL.
#
# A gate installs packages from lock files that name their artifacts by absolute
# URL: `py/uv.lock` pins 530 `https://files.pythonhosted.org/...` wheels, and
# `uv sync --frozen` follows the lock rather than the index. Under the closed
# resolver the name does not resolve and the gate fails on a fetch rather than on
# a result, which is what made six gates unproducible through this path. The
# correction is authority-side and encoded: the authority maps a request whose
# first path segment is not a declared key onto the origin named by its `Host`
# header, and the runner pins each such name at the authority for both phases.
#
# These controls are hermetic: they start the authority on a loopback port with a
# prepared closure and speak HTTP(S) to it, so they hold inside a contained gate
# (which has no docker daemon and no route off the host).
# ---------------------------------------------------------------------------
authority_report="$(TT_CONTROL_ROOT="${control_root}" python3 - <<'PY'
import hashlib
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

root = Path.cwd()
mirror = root / "scripts" / "evidence" / "mirror" / "server.py"
artifact = "packages/aa/bb/example-1.0-py3-none-any.whl"
canonical = "pypi-files/" + artifact


def free_port() -> int:
    probe = socket.socket()
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]
    probe.close()
    return port


def call(port: int, path: str, host: str, scheme: str = "http", context=None) -> dict:
    request = urllib.request.Request(
        "%s://127.0.0.1:%d%s" % (scheme, port, path), headers={"Host": host}
    )
    try:
        with urllib.request.urlopen(request, timeout=10, context=context) as response:
            return {"status": response.status, "body": response.read().decode("utf-8", "replace")}
    except urllib.error.HTTPError as error:
        return {"status": error.code, "body": error.read().decode("utf-8", "replace")}
    except Exception as error:  # noqa: BLE001 - the control reports the failure it saw
        return {"status": 0, "body": "%s: %s" % (type(error).__name__, error)}


def wait(port: int, path: str = "/healthz", scheme: str = "http", context=None) -> bool:
    deadline = time.time() + 20
    while time.time() < deadline:
        if call(port, path, "127.0.0.1:1", scheme, context)["status"] == 200:
            return True
        time.sleep(0.05)
    return False


def start(data: Path, extra: list) -> tuple:
    port = free_port()
    log = open(str(data / ("server-%d.log" % port)), "wb")
    process = subprocess.Popen(
        [
            sys.executable,
            str(mirror),
            "serve",
            "--mode",
            "replay",
            "--data",
            str(data),
            "--port",
            str(port),
            *extra,
        ],
        stdout=log,
        stderr=subprocess.STDOUT,
    )
    return process, port, log


control = Path(tempfile.mkdtemp(prefix="authority.", dir=os.environ["TT_CONTROL_ROOT"])) / "mirror"
(control / "objects").mkdir(parents=True)
body = b"contained-evidence-wheel-body\n"
digest = hashlib.sha256(body).hexdigest()
(control / "objects" / digest).write_bytes(body)
entry = {"sha256": digest, "status": 200, "contentType": "application/octet-stream", "bytes": len(body)}
index = {"GET /" + canonical: entry}
(control / "index.json").write_text(json.dumps(index), encoding="utf-8")
(control / "manifest.json").write_text(
    json.dumps({"schemaVersion": 1, "entryCount": 1, "digest": "sha256:" + "0" * 64, "entries": []}),
    encoding="utf-8",
)

report = {}
process, port, log = start(control, [])
try:
    report["started"] = wait(port)
    report["declaredKey"] = call(port, "/" + canonical, "evidence-mirror:%d" % port)
    report["absoluteUrl"] = call(port, "/" + artifact, "files.pythonhosted.org")
    report["absoluteUrlWithPort"] = call(port, "/" + artifact, "files.pythonhosted.org:443")
    report["undeclaredHost"] = call(port, "/" + artifact, "evil.example")
    report["undeclaredBoth"] = call(port, "/undeclared/" + artifact, "evil.example")
    report["undeclaredKey"] = call(port, "/undeclared/" + artifact, "files.pythonhosted.org")
    report["unrecorded"] = call(port, "/packages/aa/bb/absent-9.9.9.whl", "files.pythonhosted.org")
finally:
    process.terminate()
    process.wait(timeout=20)
    log.close()
report["indexKeys"] = sorted(json.loads((control / "index.json").read_text(encoding="utf-8")))
report["expectedBody"] = body.decode("utf-8")

# The https listener is what a lock-file URL needs: the client asks for
# `https://<host>/<artifact>`, so the authority answers on the port that scheme
# implies. The certificate is minted into the closure by the authority itself, so
# no key material is committed and every run gets its own.
if not shutil.which("openssl"):
    report["tls"] = {"status": 0, "body": "openssl not available"}
else:
    tls_port = free_port()
    process, _port, log = start(control, ["--tls-port", str(tls_port)])
    try:
        context = ssl._create_unverified_context()
        ready = wait(tls_port, "/healthz", "https", context)
        report["tlsStarted"] = ready
        report["tls"] = call(tls_port, "/" + artifact, "files.pythonhosted.org", "https", context)
        report["tlsDeclaredKey"] = call(tls_port, "/" + canonical, "files.pythonhosted.org", "https", context)
    finally:
        process.terminate()
        process.wait(timeout=20)
        log.close()
    report["tlsCertificateMinted"] = (control / "tls" / "cert.pem").is_file()

report["upstreams"] = sorted(
    json.loads((root / "scripts" / "evidence" / "mirror" / "upstreams.json").read_text(encoding="utf-8"))[
        "upstreams"
    ]
)
print(json.dumps(report))
PY
)" || authority_report=""

authority_field() { # authority_field <dotted path>
  python3 - "${authority_report}" "$1" <<'PY'
import json
import sys

try:
    document = json.loads(sys.argv[1])
except ValueError:
    print("")
    raise SystemExit(0)
value = document
for part in sys.argv[2].split("."):
    if isinstance(value, dict):
        value = value.get(part, "")
    else:
        value = ""
print(value if not isinstance(value, (dict, list)) else json.dumps(value))
PY
}

if [[ "$(authority_field started)" == "True" ]]; then
  pass "the replay authority starts over a prepared closure with no network"
else
  fail "the replay authority did not start (${authority_report:0:300})"
fi

# Ordinary offline collection: the spelling the rewritten index uses still replays.
if [[ "$(authority_field declaredKey.status)" == "200" ]] \
  && [[ "$(authority_field declaredKey.body)" == "$(authority_field expectedBody)" ]]; then
  pass "ordinary replay: a request under a declared key is served from the closure"
else
  fail "ordinary replay failed ($(authority_field declaredKey.status): $(authority_field declaredKey.body))"
fi

# The absolute URL the lock pins, mapped by the Host header onto its origin.
if [[ "$(authority_field absoluteUrl.status)" == "200" ]] \
  && [[ "$(authority_field absoluteUrl.body)" == "$(authority_field expectedBody)" ]]; then
  pass "an absolute artifact URL replays from the closure through its Host header"
else
  fail "an absolute artifact URL did not replay ($(authority_field absoluteUrl.status): $(authority_field absoluteUrl.body))"
fi
if [[ "$(authority_field absoluteUrlWithPort.status)" == "200" ]]; then
  pass "the Host header is matched with the port the scheme implies stripped off"
else
  fail "a Host header carrying a port was not mapped ($(authority_field absoluteUrlWithPort.status))"
fi

# The mapping is closed: a host no upstream declares is refused in both phases,
# and an unrecorded absolute URL is a miss rather than a fetch.
if [[ "$(authority_field undeclaredHost.status)" == "403" ]] \
  && [[ "$(authority_field undeclaredHost.body)" == *"undeclared-origin"* ]]; then
  pass "a Host header no upstream declares is refused by name"
else
  fail "an undeclared Host header was not refused ($(authority_field undeclaredHost.status): $(authority_field undeclaredHost.body))"
fi
if [[ "$(authority_field undeclaredBoth.status)" == "403" ]] \
  && [[ "$(authority_field undeclaredBoth.body)" == *"undeclared-origin"* ]]; then
  pass "a path segment and a host no upstream declares is refused, so the mapping widens nothing"
else
  fail "an address no upstream declares was accepted ($(authority_field undeclaredBoth.status): $(authority_field undeclaredBoth.body))"
fi
# A declared host with an unknown path maps onto that origin and then misses: the
# mapping decides which origin answers, never whether the closure has the bytes.
if [[ "$(authority_field undeclaredKey.status)" == "404" ]] \
  && [[ "$(authority_field undeclaredKey.body)" == *"not-provisioned"* ]] \
  && [[ "$(authority_field undeclaredKey.body)" == *"/pypi-files/undeclared/"* ]]; then
  pass "a declared host maps to its origin, where an unrecorded path is a canonical miss"
else
  fail "a declared host did not map to its canonical origin ($(authority_field undeclaredKey.status): $(authority_field undeclaredKey.body))"
fi
if [[ "$(authority_field unrecorded.status)" == "404" ]] \
  && [[ "$(authority_field unrecorded.body)" == *"not-provisioned"* ]]; then
  pass "an unrecorded absolute URL is a replay miss, never a fetch"
else
  fail "an unrecorded absolute URL was not refused ($(authority_field unrecorded.status): $(authority_field unrecorded.body))"
fi

# One artifact is one entry: the two spellings do not fork the closure, so a
# capture phase that stores the URL-keyed request replays it under either.
if [[ "$(authority_field indexKeys)" == '["GET /pypi-files/packages/aa/bb/example-1.0-py3-none-any.whl"]' ]]; then
  pass "both spellings resolve to one canonical closure entry"
else
  fail "the closure forked per spelling: $(authority_field indexKeys)"
fi

if [[ "$(authority_field tlsStarted)" == "True" ]] \
  && [[ "$(authority_field tls.status)" == "200" ]] \
  && [[ "$(authority_field tls.body)" == "$(authority_field expectedBody)" ]]; then
  pass "the https listener serves an absolute artifact URL at the port its scheme implies"
else
  fail "the https listener did not serve the artifact ($(authority_field tls.status): $(authority_field tls.body))"
fi
if [[ "$(authority_field tlsCertificateMinted)" == "True" ]]; then
  pass "the authority mints its own certificate into the run closure, so no key material is committed"
else
  fail "the authority did not mint a certificate for its https listener"
fi
if [[ "$(authority_field tlsDeclaredKey.status)" == "200" ]]; then
  pass "the https listener applies the same closed mapping to a declared key"
else
  fail "the https listener refused a declared key ($(authority_field tlsDeclaredKey.status))"
fi

# The runner must pin every absolute-URL artifact host at the authority, in both
# phases, and must keep the resolver closed.
host_pin_report="$(python3 - <<'PY'
import importlib.util
import json
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)

policy = module.load_policy()
upstreams = json.load(open("scripts/evidence/mirror/upstreams.json", encoding="utf-8"))["upstreams"]
artifact_hosts = sorted(
    host
    for name, entry in upstreams.items()
    if entry.get("lockUrlArtifacts")
    for host in module.upstream_hosts(entry, name)
)
addresses = {module.mirror_host(policy): "172.20.0.9"}
argv = module.resolution_argv(policy, addresses)
print(
    json.dumps(
        {
            "artifactHosts": artifact_hosts,
            "argv": argv,
            "pins": [
                argv[index + 1] for index, item in enumerate(argv[:-1]) if item == "--add-host"
            ],
            "dns": [
                argv[index + 1] for index, item in enumerate(argv[:-1]) if item == "--dns"
            ],
            "authorityPort": (policy.get("services") or {}).get("mirror", {}).get("port"),
            "tlsPort": (policy.get("services") or {}).get("mirror", {}).get("tlsPort", 0),
            "trusted": module.declared_environment(policy, "execute", "linux-arm64").get(
                "UV_INSECURE_HOST", ""
            ),
            "probe": module.probe_script(policy, "restricted", "unit", True),
            "declared": module.declared_environment(policy, "execute", "linux-arm64"),
        }
    )
)
PY
)" || host_pin_report=""

pin_field() { # pin_field <dotted path>
  python3 - "${host_pin_report}" "$1" <<'PY'
import json
import sys

try:
    document = json.loads(sys.argv[1])
except ValueError:
    print("")
    raise SystemExit(0)
value = document
for part in sys.argv[2].split("."):
    if isinstance(value, dict):
        value = value.get(part, "")
    else:
        value = ""
print(value if not isinstance(value, (dict, list)) else json.dumps(value))
PY
}

for host in files.pythonhosted.org; do
  if [[ "${host_pin_report}" == *"--add-host\", \"${host}:172.20.0.9\""* ]]; then
    pass "the runner pins the absolute-URL artifact host ${host} at the authority"
  else
    fail "the runner does not pin ${host} at the authority: $(pin_field pins)"
  fi
done
if [[ "$(pin_field dns)" == '["127.0.0.2"]' ]]; then
  pass "the resolver stays closed: one unreachable nameserver, no public resolver"
else
  fail "the runner's resolver is not the closed one: $(pin_field dns)"
fi
if [[ "$(pin_field tlsPort)" == "443" ]]; then
  pass "the authority's https listener is the port the lock's scheme implies"
else
  fail "the authority declares no https listener: $(pin_field tlsPort)"
fi
if [[ "$(pin_field trusted)" == "$(pin_field artifactHosts | python3 -c 'import json,sys; print("evidence-mirror " + " ".join(json.load(sys.stdin)))')" ]]; then
  pass "the declared trust list is exactly the authority plus the declared artifact hosts, space-separated"
else
  fail "the declared trust list is not the declared artifact host set: [$(pin_field trusted)] vs [$(pin_field artifactHosts)]"
fi
if [[ "$(pin_field probe)" == *"resolves to the replay authority"* ]]; then
  pass "the probe proves each pinned artifact name resolves to the authority and nowhere else"
else
  fail "the probe does not prove where a pinned artifact name resolves"
fi

# ---------------------------------------------------------------------------
# Runtime class
# ---------------------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  skip "runtime assertions: no container runtime in this environment (the encoded class still holds)"
elif ! docker info >/dev/null 2>&1; then
  skip "runtime assertions: the container runtime is not reachable here (the encoded class still holds)"
else
  # A pinned multi-architecture image that carries the two clients the probe uses
  # (bash /dev/tcp and python3): the control must fail because of the topology, not
  # because the probe could not observe it.
  control_image="python:3.14-slim-bookworm@sha256:b295aff0442bf828c71e01c8e6f4eab2076635fd84acc31099132efda6baffb7"
  if ! docker image inspect "${control_image}" >/dev/null 2>&1; then
    if ! docker pull -q "${control_image}" >/dev/null 2>&1; then
      skip "runtime assertions: ${control_image} is not available and cannot be pulled here"
    fi
  fi

  internal_net="tt-control-internal-$$"
  egress_net="tt-control-egress-$$"
  hostile_name="tt-control-hostile-$$"
  docker network create --internal "${internal_net}" >/dev/null
  docker network create "${egress_net}" >/dev/null

  cleanup() {
    docker rm -f "${hostile_name}" >/dev/null 2>&1 || true
    docker network rm "${internal_net}" "${egress_net}" >/dev/null 2>&1 || true
  }
  trap cleanup EXIT

  internal_flag="$(docker network inspect "${internal_net}" --format '{{.Internal}}')"
  if [[ "${internal_flag}" == "true" ]]; then
    pass "runtime: the declared internal network is reported internal by the runtime itself"
  else
    fail "runtime: an internal network was not internal"
  fi

  # A hostile ambient credential is refused even when everything else is declared.
  probe_script="$(python3 - <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/attestation/isolated_run.py")
module = importlib.util.module_from_spec(spec)
sys.modules["isolated_run"] = module
spec.loader.exec_module(module)
print(module.probe_script(module.load_policy(), "restricted"))
PY
)"
  probe_path="$(mktemp "${control_root}/probe.XXXXXX")"
  printf '%s\n' "${probe_script}" >"${probe_path}"
  # The control's own topology drops every capability, including the one root would
  # use to read another user's file, so the script is made world-readable rather
  # than relying on the container running as its owner.
  chmod 0644 "${probe_path}"
  docker run -d --name "${hostile_name}" --network "${internal_net}" \
    -e AWS_SECRET_ACCESS_KEY=not-the-declared-value \
    -v "${probe_path}:/probe.sh:ro" --entrypoint sh "${control_image}" \
    -c 'sleep 60' >/dev/null
  status=0
  output="$(docker exec "${hostile_name}" sh /probe.sh 2>&1)" || status=$?
  if [[ "${status}" -ne 0 && "${output}" == *"ambient credential variables"* ]]; then
    pass "runtime: a credential-shaped variable with an undeclared value fails the probe"
  else
    fail "runtime: a hostile credential variable did not fail the probe (exit ${status}: ${output:0:200})"
  fi
  docker rm -f "${hostile_name}" >/dev/null 2>&1 || true

  # The probe must also refuse when egress is reachable, which is what makes the
  # no-egress claim a measurement rather than a statement about the network.
  ok_name="tt-control-egress-$$"
  docker run -d --name "${ok_name}" --network "${egress_net}" \
    -v "${probe_path}:/probe.sh:ro" --entrypoint sh "${control_image}" -c 'sleep 60' >/dev/null
  status=0
  output="$(docker exec "${ok_name}" sh /probe.sh 2>&1)" || status=$?
  if [[ "${output}" == *"egress reachable under restricted"* ]]; then
    pass "runtime: the probe refuses a container that can reach the internet"
  else
    fail "runtime: the probe accepted a container with egress (exit ${status}: ${output:0:200})"
  fi
  docker rm -f "${ok_name}" >/dev/null 2>&1 || true

  # And it must pass in the topology the runner actually builds: internal network,
  # no socket, declared environment.
  clean_name="tt-control-clean-$$"
  status=0
  output="$(docker run --rm --name "${clean_name}" --network "${internal_net}" \
    --cap-drop ALL --security-opt no-new-privileges \
    -e HOME=/tmp/home -e AWS_SECRET_ACCESS_KEY=dummy -e AWS_REGION=us-east-1 \
    -e DYNAMODB_ENDPOINT=http://evidence-dynamodb:8000 \
    -v "${probe_path}:/probe.sh:ro" --entrypoint sh "${control_image}" -c 'sh /probe.sh' 2>&1)" || status=$?
  if [[ "${status}" -eq 0 && "${output}" == *"isolation-probe: PASS"* ]]; then
    pass "runtime: the probe passes the topology the runner builds (internal network, no socket)"
  else
    fail "runtime: the probe failed the runner's own topology (exit ${status}: ${output:0:300})"
  fi
  rm -f "${probe_path}"
fi

if [[ "${failures}" -ne 0 ]]; then
  printf 'RESULT FAIL: %d of %d contained-collection control(s) failed\n' "${failures}" "${cases}"
  exit 1
fi
printf 'RESULT PASS: %d contained-collection control(s); the execute phase is internal-only, the closure must be pinned, a hostile credential and a reachable egress are both refused\n' "${cases}"
