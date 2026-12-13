#!/usr/bin/env python3
"""Run the examples gate, provisioning the local profile when nobody else did.

``make examples-local`` is one gate with one behaviour: the harness
(``scripts/local/run_examples_local.py``) runs every classified example against
five backends whose endpoints were *declared* to it, and refuses to run when they
were not. Two things can declare them:

* a contained evidence run: the collector starts the digest-pinned backends as
  service containers on an internal network and hands over the endpoints (see
  ``.github/trust/isolation.json``);
* this wrapper, on a developer's machine, where nothing has provisioned them yet.
  It starts the checked-in compose profile under a project name unique to the
  checkout and run id, asks the runtime for an ephemeral loopback port per
  service, and runs the harness inside the same digest-pinned toolchain image the
  evidence run uses — because the Lambda emulator it drives is a Linux binary and
  the harness must not have a second, host-only behaviour.

So the decision here is about *provisioning*, not about what the gate proves: the
harness, the image, the assertions and the recorded environment are the same in
both cases.

Usage:
  examples_local_backends.py             # provision if needed, then run the gate
  examples_local_backends.py --check     # print the topology that would be used
  examples_local_backends.py --cleanup   # remove leftover stacks
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LOCAL_DIR = Path(__file__).resolve().parent
MANIFEST_PATH = LOCAL_DIR / "examples-local.json"
HARNESS = "scripts/local/run_examples_local.py"
SELFTEST = "scripts/local/test_examples_local.py"

# The daemon resolver beside the contained runner: one resolver serves every
# docker call site in this repository, so the selection cannot drift between the
# evidence collector and this harness.
sys.path.insert(0, str(LOCAL_DIR.parent / "contained"))

import docker_profile  # noqa: E402  (path first, import second)

# The AWS-standard override each logical service is addressed by. The harness
# refuses a run that is missing one, so these names are the contract between
# whoever provisions the backends and whoever uses them.
STANDARD_ENDPOINT_ENV = {
    "dynamodb": "AWS_ENDPOINT_URL_DYNAMODB",
    "kms": "AWS_ENDPOINT_URL_KMS",
    "sts": "AWS_ENDPOINT_URL_STS",
    "s3": "AWS_ENDPOINT_URL_S3",
    "sqs": "AWS_ENDPOINT_URL_SQS",
}
CONTAINED_ENV = "TABLE_THEORY_EVIDENCE_CONTAINED"


class BackendFailure(Exception):
    def __init__(self, message: str, output: str = "") -> None:
        super().__init__(message)
        self.message = message
        self.output = output


_PROFILE = None


def container_profile():
    """The daemon this harness is bound to, resolved once and logged once.

    A local harness must not depend on which Docker context the last session left
    active: the harness provisions its backends and starts the gate container
    through the daemon this resolves, per command, and it neither switches the
    host's context nor starts or stops a colima profile. An architecture mismatch
    is refused here, before any container is started.
    """
    global _PROFILE
    if _PROFILE is None:
        try:
            docker_profile.check_client()
        except OSError as exc:
            raise BackendFailure(f"the docker client cannot be executed: {exc}")
        try:
            _PROFILE = docker_profile.resolve()
        except docker_profile.DockerProfileRefused as exc:
            detail = str(exc)
            if exc.observed:
                detail += "\n" + docker_profile.selection_table(exc.observed, exc.required)
            raise BackendFailure(detail)
        print(_PROFILE.describe(), file=sys.stderr)
    return _PROFILE


def docker(argv: list[str], *, timeout: int = 300, check: bool = True) -> subprocess.CompletedProcess:
    try:
        completed = subprocess.run(
            argv,
            cwd=str(ROOT),
            env=docker_profile.child_environment(container_profile()),
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError as exc:
        raise BackendFailure(f"{argv[0]} is not available: {exc}") from exc
    except subprocess.TimeoutExpired as exc:
        raise BackendFailure(f"timed out after {timeout}s: {' '.join(argv)}") from exc
    if check and completed.returncode != 0:
        raise BackendFailure(
            f"command exited {completed.returncode}: {' '.join(argv)}",
            (completed.stdout or "") + (completed.stderr or ""),
        )
    return completed


def load_manifest() -> dict:
    try:
        return json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise BackendFailure(f"cannot read {MANIFEST_PATH}: {exc}") from exc


def project_name(name: str, run_id: str) -> str:
    """A compose project name unique to this checkout and run id."""
    material = f"{ROOT.resolve()}|{run_id}".encode("utf-8")
    return f"{name}-{hashlib.sha256(material).hexdigest()[:10]}"


def compose(profile: dict, project: str, *args: str, check: bool = True, timeout: int = 300):
    return docker(
        [
            "docker",
            "compose",
            "-f",
            str(ROOT / str(profile["composeFile"])),
            "-p",
            project,
            *args,
        ],
        timeout=timeout,
        check=check,
    )


def published_port(profile: dict, project: str, service: str, container_port: int) -> int:
    result = compose(profile, project, "port", service, str(container_port), timeout=60)
    lines = [line.strip() for line in (result.stdout or "").splitlines() if line.strip()]
    if not lines:
        raise BackendFailure(f"compose published no host port for {service}:{container_port}")
    host, _, raw = lines[0].rpartition(":")
    if host not in ("127.0.0.1", "0.0.0.0", "::1", "[::1]"):
        raise BackendFailure(
            f"{service}:{container_port} was published on {host!r}, not loopback"
        )
    try:
        return int(raw)
    except ValueError as exc:
        raise BackendFailure(f"compose reported an unusable port {lines[0]!r}") from exc


def start(profile: dict, project: str) -> dict[str, str]:
    """Start the profile and return the endpoint overrides it resolves to."""
    compose(profile, project, "down", "-v", "--remove-orphans", check=False, timeout=120)
    compose(profile, project, "up", "-d", timeout=600)
    endpoints: dict[str, str] = {}
    for service, spec in profile["endpoints"].items():
        container = str(spec["container"])
        container_port = int(profile["containers"][container]["containerPort"])
        port = published_port(profile, project, container, container_port)
        endpoints[service] = f"http://127.0.0.1:{port}"
    missing = [name for name in STANDARD_ENDPOINT_ENV if name not in endpoints]
    if missing:
        raise BackendFailure(
            "the profile does not map every required service: " + ", ".join(sorted(missing))
        )
    return endpoints


def stop(profile: dict, project: str) -> None:
    compose(profile, project, "down", "-v", "--remove-orphans", check=False, timeout=180)


def docker_available() -> bool:
    return docker(["docker", "info"], timeout=60, check=False).returncode == 0


def declared_endpoints() -> dict[str, str]:
    """The topology this process was handed, or an empty mapping."""
    declared: dict[str, str] = {}
    for service, variable in STANDARD_ENDPOINT_ENV.items():
        value = (os.environ.get(variable) or "").strip()
        if value:
            declared[service] = value.rstrip("/")
    return declared


def toolchain_image() -> str:
    """The image the gate runs in, from the policy that also governs a run."""
    return str(isolation_policy()["images"]["linux-arm64"])


def run_local(declared: dict[str, str]) -> int:
    """A topology was declared: run the gate's own commands, in place.

    This is the contained path. The marker and the runtime tree are the ones the
    policy declares, so the harness sees exactly what the evidence run sees.
    """
    if len(declared) != len(STANDARD_ENDPOINT_ENV):
        missing = sorted(set(STANDARD_ENDPOINT_ENV) - set(declared))
        raise BackendFailure(
            "part of a topology was declared and part was not: "
            + ", ".join(STANDARD_ENDPOINT_ENV[name] for name in missing)
        )
    environment = dict(os.environ)
    if environment.get(CONTAINED_ENV) == "isolated" and not environment.get(
        "TABLETHEORY_LAMBDA_RUNTIMES"
    ):
        raise BackendFailure(
            "a contained run must declare TABLETHEORY_LAMBDA_RUNTIMES; the harness "
            "executes handlers from the tree the image carries"
        )
    for command in ([sys.executable, SELFTEST], [sys.executable, HARNESS]):
        completed = subprocess.run(command, cwd=str(ROOT), env=environment, check=False)
        if completed.returncode != 0:
            return completed.returncode
    return 0


def isolation_policy() -> dict:
    return json.loads((ROOT / ".github" / "trust" / "isolation.json").read_text(encoding="utf-8"))


def cache_environment() -> tuple[str, dict[str, str], list[str]]:
    """The run-scoped cache layout, read from the policy that declares it.

    The contained run mounts the closure's cache directories at the policy's
    container path and points each package manager at them through the policy's
    environment. Both halves are read here rather than restated, so a host run
    cannot install into a cache the contained run would not have, or export a
    cache variable the contained run does not set.
    """
    policy = isolation_policy()
    base = str(policy["cache"]["containerPath"])
    variables = {
        name: value.rsplit("/", 1)[-1]
        for name, value in (policy.get("environment") or {}).items()
        if isinstance(value, str) and value.startswith(base + "/")
    }
    directories = sorted(
        set(str(item) for item in (policy["cache"].get("directories") or []))
        | set(variables.values())
    )
    return base, variables, directories


def cache_root() -> Path:
    """Run-scoped package caches, inside the checkout and outside the workspace.

    The contained evidence path materializes the same directories inside its
    closure and mounts them at the policy's cache path. This is the
    developer-machine spelling of that: one directory under ``build/``, which is
    disposable, is never the host's ``$HOME`` cache, and is mounted at the same
    path in both phases so the phase that installs and the phase that executes
    see one tree.
    """
    _, _, directories = cache_environment()
    root = ROOT / "build" / "tmp" / "examples-local" / "cache"
    for directory in directories:
        (root / directory).mkdir(parents=True, exist_ok=True)
    return root


def container_argv(
    image: str, endpoints: dict[str, str], *, resolved: bool, command: list[str]
) -> list[str]:
    """The argv for one phase of a developer-machine run.

    ``resolved`` names the phase: the provisioning phase may resolve names
    because it is the phase that installs packages, and the execution phase runs
    with the resolver pointed at an address nothing listens on, so a name this
    run did not declare - including a real AWS endpoint - does not resolve there.
    Both phases mount only the checkout and the run-scoped caches: no host home,
    no container socket, no ambient credential file.
    """
    cache = cache_root()
    base, cache_variables, _ = cache_environment()
    argv = [
        "docker",
        "run",
        "--rm",
        "--user",
        "%d:%d" % (os.getuid(), os.getgid()),
        # The harness shares the runtime's network namespace, so the loopback ports
        # the profile published are the loopback it probes: the endpoint spelling
        # stays "loopback is local", the same statement the contained run makes.
        "--network",
        "host",
    ]
    if not resolved:
        # 127.0.0.2 is the address the isolation policy closes the resolver to. A
        # bind-mounted resolv.conf would say the same thing, and is the wrong
        # spelling: the daemon resolves mount sources in its own filesystem, not
        # on the host that runs the command.
        argv += ["--dns", "127.0.0.2"]
    argv += [
        "--mount",
        "type=bind,source=%s,target=%s" % (ROOT.resolve(), ROOT.resolve()),
        "--mount",
        "type=bind,source=%s,target=%s" % (cache.resolve(), base),
        "--workdir",
        str(ROOT.resolve()),
        "--env",
        "HOME=/tmp/home",
        "--env",
        "PYTHONDONTWRITEBYTECODE=1",
        # The Go build and module caches would otherwise live under HOME; this is
        # not a token directory, because 64m turned every `go run` into a
        # disk-full error. The caches themselves are the mounted run-scoped ones.
        "--tmpfs",
        "/tmp/home:rw,size=2g,mode=1777",
        "--tmpfs",
        "/tmp:rw,exec,size=4g",
    ]
    for name, directory in sorted(cache_variables.items()):
        argv += ["--env", "%s=%s/%s" % (name, base, directory)]
    for service, url in sorted(endpoints.items()):
        argv += ["--env", "%s=%s" % (STANDARD_ENDPOINT_ENV[service], url)]
    if not resolved:
        # The execution phase resolves packages from what the provisioning phase
        # already collected instead of from an index: pip reads the wheelhouse, uv
        # and go work offline. A package the provisioning phase did not fetch is a
        # named failure here rather than a quiet download.
        argv += [
            "--env",
            "PIP_NO_INDEX=1",
            "--env",
            "PIP_FIND_LINKS=%s/wheelhouse" % base,
            "--env",
            "UV_OFFLINE=1",
            "--env",
            "GOFLAGS=-mod=readonly",
        ]
    argv += ["--env", "TABLETHEORY_LAMBDA_RUNTIMES=/opt/lambda", image, "bash", "-c"]
    argv.append(" ".join(command))
    return argv


def run_in_image(profile: dict) -> int:
    """Provision the profile, then run the gate's commands inside the image.

    Two phases, in the order the containment requirement names them: the phase
    that installs packages and populates the module caches may resolve names, and
    the phase that runs the examples may not. The image is the one the evidence
    run uses and the commands are the gate's own, so there is no second behaviour
    to keep in step -- what differs from the contained run is only who provided
    the topology, never what is proven or how.
    """
    project = project_name(str(profile["name"]), f"{os.getpid()}-{uuid.uuid4().hex[:8]}")
    image = toolchain_image()
    try:
        endpoints = start(profile, project)
    except BackendFailure:
        stop(profile, project)
        raise
    try:
        for service, url in sorted(endpoints.items()):
            print(f"examples-local: {service:<8} {url}", file=sys.stderr)
        # Inside the container the interpreter is the image's python3, not the
        # interpreter that happens to be running this wrapper on the host.
        phases = (
            ("provisioning", True, ["python3", HARNESS, "--provision-only"]),
            ("execution", False, ["python3", HARNESS]),
        )
        for name, resolved, command in phases:
            print(
                "examples-local: %s phase (resolver %s)"
                % (name, "open" if resolved else "closed"),
                file=sys.stderr,
            )
            # The gate's own output is what a reader looks at, so it streams rather
            # than being captured and summarised here. It runs on the daemon this
            # harness selected, so the container it starts is the one this run
            # proved the architecture of.
            completed = subprocess.run(
                container_argv(image, endpoints, resolved=resolved, command=command),
                cwd=str(ROOT),
                env=docker_profile.child_environment(container_profile()),
                check=False,
            )
            if completed.returncode != 0:
                return completed.returncode
        return 0
    finally:
        compose(profile, project, "down", "-v", "--remove-orphans", check=False, timeout=180)


def cleanup(prefix: str) -> int:
    """Remove every harness stack, from any checkout or run."""
    removed = 0
    containers = docker(
        ["docker", "ps", "-aq", "--filter", "label=com.docker.compose.project"],
        timeout=60,
        check=False,
    )
    for container in (containers.stdout or "").split():
        label = docker(
            [
                "docker",
                "inspect",
                "--format",
                '{{index .Config.Labels "com.docker.compose.project"}}',
                container,
            ],
            timeout=60,
            check=False,
        )
        project = (label.stdout or "").strip()
        if project == prefix or project.startswith(f"{prefix}-"):
            docker(["docker", "rm", "-f", container], timeout=120, check=False)
            removed += 1
    networks = docker(
        [
            "docker",
            "network",
            "ls",
            "--filter",
            "label=com.docker.compose.project",
            "--format",
            '{{.ID}} {{.Label "com.docker.compose.project"}}',
        ],
        timeout=60,
        check=False,
    )
    for line in (networks.stdout or "").splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        network_id, project = parts
        if project == prefix or project.startswith(f"{prefix}-"):
            docker(["docker", "network", "rm", network_id], timeout=60, check=False)
            removed += 1
    print(f"examples-local: removed {removed} container/network ref(s) for {prefix}-*")
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run the examples gate, provisioning the local profile when "
        "the run was not handed a topology."
    )
    parser.add_argument("--cleanup", action="store_true", help="remove every harness stack")
    parser.add_argument("--check", action="store_true", help="print the topology and exit")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        manifest = load_manifest()
        profile = manifest["profile"]
        name = str(profile["name"])
    except (KeyError, TypeError, BackendFailure) as exc:
        print(f"examples-local: invalid manifest: {exc}", file=sys.stderr)
        return 2

    if args.cleanup:
        return cleanup(name)

    declared = declared_endpoints()
    if args.check:
        print(json.dumps(declared, indent=2, sort_keys=True))
        return 0
    if declared:
        try:
            return run_local(declared)
        except BackendFailure as exc:
            print(f"examples-local: {exc.message}", file=sys.stderr)
            return 2

    # The daemon is chosen before anything is provisioned, so an architecture
    # mismatch is a refusal here rather than a container started under emulation.
    try:
        container_profile()
    except BackendFailure as exc:
        print(f"examples-local: {exc.message}", file=sys.stderr)
        return 2

    if not docker_available():
        print(
            "examples-local: no backend topology was declared to this run and no "
            "container runtime is available to provision one; a contained evidence "
            "run is handed its topology by the collector (see "
            ".github/trust/isolation.json)",
            file=sys.stderr,
        )
        return 2

    # On a developer machine the two-stack control in the self-test can run for
    # real, so it runs here rather than inside the image, where there is no
    # container runtime to start a second stack with.
    selftest = subprocess.run([sys.executable, SELFTEST], cwd=str(ROOT), check=False)
    if selftest.returncode != 0:
        return selftest.returncode
    try:
        return run_in_image(profile)
    except BackendFailure as exc:
        print(f"examples-local: {exc.message}", file=sys.stderr)
        if exc.output:
            print(exc.output[-4000:], file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
