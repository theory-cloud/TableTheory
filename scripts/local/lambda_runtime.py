"""Lambda runtime helpers for ``make examples-local``.

Every handler is built with its real runtime toolchain (Go, Node.js, Python) and
executed by the official AWS Lambda Runtime Interface Emulator, which this module
runs as a process rather than inside a vendor container image. The harness invokes
it over the RIE HTTP API with real event payloads; no handler is called in
process.

Why a process and not a container
---------------------------------

The harness is candidate code: it lives in the tree under test. Running it as a
child of the trusted host with a reachable container socket is exactly what the
isolated-execution contract forbids, so the harness itself runs inside the
contained sandbox (``scripts/attestation/isolated_run.py``), where there is no
container socket at all. A function container is therefore not available, and the
emulator is run directly:

* the emulator binary and the runtime client for each runtime are extracted, at
  provisioning time, from the *same* digest-pinned AWS Lambda runtime image the
  containers used to run (``AWS_LAMBDA_RUNTIME_IMAGE`` pins, recorded in
  ``scripts/local/examples-local.json`` and mirrored in
  ``scripts/evidence/toolchain-lock.json``), so the emulator and the runtime client
  are the vendor's own bytes;
* they are relocated to a run-scoped directory and identified by digest, so a
  swapped tree is refused rather than run;
* the emulator is bound to its own loopback address per function, which is the
  process analogue of one published port per container;
* the function environment is declared, never inherited: the backend endpoints are
  the ones the run declared, and the ambient host environment is not consulted.

The consequence, stated plainly and repeated in the docs: a function executes on
the profile's own interpreter and OS userland inside the sandbox, not inside the
vendor image's userland. The emulator, the runtime client and the handler build
are the vendor's; the base operating system is the toolchain image's.
"""

from __future__ import annotations

import hashlib
import json
import re
import os
import shutil
import signal
import socket
import subprocess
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
PREFLIGHT_PACKAGE = "./scripts/local/cmd/examples-local-lambda-preflight"
RIE_PORT = 8080
DEFAULT_TIMEOUT = 120
# Seconds a function may take to bind its emulator port *and* answer an HTTP
# request. A loaded machine legitimately needs longer than an idle one, so the
# budget is a documented default rather than a constant nobody can move; the
# readiness test itself is behavioural (see ``LambdaRuntime._rie_state``).
RIE_READY_SECONDS = float(os.environ.get("TABLETHEORY_RIE_READY_SECONDS", "90"))
HANDLER_NAME = "handler.handler"
# The emulator's own router path. It is deliberately *not* the invocations
# endpoint: a GET there is an invocation, so probing it runs the function early
# and, when the runtime has not finished INIT, overlapping probes make the
# emulator reserve the same sandbox twice ("ReserveFailed: AlreadyReserved") and
# panic, which kills the function and takes the row with it. The emulator's own
# router answers 404 and runs nothing, which is the answer readiness needs.
READINESS_PATH = "/"
# The runtime client execs the language binary by name; the emulator's own
# environment declares where those binaries are, never inherits it.
RUNTIME_PATH = "/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin"
# The directory a provisioned runtime tree lives in. The contained path bakes it
# into the toolchain image; the local path provisions it from the pinned images.
DEFAULT_RUNTIME_ROOT = Path("/opt/lambda")
RUNTIME_ROOT_ENV = "TABLETHEORY_LAMBDA_RUNTIMES"
IDENTITY_FILE = "identity.json"
# A runtime image reference is only acceptable pinned by content: the tag is a
# convenience for a human reader, the digest is what runs.
DIGEST_PIN_RE = re.compile(r"@sha256:[0-9a-f]{64}$")


class LambdaFailure(Exception):
    """A Lambda runtime step failed. ``output`` carries the process logs."""

    def __init__(self, message: str, output: str = "") -> None:
        super().__init__(message)
        self.message = message
        self.output = output


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return "sha256:" + digest.hexdigest()


@dataclass
class LambdaFunction:
    runtime: "LambdaRuntime"
    name: str
    # The loopback address and the log file this function's emulator writes to.
    # ``container`` is kept as the attribute name the harness already uses when it
    # prints a row's identity; it is the role name, not a container id.
    address: str
    api_port: int
    container: str
    image: str
    log_path: Path
    process: "subprocess.Popen[bytes] | None" = None
    task_dir: Path | None = None
    environment: dict = field(default_factory=dict)
    _logs_seen: int = field(default=0)

    @property
    def port(self) -> int:
        """The emulator's invoke port (fixed by the emulator, per address)."""
        return RIE_PORT

    @property
    def url(self) -> str:
        """The RIE invocation URL for this function."""
        return (
            f"http://{self.address}:{RIE_PORT}"
            "/2015-03-31/functions/function/invocations"
        )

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

    def logs(self) -> str:
        """Return the emulator and runtime output captured for this function."""
        try:
            return self.log_path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return ""

    def new_logs(self) -> str:
        """Return only lines added since the last call (or ``mark_logs``)."""
        lines = self.logs().splitlines()
        fresh = lines[self._logs_seen :]
        self._logs_seen = len(lines)
        return "\n".join(fresh)

    def mark_logs(self) -> int:
        self._logs_seen = len(self.logs().splitlines())
        return self._logs_seen

    def environment_names(self) -> list[str]:
        """The environment the running process actually has.

        Read from the process table rather than from the mapping this module
        built: the point of a check like "the security off switch is absent" is
        what the operating system handed the process, not what the caller
        intended to hand it.
        """
        if self.process is None:
            raise LambdaFailure(f"{self.name}: function is not running")
        try:
            raw = Path(f"/proc/{self.process.pid}/environ").read_bytes()
        except OSError as exc:
            raise LambdaFailure(
                f"{self.name}: the process environment cannot be read ({exc})"
            ) from exc
        names: list[str] = []
        for entry in raw.split(b"\0"):
            if not entry:
                continue
            name, _, _ = entry.partition(b"=")
            names.append(name.decode("utf-8", "replace"))
        return names

    def stop(self) -> None:
        process = self.process
        if process is None:
            return
        self.process = None
        try:
            os.killpg(os.getpgid(process.pid), signal.SIGTERM)
        except (ProcessLookupError, PermissionError):
            # An intentional race, not a swallowed error: the group leader is started in
            # its own session and can exit between `getpgid` and `killpg`, and a group
            # this user may not signal is already outside its control. Neither case
            # leaves anything to stop, and `wait` below stays the authority on whether
            # the process ended - it still raises LambdaFailure with the log tail when
            # the process outlives the timeout. Only these two errnos are tolerated.
            pass
        try:
            process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(os.getpgid(process.pid), signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                # Same race as the SIGTERM above, and the same disposition: the leader
                # that vanished between the timeout and this call has nothing left to
                # kill, and the `wait` below still decides whether it stopped. A fault
                # outside these two errnos is not tolerated, and the escape is reported
                # by the LambdaFailure the second timeout raises.
                pass
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                raise LambdaFailure(
                    f"{self.name}: the function process did not stop", self.logs()
                )


class LambdaRuntime:
    """Runs Lambda functions under the Runtime Interface Emulator for one run."""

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
        self.functions: dict[str, LambdaFunction] = {}
        self._addresses: set[str] = set()
        self._runtime_root: Path | None = None

    # --- runtime trees ------------------------------------------------------

    def runtime_root(self) -> Path:
        """The directory holding the pinned emulator and runtime clients.

        It is declared, never discovered: the toolchain image carries it, baked from
        the digest-pinned runtime images, and the run states where it is. There is no
        fallback that extracts one at run time — the emulator is a Linux binary, so a
        run that has no declared tree is a run that is not inside the image, and the
        honest answer there is a refusal rather than a second provisioning path.
        """
        if self._runtime_root is not None:
            return self._runtime_root
        declared = self.profile.runtime_root
        if not declared:
            raise LambdaFailure(
                "this run declares no Lambda runtime tree; the harness executes handlers "
                f"from {DEFAULT_RUNTIME_ROOT} inside the toolchain image, which declares "
                f"{RUNTIME_ROOT_ENV}"
            )
        root = Path(declared)
        if not (root / IDENTITY_FILE).is_file():
            raise LambdaFailure(
                f"declared Lambda runtime root {root} carries no {IDENTITY_FILE}; "
                "the toolchain image is not the one the lock describes"
            )
        self._verify_runtime_root(root)
        self._runtime_root = root
        return root

    def image_for(self, runtime: str) -> str:
        """The digest-pinned image a runtime's tree was taken from.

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

    def runtime_dir(self, runtime: str) -> Path:
        root = self.runtime_root()
        if not (root / runtime / "rie").is_file():
            raise LambdaFailure(f"runtime {runtime!r} is not provisioned under {root}")
        return root / runtime

    def _verify_runtime_root(self, root: Path) -> None:
        """Refuse a runtime tree that is not the one the manifest pins name.

        The image reference is the pin, so the tree's own identity document has to
        agree with the manifest, and the emulator that will execute has to be the
        one that document describes. A swapped or repacked tree is refused here
        rather than run.
        """
        try:
            document = json.loads((root / IDENTITY_FILE).read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            raise LambdaFailure(f"{root}/{IDENTITY_FILE} is unreadable ({exc})") from exc
        recorded = (document or {}).get("runtimes")
        if not isinstance(recorded, dict):
            raise LambdaFailure(f"{root}/{IDENTITY_FILE} declares no runtimes")
        for runtime, image in self.profile.lambda_images.items():
            entry = recorded.get(runtime)
            if not isinstance(entry, dict):
                raise LambdaFailure(f"{root} has no identity for runtime {runtime!r}")
            if entry.get("image") != image:
                raise LambdaFailure(
                    f"runtime {runtime!r} was extracted from {entry.get('image')!r}, "
                    f"but the manifest pins {image!r}"
                )
            rie = root / runtime / "rie"
            if not rie.is_file():
                raise LambdaFailure(f"{root}/{runtime}/rie is missing")
            actual = _sha256(rie)
            if entry.get("rie") != actual:
                raise LambdaFailure(
                    f"{root}/{runtime}/rie is {actual}, but its identity records "
                    f"{entry.get('rie')!r}"
                )

    # --- builds -------------------------------------------------------------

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
        # A native build: the function runs on this machine's own interpreter and
        # architecture, whether that is the sandbox (linux/arm64) or a developer
        # host. A cross build would produce a binary the emulator cannot execute.
        self.harness.run(
            ["go", "build", "-o", str(task / "bootstrap"), package],
            cwd=cwd or ROOT,
            env={"CGO_ENABLED": "0"},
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

        A deployed Python function's asset contains its dependencies; running only
        the handler would silently drop them. The pyproject is the example's own
        dependency manifest, so read it instead of duplicating pins here. The
        install runs with the interpreter that will run the handler, against the
        index this run declared, so a wheel resolved here is a wheel this
        interpreter can load.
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
        self.harness.run(
            [
                sys.executable,
                "-m",
                "pip",
                "install",
                "--quiet",
                "--no-input",
                "--disable-pip-version-check",
                "--no-warn-script-location",
                "--target",
                str(task),
                *dependencies,
            ],
            timeout=900,
        )

    # --- lifecycle ----------------------------------------------------------

    def _next_address(self) -> str:
        for index in range(2, 250):
            address = f"127.0.0.{index}"
            if address in self._addresses:
                continue
            self._addresses.add(address)
            return address
        raise LambdaFailure("no free loopback address is left for another function")

    def _free_api_port(self) -> int:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.bind(("127.0.0.1", 0))
            return int(probe.getsockname()[1])

    def _base_env(self, extra: dict[str, str] | None) -> dict[str, str]:
        """The function environment: declared, never inherited.

        The mapping starts from a fixed surface — the backend endpoints this run
        declared, the harness's static dummy credentials and the profile's own
        service URLs — and then takes the row's own values. Nothing is copied from
        the ambient environment, so a variable the surrounding process happens to
        carry cannot reach a handler.
        """
        env: dict[str, str] = {
            # The vendor runtime client execs its own language binary, so the
            # search path is part of the declared surface rather than a copy of
            # whatever PATH the surrounding process happens to carry. It is the
            # layout the runtime trees are extracted from, and a handler that
            # cannot find `node` or `python3.14` fails closed instead of falling
            # back to a host interpreter.
            "PATH": RUNTIME_PATH,
            "LANG": "C.UTF-8",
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
        for name, value in sorted(self.profile.endpoint_env().items()):
            env[name] = value
        if self.harness.env.get("KMS_KEY_ARN"):
            env["KMS_KEY_ARN"] = self.harness.env["KMS_KEY_ARN"]
        if extra:
            env.update({name: str(value) for name, value in extra.items() if value is not None})
        return env

    def _start(
        self,
        name: str,
        runtime: str,
        task_dir: Path,
        command: list[str],
        extra_env: dict[str, str] | None,
    ) -> LambdaFunction:
        if name in self.functions:
            raise LambdaFailure(f"Lambda function {name} is already running")
        directory = self.runtime_dir(runtime)
        address = self._next_address()
        api_port = self._free_api_port()
        environment = self._base_env(extra_env)
        environment.update(self._runtime_environment(runtime, directory, task_dir))
        environment["_HANDLER"] = HANDLER_NAME

        log_path = self.scratch / "logs" / f"{name}.log"
        log_path.parent.mkdir(parents=True, exist_ok=True)
        argv = [
            str(directory / "rie"),
            "--runtime-interface-emulator-address",
            f"{address}:{RIE_PORT}",
            "--runtime-api-address",
            f"{address}:{api_port}",
            *command,
        ]
        handle = log_path.open("ab")
        try:
            process = subprocess.Popen(
                argv,
                cwd=str(task_dir),
                env=environment,
                stdout=handle,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        except OSError as exc:
            handle.close()
            raise LambdaFailure(f"{name}: the emulator could not start ({exc})") from exc
        finally:
            handle.close()

        function = LambdaFunction(
            runtime=self,
            name=name,
            address=address,
            api_port=api_port,
            container=f"{self.profile.project}-lambda-{name}",
            image=self.image_for(runtime),
            log_path=log_path,
            process=process,
            task_dir=task_dir,
            environment=environment,
        )
        self.functions[name] = function
        try:
            self._await_ready(function)
        except LambdaFailure:
            self.functions.pop(name, None)
            function.stop()
            raise
        return function

    def _runtime_environment(
        self, runtime: str, directory: Path, task_dir: Path
    ) -> dict[str, str]:
        """The variables the vendor runtime client itself reads.

        These are the values the vendor images declare, restated for a relocated
        tree: the task root, the runtime directory, and the module search path the
        client resolves its own code and the handler from.
        """
        base = {
            "LAMBDA_TASK_ROOT": str(task_dir),
            "LAMBDA_RUNTIME_DIR": str(directory / "runtime"),
            # A language runtime resolves the home directory to find its own
            # configuration, and the AWS SDK reads it before it reads
            # AWS_CONFIG_FILE. Declaring it to the task root is what the vendor
            # image does (``HOME=/root`` beside the task); leaving it unset makes
            # `os.homedir()` raise and the handler exit before it runs.
            "HOME": str(task_dir),
            "TZ": "UTC",
        }
        if runtime == "node":
            base["NODE_PATH"] = str(directory / "runtime" / "node_modules")
            base["OPENSSL_CONF"] = str(directory / "runtime" / "openssl_conf" / "openssl.cnf")
        elif runtime == "python":
            base["PYTHONPATH"] = str(directory / "lang-lib" / "python3.14" / "site-packages")
        return base

    def _await_ready(self, function: LambdaFunction, seconds: int | None = None) -> None:
        # Readiness is a behaviour, not a timer: a port that accepts a connection
        # is not a function that can be invoked, so the probe also requires an
        # HTTP answer.
        budget = RIE_READY_SECONDS if seconds is None else seconds
        deadline = time.monotonic() + budget
        last = ""
        while time.monotonic() < deadline:
            if function.process is not None and function.process.poll() is not None:
                raise LambdaFailure(
                    f"{function.name}: the emulator exited with "
                    f"{function.process.returncode} before it served a request",
                    function.logs(),
                )
            state, detail = self._rie_state(function.address)
            if state == "ready":
                return
            last = detail
            time.sleep(0.25)
        raise LambdaFailure(
            f"{function.name}: RIE did not become ready within {budget}s ({last})",
            function.logs(),
        )

    @classmethod
    def _rie_state(cls, address: str, port: int = RIE_PORT) -> tuple[str, str]:
        """Report whether the emulator is serving, not merely listening."""
        if not cls._port_open(address, port):
            return "closed", f"{address}:{port} is not accepting connections yet"
        request = urllib.request.Request(
            f"http://{address}:{port}{READINESS_PATH}", method="GET"
        )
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
            return "starting", f"{address} accepted a connection but not an HTTP request ({exc})"

    @staticmethod
    def _port_open(address: str, port: int, timeout: float = 0.5) -> bool:
        try:
            with socket.create_connection((address, port), timeout=timeout):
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
        task = self.build_go(name, package, cwd)
        return self._start(name, "go", task, [str(task / "bootstrap")], extra_env)

    def start_node(self, name: str, entry: Path, extra_env: dict[str, str] | None = None) -> LambdaFunction:
        task = self.build_node(name, entry)
        directory = self.runtime_dir("node")
        return self._start(
            name,
            "node",
            task,
            ["node", str(directory / "runtime" / "index.mjs")],
            extra_env,
        )

    def start_python(
        self,
        name: str,
        handler: Path,
        extra_env: dict[str, str] | None = None,
        requirements: Path | None = None,
    ) -> LambdaFunction:
        task = self.build_python(name, handler, requirements)
        directory = self.runtime_dir("python")
        return self._start(
            name,
            "python",
            task,
            [sys.executable, str(directory / "runtime" / "bootstrap.py")],
            extra_env,
        )

    # --- topology -----------------------------------------------------------

    def container_endpoints(self) -> dict[str, str]:
        """The endpoint URL of every declared logical service."""
        return {service: self.profile.url(service) for service in sorted(self.profile.endpoints)}

    def container_url(self, name: str) -> str:
        """Return the URL of one profile container, by its manifest name.

        A row that needs a service on a container other than the logical endpoint
        the profile maps (the reconcile row uses moto's S3 and SQS) passes this URL
        to the function's environment.
        """
        for service, endpoint in self.profile.endpoints.items():
            if endpoint.container == name:
                return self.profile.url(service)
        raise LambdaFailure(f"profile has no container {name!r}")

    def preflight(self) -> dict:
        """Prove the function environment cannot reach real AWS."""
        function = self.start_go("preflight", PREFLIGHT_PACKAGE)
        try:
            result = function.invoke({"endpoints": self.container_endpoints()}, timeout=120)
        finally:
            self.stop("preflight")
        if not isinstance(result, dict) or result.get("ok") is not True:
            raise LambdaFailure("in-sandbox Lambda preflight did not report ok", json.dumps(result))
        return result

    def stop(self, name: str) -> None:
        """Stop one function process and forget it."""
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
