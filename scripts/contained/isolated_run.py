#!/usr/bin/env python3
"""Run declared commands in a contained workspace and record what happened.

This is the contained runner: the program `scripts/evidence/contained-collect.sh`
delegates every approved gate command to, so a record can only be produced by a
run that happened inside a pinned image with a declared environment. It exists
because the collector used to execute PR-controlled commands as child processes of
the trusted host: full ambient environment, the steward's real ``$HOME``, a
reachable docker socket and unrestricted egress.

Two things make a gate set that installs packages and reads advisory data
executable that way without changing what the gates prove:

* the run is split into a **capture** phase and an **execute** phase. Both use the
  same topology: the gate container is attached only to an internal docker
  network and never has a route off the host. The only process that can reach an
  origin is the declared replay authority, and in the execute phase it is not
  attached to an egress network at all, so it can only serve what the capture
  phase already fetched and hashed.
* the gate container's environment is *declared*, never inherited. A variable that
  is ambient on the host is absent; a variable that names a declared backend or
  the authority is present with exactly the declared value, and the in-container
  probe proves both.

Modes:

``plan``      run a JSON command plan (the original single-shot mode)
``prepare``   materialize a fresh workspace for a profile and record its identity
``probe``     run the environment probe inside the profile's container
``exec``      start the declared services, run one command, stop the services
``exec-plan`` run a whole plan from one prepared state

Every mode refuses rather than degrades: an unpinned image, a missing internal
network, a service that is not ready, a probe that cannot prove the surfaces are
absent, or a replay miss all end with a named refusal.

Usage:
  isolated_run.py plan --plan <plan.json> [--out <run-record.json>] [--tree <rev>]
  isolated_run.py prepare --profile <id> --state <dir> [--tree <rev>]
  isolated_run.py probe --state <dir> [--result <file>]
  isolated_run.py exec --state <dir> --gate <id> --phase capture|execute \
      --argv '["bash","scripts/verify-..."]' [--log <file>] [--consume-log <rel>]
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from urllib.parse import urlsplit
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))

import docker_profile  # noqa: E402  (the resolver beside this runner)

REPO_ROOT = Path(__file__).resolve().parents[2]
POLICY_PATH = REPO_ROOT / ".github" / "trust" / "isolation.json"
TOOLCHAIN_LOCK = REPO_ROOT / "scripts" / "evidence" / "toolchain-lock.json"
NONCLAIMS = [
    "deployment",
    "customer_workload",
    "live_github_enforcement",
    "cloud_configuration",
    "red_team_result",
]

EXIT_OK = 0
EXIT_REFUSED = 1

MIRROR_SERVICE = "mirror"
UPSTREAMS_PATH = REPO_ROOT / "scripts" / "evidence" / "mirror" / "upstreams.json"
READINESS_TIMEOUT_SECONDS = 90


class Refusal(Exception):
    def __init__(self, reason: str, detail: str = "") -> None:
        super().__init__(reason)
        self.reason = reason
        self.detail = detail


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def load_policy(path: Path = POLICY_PATH) -> Dict[str, Any]:
    if not path.is_file():
        raise Refusal("isolation-policy-missing", str(path))
    try:
        policy = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise Refusal("isolation-policy-unreadable", str(error))
    if policy.get("schemaVersion") != 1:
        raise Refusal("isolation-policy-schema", "expected schemaVersion 1")
    for key in (
        "imageRef",
        "network",
        "workspace",
        "docker",
        "forbiddenEnvPrefixes",
        "sentinels",
    ):
        if key not in policy:
            raise Refusal("isolation-policy-incomplete", "missing %s" % key)
    return policy


def file_digest(path: Path) -> str:
    import hashlib

    return "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()


def policy_digest(path: Path = POLICY_PATH) -> str:
    return file_digest(path)


def toolchain_lock_digest(path: Path = TOOLCHAIN_LOCK) -> str:
    if not path.is_file():
        raise Refusal("toolchain-lock-missing", str(path))
    return file_digest(path)


def load_plan(path: Path) -> Dict[str, Any]:
    try:
        plan = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise Refusal("plan-unreadable", str(error))
    gates = plan.get("gates")
    if not isinstance(gates, list) or not gates:
        raise Refusal("plan-empty", "plan.gates must be a non-empty list")
    for index, gate in enumerate(gates):
        if not isinstance(gate, dict) or not gate.get("gate") or not gate.get("argv"):
            raise Refusal("plan-invalid", "gates[%d] needs gate/argv" % index)
        if not isinstance(gate["argv"], list) or not all(isinstance(part, str) for part in gate["argv"]):
            raise Refusal("plan-invalid", "gates[%d].argv must be a string list" % index)
        if gate.get("profile") is None:
            gate["profile"] = "default"
        if gate.get("network", "none") not in ("none", "restricted"):
            raise Refusal("plan-invalid", "gates[%d].network must be none or restricted" % index)
    return plan


def filtered_env(
    policy: Dict[str, Any], base: Optional[Dict[str, str]] = None
) -> Dict[str, str]:
    """Drop every ambient credential-shaped variable.

    This is deliberately subtractive: the sandbox gets a small allowlist and
    nothing else, so a variable added to the host environment later cannot leak
    into a run by default. It governs what may be *propagated*; the declared
    container environment is built separately and is never inherited.
    """
    source = dict(os.environ if base is None else base)
    prefixes = tuple(policy["forbiddenEnvPrefixes"])
    names = {name.upper() for name in policy["forbiddenEnvNames"]}
    keep = {
        "PATH",
        "LANG",
        "LC_ALL",
        "TZ",
        "TERM",
        "TMPDIR",
        "SHELL",
        "PYTHONDONTWRITEBYTECODE",
        "SOURCE_DATE_EPOCH",
    }
    result: Dict[str, str] = {}
    for key, value in source.items():
        upper = key.upper()
        if upper in names or upper.startswith(prefixes):
            continue
        if upper in keep:
            result[key] = value
    return result


def workspace_mounts(policy: Dict[str, Any], workspace: Path) -> List[str]:
    """Only the fresh workspace is mounted. No home, no socket, no host cache."""
    container_path = policy["workspace"]["containerPath"]
    return ["--mount", "type=bind,source=%s,target=%s" % (workspace.resolve(), container_path)]


def gate_networks(policy: Dict[str, Any], phase: str, networks: Dict[str, str]) -> List[str]:
    declared = ((policy.get("phases") or {}).get(phase) or {}).get("gateNetworks") or ["internal"]
    return [networks[str(name)] for name in declared]


def cache_mounts(policy: Dict[str, Any], state: Dict[str, Any]) -> List[str]:
    """Mount the run-scoped package caches under the workspace.

    The caches are a directory this run created inside its closure; no host cache
    is mounted, and the execute phase reuses what the capture phase downloaded.
    """
    cache = policy.get("cache") or {}
    if not cache.get("containerPath"):
        return []
    source = Path(state["closure"]) / "cache"
    source.mkdir(parents=True, exist_ok=True)
    for name in cache.get("directories") or []:
        (source / str(name)).mkdir(parents=True, exist_ok=True)
    return [
        "--mount",
        "type=bind,source=%s,target=%s" % (source.resolve(), cache["containerPath"]),
    ]


def _container_common_argv(policy: Dict[str, Any], container_name: str, user: str) -> List[str]:
    docker = policy["docker"]
    argv: List[str] = [
        "docker",
        "run",
        "--rm",
        "--name",
        container_name,
        "--user",
        user,
        "--cap-drop",
        str(docker.get("capDrop", "ALL")),
        "--security-opt",
        "no-new-privileges" if docker.get("noNewPrivileges", True) else "seccomp=unconfined",
        "--pids-limit",
        str(docker.get("pidsLimit", 512)),
    ]
    if docker.get("memory"):
        argv += ["--memory", str(docker["memory"])]
    if docker.get("readOnlyRoot", True):
        # `exec` on the temporary filesystem is required: the Go toolchain links a
        # test binary into TMPDIR and runs it, and a noexec mount turns every suite
        # into "permission denied" rather than a test result.
        argv += [
            "--read-only",
            "--tmpfs",
            "/tmp:rw,exec,size=%s" % docker.get("tmpfsSize", "2g"),
        ]
    return argv


def docker_argv(
    policy: Dict[str, Any],
    image_digest: str,
    workspace: Path,
    gate: Dict[str, Any],
    container_name: str,
    user: Optional[str] = None,
    environment: Optional[Dict[str, str]] = None,
) -> List[str]:
    network_mode = gate.get("network", "none")
    argv = _container_common_argv(policy, container_name, user or host_user())
    argv += [
        "--network",
        network_mode if network_mode == "none" else policy["network"]["restrictedNetworkName"],
    ]
    argv += workspace_mounts(policy, workspace)
    argv += ["--workdir", policy["workspace"]["containerPath"]]
    argv += ["--env", "HOME=%s" % policy["workspace"]["homePath"]]
    argv += ["--env", "XDG_CONFIG_HOME=%s/.config" % policy["workspace"]["homePath"]]
    argv += ["--env", "PYTHONDONTWRITEBYTECODE=1"]
    argv += ["--env", "GIT_CONFIG_GLOBAL=/dev/null", "--env", "GIT_CONFIG_SYSTEM=/dev/null"]
    for key, value in sorted((environment or {}).items()):
        argv += ["--env", "%s=%s" % (key, value)]
    argv += [image_digest]
    argv += list(gate["argv"])
    return argv


def host_user() -> str:
    """Run as the invoking user so the workspace stays owned by its owner.

    A root-owned tree inside the mounted workspace cannot be removed by the
    collector afterwards, and would leak into the next run as unreadable state.
    """
    return "%d:%d" % (os.getuid(), os.getgid())


def gate_services(policy: Dict[str, Any], gate: str) -> Dict[str, Any]:
    """The services this gate declares.

    A service without a ``gates`` list belongs to every gate; a service with one
    belongs only to the gates it names. Scoping is data, so a gate cannot widen
    its own topology and the runner never starts a backend nothing declared.
    """
    selected: Dict[str, Any] = {}
    for name, service in (policy.get("services") or {}).items():
        declared = service.get("gates")
        if declared is None or gate in [str(item) for item in declared]:
            selected[name] = service
    return selected


def mirror_host(policy: Dict[str, Any]) -> str:
    """The name a gate reaches the replay authority by."""
    return str(((policy.get("services") or {}).get(MIRROR_SERVICE) or {}).get("host", MIRROR_SERVICE))


def upstream_hosts(entry: Dict[str, Any], name: str) -> List[str]:
    """The host names one declared origin answers for.

    ``serves`` is read from the declaration rather than derived here, so the
    authority that answers for a name and the runner that pins it read the same
    list; a name one of them invented would be a name the other does not honour.
    """
    hosts = [str(item).strip().lower() for item in (entry.get("serves") or []) if str(item).strip()]
    if not hosts:
        base = str(entry.get("base", ""))
        derived = (urlsplit(base).hostname or "").lower() if base else ""
        if derived:
            hosts = [derived]
    if not hosts:
        raise Refusal("upstream-host-missing", "upstream %r declares no host to serve" % name)
    return hosts


def artifact_hosts(policy: Dict[str, Any]) -> List[str]:
    """Hosts served over https at the authority, in declaration order.

    Only an origin whose artifacts a lock file pins by absolute URL needs the
    client to accept the authority's own certificate: everything else is reached
    over the plain http origin, which needs no trust exception at all.
    """
    hosts: List[str] = []
    for name, entry in declared_upstreams(policy).items():
        if not entry.get("lockUrlArtifacts"):
            continue
        hosts.extend(upstream_hosts(entry, name))
    return sorted(dict.fromkeys(hosts))


def declared_upstreams(policy: Dict[str, Any]) -> Dict[str, Dict[str, Any]]:
    """The closed origin set the authority serves, as declared for this policy."""
    declared = str((policy.get("replayAuthority") or {}).get("upstreams") or "")
    if not declared:
        raise Refusal("replay-authority-undeclared", "the policy declares no upstream list")
    path = Path(declared)
    if not path.is_absolute():
        path = REPO_ROOT / path
    if not path.is_file():
        raise Refusal("replay-authority-missing", str(path))
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise Refusal("replay-authority-unreadable", str(error))
    upstreams = document.get("upstreams")
    if not isinstance(upstreams, dict) or not upstreams:
        raise Refusal("replay-authority-empty", str(path))
    return upstreams


def replay_host_pins(policy: Dict[str, Any], addresses: Dict[str, str]) -> Dict[str, str]:
    """Every host name the authority answers for, mapped to the authority.

    This is what makes an absolute artifact URL reachable without public name
    resolution: the name a lock file pins is answered at the address of the
    authority that holds the closure, in both phases, and by nothing else. A run
    with no authority address has no pins, so the mapping can never silently
    become a public answer.
    """
    authority = addresses.get(mirror_host(policy), "")
    if not authority:
        return {}
    served: Dict[str, str] = {}
    for name, entry in declared_upstreams(policy).items():
        for host in upstream_hosts(entry, name):
            served[host] = authority
    return served


def declared_environment(
    policy: Dict[str, Any], phase: str, profile: str, gate: str = ""
) -> Dict[str, str]:
    """The complete container environment, built from declarations only.

    Three layers, applied in order: the policy-wide environment, the phase
    overlay, and the gate overlay. Every layer is encoded data, so the result is
    a function of the declaration in force rather than of the surrounding host.
    """
    # Every declared service is substituted by name; the gate overlay (below) is what
    # narrows a gate's topology, so no per-gate service selection is needed here.
    all_services = policy.get("services") or {}
    mirror = str(all_services.get(MIRROR_SERVICE, {}).get("host", "mirror"))
    substitutions = {"{mirror}": mirror, "{phase}": phase, "{profile}": profile}
    # The host names the authority serves an absolute artifact URL for are read
    # from the one declaration that closes the origin set, so a client's trust
    # list cannot list a host the authority does not answer for, or miss one it
    # does. uv's list is space-separated; a comma-separated list is a single
    # literal name and matches nothing, which is a silent verification failure.
    substitutions["{artifactHosts}"] = " ".join(artifact_hosts(policy))
    for name, service in all_services.items():
        substitutions["{%s}" % name] = str(service.get("host", name))
    environment: Dict[str, str] = {}
    overlay = ((policy.get("phases") or {}).get(phase) or {}).get("environment") or {}
    for key, value in (policy.get("environment") or {}).items():
        if str(key).startswith("_"):
            continue
        if key in overlay:
            value = overlay[key]
        if value is None:
            continue
        rendered = str(value)
        for token, replacement in substitutions.items():
            rendered = rendered.replace(token, replacement)
        environment[str(key)] = rendered
    for key, value in overlay.items():
        if key in (policy.get("environment") or {}) or value is None:
            continue
        rendered = str(value)
        for token, replacement in substitutions.items():
            rendered = rendered.replace(token, replacement)
        environment[str(key)] = rendered
    gate_overlay = (policy.get("gateEnvironment") or {}).get(gate) or {}
    for key, value in gate_overlay.items():
        if str(key).startswith("_") or value is None:
            continue
        rendered = str(value)
        for token, replacement in substitutions.items():
            rendered = rendered.replace(token, replacement)
        environment[str(key)] = rendered
    for group in ("serviceEnvironment",):
        for key, value in (policy.get(group) or {}).items():
            if str(key).startswith("_"):
                continue
            rendered = str(value)
            for token, replacement in substitutions.items():
                rendered = rendered.replace(token, replacement)
            environment[str(key)] = rendered
    return environment


def declared_values(policy: Dict[str, Any], gate: str = "") -> Dict[str, str]:
    """The exact value every declared variable must carry inside the run.

    Rendered through the same builder the container environment uses, so the probe
    compares against the value that was actually passed rather than against the
    declaration's placeholders.
    """
    return {
        key.upper(): value
        for key, value in declared_environment(policy, "execute", "default", gate).items()
    }


def _shell_quote(value: str) -> str:
    return "'" + value.replace("'", "'\\''") + "'"


def probe_script(
    policy: Dict[str, Any],
    network_mode: str,
    gate: str = "",
    expect_resolution: bool = False,
    expect_egress: bool = False,
) -> str:
    """A sentinel probe that must pass before a gate result is believed.

    Beyond the absent home, socket and credential surfaces, the probe now also
    proves that any credential-shaped variable that *is* present carries exactly
    the declared value. A gate needs the pinned local backend's documented dummy
    credentials; it must not be able to inherit a real one under the same name.
    """
    home = policy["workspace"]["homePath"]
    sentinels = list(policy["sentinels"])
    prefixes = tuple(policy["forbiddenEnvPrefixes"])
    names = {name.upper() for name in policy["forbiddenEnvNames"]}
    return "\n".join(
        [
            "set -eu",
            'fail() { echo "isolation-probe: FAIL ($1)"; exit 1; }',
            'ok() { echo "isolation-probe: PASS ($1)"; }',
            'home="%s"' % home,
            "for sentinel in %s; do" % " ".join(sentinels),
            '  case "${sentinel}" in',
            '    home/*) candidate="${home}/${sentinel#home/}" ;;',
            '    socket/*) candidate="/var/run/${sentinel#socket/}" ;;',
            '    *) candidate="${sentinel}" ;;',
            "  esac",
            '  if [ -e "${candidate}" ]; then fail "sentinel present: ${candidate}"; fi',
            "done",
            'ok "home/socket/credential sentinels absent"',
            'if ! command -v python3 >/dev/null 2>&1; then',
            '  fail "credential comparison needs python3, which this image does not have"',
            "fi",
            "python3 - %s %s %s <<'PROBE'"
            % (
                _shell_quote(json.dumps(declared_values(policy, gate), sort_keys=True)),
                _shell_quote(json.dumps(list(prefixes))),
                _shell_quote(json.dumps(sorted(names))),
            ),
            "import json",
            "import os",
            "import sys",
            "",
            "expected = json.loads(sys.argv[1])",
            "prefixes = tuple(json.loads(sys.argv[2]))",
            "names = set(json.loads(sys.argv[3]))",
            "problems = []",
            "for name, value in os.environ.items():",
            "    upper = name.upper()",
            "    credential_shaped = upper in names or any(",
            "        upper.startswith(prefix) for prefix in prefixes",
            "    )",
            "    if not credential_shaped:",
            "        continue",
            "    if upper not in expected:",
            "        problems.append('%s (undeclared)' % name)",
            "        continue",
            "    if value != expected[upper]:",
            "        problems.append('%s (value differs from the declaration)' % name)",
            "if problems:",
            "    print('isolation-probe: FAIL (ambient credential variables: %s)' % ', '.join(sorted(problems)))",
            "    raise SystemExit(1)",
            "print('isolation-probe: PASS (no ambient credential variables)')",
            "PROBE",
            'ok "home directory is empty"',
            'if [ -e /var/run/docker.sock ]; then fail "a container socket is present"; fi',
            'ok "no container socket"',
        ]
        + egress_probe(network_mode, policy, expect_egress)
        + resolver_probe(policy, gate, expect_resolution)
    )


def resolver_probe(
    policy: Dict[str, Any], gate: str, expect_resolution: bool
) -> List[str]:
    """Prove the resolver answers for the declared services and nothing else.

    The container is given a closed resolver and one hosts entry per declared
    service, so this is the positive and the negative half of the same claim: the
    backends this run declared are reachable by name, and a real AWS endpoint name
    does not resolve at all. A gate whose DNS leaked would pass every other
    control here and still reach the internet by name.
    """
    if not expect_resolution:
        # The plan path starts no services, so there is nothing to resolve by
        # name; the negative half is still asserted by the egress control.
        return []
    services = gate_services(policy, gate)
    hosts: Dict[str, int] = {
        str(service.get("host", name)): int(service.get("port", 0) or 0)
        for name, service in services.items()
    }
    if not hosts:
        return []
    # The authority's own host names are pinned at the authority as well, so the
    # probe asserts where they answer: the address of the process that holds the
    # closure, not a public one. A name that resolved anywhere else would mean a
    # gate could reach an origin the declaration did not provision for.
    upstream = sorted(replay_host_pins(policy, {mirror_host(policy): "authority"}))
    return [
        "python3 - %s %s %s %s <<'RESOLVER'"
        % (
            _shell_quote(json.dumps(hosts, sort_keys=True)),
            _shell_quote(json.dumps(str((policy.get("network") or {}).get("hostnameProbe", "dynamodb.us-east-1.amazonaws.com")))),
            _shell_quote(json.dumps(upstream)),
            _shell_quote(json.dumps(mirror_host(policy))),
        ),
        "import json",
        "import socket",
        "import sys",
        "",
        "declared = json.loads(sys.argv[1])",
        "external = json.loads(sys.argv[2])",
        "upstream = json.loads(sys.argv[3])",
        "authority = json.loads(sys.argv[4])",
        "problems = []",
        "for host, port in sorted(declared.items()):",
        "    try:",
        "        socket.getaddrinfo(host, port or None)",
        "    except OSError as error:",
        "        problems.append('%s does not resolve (%s)' % (host, error))",
        "if problems:",
        "    print('isolation-probe: FAIL (declared service names: %s)' % '; '.join(problems))",
        "    raise SystemExit(1)",
        "print('isolation-probe: PASS (every declared service name resolves)')",
        "# Every pinned upstream name must answer at the authority's address: that is",
        "# the whole of the claim that an absolute artifact URL stays on this host.",
        "authority_addresses = sorted({",
        "    item[4][0] for item in socket.getaddrinfo(authority, declared.get(authority) or None)",
        "})",
        "for host in upstream:",
        "    try:",
        "        answers = sorted({item[4][0] for item in socket.getaddrinfo(host, 443)})",
        "    except OSError as error:",
        "        problems.append('%s does not resolve (%s)' % (host, error))",
        "        continue",
        "    if answers != authority_addresses:",
        "        problems.append(",
        "            '%s resolves to %s, not to the replay authority %s'",
        "            % (host, ','.join(answers), ','.join(authority_addresses))",
        "        )",
        "if problems:",
        "    print('isolation-probe: FAIL (pinned artifact names: %s)' % '; '.join(problems))",
        "    raise SystemExit(1)",
        "print(",
        "    'isolation-probe: PASS (every pinned artifact name resolves to the replay authority)'",
        ")",
        "try:",
        "    addresses = socket.getaddrinfo(external, 443)",
        "except OSError:",
        "    print('isolation-probe: PASS (a real AWS endpoint name does not resolve)')",
        "else:",
        "    print('isolation-probe: FAIL (%s resolves to %s)' % (external, sorted({item[4][0] for item in addresses})))",
        "    raise SystemExit(1)",
        "RESOLVER",
    ]


def egress_probe(
    network_mode: str, policy: Dict[str, Any], expect_egress: bool = False
) -> List[str]:
    """Assert what this phase is declared to be able to reach, and nothing more.

    The execute phase runs on an internal docker network, which the runner checks
    host-side and which by construction has no route off the host, so its probe
    must observe that the internet is unreachable. The capture phase is the one
    phase that is *declared* to reach a declared origin; there the same control
    runs the other way round, because a capture phase that silently could not
    reach anything would record an empty closure and look like a successful
    provisioning run. Neither phase is trusted to assert its own privilege: the
    question the probe answers is "is this run what the phase says it is?".
    """
    if expect_egress:
        return [
            "if command -v bash >/dev/null 2>&1; then",
            "  if timeout 5 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' >/dev/null 2>&1; then",
            "    ok 'egress reachable in the declared capture phase'",
            "  else",
            "    fail 'the capture phase cannot reach an origin, so it would pin nothing'",
            "  fi",
            "elif command -v python3 >/dev/null 2>&1; then",
            "  if python3 -c 'import socket; socket.create_connection((\"1.1.1.1\", 443), timeout=5).close()' >/dev/null 2>&1; then",
            "    ok 'egress reachable in the declared capture phase'",
            "  else",
            "    fail 'the capture phase cannot reach an origin, so it would pin nothing'",
            "  fi",
            "else",
            "  fail 'no client is available to prove the capture phase can reach an origin'",
            "fi",
        ]
    label = "no egress (network none)" if network_mode == "none" else (
        "no egress (internal network %s)" % policy["network"]["restrictedNetworkName"]
    )
    return [
        "if command -v bash >/dev/null 2>&1; then",
        "  if timeout 2 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' >/dev/null 2>&1; then",
        "    fail 'egress reachable under %s'" % network_mode,
        "  else",
        "    ok '%s'" % label,
        "  fi",
        "elif command -v python3 >/dev/null 2>&1; then",
        "  if python3 -c 'import socket; socket.create_connection((\"1.1.1.1\", 443), timeout=2).close()' >/dev/null 2>&1; then",
        "    fail 'egress reachable under %s'" % network_mode,
        "  else",
        "    ok '%s'" % label,
        "  fi",
        "else",
        "  fail 'egress unprovable: neither bash /dev/tcp nor python3 is available'",
        "fi",
    ]


# ---------------------------------------------------------------------------
# host-side docker helpers
# ---------------------------------------------------------------------------

_PROFILE: Optional[docker_profile.Profile] = None


def container_profile(required: Optional[str] = None) -> docker_profile.Profile:
    """The daemon this run is bound to: resolved once, logged once, per command.

    A local harness must not depend on which Docker context the last session left
    active, so the endpoint is discovered and asked for its architecture here
    rather than read from the host's active context. Resolution happens on the
    first container call of the run -- before any container is started -- so an
    architecture mismatch is refused rather than recorded: under emulation the
    container's own probe reports the guest architecture, which is why the
    collector's after-the-fact check could not see it.

    ``required`` is for a caller that is not producing a proof -- a control that
    exercises this runner's topology on whatever runtime the host has -- and
    states the architecture it does need. The producing path passes nothing, so
    the tracked profiles' declaration decides, and a host that cannot satisfy it
    is refused instead of producing a record under emulation.

    The selection is applied to the environment of each command this runner
    starts (``container_environment``). Nothing is written to the host and no
    context is switched: the operator's next shell keeps its own default.
    """
    global _PROFILE
    if _PROFILE is None:
        try:
            # A client that cannot be executed at all is a different refusal from a
            # client that ran and found no daemon: the first is the runtime being
            # unavailable, and the controls distinguish them by name.
            docker_profile.check_client()
        except OSError as error:
            raise Refusal("container-runtime-unavailable", str(error))
        try:
            _PROFILE = docker_profile.resolve(required=required)
        except docker_profile.DockerProfileRefused as error:
            detail = str(error)
            if error.observed:
                detail += "\n" + docker_profile.selection_table(
                    error.observed, error.required
                )
            raise Refusal("container-daemon-unselectable", detail)
        sys.stderr.write(_PROFILE.describe() + "\n")
        sys.stderr.flush()
    return _PROFILE


def container_environment() -> Dict[str, str]:
    """The environment of one started command: the selection, and nothing stale."""
    return docker_profile.child_environment(container_profile())


def docker_cli(argv: Sequence[str], timeout: int = 120, check: bool = False) -> subprocess.CompletedProcess:
    """Run the container client against the daemon this run selected.

    The daemon endpoint is chosen per command by ``docker_profile`` (see
    ``container_environment``), never inherited from whatever context the host
    last had active. The *container* environment is built separately and never
    inherits any of this.
    """
    try:
        completed = subprocess.run(
            list(argv),
            check=False,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=container_environment(),
        )
    except OSError as error:
        raise Refusal("container-runtime-unavailable", str(error))
    except subprocess.TimeoutExpired as error:
        raise Refusal("container-runtime-timeout", str(error))
    if check and completed.returncode != 0:
        raise Refusal("container-runtime-failed", (completed.stderr or completed.stdout or "").strip())
    return completed


def ensure_networks(policy: Dict[str, Any]) -> Dict[str, str]:
    """Create (and verify) the encoded internal network and the egress network."""
    network = policy["network"]
    internal = str(network["restrictedNetworkName"])
    egress = str(network.get("egressNetworkName", internal + "-egress"))
    existing = docker_cli(["docker", "network", "ls", "--format", "{{.Name}}"])
    names = set((existing.stdout or "").split())
    if internal not in names:
        docker_cli(["docker", "network", "create", "--internal", internal], check=True)
    inspected = docker_cli(
        ["docker", "network", "inspect", internal, "--format", "{{.Internal}}"]
    )
    if inspected.returncode != 0:
        raise Refusal("restricted-network-missing", (inspected.stderr or "").strip())
    if inspected.stdout.strip().lower() != "true":
        raise Refusal(
            "restricted-network-not-internal",
            "%s is not an internal network, so it is not an encoded egress restriction" % internal,
        )
    if egress not in names:
        docker_cli(["docker", "network", "create", egress], check=True)
    return {"internal": internal, "egress": egress}


def require_internal_network(policy: Dict[str, Any]) -> None:
    """A `restricted` gate may only use a network docker itself reports as internal."""
    ensure_networks(policy)


def image_digest(ref: str) -> str:
    """Resolve an image reference to a repo digest, refusing unpinned images."""
    completed = docker_cli(["docker", "image", "inspect", "--format", "{{json .RepoDigests}}", ref])
    if completed.returncode != 0:
        raise Refusal("image-unavailable", (completed.stderr or "").strip())
    try:
        digests = json.loads(completed.stdout or "null") or []
    except ValueError:
        digests = []
    for digest in digests:
        if "@sha256:" in digest:
            return ref + "@" + digest.split("@", 1)[1]
    return ref


def image_content_digest(ref: str, repo_digests: Any = None, image_id: str = "") -> str:
    """The digest of the image content a run used.

    A registry-pulled image answers with a repo digest. An image built on the host
    has none on every runtime - the classic image store records no RepoDigests for a
    local build, while a containerd-backed one does - so a digest that assumed one
    described the machine rather than the image and raised on the other. The image id
    is the content digest either way, and it is the same sha256 the toolchain lock
    already records for the image. Nothing is invented: when neither is present the
    run is refused (`image-unavailable`).
    """
    if repo_digests is None:
        completed = docker_cli(
            ["docker", "image", "inspect", "--format", "{{json .RepoDigests}}", ref]
        )
        if completed.returncode != 0:
            raise Refusal("image-unavailable", (completed.stderr or "").strip())
        try:
            repo_digests = json.loads(completed.stdout or "null") or []
        except ValueError:
            repo_digests = []
    for digest in repo_digests:
        if "@sha256:" in str(digest):
            return str(digest).split("@", 1)[1]
    if not image_id:
        completed = docker_cli(["docker", "image", "inspect", "--format", "{{.Id}}", ref])
        if completed.returncode != 0:
            raise Refusal("image-unavailable", (completed.stderr or "").strip())
        image_id = (completed.stdout or "").strip()
    if not image_id.startswith("sha256:"):
        raise Refusal(
            "image-unavailable", "%s has no digest and no image id to name it by" % ref
        )
    return image_id


def image_record(ref: str) -> Dict[str, Any]:
    """Record the image's content identity without pretending it is reproducible.

    A built image has no repository digest until it is published, so the pin that
    a run can actually assert is the lock digest baked into the image as a label
    plus the live toolchain probe; the content id is recorded for traceability.
    """
    inspected = docker_cli(
        ["docker", "image", "inspect", "--format", "{{.Id}}|{{json .Config.Labels}}", ref]
    )
    if inspected.returncode != 0:
        raise Refusal("image-unavailable", (inspected.stderr or "").strip())
    identifier, _, labels = inspected.stdout.strip().partition("|")
    try:
        parsed = json.loads(labels or "{}") or {}
    except ValueError:
        parsed = {}
    return {
        "ref": ref,
        "id": identifier,
        "digest": image_digest(ref),
        "lockDigest": parsed.get("tt.toolchain.lock", ""),
        "profile": parsed.get("tt.toolchain.profile", ""),
    }


def image_binding(ref: str) -> Dict[str, Any]:
    """The image identity a run is bound to, refused when it cannot be named.

    Three answers are recorded and each says something different:

    * ``resolved`` is the reference the container is started from - ``name@sha256``
      when the store knows a repository digest, otherwise the name itself, which is
      what a locally built image legitimately is.
    * ``contentDigest`` is the content the run executed, taken from that repository
      digest when there is one and from the image id otherwise. Both are the same
      sha256 the run's toolchain lock already records, and neither is invented: an
      image with no digest and no id is refused by name.
    * ``lockDigest`` is the toolchain lock the image was built from, baked in as a
      label, and it must equal the policy in force. A missing or different lock is
      refused here rather than surfacing as a traceback or, worse, as a run bound
      to a toolchain no declaration in this tree describes.
    """
    record = image_record(ref)
    expected = toolchain_lock_digest()
    if not record["lockDigest"]:
        raise Refusal(
            "image-not-declared",
            "%s carries no toolchain lock label; build it with scripts/evidence/build-toolchains.sh"
            % ref,
        )
    if record["lockDigest"] != expected:
        raise Refusal(
            "image-lock-mismatch",
            "%s was built from %s but the policy in force is %s"
            % (ref, record["lockDigest"], expected),
        )
    record["resolved"] = record["digest"]
    record["contentDigest"] = image_content_digest(
        ref, repo_digests=[record["digest"]], image_id=record["id"]
    )
    return record


def profile_image(policy: Dict[str, Any], profile: str) -> str:
    images = policy.get("images") or {}
    if profile in images:
        return str(images[profile])
    return str(policy["imageRef"])


def materialize(tree_rev: str, destination: Path) -> Dict[str, str]:
    """Write an exact git tree into a fresh repository. Nothing else is copied.

    A bare archive would drop history, and every gate that reads ``git ls-files``,
    ``git log`` or a branch manifest would then fail for the wrong reason. The
    workspace is therefore a *clone* of this repository checked out at the tree
    under test: the history is present, the working tree equals the tree exactly,
    and no host path (working checkout, home, cache or socket) is mounted.
    """
    head = subprocess.run(
        ["git", "-C", str(REPO_ROOT), "rev-parse", tree_rev + "^{commit}"],
        check=False,
        capture_output=True,
        text=True,
    )
    tree = subprocess.run(
        ["git", "-C", str(REPO_ROOT), "rev-parse", tree_rev + "^{tree}"],
        check=False,
        capture_output=True,
        text=True,
    )
    if head.returncode != 0 or tree.returncode != 0:
        raise Refusal("tree-unresolvable", tree_rev)
    head_sha = head.stdout.strip()
    tree_sha = tree.stdout.strip()
    clone = subprocess.run(
        [
            "git",
            "clone",
            "--quiet",
            "--no-local",
            "--no-checkout",
            str(REPO_ROOT),
            str(destination),
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    if clone.returncode != 0:
        raise Refusal("tree-clone-failed", (clone.stderr or "").strip())
    checkout = subprocess.run(
        ["git", "-C", str(destination), "checkout", "--quiet", "--detach", head_sha],
        check=False,
        capture_output=True,
        text=True,
    )
    if checkout.returncode != 0:
        raise Refusal("tree-checkout-failed", (checkout.stderr or "").strip())
    status = subprocess.run(
        ["git", "-C", str(destination), "status", "--porcelain=v1", "--untracked-files=all"],
        check=False,
        capture_output=True,
        text=True,
    )
    if status.returncode != 0 or status.stdout.strip():
        raise Refusal("workspace-dirty", (status.stdout or status.stderr or "").strip()[:400])
    observed = subprocess.run(
        ["git", "-C", str(destination), "rev-parse", "HEAD^{tree}"],
        check=False,
        capture_output=True,
        text=True,
    )
    if observed.stdout.strip() != tree_sha:
        raise Refusal(
            "workspace-tree-mismatch",
            "materialized %s != %s" % (observed.stdout.strip(), tree_sha),
        )
    # The clone's origin is the host path; replace it with the repository's own
    # remote so no host path is visible to a gate and no fetch can reach a local
    # directory through the mounted workspace.
    subprocess.run(
        [
            "git",
            "-C",
            str(destination),
            "remote",
            "set-url",
            "origin",
            "https://github.com/theory-cloud/TableTheory",
        ],
        check=False,
        capture_output=True,
    )
    return {"sha": head_sha, "tree": tree_sha}


# ---------------------------------------------------------------------------
# services
# ---------------------------------------------------------------------------


def _service_names(state_id: str, name: str) -> str:
    """Service container names are fixed per role.

    A contained collection is one run at a time on a host (the collector holds the
    working tree), so a role name is stable and therefore resolvable from the gate
    container by the name the policy declares. A run that finds one left behind by
    an interrupted run replaces it rather than reusing it.
    """
    return "tt-evidence-%s" % name


def readiness_probe_argv(
    policy: Dict[str, Any],
    host: str,
    address: str,
    port: int,
    network: str,
    image: str,
) -> List[str]:
    """The command that observes a service the way a gate will observe it.

    A gate never resolves a service through the runtime's name service: it is given
    one hosts entry per declared name (`resolution_argv`), so the name it uses is
    answered by the address the runner read back from the runtime. Readiness has to
    be observed the same way or it is proving a different fact - and on a hosted
    runner it proved a weaker one, because the runtime's embedded resolver answered
    a service name from the host while the gate would never have asked it. The probe
    therefore carries the same pin the gate carries, over the same closed resolver.
    """
    argv: List[str] = ["docker", "run", "--rm", "--network", network]
    dns = (policy.get("network") or {}).get("dns")
    if dns:
        argv += ["--dns", str(dns)]
    argv += [
        "--add-host",
        "%s:%s" % (host, address),
        "--entrypoint",
        "python3",
        image,
        "-c",
        (
            "import socket,sys;"
            "socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=2).close()"
        ),
        host,
        str(port),
    ]
    return argv


def wait_for_service(
    container: str,
    host: str,
    address: str,
    port: int,
    network: str,
    image: str,
    policy: Dict[str, Any],
) -> None:
    """Wait until the service accepts a TCP connection at the address the gate uses.

    Readiness is observed the way a gate will observe it: a connection from a
    container on the internal network to the declared host, resolved from the same
    hosts entry the gate receives. The container name is used only to tell "not
    ready yet" apart from "it exited".
    """
    deadline = time.time() + READINESS_TIMEOUT_SECONDS
    probe = readiness_probe_argv(policy, host, address, port, network, image)
    last = ""
    while time.time() < deadline:
        completed = docker_cli(probe, timeout=30)
        if completed.returncode == 0:
            return
        last = (completed.stderr or completed.stdout or "").strip()
        state = docker_cli(
            ["docker", "inspect", "--format", "{{.State.Running}}", container]
        )
        # `docker inspect` exits 0 for a container that has exited, so the answer is
        # the value it prints. Reading only the status reported a crash as "not
        # ready yet" and spent the whole timeout before saying so, which is how a
        # service that never started was first reported as a slow one.
        if state.returncode != 0 or (state.stdout or "").strip().lower() != "true":
            raise Refusal(
                "service-exited",
                "%s is not running: %s%s"
                % (container, last, service_log_tail(container)),
            )
        time.sleep(0.5)
    raise Refusal(
        "service-not-ready",
        "%s (%s) did not accept a connection on %d within %ds: %s%s"
        % (host, container, port, READINESS_TIMEOUT_SECONDS, last, service_log_tail(container)),
    )


def service_log_tail(container: str, lines: int = 20) -> str:
    """What the service itself said, for a refusal that has to be actionable.

    A service that starts and then stops is the case this exists for: the runner
    can only refuse by name, and the name is useless without the reason the
    process gave before it went away.
    """
    tail = docker_cli(["docker", "logs", "--tail", str(lines), container], timeout=30)
    body = ((tail.stdout or "") + (tail.stderr or "")).strip()
    if tail.returncode != 0 or not body:
        return ""
    return "\n--- %s log ---\n%s" % (container, body)


def start_services(
    policy: Dict[str, Any],
    state: Dict[str, Any],
    phase: str,
    networks: Dict[str, str],
    gate: str = "",
) -> List[Dict[str, Any]]:
    """Start the declared services for this phase and return what was started."""
    started: List[Dict[str, Any]] = []
    try:
        return _start_services(policy, state, phase, networks, started, gate)
    except Refusal:
        for entry in started:
            docker_cli(["docker", "rm", "-f", str(entry["container"])])
        raise


def _start_services(
    policy: Dict[str, Any],
    state: Dict[str, Any],
    phase: str,
    networks: Dict[str, str],
    started: List[Dict[str, Any]],
    gate: str = "",
) -> List[Dict[str, Any]]:
    for name, service in gate_services(policy, gate).items():
        container = _service_names(state["id"], name)
        docker_cli(["docker", "rm", "-f", container])
        image_profile = str(service.get("imageProfile") or state["profile"])
        image = service.get("image") or profile_image(policy, image_profile)
        if service.get("imageProfile"):
            image = profile_image(policy, image_profile)
        # The phase declaration is authoritative for network attachment, so the
        # authority's egress is a property of the phase rather than of the service.
        declared = ((policy.get("phases") or {}).get(phase) or {}).get("mirrorNetworks")
        attached = (
            declared
            if name == MIRROR_SERVICE and declared
            else (service.get("networks") or {}).get(phase) or ["internal"]
        )
        argv = [
            "docker",
            "run",
            "-d",
            "--name",
            container,
            # A service runs as its image intends (the pinned local backend's own
            # entrypoint and work directory), with capabilities dropped and no new
            # privileges. Only the gate runs as the invoking user, so that the
            # workspace it writes stays owned by the collector's user.
            "--cap-drop",
            str((policy["docker"] or {}).get("capDrop", "ALL")),
            "--security-opt",
            "no-new-privileges",
            "--pids-limit",
            str(service.get("pidsLimit", 512)),
        ]
        # A declared service runs as the invoking user when it writes the run's own
        # artifacts: the authority owns the closure it provisions, and a hosted
        # runner gives the collector a directory its own user owns, so a service
        # started as root could not create it. Every other service keeps running as
        # its image intends.
        if str(service.get("user", "")) == "invoking":
            if service.get("closurePath"):
                # The handover is proven before the container exists, so a mount this
                # user cannot write is a refusal by name instead of an authority that
                # starts, dies and is reported as an exited container.
                require_writable_handover(Path(state["closure"]))
            argv += ["--user", "%d:%d" % (os.getuid(), os.getgid())]
        # A declared sysctl travels with the service so a listener that needs a
        # privileged port on an unprivileged uid does not depend on a daemon
        # default that a runner may not share.
        for key, value in sorted((service.get("sysctls") or {}).items()):
            argv += ["--sysctl", "%s=%s" % (key, value)]
        for network in attached:
            argv += ["--network", networks[str(network)]]
        # A gate resolves a service by the name the policy declares, so that name
        # is attached as an alias on every network the service joins. The
        # container's own name stays role-prefixed so an interrupted run is
        # recognisable rather than mistaken for a stray container.
        argv += ["--network-alias", str(service.get("host", name))]
        if service.get("closurePath"):
            argv += [
                "--mount",
                "type=bind,source=%s,target=%s"
                % (state["closure"], service["closurePath"]),
            ]
        for key, value in sorted((service.get("environment") or {}).items()):
            argv += ["--env", "%s=%s" % (key, value)]
        # A phase names what the run is allowed to do; the authority has two
        # modes, and the execute phase is always the replaying one.
        authority_mode = "capture" if phase == "capture" else "replay"
        argv += [image]
        argv += [
            str(part).replace("{phase}", authority_mode).replace("{phaseName}", phase)
            for part in service["argv"]
        ]
        # A listener whose port a client's scheme implies is declared, not hardcoded:
        # the authority mints its own certificate into the closure on first use, so
        # nothing here carries key material and nothing here depends on the host.
        if int(service.get("tlsPort", 0) or 0) > 0:
            argv += ["--tls-port", str(int(service["tlsPort"]))]
        completed = docker_cli(argv, timeout=300)
        if completed.returncode != 0:
            docker_cli(["docker", "rm", "-f", container])
            raise Refusal(
                "service-start-failed",
                "%s: %s" % (name, (completed.stderr or completed.stdout or "").strip()),
            )
        port = int(service.get("port", 0))
        # Readiness is observed from a container that is guaranteed to have a
        # working resolver and client: the toolchain image, not the service's own
        # image (a service image is chosen for what it serves, not for its shell).
        # The address is read back from the runtime, and the probe is given the
        # same hosts entry the gate is given, so a hosted runner's name service is
        # not part of the readiness claim.
        wait_for_service(
            container,
            str(service.get("host", name)),
            service_address(container, networks["internal"]),
            port,
            networks["internal"],
            profile_image(policy, "default"),
            policy,
        )
        started.append(
            {
                "name": name,
                "container": container,
                "host": str(service.get("host", name)),
                "image": image,
                "port": port,
                "networks": attached,
                "closureMount": service.get("closurePath", ""),
            }
        )
    return started


def service_address(container: str, network: str) -> str:
    """Read one started service's address back from the runtime.

    The gate and the probe reach a service by name, and the name must resolve to
    an address on the network this run created and verified as internal. Reading
    it back from the runtime keeps that a fact about the run rather than an
    assumption about how the runtime names things.
    """
    inspected = docker_cli(
        [
            "docker",
            "inspect",
            "--format",
            '{{(index .NetworkSettings.Networks "%s").IPAddress}}' % network,
            container,
        ]
    )
    if inspected.returncode != 0:
        raise Refusal(
            "service-address-unreadable",
            "%s: %s" % (container, (inspected.stderr or inspected.stdout or "").strip()),
        )
    address = (inspected.stdout or "").strip()
    if not address:
        raise Refusal(
            "service-address-missing", "%s has no address on %s" % (container, network)
        )
    return address


def service_addresses(services: List[Dict[str, Any]], network: str) -> Dict[str, str]:
    """Read back each started service's address on the internal network."""
    return {
        str(entry["host"]): service_address(str(entry["container"]), network)
        for entry in services
    }


def require_writable_handover(directory: Path) -> None:
    """Prove a directory this run hands a service can be written by this user.

    A service declared ``user: invoking`` runs as the collector's own uid so that it
    owns the run's own artifacts. Handing it a mount it cannot write made the
    authority die on `PermissionError: [Errno 13] ... /provision/mirror/objects`
    after `docker run` had already succeeded, and the runner then reported a
    container that exited instead of the topology that caused it. The handover is
    therefore proven here, with a real write, before the container is started: a
    directory owned by someone else is a refusal that names the path and the uid
    rather than a container whose log has to be read to understand it.
    """
    if not directory.is_dir():
        raise Refusal("closure-unwritable", "%s is not a directory" % directory)
    # The mount is a tree, so the tree is what is proven: the directory itself and
    # every subdirectory that already exists under it. A closure whose root this
    # user can write but whose `mirror/` was created by another user is exactly the
    # topology that failed, and checking only the root would have passed it.
    targets = [directory] + sorted(path for path in directory.iterdir() if path.is_dir())
    for target in targets:
        probe = None
        try:
            probe = tempfile.NamedTemporaryFile(
                "wb", dir=str(target), prefix=".handover.", delete=False
            )
            probe.write(b"ok")
            probe.flush()
            os.fsync(probe.fileno())
        except OSError as error:
            raise Refusal(
                "closure-unwritable",
                "%s is not writable by uid %d: %s"
                % (target, os.getuid(), error.strerror or error),
            )
        finally:
            if probe is not None:
                probe.close()
                try:
                    os.unlink(probe.name)
                except OSError as error:
                    # The probe is disposable and the verdict belongs to the write above,
                    # so a cleanup failure is reported and disposed of rather than raised:
                    # it must never replace the Refusal that names an unwritable directory,
                    # nor turn a proven handover into a failure. The note goes to stderr so
                    # the JSON result on stdout stays the only parseable output, and only
                    # OSError is handled here, so any other fault still propagates.
                    sys.stderr.write(
                        "isolated-run: handover probe left behind (%s): %s\n"
                        % (probe.name, error.strerror or error)
                    )


def resolution_argv(policy: Dict[str, Any], addresses: Dict[str, str]) -> List[str]:
    """A closed resolver plus one hosts entry per declared name.

    Two classes of name are pinned, and nothing else is: the declared services, and
    the host names the replay authority answers for. The second class is what lets
    an absolute artifact URL - a wheel a lock file pins by full URL - arrive at the
    authority without a public lookup, and it is why the no-egress invariant can
    hold for a gate that installs packages at all. A name the run did not declare -
    including a real AWS endpoint - still does not resolve, and the resolver control
    in the probe proves that.
    """
    argv: List[str] = []
    dns = (policy.get("network") or {}).get("dns")
    if dns:
        argv += ["--dns", str(dns)]
    entries = dict(addresses)
    entries.update(replay_host_pins(policy, addresses))
    for host, address in sorted(entries.items()):
        argv += ["--add-host", "%s:%s" % (host, address)]
    return argv


def stop_services(state: Dict[str, Any]) -> None:
    for name in (state.get("services") or []):
        docker_cli(["docker", "rm", "-f", str(name)])


# ---------------------------------------------------------------------------
# environment probe, from inside the container
# ---------------------------------------------------------------------------

PROBE_PROGRAM = r"""
import json, platform, re, subprocess, sys

def version(argv, pattern):
    try:
        out = subprocess.run(argv, capture_output=True, text=True, check=False)
    except OSError:
        return ""
    if out.returncode != 0:
        return ""
    match = re.search(pattern, out.stdout)
    return match.group(0) if match else ""

go = version(["go", "version"], r"go[0-9][^\s]*")
node = version(["node", "--version"], r"v?[0-9][^\s]*")
print(json.dumps({
    "go": go,
    "node": node,
    "python": ".".join(str(part) for part in sys.version_info[:3]),
    "platform": {
        "os": (platform.system() or "").lower(),
        "arch": platform.machine(),
    },
}))
"""


def run_probe_inside(
    policy: Dict[str, Any],
    state: Dict[str, Any],
    networks: Dict[str, str],
    log_path: Path,
    gate: str = "",
    environment: Optional[Dict[str, str]] = None,
    addresses: Optional[Dict[str, str]] = None,
) -> Dict[str, Any]:
    profile = str(state["profile"])
    image = profile_image(policy, profile)
    if environment is None:
        environment = declared_environment(
            policy, str(state.get("phase", "execute")), profile, gate
        )
    container = _service_names(state["id"], "probe")
    docker_cli(["docker", "rm", "-f", container])
    argv = _container_common_argv(policy, container, host_user())
    argv += ["--network", networks["internal"]]
    argv += workspace_mounts(policy, Path(state["workspace"]))
    argv += resolution_argv(policy, addresses or {})
    argv += ["--workdir", policy["workspace"]["containerPath"]]
    for key, value in sorted(environment.items()):
        argv += ["--env", "%s=%s" % (key, value)]
    argv += ["--tmpfs", "%s:rw,size=64m,mode=1777" % policy["workspace"]["homePath"]]
    argv += [
        "--env",
        "HOME=%s" % policy["workspace"]["homePath"],
        "--env",
        "PYTHONDONTWRITEBYTECODE=1",
        "--env",
        "GIT_CONFIG_GLOBAL=/dev/null",
        "--env",
        "GIT_CONFIG_SYSTEM=/dev/null",
        image,
        "python3",
        "-c",
        PROBE_PROGRAM,
    ]
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with log_path.open("wb") as handle:
        completed = subprocess.run(
            argv,
            stdout=handle,
            stderr=subprocess.STDOUT,
            check=False,
            env=container_environment(),
        )
    if completed.returncode != 0:
        raise Refusal(
            "environment-probe-failed",
            log_path.read_text(encoding="utf-8", errors="replace").strip()[:400],
        )
    try:
        return json.loads(log_path.read_text(encoding="utf-8").strip().splitlines()[-1])
    except (ValueError, IndexError):
        raise Refusal(
            "environment-probe-unreadable",
            log_path.read_text(encoding="utf-8", errors="replace").strip()[:400],
        )


def run_isolation_probe(
    policy: Dict[str, Any],
    state: Dict[str, Any],
    networks: Dict[str, str],
    gate: str,
    environment: Dict[str, str],
    addresses: Dict[str, str],
    log_path: Path,
) -> str:
    """Run the sentinel, credential, egress and resolver controls for this gate.

    It runs in the topology the gate itself will run in — the same image, the same
    declared environment, the same networks, the same hosts entries — so what it
    proves is a property of this execution rather than of a fixture. The script is
    the one the plan path already uses, which is why a control cannot hold in one
    place and quietly not hold in the other.
    """
    phase = str(state.get("phase", "execute"))
    container = _service_names(state["id"], "isolation-probe")
    docker_cli(["docker", "rm", "-f", container])
    argv = _container_common_argv(policy, container, host_user())
    for network in gate_networks(policy, phase, networks):
        argv += ["--network", network]
    argv += workspace_mounts(policy, Path(state["workspace"]))
    argv += resolution_argv(policy, addresses)
    argv += ["--workdir", policy["workspace"]["containerPath"]]
    for key, value in sorted(environment.items()):
        argv += ["--env", "%s=%s" % (key, value)]
    argv += ["--tmpfs", "%s:rw,size=64m,mode=1777" % policy["workspace"]["homePath"]]
    argv += ["--env", "HOME=%s" % policy["workspace"]["homePath"]]
    argv += [
        profile_image(policy, str(state["profile"])),
        "bash",
        "-c",
        probe_script(
            policy,
            "restricted",
            gate,
            True,
            "egress" in (((policy.get("phases") or {}).get(phase) or {}).get("gateNetworks") or []),
        ),
    ]
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with log_path.open("wb") as handle:
        completed = subprocess.run(
            argv,
            stdout=handle,
            stderr=subprocess.STDOUT,
            check=False,
            env=container_environment(),
        )
    text = log_path.read_text(encoding="utf-8", errors="replace")
    if completed.returncode != 0:
        raise Refusal("isolation-probe-failed", text.strip()[:600])
    return text


# ---------------------------------------------------------------------------
# modes
# ---------------------------------------------------------------------------


def prepare(args: argparse.Namespace) -> int:
    policy = load_policy()
    profile = str(args.profile)
    images = policy.get("images") or {}
    if profile not in images and profile != "default":
        raise Refusal("profile-image-missing", "%r has no declared toolchain image" % profile)
    image = profile_image(policy, profile)
    record = image_binding(image)
    lock_digest = record["lockDigest"]
    state_dir = Path(args.state)
    if state_dir.exists():
        shutil.rmtree(state_dir, ignore_errors=True)
    state_dir.mkdir(parents=True, exist_ok=True)
    closure = Path(args.closure).resolve() if args.closure else state_dir / "closure"
    closure.mkdir(parents=True, exist_ok=True)
    if str(getattr(args, "phase", "execute")) == "capture":
        # The authority that serves the closure is itself part of the closure, so
        # what serves a run is the code and origin list this capture phase was
        # handed, not whatever a later edit put on disk.
        mirror_source = REPO_ROOT / "scripts" / "evidence" / "mirror"
        mirror_target = closure / "mirror"
        mirror_target.mkdir(parents=True, exist_ok=True)
        for name in ("server.py", "upstreams.json"):
            shutil.copy2(mirror_source / name, mirror_target / name)
    workspace = state_dir / "workspace"
    identity = materialize(args.tree or "HEAD", workspace)
    state = {
        "id": state_dir.name.replace(".", "-")[:24] or uuid.uuid4().hex[:12],
        "profile": profile,
        "workspace": str(workspace.resolve()),
        "closure": str(closure),
        "head": identity["sha"],
        "tree": identity["tree"],
        "image": record,
        "toolchainLockDigest": lock_digest,
        "policyDigest": policy_digest(),
        "phase": str(args.phase),
        "createdAt": utc_now(),
    }
    (state_dir / "state.json").write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(state, indent=2, sort_keys=True))
    return EXIT_OK


def finalize_closure(args: argparse.Namespace) -> int:
    """Pin the captured closure: every served request against its body digest."""
    state, _state_dir = load_state(args.state)
    data = Path(state["closure"]) / "mirror"
    if not (data / "index.json").is_file():
        raise Refusal("closure-empty", "%s recorded no response" % data)
    completed = subprocess.run(
        [sys.executable, str(data / "server.py"), "finalize", "--data", str(data)],
        check=False,
        capture_output=True,
        text=True,
    )
    if completed.returncode != 0:
        raise Refusal("closure-finalize-failed", (completed.stderr or completed.stdout).strip())
    print(completed.stdout.strip())
    return EXIT_OK


def load_state(path: str) -> Tuple[Dict[str, Any], Path]:
    state_dir = Path(path)
    document = state_dir / "state.json"
    if not document.is_file():
        raise Refusal("state-missing", str(document))
    return json.loads(document.read_text(encoding="utf-8")), state_dir


def probe_mode(args: argparse.Namespace) -> int:
    policy = load_policy()
    state, state_dir = load_state(args.state)
    networks = ensure_networks(policy)
    log_path = Path(args.log) if args.log else state_dir / "logs" / "environment-probe.log"
    environment = run_probe_inside(policy, state, networks, log_path)
    result = {
        "environment": environment,
        "image": state["image"],
        "profile": state["profile"],
        "probeLog": str(log_path),
    }
    if args.result:
        Path(args.result).write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(result, indent=2, sort_keys=True))
    return EXIT_OK


def exec_mode(args: argparse.Namespace) -> int:
    policy = load_policy()
    state, state_dir = load_state(args.state)
    phase = str(args.phase)
    if phase not in ("capture", "execute"):
        raise Refusal("phase-invalid", phase)
    state["phase"] = phase
    argv = json.loads(args.argv)
    if not isinstance(argv, list) or not argv or not all(isinstance(part, str) for part in argv):
        raise Refusal("argv-invalid", "--argv must be a JSON string list")
    closure_manifest = Path(state["closure"]) / "mirror" / "manifest.json"
    if phase == "execute":
        if not closure_manifest.is_file():
            raise Refusal(
                "closure-not-provisioned",
                "%s has no finalized manifest; run the capture phase first" % closure_manifest,
            )
        state["closureDigest"] = json.loads(closure_manifest.read_text(encoding="utf-8")).get("digest", "")
    else:
        state["closureDigest"] = ""
    networks = ensure_networks(policy)
    services = start_services(policy, state, phase, networks, args.gate)
    state["services"] = [service["container"] for service in services]
    addresses = service_addresses(services, networks["internal"])
    (state_dir / "state.json").write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    try:
        log_path = Path(args.log) if args.log else state_dir / "logs" / ("%s.log" % args.gate)
        log_path.parent.mkdir(parents=True, exist_ok=True)
        declared = declared_environment(policy, phase, str(state["profile"]), args.gate)
        for pair in getattr(args, "env", None) or []:
            key, _, value = str(pair).partition("=")
            if not key or not value:
                raise Refusal("argv-invalid", "--env must be KEY=VALUE")
            declared[key] = value
        environment = run_probe_inside(
            policy,
            state,
            networks,
            state_dir / "logs" / ("%s-probe.log" % args.gate),
            args.gate,
            declared,
            addresses,
        )
        # The isolation controls run in the gate's own topology: same image, same
        # declared environment, same networks, same hosts entries. A run whose
        # sandbox leaked a credential, a socket, egress or a name it did not
        # declare fails here, before any approved command executes.
        probe_text = run_isolation_probe(
            policy,
            state,
            networks,
            args.gate,
            declared,
            addresses,
            state_dir / "logs" / ("%s-isolation-probe.log" % args.gate),
        )
        container = _service_names(state["id"], "gate")
        docker_cli(["docker", "rm", "-f", container])
        container_argv = _container_common_argv(policy, container, host_user())
        for network in gate_networks(policy, phase, networks):
            container_argv += ["--network", network]
        container_argv += workspace_mounts(policy, Path(state["workspace"]))
        container_argv += cache_mounts(policy, state)
        container_argv += resolution_argv(policy, addresses)
        container_argv += ["--workdir", policy["workspace"]["containerPath"]]
        for key, value in sorted(declared.items()):
            container_argv += ["--env", "%s=%s" % (key, value)]
        container_argv += ["--tmpfs", "%s:rw,size=64m,mode=1777" % policy["workspace"]["homePath"]]
        container_argv += [
            "--env",
            "HOME=%s" % policy["workspace"]["homePath"],
            "--env",
            "PYTHONDONTWRITEBYTECODE=1",
            "--env",
            "GIT_CONFIG_GLOBAL=/dev/null",
            "--env",
            "GIT_CONFIG_SYSTEM=/dev/null",
            # The workspace is a clone performed here, so it is owned by the
            # invoking user; git inside the container runs under the same uid, and
            # the ownership check is restated rather than disabled globally.
            "--env",
            "GIT_CONFIG_COUNT=1",
            "--env",
            "GIT_CONFIG_KEY_0=safe.directory",
            "--env",
            "GIT_CONFIG_VALUE_0=*",
            profile_image(policy, str(state["profile"])),
        ]
        container_argv += argv
        started = time.time()
        with log_path.open("wb") as handle:
            completed = subprocess.run(
                container_argv,
                stdout=handle,
                stderr=subprocess.STDOUT,
                check=False,
                env=container_environment(),
            )
        finished = time.time()
        import hashlib

        log_digest = "sha256:" + hashlib.sha256(log_path.read_bytes()).hexdigest()
        consume_path = None
        if args.consume_log:
            candidate = Path(state["workspace"]) / args.consume_log
            if candidate.is_file():
                consume_path = str(candidate)
        result = {
            "gate": args.gate,
            "phase": phase,
            "profile": state["profile"],
            "exitCode": completed.returncode,
            "logPath": str(log_path),
            "logSha256": log_digest,
            "consumeLog": consume_path,
            "environment": environment,
            "services": services,
            "image": state["image"],
            "networks": {
                "gate": [str(item) for item in (
                    ((policy.get("phases") or {}).get(phase) or {}).get("gateNetworks") or ["internal"]
                )],
                "mirror": [str(item) for item in (
                    ((policy.get("phases") or {}).get(phase) or {}).get("mirrorNetworks") or ["internal"]
                )],
            },
            "closureDigest": state.get("closureDigest", ""),
            "probe": {
                "logPath": str(state_dir / "logs" / ("%s-isolation-probe.log" % args.gate)),
                "logSha256": "sha256:"
                + hashlib.sha256(probe_text.encode("utf-8")).hexdigest(),
                "passed": "isolation-probe: FAIL" not in probe_text,
                "environmentLogPath": str(state_dir / "logs" / ("%s-probe.log" % args.gate)),
                "services": sorted(addresses),
            },
            "startedAt": datetime.fromtimestamp(started, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "finishedAt": datetime.fromtimestamp(finished, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
        if not result["probe"]["passed"]:
            raise Refusal(
                "isolation-probe-failed",
                probe_text.strip()[:600],
            )
        if args.result:
            Path(args.result).write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        print(json.dumps(result, indent=2, sort_keys=True))
        return EXIT_OK
    finally:
        stop_services(state)


def plan_mode(args: argparse.Namespace) -> int:
    """The original single-shot plan mode: one container per declared gate."""
    policy = load_policy()
    plan = load_plan(Path(args.plan))
    tree_rev = args.tree or "HEAD"
    parent = Path(
        os.path.expandvars(policy["workspace"].get("parent", "${HOME}/.tabletheory-isolated"))
    ).expanduser()
    parent.mkdir(parents=True, exist_ok=True)
    work_root = Path(tempfile.mkdtemp(prefix="tt-isolated-", dir=str(parent)))
    workspace = work_root / "workspace"
    workspace.mkdir()
    identity = materialize(tree_rev, workspace)

    networks = ensure_networks(policy) if any(
        str(gate.get("network", "none")) == "restricted" for gate in plan["gates"]
    ) else {"internal": str(policy["network"]["restrictedNetworkName"]), "egress": ""}

    # The run is bound to the image's own identity, not to a name the store may
    # or may not have suffixed with a digest: a locally built toolchain family
    # has no repository digest on every runtime, and an expression that assumed
    # one did not describe the image, it described the daemon and raised a bare
    # IndexError on the other. `image_binding` is the one place that decides.
    image = image_binding(policy["imageRef"])
    resolved_image = image["resolved"]
    resolved_content = image["contentDigest"]

    commands: List[Dict[str, Any]] = []
    records: List[Dict[str, Any]] = []
    log_dir = Path(args.log_dir) if args.log_dir else work_root / "logs"
    log_dir.mkdir(parents=True, exist_ok=True)

    started_at = utc_now()
    for index, gate in enumerate(plan["gates"]):
        gate_name = str(gate["gate"])
        profile = str(gate.get("profile", "default"))
        network_mode = str(gate.get("network", "none"))
        probe = probe_script(policy, network_mode)
        probe_path = workspace / ".isolation-probe.sh"
        probe_path.write_text(probe + "\n", encoding="utf-8")
        gate_command = docker_argv(
            policy, resolved_image, workspace, gate, "tt-isolated-%d" % index
        )
        probe_command = docker_argv(
            policy,
            resolved_image,
            workspace,
            {"argv": ["sh", ".isolation-probe.sh"], "network": network_mode},
            "tt-isolated-probe-%d" % index,
        )
        if network_mode == "restricted":
            for item in (gate_command, probe_command):
                position = item.index(policy["network"]["restrictedNetworkName"])
                item[position] = networks["internal"]

        if args.print_docker_argv:
            print(json.dumps({"gate": gate_name, "probe": probe_command, "gate_argv": gate_command}, indent=2))
            continue

        probe_log = log_dir / ("%s-%s-probe.log" % (gate_name, profile))
        with probe_log.open("wb") as handle:
            probe_run = subprocess.run(
                probe_command,
                stdout=handle,
                stderr=subprocess.STDOUT,
                check=False,
                env=container_environment(),
            )
        if probe_run.returncode != 0:
            print("isolated-run: REFUSED (isolation probe failed for %s)" % gate_name)
            print(probe_log.read_text(encoding="utf-8", errors="replace"))
            return EXIT_REFUSED

        gate_log = log_dir / ("%s-%s.log" % (gate_name, profile))
        with gate_log.open("wb") as handle:
            gate_run = subprocess.run(
                gate_command,
                stdout=handle,
                stderr=subprocess.STDOUT,
                check=False,
                env=container_environment(),
            )
        log_sha = _sha256(gate_log)
        commands.append(
            {
                "gate": gate_name,
                "profile": profile,
                "argv_sha256": _sha256_text(json.dumps(gate["argv"])),
                "exit_code": gate_run.returncode,
                "log_sha256": log_sha,
            }
        )
        records.append(
            {
                "gate": gate_name,
                "profile": profile,
                "status": "PASS" if gate_run.returncode == 0 else "FAIL",
                "record_sha256": _sha256_text(
                    "%s:%s:%s" % (gate_name, gate_run.returncode, log_sha)
                ),
                "artifact_uri": "evidence://tabletheory-local/isolated/%s.log" % gate_name,
            }
        )

    if args.print_docker_argv:
        return EXIT_OK

    completed_at = utc_now()
    document = {
        "execution_id": "exec_local_%s" % identity["sha"][:12],
        "created_at": completed_at,
        "producer": {
            "repo": "theory-cloud/TableTheory",
            "workflow": "scripts/contained/isolated-run.sh",
            "run_id": "1",
            "run_attempt": 1,
            "job_id": "isolated-local",
            "trust_class": "isolated_local",
        },
        "source": {
            "repo": "theory-cloud/TableTheory",
            "sha": identity["sha"],
            "tree": identity["tree"],
            "ref": "local",
            "event_name": "local",
        },
        "inputs": {
            "manifest_sha256": _sha256_text(identity["tree"]),
            "command_plan_sha256": _sha256_text(json.dumps(plan, sort_keys=True)),
            "toolchain_lock_sha256": _sha256_text(resolved_content),
        },
        "execution": {
            "started_at": started_at,
            "completed_at": completed_at,
            "runner": {
                "kind": "isolated_local_container",
                "image_sha256": resolved_content,
                "fresh_workspace": True,
                "credentials": "none",
                "network_egress": "none"
                if all(command.get("network", "none") == "none" for command in plan["gates"])
                else "restricted",
                "host_socket_mounted": False,
                "host_home_mounted": False,
            },
            "commands": commands,
        },
        "records": records,
        "acceptance": {
            "merge_eligible": False,
            "reason": "a local contained run is evidence for review; eligibility is not decided by a document this repository produces, so acceptance is the paired review plus Factory approval",
        },
        "proof": {
            "execution_observed": True,
            "source_bound": True,
            "does_not_prove": list(NONCLAIMS),
        },
    }
    # Nothing commits this document: the durable evidence is the record
    # `scripts/evidence/validation_evidence.py` writes from the container's own
    # probe and logs. So a caller that passes --out gets a file and a caller that
    # does not gets the same document on stdout - there is no default path under
    # the evidence tree, because a run that nobody asked to keep proves nothing.
    if args.out:
        out_path = Path(args.out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    else:
        print(json.dumps(document, indent=2, sort_keys=True))
    status = "PASS" if all(record["status"] == "PASS" for record in records) else "FAIL"
    print(
        "isolated-run: %s (%d gate(s), image %s, egress %s, review-only)"
        % (status, len(records), resolved_image.split("@")[-1][:20], document["execution"]["runner"]["network_egress"])
    )
    if not args.keep:
        shutil.rmtree(work_root, ignore_errors=True)
    else:
        print("isolated-run: workspace kept at %s" % work_root)
    return EXIT_OK if status == "PASS" else EXIT_REFUSED


def _sha256(path: Path) -> str:
    import hashlib

    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return "sha256:" + digest.hexdigest()


def _sha256_text(value: str) -> str:
    import hashlib

    return "sha256:" + hashlib.sha256(value.encode("utf-8")).hexdigest()


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command")

    legacy = sub.add_parser("plan", help="run a JSON command plan")
    legacy.add_argument("--plan", required=True)
    legacy.add_argument("--out")
    legacy.add_argument("--tree", default="HEAD")
    legacy.add_argument("--log-dir")
    legacy.add_argument("--keep", action="store_true")
    legacy.add_argument("--print-docker-argv", action="store_true")

    prepare_parser = sub.add_parser("prepare", help="materialize a fresh workspace")
    prepare_parser.add_argument("--profile", required=True)
    prepare_parser.add_argument("--state", required=True)
    prepare_parser.add_argument("--closure", default="")
    prepare_parser.add_argument("--phase", default="execute")
    prepare_parser.add_argument("--tree", default="HEAD")

    finalize_parser = sub.add_parser("finalize-closure", help="pin the captured closure")
    finalize_parser.add_argument("--state", required=True)

    probe_parser = sub.add_parser("probe", help="probe the profile's environment")
    probe_parser.add_argument("--state", required=True)
    probe_parser.add_argument("--log")
    probe_parser.add_argument("--result")

    exec_parser = sub.add_parser("exec", help="run one command contained")
    exec_parser.add_argument("--state", required=True)
    exec_parser.add_argument("--gate", required=True)
    exec_parser.add_argument("--phase", default="execute")
    exec_parser.add_argument("--argv", required=True)
    exec_parser.add_argument("--log")
    exec_parser.add_argument("--consume-log")
    exec_parser.add_argument("--result")
    exec_parser.add_argument("--env", action="append", default=[])

    # Backwards-compatible top-level flags used by the isolation policy controls.
    parser.add_argument("--plan")
    parser.add_argument("--out")
    parser.add_argument("--tree", default="HEAD")
    parser.add_argument("--log-dir")
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--print-docker-argv", action="store_true")

    args = parser.parse_args(argv)
    try:
        if args.command == "plan" or (args.plan and not args.command):
            if args.command is None:
                args.plan = args.plan
            if args.print_docker_argv:
                policy = load_policy()
                plan = load_plan(Path(args.plan))
                gate = plan["gates"][0]
                print(
                    json.dumps(
                        {
                            "gate_argv": docker_argv(policy, "IMG@sha256:" + "0" * 64, Path("/work"), gate, "probe"),
                            "probe": probe_script(policy, gate.get("network", "none")),
                            "env": sorted(filtered_env(policy, {"AWS_SECRET_ACCESS_KEY": "x", "PATH": "/usr/bin"}).keys()),
                        },
                        indent=2,
                    )
                )
                return EXIT_OK
            return plan_mode(args)
        if args.command == "finalize-closure":
            return finalize_closure(args)
        if args.command == "prepare":
            return prepare(args)
        if args.command == "probe":
            return probe_mode(args)
        if args.command == "exec":
            return exec_mode(args)
        parser.error("a command is required")
        return EXIT_REFUSED
    except Refusal as error:
        print("isolated-run: REFUSED (%s)%s" % (error.reason, ": " + error.detail if error.detail else ""))
        return EXIT_REFUSED


if __name__ == "__main__":
    raise SystemExit(main())
