"""Lambda runtime helpers for ``make examples-local``.

Every handler is built with its real runtime toolchain and started in the
official AWS Lambda runtime image, which embeds the Runtime Interface Emulator.
The harness invokes it over the RIE HTTP API with real event payloads; no
handler is called in process.

The function container joins the run's private compose network, resolves the
profile services through ``/etc/hosts``, and gets a closed DNS server so a real
AWS hostname cannot resolve. That, the static dummy credentials and the endpoint
overrides together keep every request local; the in-container preflight proves
it before any example runs.

Runtime images are not named here. The manifest (``examples-local.json``) pins
each one by multi-arch index digest, and this module refuses an image that is
not digest-pinned, so a moved tag cannot silently change what the harness runs.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import socket
import sys
import time
import tomllib
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

LIB_DIR = Path(__file__).resolve().parents[1] / "lib"
if str(LIB_DIR) not in sys.path:
    sys.path.insert(0, str(LIB_DIR))

import cleanup_safety  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
# The one directory this harness is allowed to create and remove build scratch
# in. Every delete under it is proved against this root, so a manifest value
# that tries to escape it is refused instead of followed.
SCRATCH_ROOT = ROOT / "tmp" / "examples-local"
DIGEST_PIN_RE = re.compile(r"@sha256:[0-9a-f]{64}$")
PREFLIGHT_PACKAGE = "./scripts/local/cmd/examples-local-lambda-preflight"
RIE_PORT = 8080
DEFAULT_TIMEOUT = 120
# Seconds a function container may take to publish a loopback port *and* answer
# an HTTP request. A loaded host legitimately needs longer than an idle one, so
# the budget is a documented default rather than a constant nobody can move; the
# readiness test itself is behavioural (see ``LambdaRuntime._rie_state``).
RIE_READY_SECONDS = float(os.environ.get("TABLETHEORY_RIE_READY_SECONDS", "90"))
CLOSED_DNS = "127.0.0.2"
HANDLER_NAME = "handler.handler"
# The path a readiness probe may speak to. It is deliberately *not* the
# invocations endpoint: a GET there is an invocation, so probing it runs the
# function early and, when the runtime has not finished INIT, overlapping probes
# make the emulator reserve the same sandbox twice ("ReserveFailed:
# AlreadyReserved") and panic with a nil-pointer dereference in
# rapidcore.(*Server).Invoke, which kills the container and takes the row with
# it. The emulator's own router answers 404 and runs nothing, which is the
# answer readiness actually needs.
READINESS_PATH = "/"


class LambdaFailure(Exception):
    """A Lambda runtime step failed. ``output`` carries the container logs."""

    def __init__(self, message: str, output: str = "") -> None:
        super().__init__(message)
        self.message = message
        self.output = output


@dataclass
class LambdaFunction:
    runtime: "LambdaRuntime"
    name: str
    container: str
    image: str
    port: int
    task_dir: Path
    _logs_seen: int = field(default=0)

    @property
    def url(self) -> str:
        """The RIE invocation URL for this function container."""
        return f"http://127.0.0.1:{self.port}/2015-03-31/functions/function/invocations"

    def invoke(self, payload: dict, *, timeout: int = DEFAULT_TIMEOUT) -> object:
        """POST one event to the RIE endpoint and return the decoded response."""
        url = self.url
        request = urllib.request.Request(
            url,
            data=json.dumps(payload).encode("utf-8"),
            method="POST",
            headers={"Content-Type": "application/json"},
        )
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(request, timeout=timeout) as response:
                body = response.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", "replace")
            raise LambdaFailure(
                f"{self.name}: RIE returned HTTP {exc.code}",
                body + "\n" + self.logs(),
            ) from exc
        except (urllib.error.URLError, OSError) as exc:
            raise LambdaFailure(f"{self.name}: RIE invocation failed: {exc}", self.logs()) from exc

        try:
            decoded = json.loads(body)
        except json.JSONDecodeError as exc:
            raise LambdaFailure(f"{self.name}: RIE response is not JSON", body + "\n" + self.logs()) from exc
        if isinstance(decoded, dict) and ("errorType" in decoded or "errorMessage" in decoded):
            raise LambdaFailure(f"{self.name}: handler error", body + "\n" + self.logs())
        return decoded

    def logs(self, since: float | None = None) -> str:
        """Return container logs, optionally only lines since a Unix timestamp."""
        argv = ["docker", "logs"]
        if since is not None:
            argv.extend(["--since", str(int(since))])
        argv.append(self.container)
        result = self.runtime.harness.run(argv, timeout=60, check=False)
        output = (result.stdout or "") + (result.stderr or "")
        return output

    def new_logs(self) -> str:
        """Return only lines added since the last call (or ``mark_logs``)."""
        lines = self.logs().splitlines()
        fresh = lines[self._logs_seen :]
        self._logs_seen = len(lines)
        return "\n".join(fresh)

    def mark_logs(self) -> int:
        self._logs_seen = len(self.logs().splitlines())
        return self._logs_seen

    def stop(self) -> None:
        self.runtime.harness.run(["docker", "rm", "-f", self.container], timeout=120, check=False)


class LambdaRuntime:
    """Starts and invokes Lambda function containers for one harness run."""

    def __init__(self, harness, profile, scratch: Path) -> None:
        self.harness = harness
        self.profile = profile
        # Prove and resolve the scratch tree before anything is created or
        # removed inside it. The value is derived from the manifest, so it is
        # proved to be a strict descendant of the owned root here rather than
        # trusted, and an escape is refused instead of deleted.
        self.scratch = cleanup_safety.resolve_owned_target(
            scratch, SCRATCH_ROOT, label="Lambda scratch directory"
        )
        self.network = f"{profile.project}_default"
        self.functions: dict[str, LambdaFunction] = {}
        self._service_ips: dict[str, str] = {}
        self._go_arch: str | None = None

    # --- environment --------------------------------------------------------

    def _compose(self, *args: str):
        return self.harness.run(
            [
                "docker",
                "compose",
                "-f",
                str(self.profile.compose_file),
                "-p",
                self.profile.project,
                *args,
            ],
            timeout=120,
        )

    def service_ips(self) -> dict[str, str]:
        if self._service_ips:
            return self._service_ips
        for name in self.profile.containers:
            result = self._compose("ps", "-q", name)
            container = result.stdout.strip().splitlines()
            if not container:
                raise LambdaFailure(f"profile service {name} has no container")
            inspect = self.harness.run(
                [
                    "docker",
                    "inspect",
                    "--format",
                    "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}",
                    container[0],
                ],
                timeout=60,
            )
            address = inspect.stdout.strip()
            if not address:
                raise LambdaFailure(f"profile service {name} has no network address")
            self._service_ips[name] = address
        return self._service_ips

    def container_endpoints(self) -> dict[str, str]:
        endpoints: dict[str, str] = {}
        for service, spec in self.profile.endpoints.items():
            container = self.profile.containers[spec.container]
            endpoints[service] = f"http://{spec.container}:{container.container_port}"
        return endpoints

    def container_url(self, name: str) -> str:
        """Return the compose-network URL of one profile container.

        A row that needs a service on a container other than the logical
        endpoint the profile maps (the reconcile row uses moto's S3 and SQS)
        passes this URL to the function's environment.
        """
        try:
            container = self.profile.containers[name]
        except KeyError as exc:
            raise LambdaFailure(f"profile has no container {name!r}") from exc
        return f"http://{name}:{container.container_port}"

    def _container_env(self, extra: dict[str, str] | None) -> dict[str, str]:
        env = {
            "AWS_REGION": "us-east-1",
            "AWS_DEFAULT_REGION": "us-east-1",
            "AWS_ACCESS_KEY_ID": "dummy",
            "AWS_SECRET_ACCESS_KEY": "dummy",
            "AWS_EC2_METADATA_DISABLED": "true",
            "AWS_CONFIG_FILE": os.devnull,
            "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
            "AWS_LAMBDA_FUNCTION_TIMEOUT": "60",
            "PYTHONUNBUFFERED": "1",
        }
        for service, endpoint in self.profile.endpoints.items():
            url = self.container_endpoints()[service]
            for name in endpoint.env:
                env[name] = url
        if self.harness.env.get("KMS_KEY_ARN"):
            env["KMS_KEY_ARN"] = self.harness.env["KMS_KEY_ARN"]
        if extra:
            env.update({name: str(value) for name, value in extra.items() if value is not None})
        return env

    def _go_architecture(self) -> str:
        if self._go_arch is None:
            result = self.harness.run(["docker", "version", "--format", "{{.Server.Arch}}"], timeout=60)
            arch = result.stdout.strip().lower()
            mapping = {"arm64": "arm64", "aarch64": "arm64", "amd64": "amd64", "x86_64": "amd64"}
            if arch not in mapping:
                raise LambdaFailure(f"unsupported Docker server architecture {arch!r}")
            self._go_arch = mapping[arch]
        return self._go_arch

    # --- builds -------------------------------------------------------------

    def image_for(self, runtime: str) -> str:
        """Return the manifest's digest-pinned image for one runtime.

        Fail closed: an absent pin, a moved tag or a literal image is a harness
        bug, not something to guess around.
        """
        try:
            image = self.profile.lambda_images[runtime]
        except KeyError as exc:
            raise LambdaFailure(f"profile has no Lambda image pin for runtime {runtime!r}") from exc
        if not DIGEST_PIN_RE.search(image):
            raise LambdaFailure(
                f"Lambda runtime image for {runtime!r} is not pinned by digest: {image!r}"
            )
        return image

    def _task_dir(self, name: str) -> Path:
        """Create (and first clear) one task directory inside the owned scratch tree.

        The task name comes from the harness, but it is still proved to be a
        single path segment and then proved to live under the owned scratch
        root, so a name that tries to leave the tree is refused rather than
        deleted.
        """
        if not name or name in {".", ".."} or Path(name).name != name or os.sep in name:
            raise LambdaFailure(f"task name {name!r} is not a single path segment")
        path = cleanup_safety.safe_rmtree(
            self.scratch / name,
            SCRATCH_ROOT,
            label=f"Lambda task directory {name!r}",
        )
        path.mkdir(parents=True)
        return path

    def build_go(self, name: str, package: str, cwd: Path | None = None) -> Path:
        task = self._task_dir(name)
        self.harness.run(
            ["go", "build", "-o", str(task / "bootstrap"), package],
            cwd=cwd or ROOT,
            env={
                "GOOS": "linux",
                "GOARCH": self._go_architecture(),
                "CGO_ENABLED": "0",
            },
            timeout=600,
        )
        if not (task / "bootstrap").is_file():
            raise LambdaFailure(f"{name}: go build produced no bootstrap")
        return task

    def build_node(self, name: str, entry: Path) -> Path:
        esbuild = ROOT / "ts" / "node_modules" / ".bin" / "esbuild"
        if not esbuild.exists():
            raise LambdaFailure(f"esbuild is missing at {esbuild}; run npm ci in ts/")
        task = self._task_dir(name)
        self.harness.run(
            [
                str(esbuild),
                str(entry),
                "--bundle",
                "--platform=node",
                "--format=cjs",
                f"--outfile={task / 'handler.js'}",
                "--log-level=warning",
            ],
            timeout=300,
        )
        if not (task / "handler.js").is_file():
            raise LambdaFailure(f"{name}: esbuild produced no handler.js")
        return task

    def build_python(self, name: str, handler: Path, requirements: Path | None = None) -> Path:
        task = self._task_dir(name)
        package = ROOT / "py" / "src" / "tabletheory_py"
        shutil.copytree(
            package,
            task / "tabletheory_py",
            ignore=shutil.ignore_patterns("__pycache__", "*.pyc"),
        )
        shutil.copy2(handler, task / "handler.py")
        if requirements is not None:
            self._install_python_dependencies(name, requirements, task)
        return task

    def _install_python_dependencies(self, name: str, project: Path, task: Path) -> None:
        """Install the handler project's declared runtime dependencies.

        A deployed Python function's asset contains its dependencies; mounting
        only the handler and the runtime would silently drop them. The pyproject
        is the example's own dependency manifest, so read it instead of
        duplicating pins here. The install runs inside the same pinned Lambda
        Python image, because a host pip would resolve macOS/arm64 wheels the
        Linux function container cannot load.
        """
        manifest = project / "pyproject.toml"
        try:
            declared = tomllib.loads(manifest.read_text(encoding="utf-8"))
        except FileNotFoundError as exc:
            raise LambdaFailure(f"{name}: missing dependency manifest {manifest}") from exc
        except tomllib.TOMLDecodeError as exc:
            raise LambdaFailure(f"{name}: invalid {manifest}: {exc}") from exc
        dependencies = (declared.get("project") or {}).get("dependencies") or []
        if not dependencies:
            return
        install = " ".join(shlex.quote(dependency) for dependency in dependencies)
        install_command = (
            "python -m pip install --quiet --no-input --disable-pip-version-check "
            f"--no-warn-script-location -t /var/task {install}"
        )
        self.harness.run(
            [
                "docker",
                "run",
                "--rm",
                "-v",
                f"{task}:/var/task",
                "--entrypoint",
                "/bin/bash",
                self.image_for("python"),
                "-c",
                install_command,
            ],
            timeout=900,
        )

    # --- lifecycle ----------------------------------------------------------

    def _start(
        self,
        name: str,
        image: str,
        task_dir: Path,
        handler_arg: str | None,
        extra_env: dict[str, str] | None,
    ) -> LambdaFunction:
        if name in self.functions:
            raise LambdaFailure(f"Lambda function {name} is already running")
        container = f"{self.profile.project}-lambda-{name}"
        self.harness.run(["docker", "rm", "-f", container], timeout=120, check=False)

        argv = [
            "docker",
            "run",
            "-d",
            "--name",
            container,
            "--network",
            self.network,
            "--dns",
            CLOSED_DNS,
            "-p",
            f"127.0.0.1::{RIE_PORT}",
            "-v",
            f"{task_dir}:/var/task:ro",
        ]
        for service, address in self.service_ips().items():
            argv.extend(["--add-host", f"{service}:{address}"])
        for key, value in sorted(self._container_env(extra_env).items()):
            argv.extend(["-e", f"{key}={value}"])
        argv.append(image)
        if handler_arg:
            argv.append(handler_arg)

        self.harness.run(argv, timeout=300)
        try:
            port = self._published_port(container)
        except LambdaFailure:
            self.harness.run(["docker", "rm", "-f", container], timeout=120, check=False)
            raise
        function = LambdaFunction(
            runtime=self,
            name=name,
            container=container,
            image=image,
            port=port,
            task_dir=task_dir,
        )
        self.functions[name] = function
        return function

    def _published_port(self, container: str, seconds: int | None = None) -> int:
        # Readiness is a behaviour, not a timer. Under load the kernel accepts a
        # published port before the emulator is serving, so a port that accepts a
        # connection is not a function that can be invoked: the probe below also
        # requires an HTTP answer. The deadline stays bounded (and configurable,
        # because a loaded host may legitimately need longer than a fast one) so a
        # container that never becomes ready still fails the run with its logs
        # instead of hanging.
        budget = RIE_READY_SECONDS if seconds is None else seconds
        deadline = time.monotonic() + budget
        last = ""
        while time.monotonic() < deadline:
            result = self.harness.run(
                ["docker", "port", container, str(RIE_PORT)], timeout=60, check=False
            )
            lines = [line.strip() for line in (result.stdout or "").splitlines() if line.strip()]
            if lines:
                host, _, raw_port = lines[0].rpartition(":")
                if host in ("127.0.0.1", "0.0.0.0", "::1", "[::1]"):
                    try:
                        port = int(raw_port)
                    except ValueError:
                        last = lines[0]
                    else:
                        state, detail = self._rie_state(port)
                        if state == "ready":
                            return port
                        last = detail
                else:
                    last = f"published on {host!r}, not loopback"
            time.sleep(0.25)
        raise LambdaFailure(
            f"{container}: RIE did not become ready within {budget}s ({last})"
        )

    @classmethod
    def _rie_state(cls, port: int) -> tuple[str, str]:
        """Report whether the emulator is serving, not merely listening.

        ``docker port`` proves a listener exists; the emulator's HTTP server can
        still be starting. An HTTP answer — any status, including the 404 the
        emulator returns for a path it does not serve — is what proves that the
        process inside the container is serving requests.

        The probe never touches the invocations endpoint: that endpoint invokes
        the function, so it would run a handler before the row asks for it, and
        repeated overlapping probes make the emulator reserve the same sandbox
        twice and panic (see ``READINESS_PATH``).
        """
        if not cls._port_open(port):
            return "closed", f"port {port} is not accepting connections yet"
        request = urllib.request.Request(f"http://127.0.0.1:{port}{READINESS_PATH}", method="GET")
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(request, timeout=2) as response:
                response.read(1)
                return "ready", f"HTTP {response.status}"
        except urllib.error.HTTPError as exc:
            # Any HTTP status means the emulator parsed the request. The body is
            # not read, so the response is closed rather than left to the GC.
            code = exc.code
            exc.close()
            return "ready", f"HTTP {code}"
        except (urllib.error.URLError, OSError) as exc:
            return "starting", f"port {port} accepted a connection but not an HTTP request ({exc})"

    @staticmethod
    def _port_open(port: int, timeout: float = 0.5) -> bool:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=timeout):
                return True
        except OSError:
            return False

    def start_go(
        self,
        name: str,
        package: str,
        extra_env: dict[str, str] | None = None,
        cwd: Path | None = None,
    ) -> LambdaFunction:
        return self._start(
            name,
            self.image_for("go"),
            self.build_go(name, package, cwd),
            "bootstrap",
            extra_env,
        )

    def start_node(self, name: str, entry: Path, extra_env: dict[str, str] | None = None) -> LambdaFunction:
        return self._start(
            name, self.image_for("node"), self.build_node(name, entry), HANDLER_NAME, extra_env
        )

    def start_python(
        self,
        name: str,
        handler: Path,
        extra_env: dict[str, str] | None = None,
        requirements: Path | None = None,
    ) -> LambdaFunction:
        return self._start(
            name,
            self.image_for("python"),
            self.build_python(name, handler, requirements),
            HANDLER_NAME,
            extra_env,
        )

    def preflight(self) -> dict:
        """Prove the function environment cannot reach real AWS."""
        function = self.start_go("preflight", PREFLIGHT_PACKAGE)
        try:
            result = function.invoke({"endpoints": self.container_endpoints()}, timeout=120)
        finally:
            self.stop("preflight")
        if not isinstance(result, dict) or result.get("ok") is not True:
            raise LambdaFailure("in-container Lambda preflight did not report ok", json.dumps(result))
        return result

    def stop(self, name: str) -> None:
        """Stop one function container and forget it."""
        function = self.functions.pop(name, None)
        if function is not None:
            function.stop()

    def close(self) -> None:
        for function in list(self.functions.values()):
            function.stop()
        self.functions.clear()
        if self.scratch.exists():
            # No ignore_errors: an unsafe or unremovable scratch tree must be
            # reported, never silently skipped.
            cleanup_safety.safe_rmtree(
                self.scratch, SCRATCH_ROOT, label="Lambda scratch directory"
            )
