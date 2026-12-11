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

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/contained/isolated_run.py")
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

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/contained/isolated_run.py")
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

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/contained/isolated_run.py")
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

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/contained/isolated_run.py")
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

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/contained/isolated_run.py")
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

# Scratch data may live under the control root, but a program this suite executes
# may not. A contained gate mounts its home as a small tmpfs without `exec` - the
# encoded policy declares `exec` for the temporary filesystem alone - so a runner
# stub written under ${control_root} cannot be executed from inside a contained
# gate. The stub then fails to start, the runner refuses the topology by name
# (`container-runtime-unavailable`), no call is recorded, and a `set -e` suite that
# read the call log unconditionally exited with no message at all. Both halves of
# that are controlled below; the placement fix is here, once.
stub_root="${TMPDIR:-/tmp}"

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
output="$(python3 scripts/contained/isolated_run.py exec --state "${state_dir}" --gate control \
  --phase execute --argv '["true"]' 2>&1)" || status=$?
if [[ "${status}" -eq 1 && "${output}" == *"closure-not-provisioned"* ]]; then
  pass "an execute phase refuses to run from a closure that was never pinned"
else
  fail "an execute phase ran from an unpinned closure (exit ${status}: ${output})"
fi
rm -rf "${state_dir}" "$(dirname "${unpinned}")"

# An image built from other inputs must be refused rather than used.
scratch="$(cd "$(mktemp -d "${control_root}/scratch.XXXXXX")" && pwd -P)"
mkdir -p "${scratch}/scripts/contained" "${scratch}/scripts/evidence" "${scratch}/.github/trust"
cp scripts/contained/isolated_run.py "${scratch}/scripts/contained/isolated_run.py"
cp scripts/contained/docker_profile.py "${scratch}/scripts/contained/docker_profile.py"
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
output="$(python3 "${scratch}/scripts/contained/isolated_run.py" prepare --profile linux-arm64 \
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

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/contained/isolated_run.py")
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
# A registry really spells the separator in a scoped package as an escape
# (`/@scope%2fname`), so one entry is keyed that way as well: the canonicalisation
# that refuses an address must not refuse a spelling a lock file actually contains.
scoped = "npm/@scope%2fname"
index = {"GET /" + canonical: entry, "GET /" + scoped: entry}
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
    report["scopedPackage"] = call(port, "/" + scoped, "registry.npmjs.org")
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
# capture phase that stores the URL-keyed request replays it under either. The
# scoped-package entry is keyed by the escape the registry itself uses, so this is
# also the assertion that an escaped separator is a key rather than an address.
if [[ "$(authority_field indexKeys)" == '["GET /npm/@scope%2fname", "GET /pypi-files/packages/aa/bb/example-1.0-py3-none-any.whl"]' ]]; then
  pass "both spellings resolve to one canonical closure entry"
else
  fail "the closure forked per spelling: $(authority_field indexKeys)"
fi

# The authorized ordinary case for an escaped separator: a real registry path
# replays, so the refusal above narrowed nothing that a lock file contains.
if [[ "$(authority_field scopedPackage.status)" == "200" ]] \
  && [[ "$(authority_field scopedPackage.body)" == "$(authority_field expectedBody)" ]]; then
  pass "an escaped separator a registry really uses replays from the closure"
else
  fail "a scoped-package escape stopped replaying ($(authority_field scopedPackage.status): $(authority_field scopedPackage.body))"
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

# ---------------------------------------------------------------------------
# The capture phase is closed too.
#
# The declaration closes the set of origins, and that has to hold while capturing
# as well as while replaying - otherwise an answer that arrives over the wire moves
# the phase that is allowed to speak to the internet onto a host the run never
# declared, and the closure records bytes from an undeclared origin as evidence.
# Two properties decide it:
#
#   * the connection's authority is read from the declaration, so the client
#     contributes a resource path and never a host;
#   * a redirect is followed only onto another origin the same declaration names.
#
# The controls below run the authority in capture mode against two loopback
# upstreams it declares, one of which answers with a redirect onto the other. The
# second upstream's hit count is the assertion that matters: a refused redirect
# that was still fetched records a hit, so "refused" alone would not prove it.
# ---------------------------------------------------------------------------
capture_report="$(TT_CONTROL_ROOT="${control_root}" python3 - <<'PY'
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

root = Path.cwd()
mirror = Path(os.environ.get("TT_MIRROR_SERVER") or (root / "scripts" / "evidence" / "mirror" / "server.py"))
openssl = shutil.which("openssl")
if not openssl:
    print(json.dumps({"skipped": "openssl not available"}))
    raise SystemExit(0)
hits: dict[str, list] = {"local": [], "elsewhere": [], "stranger": []}
answers = {
    "/ok": (200, "text/plain", b"alpha\n"),
    "/moved": (302, "/ok", b""),
    "/away": (302, "AWAY", b""),
    "/proto": (302, "PROTO", b""),
    "/stolen": (200, "text/plain", b"beta\n"),
}


def free_port() -> int:
    probe = socket.socket()
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]
    probe.close()
    return port


def upstream(name: str, port: int) -> ThreadingHTTPServer:
    class Fake(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):  # noqa: A003 - stdlib signature
            return

        def do_GET(self):  # noqa: N802 - stdlib contract
            hits[name].append(self.path)
            status, location, body = answers.get(self.path, (404, "", b"absent\n"))
            if location == "AWAY":
                location = "https://127.0.0.1:%d/stolen" % stranger_port
            elif location == "PROTO":
                # Protocol-relative: the scheme is inherited from the declared
                # origin, so only the authority in the header can move the fetch -
                # and it names a host the run never declared.
                location = "//127.0.0.1:%d/stolen" % stranger_port
            self.send_response(status)
            self.send_header("Content-Length", str(len(body)))
            if location:
                self.send_header("Location", location)
            self.end_headers()
            self.wfile.write(body)

    server = ThreadingHTTPServer(("127.0.0.1", port), Fake)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(str(cert), str(key))
    server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def call(port: int, path: str, host: str) -> dict:
    request = urllib.request.Request(
        "http://127.0.0.1:%d%s" % (port, path), headers={"Host": host}
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            return {"status": response.status, "body": response.read().decode("utf-8", "replace")}
    except urllib.error.HTTPError as error:
        return {"status": error.code, "body": error.read().decode("utf-8", "replace")}
    except Exception as error:  # noqa: BLE001 - the control reports the failure it saw
        return {"status": 0, "body": "%s: %s" % (type(error).__name__, error)}


# The declaration closes the set of origins, and every base in it is https: the
# capture phase is the one phase allowed to speak to the internet, and it speaks to
# a declared origin over a verified connection. The control therefore answers over
# TLS with a certificate it mints for loopback and tells this one child process to
# trust it, rather than teaching the authority to accept a plaintext origin it
# would never declare in production.
workdir = Path(tempfile.mkdtemp(prefix="capture.", dir=os.environ["TT_CONTROL_ROOT"]))
workdir_cert = workdir / "tls"
workdir_cert.mkdir(parents=True, exist_ok=True)
cert = workdir_cert / "upstream.crt"
key = workdir_cert / "upstream.key"
minted = subprocess.run(
    [
        openssl,
        "req",
        "-x509",
        "-newkey",
        "rsa:2048",
        "-sha256",
        "-days",
        "2",
        "-nodes",
        "-keyout",
        str(key),
        "-out",
        str(cert),
        "-subj",
        "/CN=127.0.0.1",
        "-addext",
        "subjectAltName=IP:127.0.0.1",
        "-addext",
        "basicConstraints=critical,CA:TRUE",
    ],
    capture_output=True,
    text=True,
    check=False,
)
if minted.returncode != 0:
    print(json.dumps({"skipped": "openssl could not mint the control certificate"}))
    raise SystemExit(0)

declared_port = free_port()
elsewhere_port = free_port()
stranger_port = free_port()
declared = upstream("local", declared_port)
elsewhere = upstream("elsewhere", elsewhere_port)
# A third origin that answers the same way but is deliberately absent from the
# declaration: the redirect that leaves the closure points here, so the hit count
# of a host the run never declared is the assertion.
stranger = upstream("stranger", stranger_port)

data = workdir / "mirror"
data.mkdir(parents=True)
declaration = workdir / "upstreams.json"
declaration.write_text(
    json.dumps(
        {
            "schemaVersion": 1,
            "description": "control declaration",
            "upstreams": {
                "local": {"base": "https://127.0.0.1:%d" % declared_port, "serves": ["local.test"]},
                "elsewhere": {
                    "base": "https://127.0.0.1:%d" % elsewhere_port,
                    "serves": ["elsewhere.test"],
                },
            },
            "headers": {},
        }
    ),
    encoding="utf-8",
)

# The authority fetches a declared origin over a verified connection, so the
# control loopback origin answers with a certificate minted here and the child is
# started through a launcher that adds exactly that certificate to its trust store.
# Nothing in the authority is relaxed for this: the origin set, the path rule and
# the redirect rule are the ones the gates run under, and verification stays on.
launcher = workdir / "launcher.py"
launcher.write_text(
    "import runpy, ssl, sys\n"
    "ca, target = sys.argv[1], sys.argv[2]\n"
    "original = ssl.create_default_context\n"
    "def trusting(*args, **kwargs):\n"
    "    context = original(*args, **kwargs)\n"
    "    context.load_verify_locations(cafile=ca)\n"
    "    return context\n"
    "ssl.create_default_context = trusting\n"
    "sys.argv = [target] + sys.argv[3:]\n"
    "runpy.run_path(target, run_name=\"__main__\")\n",
    encoding="utf-8",
)

port = free_port()
log = open(str(workdir / "authority.log"), "wb")
process = subprocess.Popen(
    [
        sys.executable,
        str(launcher),
        str(cert),
        str(mirror),
        "serve",
        "--mode",
        "capture",
        "--data",
        str(data),
        "--upstreams",
        str(declaration),
        "--port",
        str(port),
    ],
    stdout=log,
    stderr=subprocess.STDOUT,
)
report: dict = {}
try:
    deadline = time.time() + 20
    while time.time() < deadline and call(port, "/healthz", "local.test")["status"] != 200:
        time.sleep(0.05)
    report["started"] = call(port, "/healthz", "local.test")["status"] == 200
    report["ordinary"] = call(port, "/local/ok", "local.test")
    report["withinOrigin"] = call(port, "/local/moved", "local.test")
    report["leavingOrigin"] = call(port, "/local/away", "local.test")
    report["addressInPath"] = call(port, "/local//127.0.0.1:%d/stolen" % elsewhere_port, "local.test")
    # The hit counts are read here, before the declared origin is exercised again:
    # the assertion is that the refused redirect fetched nothing, so a snapshot
    # taken after a legitimate request to the same origin would prove nothing.
    report["hitsAfterRefusal"] = {name: list(paths) for name, paths in hits.items()}
    report["hostSpelling"] = call(port, "/stolen", "elsewhere.test")
    # Hostile remainders the previous implementation forwarded to the origin as
    # received. Each is a spelling that something between this authority and the
    # origin could read as an address; each is refused here by name instead.
    report["hostileEscapedBackslash"] = call(port, "/local/back%5Cslash", "local.test")
    report["hostileTraversal"] = call(port, "/local/..%2F..%2Fstolen", "local.test")
    report["hostileAbsolute"] = call(port, "/local/https:%2F%2Felsewhere.test%2Fstolen", "local.test")
    # The authorized ordinary case for the same rule: the escaped separator a
    # registry uses is a path on the declared origin, so it is forwarded and the
    # answer it returns is what is recorded.
    report["escapedSeparator"] = call(port, "/local/a%2Fb", "local.test")
    # A redirect that names a stranger by a protocol-relative authority: refused,
    # and the stranger records no hit.
    report["protocolRelativeRedirect"] = call(port, "/local/proto", "local.test")
    report["hitsAfterHostile"] = {name: list(paths) for name, paths in hits.items()}
finally:
    process.terminate()
    process.wait(timeout=20)
    log.close()
    declared.shutdown()
    elsewhere.shutdown()
    stranger.shutdown()
report["hits"] = {name: list(paths) for name, paths in hits.items()}
report["declaredBase"] = "https://127.0.0.1:%d" % declared_port
print(json.dumps(report))
PY
)" || capture_report=""

capture_field() { # capture_field <dotted path>
  python3 - "${capture_report}" "$1" <<'PY'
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

if [[ "$(capture_field started)" == "True" ]]; then
  pass "the capture authority starts against a declaration with no network involved"
else
  fail "the capture authority did not start (${capture_report:0:300})"
fi
if [[ "$(capture_field ordinary.status)" == "200" ]] \
  && [[ "$(capture_field ordinary.body)" == "alpha"* ]]; then
  pass "ordinary capture: a request under a declared key is fetched from its declared origin"
else
  fail "ordinary capture failed ($(capture_field ordinary.status): $(capture_field ordinary.body))"
fi
if [[ "$(capture_field withinOrigin.status)" == "200" ]] \
  && [[ "$(capture_field withinOrigin.body)" == "alpha"* ]]; then
  pass "a redirect onto the same declared origin is followed and answered from it"
else
  fail "a redirect within the declared origin was not followed ($(capture_field withinOrigin.status): $(capture_field withinOrigin.body))"
fi
if [[ "$(capture_field leavingOrigin.status)" == "403" ]] \
  && [[ "$(capture_field leavingOrigin.body)" == *"redirect-origin"* ]]; then
  pass "a redirect onto an origin the run did not declare is refused by name"
else
  fail "a redirect off the declared origins was not refused ($(capture_field leavingOrigin.status): $(capture_field leavingOrigin.body))"
fi
# Refused is not enough: the assertion is that nothing was fetched. The second
# upstream records every request it answers, so a single hit here means the capture
# phase left the declaration while claiming it had not.
if [[ "$(capture_field hitsAfterRefusal.stranger)" == "[]" ]]; then
  pass "the undeclared origin is never contacted: the refusal happens before the fetch"
else
  fail "the capture phase contacted an undeclared origin: $(capture_field hitsAfterRefusal.stranger)"
fi
if [[ "$(capture_field addressInPath.status)" == "403" ]] \
  && [[ "$(capture_field addressInPath.body)" == *"request-address"* ]]; then
  pass "a remainder that spells an address is refused: the client chooses a resource, not a host"
else
  fail "a remainder spelling an address was not refused ($(capture_field addressInPath.status): $(capture_field addressInPath.body))"
fi
if [[ "$(capture_field hostSpelling.status)" == "200" ]] \
  && [[ "$(capture_field hostSpelling.body)" == "beta"* ]] \
  && [[ "$(capture_field hits.elsewhere)" == *"/stolen"* ]]; then
  pass "a declared host is still reachable through its own key, so the closure did not narrow"
else
  fail "a declared origin stopped answering ($(capture_field hostSpelling.status): $(capture_field hostSpelling.body))"
fi

# The hostile remainders, in the capture phase where a request is actually
# forwarded: each was forwarded as received before, and each is refused here.
if [[ "$(capture_field hostileEscapedBackslash.status)" == "403" ]] \
  && [[ "$(capture_field hostileEscapedBackslash.body)" == *"request-address"* ]]; then
  pass "capture refuses an escaped backslash by name instead of forwarding it"
else
  fail "an escaped backslash was not refused in capture ($(capture_field hostileEscapedBackslash.status): $(capture_field hostileEscapedBackslash.body))"
fi
if [[ "$(capture_field hostileTraversal.status)" == "403" ]] \
  && [[ "$(capture_field hostileTraversal.body)" == *"request-address"* ]]; then
  pass "capture refuses a traversal spelled in escapes by name"
else
  fail "a traversal was not refused in capture ($(capture_field hostileTraversal.status): $(capture_field hostileTraversal.body))"
fi
if [[ "$(capture_field hostileAbsolute.status)" == "403" ]] \
  && [[ "$(capture_field hostileAbsolute.body)" == *"request-address"* ]]; then
  pass "capture refuses an encoded absolute URL in the remainder by name"
else
  fail "an encoded absolute URL was not refused in capture ($(capture_field hostileAbsolute.status): $(capture_field hostileAbsolute.body))"
fi
# The authorized ordinary case: the escaped separator a registry uses is a
# resource path on the declared origin, so it is forwarded and its answer is what
# the closure records.
if [[ "$(capture_field escapedSeparator.status)" == "404" ]] \
  && [[ "$(capture_field escapedSeparator.body)" == *"absent"* ]] \
  && [[ "$(capture_field hitsAfterHostile.local)" == *"/a%2Fb"* ]]; then
  pass "capture forwards an escaped separator a registry uses, and records its answer"
else
  fail "an escaped separator was not forwarded in capture ($(capture_field escapedSeparator.status): $(capture_field escapedSeparator.body) / $(capture_field hitsAfterHostile.local))"
fi
# A redirect that names a stranger by a protocol-relative authority is refused,
# and the refusal is before the fetch: the stranger records nothing.
if [[ "$(capture_field protocolRelativeRedirect.status)" == "403" ]] \
  && [[ "$(capture_field protocolRelativeRedirect.body)" == *"redirect-origin"* ]] \
  && [[ "$(capture_field hitsAfterHostile.stranger)" == "[]" ]]; then
  pass "a protocol-relative redirect onto an undeclared origin is refused before the fetch"
else
  fail "a protocol-relative redirect was not refused ($(capture_field protocolRelativeRedirect.status): $(capture_field protocolRelativeRedirect.body) / $(capture_field hitsAfterHostile.stranger))"
fi
# The declared origins saw the ordinary requests and nothing else: no hostile
# spelling reached any origin, which is the assertion that the refusal is not
# merely something the client was told.
hostile_reached="$(python3 - "${capture_report}" <<'PY'
import json
import sys

try:
    document = json.loads(sys.argv[1])
except ValueError:
    print("unreadable")
    raise SystemExit(0)
hits = document.get("hitsAfterHostile") or {}
reached = []
for name, paths in hits.items():
    for path in paths:
        if any(marker in path for marker in ("%5C", "%5c", "..", "https:", "//")):
            reached.append("%s:%s" % (name, path))
print("|".join(sorted(reached)))
PY
)"
if [[ "${hostile_reached}" == "" ]]; then
  pass "no origin declared by the run was asked for a hostile spelling"
else
  fail "a hostile spelling reached an origin: ${hostile_reached}"
fi

# The https listener names a protocol floor rather than taking whatever a library
# default still permits. The context is read directly - the assertion is about the
# floor declared, not about which version a particular OpenSSL build still offers.
tls_floor_report="$(python3 - <<'PY'
import importlib.util
import json
import ssl
import sys
import tempfile
from pathlib import Path

spec = importlib.util.spec_from_file_location("mirror_server", "scripts/evidence/mirror/server.py")
module = importlib.util.module_from_spec(spec)
sys.modules["mirror_server"] = module
spec.loader.exec_module(module)

workdir = Path(tempfile.mkdtemp(prefix="tls-floor."))
cert, key = workdir / "cert.pem", workdir / "key.pem"
module.ensure_certificate(cert, key)
context = module.tls_context(cert, key)
print(
    json.dumps(
        {
            "minimum": int(context.minimum_version),
            "floor": int(ssl.TLSVersion.TLSv1_2),
            "certificate": cert.is_file(),
        }
    )
)
PY
)" || tls_floor_report=""
if [[ "${tls_floor_report}" == *'"certificate": true'* ]] \
  && [[ "$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["minimum"] >= d["floor"])' "${tls_floor_report}" 2>/dev/null)" == "True" ]]; then
  pass "the https listener declares a TLS 1.2 floor instead of a library default"
else
  fail "the https listener declares no protocol floor: ${tls_floor_report}"
fi

# The same floor on the fetch side. A listener that refuses a deprecated protocol
# while the client negotiates one is half a policy: the default context this
# replaces leaves `minimum_version` to whatever the running OpenSSL and interpreter
# happen to permit, so the reached origin and the reaching client disagree about what
# the run allows. The floor is therefore named in the code, and both halves are
# reported: the effective value the replacement carries, and the fact that the
# construction it replaced names no floor at all.
client_tls_report="$(
  python3 - <<'PY'
import importlib.util
import inspect
import json
import ssl
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "evidence_mirror", Path("scripts/evidence/mirror/server.py")
)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
current = module.client_tls_context()
body = inspect.getsource(module.client_tls_context)
replaced = ssl.create_default_context()
floor = int(ssl.TLSVersion.TLSv1_2)
print(
    json.dumps(
        {
            "floor": floor,
            "current": int(current.minimum_version),
            "library_default": int(replaced.minimum_version),
            # The replacement has to SAY the floor. A value it merely inherits is a
            # property of the environment it ran in, not of the run it attests.
            "names_floor": int(ssl.TLSVersion.TLSv1_2) == floor
            and "minimum_version = ssl.TLSVersion.TLSv1_2" in body,
            "verify": int(current.verify_mode),
            "hostname": bool(current.check_hostname),
            "required": int(ssl.CERT_REQUIRED),
        }
    )
)
PY
)"
client_tls_field() {
  python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get(sys.argv[2]))' "${client_tls_report}" "$1"
}
if [[ "$(client_tls_field names_floor)" == "True" ]] \
  && [[ "$(client_tls_field current)" -ge "$(client_tls_field floor)" ]]; then
  pass "the fetch context names its TLS floor in code; this interpreter's library default would have been $(client_tls_field library_default)"
else
  fail "the fetch context inherits a floor instead of naming one: ${client_tls_report}"
fi
if [[ "$(client_tls_field current)" -ge "$(client_tls_field floor)" ]] \
  && [[ "$(client_tls_field verify)" == "$(client_tls_field required)" ]] \
  && [[ "$(client_tls_field hostname)" == "True" ]]; then
  pass "the fetch client declares a TLS 1.2 floor, verifies the origin and checks its name"
else
  fail "the fetch client declares no protocol floor or stops verifying: ${client_tls_report}"
fi

# The runner must pin every absolute-URL artifact host at the authority, in both
# phases, and must keep the resolver closed.
host_pin_report="$(python3 - <<'PY'
import importlib.util
import json
import sys

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/contained/isolated_run.py")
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
# The authority's data directory in the topology the hosted producer builds.
#
# The producer's first refusal was `service-exited`: the replay authority died on
# `PermissionError: [Errno 13] Permission denied: '/provision/mirror/objects'`,
# because the run directory a hosted runner hands the collector belongs to the
# collector's user and the authority was started as the image's own user. Two
# halves are asserted here, failing-first: the bare directory creation raises the
# error the producer saw, and the paths the producer actually uses turn that into a
# refusal that names the directory and the uid - so a repeat of the topology tells
# the reader which mount was wrong instead of leaving them a container log.
# ---------------------------------------------------------------------------
closure_control="$(cd "$(mktemp -d "${control_root}/closure.XXXXXX")" && pwd -P)"
run_parent="${closure_control}/run"
mkdir -p "${run_parent}/mirror"
chmod 0555 "${run_parent}/mirror"

if [[ "$(id -u)" -eq 0 ]]; then
  skip "closure handover: running as root, so an unwritable directory is not unwritable (encoded refusal controls still hold)"
else
  observed="$(python3 - "${run_parent}" <<'PY'
import sys
from pathlib import Path

try:
    (Path(sys.argv[1]) / "mirror" / "objects").mkdir(parents=True, exist_ok=True)
    print("created")
except PermissionError as error:
    print("%s: %s" % (type(error).__name__, error))
PY
)"
  if [[ "${observed}" == PermissionError*"Permission denied"*"mirror/objects"* ]]; then
    pass "closure handover: a data directory the run cannot write fails the way the hosted producer observed it (old path fails)"
  else
    fail "closure handover: the observed directory refusal was not reproduced: ${observed}"
  fi

  authority_status=0
  authority_output="$(python3 scripts/evidence/mirror/server.py serve --mode replay \
    --data "${run_parent}/mirror" --port 8741 2>&1)" || authority_status=$?
  if [[ "${authority_status}" -eq 2 && "${authority_output}" == *"mirror: closure-unwritable:"* \
    && "${authority_output}" == *"uid $(id -u)"* && "${authority_output}" != *"Traceback"* ]]; then
    pass "closure handover: the authority refuses an unwritable closure by name, with the directory and the uid"
  else
    fail "closure handover: an unwritable closure was not refused by name (exit ${authority_status}: ${authority_output:0:300})"
  fi

  finalize_status=0
  finalize_output="$(python3 scripts/evidence/mirror/server.py finalize \
    --data "${run_parent}/mirror" 2>&1)" || finalize_status=$?
  if [[ "${finalize_status}" -eq 2 && "${finalize_output}" == *"mirror: closure-unwritable:"* \
    && "${finalize_output}" != *"Traceback"* ]]; then
    pass "closure handover: pinning a closure the run cannot write is refused by name too"
  else
    fail "closure handover: finalize on an unwritable closure was not refused (exit ${finalize_status}: ${finalize_output:0:300})"
  fi

  # The runner must refuse the handover before the container exists. The runtime is
  # stubbed and every invocation is logged, so "no container was started" is a fact
  # about the calls the runner made rather than an inference from its message.
  handover_shim="$(cd "$(mktemp -d "${stub_root}/tabletheory-stub.XXXXXX")" && pwd -P)"
  # The stub is also the one daemon this control declares. Naming it explicitly is
  # the same act a human performs when several daemons are reachable, and it keeps
  # the control about the handover rather than about which daemon the host has.
  fixture_endpoint="unix://${handover_shim}/docker.sock"
  cat >"${handover_shim}/docker" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${TT_SHIM_LOG}"
case "$*" in
  # The daemon resolver asks each daemon what architecture it serves. The stub is
  # one arm64 daemon, so the runner binds to it exactly as it binds to a real one.
  "--host"*"info --format {{.Architecture}}"*) printf 'arm64\n' ;;
  "inspect --format {{(index"*) printf '172.20.0.9\n' ;;
  "inspect --format {{.State.Running}}"*) printf 'true\n' ;;
  "inspect"*) printf 'sha256:0000000000000000000000000000000000000000000000000000000000000000\n' ;;
  "run"*) printf 'shim-container\n' ;;
  *) : ;;
esac
exit 0
SHIM
  chmod +x "${handover_shim}/docker"

  handover_report="$(PATH="${handover_shim}:${PATH}" TT_SHIM_LOG="${handover_shim}/calls.log" \
    DOCKER_HOST="${fixture_endpoint}" \
    python3 - "${run_parent}" <<'PY'

import json
import os
import sys
from pathlib import Path

sys.path.insert(0, "scripts/contained")
import isolated_run as module

root = Path(sys.argv[1])
policy = module.load_policy()
report = {}
state = {
    "id": "closure-control",
    "profile": "linux-arm64",
    "closure": str(root),
    "image": {"ref": "tabletheory-evidence:control"},
}
networks = {"internal": "tabletheory-evidence-internal", "egress": "tabletheory-evidence-egress"}
try:
    services = module.start_services(policy, state, "capture", networks, "")
    report["outcome"] = "started:%d" % len(services)
except module.Refusal as error:
    report["outcome"] = error.reason
    report["detail"] = error.detail or ""
except Exception as error:  # noqa: BLE001 - the report names what happened
    report["outcome"] = "raised:%s" % type(error).__name__
    report["detail"] = str(error)[:300]
log = Path(os.environ["TT_SHIM_LOG"])
report["log"] = str(log)
report["calls"] = log.read_text(encoding="utf-8") if log.exists() else ""
print(json.dumps(report))
PY
)"
  handover_reason="$(python3 - "${handover_report}" <<'PY'
import json
import sys

try:
    document = json.loads(sys.argv[1])
except ValueError:
    print("unreadable")
    raise SystemExit(0)
runs = [line for line in document.get("calls", "").splitlines() if line.startswith("run ")]
print("%s|%d|%s" % (document.get("outcome", "?"), len(runs), document.get("detail", "")[:120]))
PY
)"
  if [[ "${handover_reason}" == closure-unwritable\|0\|* && "${handover_reason}" == *"uid $(id -u)"* ]]; then
    pass "closure handover: the runner refuses a mount this user cannot write before starting any container"
  else
    fail "closure handover: the runner did not refuse the handover before starting a container: ${handover_reason}"
  fi

  # Ordinary success on the same path: the directory a hosted runner actually hands
  # the collector is owned by the invoking user, so the handover succeeds and the
  # authority it starts writes the objects and the index it provisions.
  chmod 0755 "${run_parent}/mirror"
  owned="${run_parent}/owned"
  mkdir -p "${owned}/mirror"
  handover_ok="$(PATH="${handover_shim}:${PATH}" TT_SHIM_LOG="${handover_shim}/owned.log" \
    DOCKER_HOST="${fixture_endpoint}" \
    python3 - "${owned}" <<'PY' 2>&1
import json
import sys
from pathlib import Path

sys.path.insert(0, "scripts/contained")
import isolated_run as module

root = Path(sys.argv[1])
policy = module.load_policy()
state = {"id": "closure-owned", "profile": "linux-arm64", "closure": str(root), "image": {"ref": "control"}}
networks = {"internal": "tabletheory-evidence-internal", "egress": "tabletheory-evidence-egress"}
try:
    services = module.start_services(policy, state, "capture", networks, "")
    print("started:%d" % len(services))
except module.Refusal as error:
    print("refused:%s:%s" % (error.reason, error.detail or ""))
PY
)"
  # The report's own line is what is asserted; the resolver's run-log line on
  # stderr is diagnostic context around it, which is why the capture keeps it.
  if [[ "${handover_ok}" == *"started:"* ]]; then
    pass "closure handover: a run directory this user owns is handed over and its declared services start"
  else
    fail "closure handover: an owned run directory was not handed over: ${handover_ok}"
  fi

  # Where that refusal was proven from matters as much as the refusal itself. This
  # file also runs inside a contained gate, whose home is a small tmpfs the policy
  # mounts without `exec`, so a stub written there cannot be executed, the runner
  # refuses with `container-runtime-unavailable` instead of naming the topology, and
  # no call is recorded. A stub, unlike scratch data, therefore lives on the
  # filesystem the policy declares executable.
  resolved_stub_root="$(cd "${stub_root}" && pwd -P)"
  if [[ "${handover_shim}" == "${resolved_stub_root}/"* && -x "${handover_shim}/docker" ]]; then
    pass "the runner stub lives on the temporary filesystem the policy declares executable, not in the gate home"
  else
    fail "the runner stub is not executable where it was written: ${handover_shim}"
  fi

  # Failing-first for the defect that ended a whole gate run silently: the suite used
  # to read the call log unconditionally and capture the report stderr into a
  # variable, so a runtime call that could not execute aborted the file through
  # `set -e` with nothing printed. The stub here is executable and reachable, and it
  # still cannot run - the filesystem marks it unexecutable, as a gate's home tmpfs
  # does - and the search that resolves the client is given nothing to fall through
  # to, as a hosted gate has no client of its own. The report must come back as a
  # named refusal with no call recorded, on a closure this user can write so nothing
  # earlier can answer instead.
  unrunnable_shim="$(cd "$(mktemp -d "${stub_root}/tabletheory-stub-unrunnable.XXXXXX")" && pwd -P)"
  printf '#!/usr/bin/env bash\nexit 0\n' >"${unrunnable_shim}/docker"
  chmod 0644 "${unrunnable_shim}/docker"
  # The client is resolved through PATH, and a search that falls through to another
  # `docker` would prove nothing: a hosted gate has none, so the search here is given
  # nothing but the stub, and the interpreter is named absolutely for the same reason.
  python_bin="$(command -v python3)"
  unrunnable_report="$(PATH="${unrunnable_shim}" TT_SHIM_LOG="${unrunnable_shim}/calls.log" \
    "${python_bin}" - "${owned}" <<'PY'
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, "scripts/contained")
import isolated_run as module

policy = module.load_policy()
report = {}
state = {
    "id": "closure-unrunnable",
    "profile": "linux-arm64",
    "closure": sys.argv[1],
    "image": {"ref": "tabletheory-evidence:control"},
}
networks = {"internal": "tabletheory-evidence-internal", "egress": "tabletheory-evidence-egress"}
try:
    services = module.start_services(policy, state, "capture", networks, "")
    report["outcome"] = "started:%d" % len(services)
except module.Refusal as error:
    report["outcome"] = error.reason
    report["detail"] = error.detail or ""
except Exception as error:  # noqa: BLE001 - the report names what happened
    report["outcome"] = "raised:%s" % type(error).__name__
    report["detail"] = str(error)[:300]
log = Path(os.environ["TT_SHIM_LOG"])
report["calls"] = log.read_text(encoding="utf-8") if log.exists() else ""
print(json.dumps(report))
PY
)"
  unrunnable_outcome="$(python3 - "${unrunnable_report}" <<'PY'
import json
import sys

try:
    document = json.loads(sys.argv[1])
except ValueError:
    print("unreadable")
    raise SystemExit(0)
print(
    "%s|%d|%s"
    % (
        document.get("outcome", "?"),
        len(document.get("calls", "").splitlines()),
        document.get("detail", "")[:160],
    )
)
PY
)"
  if [[ "${unrunnable_outcome}" == container-runtime-unavailable\|0\|* ]] \
    && [[ "${unrunnable_outcome}" == *"Permission denied"* ]]; then
    pass "a runtime call that cannot execute is a named refusal with no call recorded, not a silent exit"
  else
    fail "an unrunnable runtime stub was not reported by name: ${unrunnable_outcome}"
  fi

  # And the authority itself, on that same owned directory, creates what it writes
  # and answers: the listener, the object store and the /healthz the runner probes.
  port_report="$(python3 - "${owned}/mirror" <<'PY' 2>&1
import json
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

data = Path(sys.argv[1])
probe = socket.socket()
probe.bind(("127.0.0.1", 0))
port = probe.getsockname()[1]
probe.close()
log = open(str(data.parent / "authority.log"), "wb")
process = subprocess.Popen(
    [
        sys.executable,
        "scripts/evidence/mirror/server.py",
        "serve",
        "--mode",
        "replay",
        "--data",
        str(data),
        "--port",
        str(port),
    ],
    stdout=log,
    stderr=subprocess.STDOUT,
)
report = {}
try:
    deadline = time.time() + 20
    healthy = False
    while time.time() < deadline:
        try:
            with urllib.request.urlopen("http://127.0.0.1:%d/healthz" % port, timeout=1) as answer:
                healthy = answer.status == 200
        except Exception:  # noqa: BLE001 - the control waits for the listener
            healthy = False
        if healthy:
            break
        time.sleep(0.05)
    report["healthy"] = healthy
    report["objects"] = (data / "objects").is_dir()
    report["objectsOwner"] = (data / "objects").stat().st_uid == __import__("os").getuid()
    try:
        urllib.request.urlopen("http://127.0.0.1:%d/goproxy/unrecorded" % port, timeout=5)
        report["unrecorded"] = "answered"
    except Exception as error:  # noqa: BLE001 - a refusal is the expected outcome
        report["unrecorded"] = getattr(error, "code", type(error).__name__)
finally:
    process.terminate()
    process.wait(timeout=20)
    log.close()
print(json.dumps(report))
PY
)"
  if [[ "${port_report}" == *'"healthy": true'* && "${port_report}" == *'"objects": true'* \
    && "${port_report}" == *'"objectsOwner": true'* ]]; then
    pass "closure handover: the authority creates the object store it writes, owns it, and answers /healthz"
  else
    fail "closure handover: the authority did not come up on an owned run directory: ${port_report:0:300}"
  fi
  if [[ "${port_report}" == *'"unrecorded": 502'* || "${port_report}" == *'"unrecorded": 404'* ]]; then
    pass "closure handover: an unrecorded request is refused by the replaying authority instead of answered"
  else
    fail "closure handover: the replay authority did not refuse an unrecorded request: ${port_report:0:300}"
  fi
fi

chmod 0755 "${run_parent}/mirror" 2>/dev/null || true
rm -rf "${closure_control}"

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

spec = importlib.util.spec_from_file_location("isolated_run", "scripts/contained/isolated_run.py")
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

  # Readiness must be observed the way a gate observes a service.
  #
  # A gate never asks the runtime to resolve a service: it is handed one hosts
  # entry per declared name. Readiness used to ask anyway - a bare name from a
  # container on the internal network - and a hosted run answered that
  # differently from the machine the path was built on, so that run refused
  # its first command with "service-not-ready" while the same run passed locally.
  # The control reproduces exactly that shape: a service container that is running
  # and listening, under a name the runtime resolver does not answer.
  readiness_name="tt-control-readiness-$$"
  readiness_host="evidence-mirror"
  docker run -d --name "${readiness_name}" --network "${internal_net}" \
    --entrypoint python3 "${control_image}" \
    -c 'import http.server,socketserver
socketserver.TCPServer.allow_reuse_address = True
socketserver.TCPServer(("0.0.0.0", 8731), http.server.SimpleHTTPRequestHandler).serve_forever()' \
    >/dev/null
  # The control is about *how* readiness is observed, not about whether a container
  # needs a moment to bind its socket: `docker run -d` returns as soon as the
  # process is created, so the port is waited for here, from inside the container,
  # exactly as the runner's own readiness loop would. Without this the assertion was
  # a race - it passed or failed on how fast the interpreter started - and a control
  # that reports a topology failure for a timing reason is worse than no control.
  for _ in $(seq 1 200); do
    if docker exec "${readiness_name}" python3 -c \
      'import socket; socket.create_connection(("127.0.0.1", 8731), timeout=1).close()' >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done
  readiness_report="$(python3 - "${internal_net}" "${readiness_name}" "${readiness_host}" "${control_image}" <<'PY'
import json
import subprocess
import sys

network, container, host, image = sys.argv[1:5]
sys.path.insert(0, "scripts/contained")
import isolated_run as module

# This class is a control, not a proof: it exercises the runner's topology on
# whatever runtime this host has. It therefore binds the runner to the host's own
# architecture instead of the arm64 the tracked proof profiles declare -- on an
# amd64 runner the arm64 requirement is unsatisfiable by construction, and the
# class would be lost rather than proven. The producing path states nothing and
# stays bound to the declaration, so a host that cannot serve it is refused.
module.container_profile(module.docker_profile.host_architecture())

report = {"host": host}
try:
    policy = module.load_policy()
    address = module.service_address(container, network)
    report["address"] = address
    argv = module.readiness_probe_argv(policy, host, address, 8731, network, image)
    report["pin"] = argv[argv.index("--add-host") + 1]
    report["dns"] = argv[argv.index("--dns") + 1] if "--dns" in argv else ""
    pinned = subprocess.run(
        argv,
        capture_output=True,
        text=True,
        check=False,
        timeout=120,
        env=module.container_environment(),
    )
    report["pinnedExit"] = pinned.returncode
    report["pinnedError"] = (pinned.stderr or "").strip()[-200:]
    bare = subprocess.run(
        [
            "docker",
            "run",
            "--rm",
            "--network",
            network,
            "--entrypoint",
            "python3",
            image,
            "-c",
            "import socket,sys;"
            "socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=2).close()",
            host,
            "8731",
        ],
        capture_output=True,
        text=True,
        check=False,
        timeout=120,
    )
    report["bareExit"] = bare.returncode
    report["bareError"] = (bare.stderr or "").strip()[-200:]
except Exception as error:  # noqa: BLE001 - the control reports what it saw
    report["error"] = "%s: %s" % (type(error).__name__, error)
print(json.dumps(report))
PY
)" || readiness_report=""
  docker rm -f "${readiness_name}" >/dev/null 2>&1 || true

  readiness_field() { # readiness_field <key>
    python3 - "${readiness_report}" "$1" <<'PY'
import json
import sys

try:
    document = json.loads(sys.argv[1])
except ValueError:
    print("")
    raise SystemExit(0)
value = document.get(sys.argv[2], "")
print(value if not isinstance(value, (dict, list)) else json.dumps(value))
PY
  }

  if [[ "$(readiness_field bareExit)" != "0" ]]; then
    pass "runtime: readiness by bare name fails here, which is the shape the hosted producer refused"
  else
    fail "runtime: a bare-name readiness probe succeeded, so the reproduction is vacuous"
  fi
  if [[ "$(readiness_field pinnedExit)" == "0" ]] \
    && [[ "$(readiness_field pin)" == "${readiness_host}:"* ]] \
    && [[ -n "$(readiness_field dns)" ]]; then
    pass "runtime: readiness passes through the hosts entry the gate receives, at the address read back from the runtime"
  else
    fail "runtime: readiness did not pass through the gate pin ($(readiness_field pinnedExit)): $(readiness_field pinnedError)"
  fi

  # A service that starts and then stops has to be refused as exited, with what it
  # said. `docker inspect` exits 0 for an exited container, so reading only its
  # status reported a crash as "not ready yet" and spent the whole timeout before
  # saying so - which is how the producer's first refusal was misread as a slow
  # service rather than a dead one.
  exited_name="tt-control-exited-$$"
  docker run -d --name "${exited_name}" --network "${internal_net}" \
    --entrypoint python3 "${control_image}" \
    -c 'import sys;sys.stderr.write("the authority refused to serve this run\n");sys.exit(3)' \
    >/dev/null
  sleep 2
  exited_report="$(python3 - "${internal_net}" "${exited_name}" "${control_image}" <<'PY'
import json
import sys
import time

network, container, image = sys.argv[1:4]
sys.path.insert(0, "scripts/contained")
import isolated_run as module

# This class is a control, not a proof: it exercises the runner's topology on
# whatever runtime this host has. It therefore binds the runner to the host's own
# architecture instead of the arm64 the tracked proof profiles declare -- on an
# amd64 runner the arm64 requirement is unsatisfiable by construction, and the
# class would be lost rather than proven. The producing path states nothing and
# stays bound to the declaration, so a host that cannot serve it is refused.
module.container_profile(module.docker_profile.host_architecture())

report = {}
started = time.time()
try:
    module.wait_for_service(
        container, "evidence-mirror", "127.0.0.1", 8731, network, image, module.load_policy()
    )
    report["outcome"] = "accepted"
except module.Refusal as error:
    report["outcome"] = error.reason
    report["detail"] = error.detail
except Exception as error:  # noqa: BLE001 - the control reports what it saw
    report["outcome"] = type(error).__name__
    report["detail"] = str(error)
report["seconds"] = round(time.time() - started, 1)
print(json.dumps(report))
PY
)" || exited_report=""
  docker rm -f "${exited_name}" >/dev/null 2>&1 || true

  exited_field() { # exited_field <key>
    python3 - "${exited_report}" "$1" <<'PY'
import json
import sys

try:
    document = json.loads(sys.argv[1])
except ValueError:
    print("")
    raise SystemExit(0)
value = document.get(sys.argv[2], "")
print(value if not isinstance(value, (dict, list)) else json.dumps(value))
PY
  }

  if [[ "$(exited_field outcome)" == "service-exited" ]] \
    && [[ "$(exited_field detail)" == *"the authority refused to serve this run"* ]]; then
    pass "runtime: a service that exits is refused as service-exited with its own log, not as a timeout"
  else
    fail "runtime: an exited service was reported as $(exited_field outcome) after $(exited_field seconds)s: $(exited_field detail)"
  fi
fi

# The request line is written by the authority, not by a URL client.
#
# The implementation this change replaces forwarded the client's remainder to
# `HTTPConnection.request(method, path)`, so the request target travelled as the
# client spelled it: a traversal, an escaped separator, a backslash and an
# absolute URL all reached the origin unchanged, and anything between this
# authority and the origin was free to read one of them as an address. The
# remainder is now decomposed into segments, each decoded once and re-encoded
# against a fixed safe set, and a spelling that cannot be a path on the declared
# origin is refused by name.
#
# Both behaviours are evaluated below on the same remainders. The previous
# implementation is kept verbatim as a control fixture, so this asserts what
# changed rather than restating the new behaviour in isolation: a fixture that
# accepted a hostile remainder and a production path that refuses it are the same
# table, and the ordinary stay-unchanged cases sit beside them so the refusal is
# not widened into "refuse everything".
# ---------------------------------------------------------------------------
remainder_report="$(python3 - <<'PY'
import importlib.util
import json
import sys
import urllib.parse

spec = importlib.util.spec_from_file_location("mirror_server", "scripts/evidence/mirror/server.py")
module = importlib.util.module_from_spec(spec)
sys.modules["mirror_server"] = module
spec.loader.exec_module(module)


def previous_request_path(rest: str) -> str:
    """The implementation this change replaced, kept verbatim as a fixture."""
    if rest.startswith("/") or any(character in rest for character in ("\r", "\n", "\0")):
        raise ValueError("request-address")
    parsed = urllib.parse.urlsplit("/" + rest)
    if parsed.scheme or parsed.netloc:
        raise ValueError("request-address")
    return parsed.path + ("?" + parsed.query if parsed.query else "")


def refusal(function, rest):
    try:
        return {"target": function(rest)}
    except Exception as error:  # noqa: BLE001 - the reason is what is compared
        reason = str(error)
        if reason.startswith("request-address"):
            return {"refused": "request-address"}
        return {"refused": reason.split(":", 1)[0]}


table = {
    "traversal": "..%2F..%2Fetc/passwd",
    "escapedBackslash": "back%5Cslash",
    "backslash": "back\\slash",
    "absoluteUrl": "https://elsewhere.test/stolen",
    "protocolRelative": "//elsewhere.test/stolen",
    "escapedSeparator": "@scope%2fname",
    "ordinary": "packages/aa/bb/example-1.0-py3-none-any.whl",
    "query": "simple/example/?sha256=deadbeef&x=1",
}
report = {}
for name, rest in table.items():
    report[name] = {"rest": rest, "previous": refusal(previous_request_path, rest), "current": refusal(module.request_path, rest)}
print(json.dumps(report))
PY
)"

remainder_field() { # remainder_field <remainder> <previous|current> <target|refused>
  python3 - "${remainder_report}" "$1" "$2" "$3" <<'PY'
import json
import sys

try:
    document = json.loads(sys.argv[1])
except ValueError:
    print("")
    raise SystemExit(0)
value = (document.get(sys.argv[2]) or {}).get(sys.argv[3]) or {}
print(value.get(sys.argv[4], ""))
PY
}

# The failing-first evidence: each of these was accepted by the previous
# implementation as a request target and is now refused by name.
if [[ "$(remainder_field traversal previous target)" == "/..%2F..%2Fetc/passwd" ]] \
  && [[ "$(remainder_field traversal previous refused)" == "" ]] \
  && [[ "$(remainder_field traversal current refused)" == "request-address" ]]; then
  pass "a traversal spelled in escapes was forwarded before and is refused by name now"
else
  fail "the traversal control did not separate the two behaviours ($(remainder_field traversal previous target) / $(remainder_field traversal current refused))"
fi
if [[ "$(remainder_field escapedBackslash previous target)" == "/back%5Cslash" ]] \
  && [[ "$(remainder_field escapedBackslash current refused)" == "request-address" ]]; then
  pass "an escaped backslash was forwarded before and is refused by name now"
else
  fail "the escaped-backslash control did not separate the two behaviours ($(remainder_field escapedBackslash previous target) / $(remainder_field escapedBackslash current refused))"
fi
if [[ "$(remainder_field backslash previous target)" == '/back\slash' ]] \
  && [[ "$(remainder_field backslash current refused)" == "request-address" ]]; then
  pass "a literal backslash was forwarded before and is refused by name now"
else
  fail "the backslash control did not separate the two behaviours ($(remainder_field backslash previous target) / $(remainder_field backslash current refused))"
fi
if [[ "$(remainder_field absoluteUrl previous target)" == "/https://elsewhere.test/stolen" ]] \
  && [[ "$(remainder_field absoluteUrl current refused)" == "request-address" ]]; then
  pass "an absolute URL in the remainder was forwarded before and is refused by name now"
else
  fail "the absolute-URL control did not separate the two behaviours ($(remainder_field absoluteUrl previous target) / $(remainder_field absoluteUrl current refused))"
fi
if [[ "$(remainder_field protocolRelative previous refused)" == "request-address" ]] \
  && [[ "$(remainder_field protocolRelative current refused)" == "request-address" ]]; then
  pass "a protocol-relative remainder is refused by both implementations, and stays refused"
else
  fail "the protocol-relative remainder changed meaning ($(remainder_field protocolRelative current refused))"
fi

# The other direction: the canonicalisation must not narrow a real request. An
# ordinary remainder, a query and the escaped separator a registry really uses all
# survive, and the escaped separator survives as exactly one separator.
if [[ "$(remainder_field ordinary current target)" == "/packages/aa/bb/example-1.0-py3-none-any.whl" ]] \
  && [[ "$(remainder_field ordinary current target)" == "$(remainder_field ordinary previous target)" ]]; then
  pass "an ordinary remainder is unchanged by the canonicalisation"
else
  fail "an ordinary remainder was rewritten ($(remainder_field ordinary current target))"
fi
if [[ "$(remainder_field query current target)" == "/simple/example/?sha256=deadbeef&x=1" ]]; then
  pass "an ordinary query survives the canonicalisation unchanged"
else
  fail "an ordinary query was rewritten ($(remainder_field query current target))"
fi
if [[ "$(remainder_field escapedSeparator current target)" == "/@scope%2Fname" ]]; then
  pass "an escaped separator a registry uses survives as one separator, re-encoded by the authority"
else
  fail "an escaped separator a registry uses was not preserved ($(remainder_field escapedSeparator current target))"
fi

# ---------------------------------------------------------------------------

if [[ "${failures}" -ne 0 ]]; then
  printf 'RESULT FAIL: %d of %d contained-collection control(s) failed\n' "${failures}" "${cases}"
  exit 1
fi
printf 'RESULT PASS: %d contained-collection control(s); the execute phase is internal-only, the closure must be pinned, a hostile credential and a reachable egress are both refused\n' "${cases}"
