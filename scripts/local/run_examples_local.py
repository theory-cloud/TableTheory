#!/usr/bin/env python3
"""TableTheory local examples harness (``make examples-local``).

Runs every example entrypoint classified by ``scripts/local/examples-local.json``
against the checked-in DynamoDB Local profile, asserting each example's real
outcome. It never contacts AWS: the harness sets the endpoint overrides and
static dummy credentials itself, and the preflight refuses to start when an SDK
would resolve DynamoDB anywhere else.

Rules enforced here:

* enumeration is derived from the repository tree, so an entrypoint that is not
  in the manifest fails the run;
* every manifest row names a file that exists in the tree, pending rows
  included; only ``coveredBy`` may point at a non-entrypoint helper;
* a skip is a failure, including a ``t.Skip`` inside a Go test;
* entries owned by a later milestone are reported as ``PENDING-MILESTONE`` and
  are never counted as pass;
* every assertion is made against real output or real HTTP behavior, never
  against a mock.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
import time
import tomllib
import traceback
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

LIB_DIR = Path(__file__).resolve().parents[1] / "lib"
if str(LIB_DIR) not in sys.path:
    sys.path.insert(0, str(LIB_DIR))

import cleanup_safety  # noqa: E402
import lambda_runtime  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HARNESS_DIR = Path(__file__).resolve().parent
MANIFEST_PATH = HARNESS_DIR / "examples-local.json"
# The one directory this harness is allowed to create and remove scratch in.
# Every delete below is proved against it.
SCRATCH_ROOT = ROOT / "tmp" / "examples-local"

CLASSES = ("L1", "L2", "L3", "I")
MILESTONES = ("T2", "T3", "T4a", "T4b")
# Logical services every local profile must wire, and the AWS-standard endpoint
# variable each one must expose. KMS and STS deliberately share one container.
REQUIRED_ENDPOINTS = ("dynamodb", "kms", "sts", "s3", "sqs")
STANDARD_ENDPOINT_ENV = {
    "dynamodb": "AWS_ENDPOINT_URL_DYNAMODB",
    "kms": "AWS_ENDPOINT_URL_KMS",
    "sts": "AWS_ENDPOINT_URL_STS",
    "s3": "AWS_ENDPOINT_URL_S3",
    "sqs": "AWS_ENDPOINT_URL_SQS",
}
DIGEST_PIN_RE = re.compile(r"@sha256:[0-9a-f]{64}$")
PINNED_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
# Docker's own rule for a compose project name. The harness also uses the
# project name as this run's scratch directory name, so the same rule is what
# keeps a manifest value from carrying a path separator or a parent reference.
COMPOSE_PROJECT_RE = re.compile(r"^[a-z0-9][a-z0-9_-]*$")
# Lambda runtime images the harness starts. The manifest carries one entry per
# runtime so the image reference is pinned in exactly one place.
LAMBDA_RUNTIMES = ("go", "node", "python")
# Dependency trees and build output: never entrypoints.
EXCLUDED_DIR_PARTS = {
    "node_modules",
    "cdk.out",
    "dist",
    "vendor",
    "__pycache__",
    ".venv",
}
# Support modules and test trees inside an example: real code, no entrypoint.
NON_ENTRYPOINT_DIR_PARTS = {"lib", "test", "tests"}
TS_SUFFIXES = frozenset({".ts", ".mts", ".cts", ".js", ".mjs", ".cjs"})
RUNTIME_SUFFIXES = TS_SUFFIXES | {".py"}
TEST_FILE_MARKERS = (".test.", ".spec.", "_test.")
GENERATED_MARKER_RE = re.compile(r"Code generated .*\bDO NOT EDIT\b")
GO_MAIN_RE = re.compile(r"^func main\(\)", re.MULTILINE)
MULTI_TENANT = ROOT / "examples" / "multi-tenant"
# The token's self-description, published by the example on purpose: a claim that
# only says which service issued a token carries no authority.
MULTI_TENANT_ISSUER = "tabletheory-multi-tenant"
MULTI_TENANT_AUDIENCE = "tabletheory-multi-tenant-api"
# Passwords the two multi-tenant rows register and then sign in with. They are
# row fixtures, not secrets: each row creates a throwaway organization.
HTTP_ROW_PASSWORD = "harness-owner-password"
TOKEN_ROW_PASSWORD = "token-row-owner-password"
BLOG = ROOT / "examples" / "blog"
CDK_MULTILANG = ROOT / "examples" / "cdk-multilang"
BLOG_JWT_SECRET = "tabletheory-local-blog-secret"
BLOG_ENVIRONMENT = "dev"
BLOG_TABLES = (
    "dev-blog-posts",
    "dev-blog-comments",
    "dev-blog-authors",
    "dev-blog-search",
)
CDK_DEMO_TABLE = "multilang_local"
CDK_EVIDENCE_TABLE = "multilang_evidence_local"
CDK_ARCHIVE_BUCKET = "multilang-archive-local"
CDK_ARCHIVE_PREFIX = "evidence-snapshots"
CDK_SMOKE_ARCHIVE_PREFIX = "evidence-smoke-snapshots"
CDK_TTL_ATTRIBUTE = "expires_at"
# The multi-tenant example signs its own bearer tokens, and its server refuses
# to start without a signing secret. The harness therefore generates one per run
# and never publishes it: a checked-in constant is exactly the value an attacker
# reads to forge an identity, and the example's tests assert that even knowing it
# is not enough.
def new_jwt_secret() -> str:
    return secrets.token_hex(32)
DEFAULT_TIMEOUT = 900
FAILURE_OUTPUT_LINES = 60


class HarnessFailure(Exception):
    """A row failed. ``output`` carries the child process output for reporting."""

    def __init__(self, message: str, output: str = "") -> None:
        super().__init__(message)
        self.message = message
        self.output = output


@dataclass
class Entry:
    key: str
    kind: str
    data: dict

    @property
    def class_name(self) -> str:
        return str(self.data.get("class", ""))

    @property
    def pending(self) -> str:
        return str(self.data.get("pending", ""))

    @property
    def runner(self) -> str:
        return str(self.data.get("run", ""))

    @property
    def covered_by(self) -> str:
        return str(self.data.get("coveredBy", ""))

    @property
    def description(self) -> str:
        return str(self.data.get("description", ""))

    @property
    def gap(self) -> str:
        return str(self.data.get("gap", ""))

    @property
    def label(self) -> str:
        return f"{self.key} [{self.kind}]" if self.kind == "suite" else self.key


@dataclass(frozen=True)
class Container:
    name: str
    image: str
    container_port: int


@dataclass(frozen=True)
class Endpoint:
    service: str
    container: str
    env: tuple[str, ...]


@dataclass
class LocalProfile:
    """One harness run's view of the checked-in profile.

    The harness never starts a backend itself. The run's topology is *declared*
    to it in the five AWS-standard endpoint overrides, and ``endpoint_urls`` is
    that declaration after it was resolved and verified. Two consequences follow,
    and both are the point:

    * the same harness code runs on a developer host (where
      ``scripts/local/examples_local_backends.py`` provisioned the profile's
      compose stack and exported those overrides) and inside the contained
      evidence sandbox (where the collector started the same digest-pinned images
      as declared service containers on an internal network). The two differ in
      who provided the topology and in what the run may reach — never in what it
      proves;
    * a run that is handed no topology, or a partial one, is refused by name
      rather than quietly reaching for a backend it was not given.
    """

    name: str
    compose_file: Path
    containers: dict[str, Container]
    endpoints: dict[str, Endpoint]
    lambda_images: dict[str, str]
    run_id: str
    project: str
    endpoint_urls: dict[str, str] = field(default_factory=dict)
    runtime_root: str = ""

    def url(self, service: str) -> str:
        if service not in STANDARD_ENDPOINT_ENV:
            raise HarnessFailure(f"unknown logical service {service!r}")
        try:
            return self.endpoint_urls[service]
        except KeyError as exc:
            raise HarnessFailure(
                f"endpoint {service!r} was not declared to this run; "
                f"set {STANDARD_ENDPOINT_ENV[service]} to the URL of its service"
            ) from exc

    def host_port(self, service: str) -> tuple[str, int]:
        """The host and port of a declared endpoint, for a readiness probe."""
        parsed = urllib.parse.urlsplit(self.url(service))
        if not parsed.hostname or not parsed.port:
            raise HarnessFailure(
                f"endpoint {service!r} is {self.url(service)!r}, which has no host and port"
            )
        return parsed.hostname, int(parsed.port)

    def endpoint_env(self) -> dict[str, str]:
        env: dict[str, str] = {}
        for service in sorted(self.endpoints):
            for name in self.endpoints[service].env:
                env[name] = self.url(service)
        return env


def project_name(profile_name: str, root: Path, run_id: str) -> str:
    """Return a compose project name unique to this checkout and run.

    Two harness instances in different checkouts, or two runs in the same
    checkout, get different project names and therefore different containers
    and networks. ``--run-id`` makes the value reproducible for debugging.

    The result is also the name of this run's scratch directory, so it is
    restricted to what Docker accepts for a compose project (a lowercase
    letter or digit followed by lowercase letters, digits, dashes and
    underscores). That refuses ``/``, ``.`` and ``..`` at the source instead of
    letting a manifest value reach a path join that could leave the scratch
    root.
    """
    material = f"{root.resolve()}|{run_id}".encode("utf-8")
    project = f"{profile_name}-{hashlib.sha256(material).hexdigest()[:10]}"
    if not COMPOSE_PROJECT_RE.match(project):
        raise HarnessFailure(
            f"profile name {profile_name!r} does not form a valid compose project name ({project!r})"
        )
    return project


def lambda_image(spec: dict) -> str:
    """Return the ``tag@sha256:...`` reference a Lambda runtime image pin names."""
    return f"{spec.get('tag', '')}@{spec.get('digest', '')}"


def build_profile(
    profile: dict, root: Path, run_id: str, endpoint_urls: dict[str, str]
) -> LocalProfile:
    containers = {
        name: Container(
            name=name,
            image=str(spec["image"]),
            container_port=int(spec["containerPort"]),
        )
        for name, spec in profile["containers"].items()
    }
    endpoints = {
        name: Endpoint(
            service=name,
            container=str(spec["container"]),
            env=tuple(str(item) for item in spec["env"]),
        )
        for name, spec in profile["endpoints"].items()
    }
    lambda_images = {
        name: lambda_image(spec) for name, spec in profile["lambda"]["images"].items()
    }
    return LocalProfile(
        name=str(profile["name"]),
        compose_file=root / str(profile["composeFile"]),
        containers=containers,
        endpoints=endpoints,
        lambda_images=lambda_images,
        run_id=run_id,
        project=project_name(str(profile["name"]), root, run_id),
        endpoint_urls=dict(endpoint_urls),
        runtime_root=str(os.environ.get(lambda_runtime.RUNTIME_ROOT_ENV, "")),
    )


def declared_endpoints() -> dict[str, str]:
    """Read the run's declared backend topology, or refuse by name.

    The five AWS-standard overrides are the declaration: they name where each
    logical service is, and nothing else about a backend is assumed. A missing
    override is reported with the variable to set, because the alternative —
    guessing a default endpoint — is how a run silently reaches something it was
    never given.
    """
    endpoints: dict[str, str] = {}
    missing: list[str] = []
    for service in REQUIRED_ENDPOINTS:
        variable = STANDARD_ENDPOINT_ENV[service]
        value = (os.environ.get(variable) or "").strip()
        if not value:
            missing.append(variable)
            continue
        parsed = urllib.parse.urlsplit(value)
        if not parsed.hostname or not parsed.port:
            raise HarnessFailure(
                f"{variable} is {value!r}, which does not name a host and a port"
            )
        endpoints[service] = value.rstrip("/")
    if missing:
        raise HarnessFailure(
            "this run was handed no backend topology (missing "
            + ", ".join(missing)
            + "); `make examples-local` provisions the checked-in profile and exports "
            "them, and a contained run receives them from the isolation policy"
        )
    return endpoints


@dataclass
class Harness:
    env: dict
    ports: dict
    timeout: int = DEFAULT_TIMEOUT
    runtime: object | None = None
    # Generated once per run and never written to disk or printed.
    jwt_secret: str = ""

    def __post_init__(self) -> None:
        if not self.jwt_secret:
            self.jwt_secret = new_jwt_secret()

    def run(
        self,
        argv: list[str],
        *,
        cwd: Path | None = None,
        env: dict | None = None,
        timeout: int | None = None,
        input: str | None = None,
        check: bool = True,
    ) -> subprocess.CompletedProcess:
        child_env = dict(self.env)
        if env:
            child_env.update(env)
        try:
            result = subprocess.run(
                argv,
                cwd=str(cwd or ROOT),
                env=child_env,
                input=input,
                capture_output=True,
                text=True,
                timeout=timeout or self.timeout,
                check=False,
            )
        except FileNotFoundError as exc:
            raise HarnessFailure(f"{argv[0]} is not available: {exc}") from exc
        except subprocess.TimeoutExpired as exc:
            output = _decode_timeout_output(exc)
            raise HarnessFailure(
                f"timed out after {timeout or self.timeout}s: {' '.join(argv)}", output
            ) from exc

        if check and result.returncode != 0:
            raise HarnessFailure(
                f"command exited {result.returncode}: {' '.join(argv)}",
                _combined_output(result),
            )
        return result


def _decode_timeout_output(exc: subprocess.TimeoutExpired) -> str:
    parts = []
    for blob in (exc.stdout, exc.stderr):
        if blob is None:
            continue
        if isinstance(blob, bytes):
            parts.append(blob.decode("utf-8", "replace"))
        else:
            parts.append(blob)
    return "".join(parts)


def _combined_output(result: subprocess.CompletedProcess) -> str:
    stdout = result.stdout or ""
    stderr = result.stderr or ""
    if stdout and stderr:
        return f"{stdout}{stderr}" if stdout.endswith("\n") else f"{stdout}\n{stderr}"
    return stdout or stderr


def _tail(text: str, lines: int = FAILURE_OUTPUT_LINES) -> str:
    rows = text.rstrip().splitlines()
    if len(rows) <= lines:
        return "\n".join(rows)
    return "\n".join([f"... ({len(rows) - lines} earlier lines omitted)"] + rows[-lines:])


def expect_output(output: str, needles: list[str], label: str) -> None:
    missing = [needle for needle in needles if needle not in output]
    if missing:
        rendered = "\n".join(f"  missing: {needle!r}" for needle in missing)
        raise HarnessFailure(f"{label}: expected output not observed\n{rendered}", output)


def reject_output(output: str, needles: list[str], label: str) -> None:
    found = [needle for needle in needles if needle in output]
    if found:
        rendered = "\n".join(f"  unexpected: {needle!r}" for needle in found)
        raise HarnessFailure(f"{label}: unexpected output observed\n{rendered}", output)


def decode_jwt(token: str) -> tuple[dict, dict]:
    parts = token.split(".")
    if len(parts) != 3 or not all(parts):
        raise HarnessFailure(f"token is not a three-segment JWT: {token!r}")
    try:
        header = json.loads(_b64url_decode(parts[0]))
        payload = json.loads(_b64url_decode(parts[1]))
    except (ValueError, json.JSONDecodeError) as exc:
        raise HarnessFailure(f"token payload is not decodable JSON: {exc}") from exc
    return header, payload


def _b64url_decode(segment: str) -> str:
    padded = segment + "=" * (-len(segment) % 4)
    return base64.urlsafe_b64decode(padded).decode("utf-8")


def _b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def forge_token(claims: dict, secret: str) -> str:
    """Mint an HS256 token offline, the way an attacker would.

    The example no longer exposes any minting path, so a hostile row has to do
    what an attacker does: know a secret and sign a claim set with it. The rows
    below use this both for the wrong-secret case and for the far more important
    case where the claim set is signed with the server's own secret but names no
    session the server issued.
    """
    header = _b64url(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode())
    payload = _b64url(json.dumps(claims, separators=(",", ":")).encode())
    signing_input = f"{header}.{payload}".encode()
    signature = hmac.new(secret.encode(), signing_input, hashlib.sha256).digest()
    return f"{header}.{payload}.{_b64url(signature)}"


def sign_in(base: str, slug: str, email: str, password: str) -> str:
    """Exchange credentials for a server-issued session token."""
    status, body = http_request(
        "POST",
        f"{base}/sessions",
        payload={"org_slug": slug, "email": email, "password": password},
    )
    expect_status(status, 200, "POST /sessions", body)
    issued = _json_body(body, "POST /sessions")
    token = str(issued.get("token", ""))
    if not token:
        raise HarnessFailure("POST /sessions returned no token", body)
    return token


def http_request(
    method: str,
    url: str,
    *,
    token: str | None = None,
    payload: dict | None = None,
    timeout: float = 20.0,
) -> tuple[int, str]:
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
    request = urllib.request.Request(url, data=data, method=method)
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    if data is not None:
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status, response.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8", "replace")
    except urllib.error.URLError as exc:
        raise HarnessFailure(f"{method} {url} failed: {exc}") from exc


def expect_status(actual: int, expected: int, label: str, body: str = "") -> None:
    if actual != expected:
        raise HarnessFailure(
            f"{label}: expected HTTP {expected}, got {actual}", f"response body:\n{_tail(body)}"
        )


# --- discovery and manifest -------------------------------------------------


def discover(root: Path) -> dict[str, str]:
    """Return every example entrypoint discovered from the tree.

    The rules are structural, so an example cannot hide from the manifest:

    * ``examples/**/*.go`` that declares ``func main`` is a Go entrypoint
      (``func main`` is the entrypoint marker; path conventions do not apply);
    * a ``.sh`` file under ``examples/``, ``ts/examples/`` or ``py/examples/``
      is a shell runner;
    * files under ``examples/``, ``ts/examples/`` and ``py/examples/`` with a
      runtime suffix (``.ts``, ``.mts``, ``.cts``, ``.js``, ``.mjs``, ``.cjs``,
      ``.py``) are runtime entrypoints;
    * any other executable file under those trees is a runner.

    Non-entrypoint files are skipped by a documented convention:

    * dependency trees and build output (``node_modules``, ``cdk.out``,
      ``dist``, ``vendor``, ``__pycache__``, ``.venv``);
    * support modules and test trees inside an example (``lib/``, ``test/``,
      ``tests/``) and test files (``*.test.*``, ``*.spec.*``, ``*_test.*``);
    * generated output, marked ``Code generated ... DO NOT EDIT`` in its first
      lines (``examples/cdk-multilang/local/generated-table.ts``).

    ``bin/`` is deliberately *not* excluded: a CDK app entrypoint such as
    ``examples/cdk-multilang/bin/app.ts`` is a real entrypoint that must be
    classified like any other runtime file.
    """
    found: dict[str, str] = {}

    def relative(path: Path) -> str:
        return path.relative_to(root).as_posix()

    def excluded_dir(path: Path) -> bool:
        return any(part in EXCLUDED_DIR_PARTS for part in path.relative_to(root).parts)

    def excluded_runtime_file(path: Path) -> bool:
        parts = path.relative_to(root).parts
        if any(part in EXCLUDED_DIR_PARTS for part in parts):
            return True
        if any(part in NON_ENTRYPOINT_DIR_PARTS for part in parts[:-1]):
            return True
        if any(marker in path.name for marker in TEST_FILE_MARKERS):
            return True
        return generated_output(path)

    for path in sorted((root / "examples").rglob("*.go")):
        if excluded_dir(path):
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        if GO_MAIN_RE.search(text):
            found[relative(path)] = "go-main"

    for path in sorted((root / "examples").rglob("*.sh")):
        if excluded_runtime_file(path):
            continue
        found[relative(path)] = "shell-runner"

    for base_parts in (("examples",), ("ts", "examples"), ("py", "examples")):
        base = root.joinpath(*base_parts)
        if not base.is_dir():
            continue
        for path in _walk_files(base):
            if excluded_runtime_file(path):
                continue
            suffix = path.suffix.lower()
            if suffix == ".sh":
                # The examples/**/*.sh pass above already covers examples/;
                # this branch keeps shell runners under ts/examples and
                # py/examples visible instead of silently dropping them.
                found[relative(path)] = "shell-runner"
            elif suffix in RUNTIME_SUFFIXES:
                found[relative(path)] = "ts" if suffix in TS_SUFFIXES else "py"
            elif os.access(path, os.X_OK):
                found[relative(path)] = "executable"

    return found


def _walk_files(base: Path):
    """Yield files below ``base`` without descending into excluded trees."""
    for current, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(
            name
            for name in dirnames
            if name not in EXCLUDED_DIR_PARTS and name not in NON_ENTRYPOINT_DIR_PARTS
        )
        for name in sorted(filenames):
            yield Path(current) / name


def generated_output(path: Path) -> bool:
    """True when the file carries the ``Code generated ... DO NOT EDIT`` marker."""
    try:
        head = path.read_text(encoding="utf-8", errors="replace").splitlines()[:5]
    except OSError:
        return False
    return any(GENERATED_MARKER_RE.search(line) for line in head)


def load_manifest(path: Path) -> tuple[dict, list[Entry]]:
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise HarnessFailure(f"missing classification manifest: {path}") from exc
    except json.JSONDecodeError as exc:
        raise HarnessFailure(f"invalid JSON in {path}: {exc}") from exc

    if not isinstance(raw, dict) or raw.get("version") != 1:
        raise HarnessFailure(f"{path}: expected a version 1 classification manifest")

    profile = raw.get("profile")
    if not isinstance(profile, dict):
        raise HarnessFailure(f"{path}: missing profile object")
    for key in ("composeFile", "containers", "endpoints"):
        if key not in profile:
            raise HarnessFailure(f"{path}: profile is missing {key}")

    entries: list[Entry] = []
    for key, data in raw.get("entrypoints", {}).items():
        if not isinstance(data, dict):
            raise HarnessFailure(f"{path}: entry {key} must be an object")
        entries.append(Entry(key=key, kind="entrypoint", data=data))
    for key, data in raw.get("suites", {}).items():
        if not isinstance(data, dict):
            raise HarnessFailure(f"{path}: suite {key} must be an object")
        entries.append(Entry(key=key, kind="suite", data=data))

    return profile, entries


def validate_manifest(
    root: Path,
    manifest_path: Path,
    profile: dict,
    entries: list[Entry],
    discovered: dict[str, str],
    runners: dict[str, Callable],
) -> list[str]:
    errors: list[str] = []

    entrypoint_keys = {entry.key for entry in entries if entry.kind == "entrypoint"}
    by_key = {entry.key: entry for entry in entries}
    for path in sorted(set(discovered) - entrypoint_keys):
        errors.append(f"unclassified entrypoint (add it to {manifest_path.name}): {path}")

    # Every row names a real file, pending rows included: a pending row is a
    # claim about the tree just like a classified one. Only a coveredBy row may
    # point at a file that discovery does not treat as an entrypoint, because it
    # documents a helper executed inside another row.
    for path in sorted(entrypoint_keys):
        entry = by_key[path]
        if not (root / path).is_file():
            errors.append(f"manifest entry does not name a file in the tree: {path}")
        elif not entry.covered_by and path not in discovered:
            errors.append(
                f"{path}: pending and classified rows must name a discovered entrypoint"
            )

    runner_owner: dict[str, str] = {}

    for entry in entries:
        if entry.kind == "suite":
            suite_dir = root / entry.key
            if not (suite_dir / "go.mod").is_file():
                errors.append(f"suite is not a Go module: {entry.key}")

        if entry.class_name and entry.pending:
            errors.append(f"{entry.key}: declare either class or pending, not both")
        if not entry.class_name and not entry.pending:
            errors.append(f"{entry.key}: declare a class ({'/'.join(CLASSES)}) or pending <milestone>")
        if entry.class_name and entry.class_name not in CLASSES:
            errors.append(f"{entry.key}: unknown class {entry.class_name!r}")
        if "gap" in entry.data:
            gap = entry.data["gap"]
            if not isinstance(gap, str) or not gap.strip():
                errors.append(f"{entry.key}: gap must be a non-empty string")
        if entry.class_name in ("L3", "I") and not entry.gap:
            errors.append(f"{entry.key}: class {entry.class_name} requires a named gap")
        if entry.pending and entry.pending not in MILESTONES:
            errors.append(f"{entry.key}: unknown milestone {entry.pending!r}")

        if entry.pending:
            if entry.runner or entry.covered_by:
                errors.append(f"{entry.key}: a pending entry must not be executed")
            continue

        if entry.covered_by:
            target = by_key.get(entry.covered_by)
            if target is None:
                errors.append(f"{entry.key}: coveredBy target is not in the manifest: {entry.covered_by}")
            elif not target.runner or target.pending:
                errors.append(f"{entry.key}: coveredBy target has no runner: {entry.covered_by}")
            elif entry.covered_by == entry.key:
                errors.append(f"{entry.key}: coveredBy cannot reference itself")
            continue

        if not entry.runner:
            errors.append(f"{entry.key}: classified examples need a runner")
            continue
        if entry.runner not in runners:
            errors.append(f"{entry.key}: unknown runner {entry.runner!r}")
        if entry.runner in runner_owner:
            errors.append(
                f"{entry.key}: runner {entry.runner!r} is already used by {runner_owner[entry.runner]}"
            )
        else:
            runner_owner[entry.runner] = entry.key

    compose_path = root / str(profile.get("composeFile", ""))
    containers = profile.get("containers", {})
    endpoints = profile.get("endpoints", {})
    if not isinstance(containers, dict) or not containers:
        errors.append("profile.containers must be a non-empty object")
    if not isinstance(endpoints, dict) or not endpoints:
        errors.append("profile.endpoints must be a non-empty object")
    if not isinstance(containers, dict) or not isinstance(endpoints, dict):
        return errors

    seen_env: dict[str, str] = {}
    for service in REQUIRED_ENDPOINTS:
        spec = endpoints.get(service)
        if not isinstance(spec, dict):
            errors.append(f"profile.endpoints.{service} is required")
            continue
        container_name = str(spec.get("container", ""))
        if container_name not in containers:
            errors.append(f"profile.endpoints.{service} names an undeclared container: {container_name!r}")
        env = spec.get("env")
        if not isinstance(env, list) or not env:
            errors.append(f"profile.endpoints.{service}.env must be a non-empty list")
            continue
        standard = STANDARD_ENDPOINT_ENV[service]
        if standard not in env:
            errors.append(
                f"profile.endpoints.{service}.env must include the AWS-standard override {standard}"
            )
        for name in env:
            name = str(name)
            if name in seen_env:
                errors.append(
                    f"endpoint variable {name} is used by both {seen_env[name]} and {service}"
                )
            else:
                seen_env[name] = service

    for name, spec in containers.items():
        if not isinstance(spec, dict):
            errors.append(f"profile.containers.{name} must be an object")
            continue
        image = str(spec.get("image", ""))
        port = spec.get("containerPort")
        if not DIGEST_PIN_RE.search(image):
            errors.append(
                f"profile.containers.{name}.image must be pinned by digest (@sha256:...), got {image!r}"
            )
        if not isinstance(port, int) or port <= 0:
            errors.append(f"profile.containers.{name}.containerPort must be a positive integer")

    # Lambda runtime images are declared once, in the manifest, and must be as
    # pinned as the emulator images: a moving tag cannot decide what the harness
    # runs.
    lambda_spec = profile.get("lambda")
    lambda_images = lambda_spec.get("images") if isinstance(lambda_spec, dict) else None
    if not isinstance(lambda_spec, dict):
        errors.append("profile.lambda must declare the Lambda runtime image pins")
    elif not isinstance(lambda_images, dict) or not lambda_images:
        errors.append("profile.lambda.images must be a non-empty object")
    else:
        for runtime in LAMBDA_RUNTIMES:
            if runtime not in lambda_images:
                errors.append(f"profile.lambda.images.{runtime} is required")
        for runtime, spec in lambda_images.items():
            if not isinstance(spec, dict):
                errors.append(f"profile.lambda.images.{runtime} must be an object")
                continue
            tag = str(spec.get("tag", ""))
            pinned = str(spec.get("pinned", ""))
            reference = lambda_image(spec)
            repository, _, tag_name = tag.rpartition(":")
            if not DIGEST_PIN_RE.search(reference):
                errors.append(
                    f"profile.lambda.images.{runtime} must be pinned by digest "
                    f"(tag@sha256:...), got {reference!r}"
                )
            if not repository or not tag_name or "/" in tag_name or "@" in tag_name:
                errors.append(
                    f"profile.lambda.images.{runtime}.tag must be a tagged image reference, got {tag!r}"
                )
            if not PINNED_DATE_RE.match(pinned):
                errors.append(
                    f"profile.lambda.images.{runtime}.pinned must be an ISO date (YYYY-MM-DD), "
                    f"got {pinned!r}"
                )

    if not compose_path.is_file():
        errors.append(f"profile compose file is missing: {profile.get('composeFile')}")
    else:
        compose_text = compose_path.read_text(encoding="utf-8")
        if "container_name:" in compose_text:
            errors.append(f"{compose_path}: container_name is fixed and would collide across runs")
        for line in compose_text.splitlines():
            if line.startswith("name:"):
                errors.append(f"{compose_path}: a top-level name fixes the compose project across runs")
                break
        for name, spec in containers.items():
            if not isinstance(spec, dict):
                continue
            image = str(spec.get("image", ""))
            port = spec.get("containerPort")
            if image and f"image: {image}" not in compose_text:
                errors.append(f"{compose_path}: image pin does not match the manifest for {name} ({image})")
            if isinstance(port, int):
                if f"127.0.0.1::{port}" not in compose_text:
                    errors.append(
                        f"{compose_path}: {name} must publish an ephemeral loopback port "
                        f"(127.0.0.1::{port}) so concurrent runs cannot collide"
                    )

    return errors


# --- preflight --------------------------------------------------------------


def port_open(host: str, port: int, timeout: float = 0.5) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def go_toolchain() -> str:
    match = re.search(r"^toolchain (\S+)$", (ROOT / "go.mod").read_text(encoding="utf-8"), re.MULTILINE)
    if not match:
        raise HarnessFailure("go.mod has no toolchain directive")
    return match.group(1)


def build_env(profile: LocalProfile) -> dict:
    # Start from a clean AWS surface: an inherited profile, session token or
    # endpoint override must not be able to redirect any child process.
    env = {key: value for key, value in os.environ.items() if not key.startswith("AWS_")}
    for key in (
        "JWT_SECRET",
        "MULTI_TENANT_LISTEN_ADDR",
        "DEMO_TABLE_NAME",
        "FACETHEORY_CACHE_TABLE_NAME",
        "ORG_ID",
        "USER",
        "KMS_KEY_ARN",
        "KMS_ENDPOINT",
        "S3_ENDPOINT",
        "STS_ENDPOINT",
        "SQS_ENDPOINT",
        "ENVIRONMENT",
        "BLOG_ALLOW_HEADER_IDENTITY",
        "TABLE_NAME",
        "EVIDENCE_TABLE_NAME",
        "DMS_MODEL_B64",
        "ARCHIVE_BUCKET_NAME",
        "ARCHIVE_PREFIX",
        "TTL_ATTRIBUTE_NAME",
        "CDK_OUTDIR",
        "CDK_SYNTH_NO_BUNDLING",
        "CDK_DEFAULT_ACCOUNT",
        "CDK_DEFAULT_REGION",
        "CDK_CONTEXT_JSON",
    ):
        env.pop(key, None)
    # Proxy variables are cleared in both cases for the same reason: no child
    # request may be routed anywhere the harness did not choose.
    for key in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"):
        env.pop(key, None)
        env.pop(key.lower(), None)
    env.update(
        {
            "AWS_REGION": "us-east-1",
            "AWS_DEFAULT_REGION": "us-east-1",
            "AWS_ACCESS_KEY_ID": "dummy",
            "AWS_SECRET_ACCESS_KEY": "dummy",
            "AWS_EC2_METADATA_DISABLED": "true",
            "AWS_CONFIG_FILE": os.devnull,
            "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
            "GOTOOLCHAIN": go_toolchain(),
        }
    )
    env.update(profile.endpoint_env())
    return env


def free_port(taken: set[int]) -> int:
    """Return a loopback port nothing is listening on right now."""
    while True:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.bind(("127.0.0.1", 0))
            port = int(probe.getsockname()[1])
        if port in taken or port_open("127.0.0.1", port):
            continue
        taken.add(port)
        return port


def verify_topology(harness: Harness, profile: LocalProfile) -> None:
    """Prove every declared backend answers before any example runs.

    Readiness is observed the way the examples will observe it — over the network,
    at the URL this run was handed — and each service is probed with the protocol
    the examples use, so "the endpoint variable is set" is never mistaken for "the
    backend works".
    """
    wait_for_dynamodb_local(harness, profile.url("dynamodb"))
    print(f"  PASS  DynamoDB Local answers at {profile.url('dynamodb')}")
    wait_for_http(f"{profile.url('kms').rstrip('/')}/moto-api/")
    print(f"  PASS  moto answers at {profile.url('kms')} (KMS and STS)")
    host, port = profile.host_port("s3")
    wait_for_port(port, host)
    print(f"  PASS  s3proxy listens at {profile.url('s3')}")
    host, port = profile.host_port("sqs")
    wait_for_port(port, host)
    print(f"  PASS  ElasticMQ listens at {profile.url('sqs')}")
    hosts = {profile.host_port(service) for service in REQUIRED_ENDPOINTS}
    if len({port for _host, port in hosts}) < len(REQUIRED_ENDPOINTS) - 1:
        raise HarnessFailure(
            f"the declared topology gives distinct services the same port: {sorted(hosts)}"
        )
    print(
        "  PASS  every declared backend is reachable exactly where this run was told it is"
    )


def wait_for_dynamodb_local(harness: Harness, endpoint: str, seconds: int = 120) -> None:
    deadline = time.monotonic() + seconds
    last = ""
    while time.monotonic() < deadline:
        result = harness.run(
            [
                "go",
                "run",
                "./internal/dynamodbprobe/cmd/dynamodb-local-check",
                "-endpoint",
                endpoint,
            ],
            timeout=180,
            check=False,
        )
        if result.returncode == 0:
            return
        last = _combined_output(result)
        time.sleep(1)
    raise HarnessFailure(f"DynamoDB Local did not become ready at {endpoint}", last)


def wait_for_http(url: str, seconds: int = 120) -> None:
    deadline = time.monotonic() + seconds
    last = ""
    # An inherited proxy must not be able to intercept this readiness probe.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    while time.monotonic() < deadline:
        try:
            with opener.open(url, timeout=2) as response:
                if response.status == 200:
                    return
                last = f"HTTP {response.status}"
        except (urllib.error.URLError, OSError) as exc:
            last = str(exc)
        time.sleep(0.5)
    raise HarnessFailure(f"local service did not answer at {url}", last)


def wait_for_port(port: int, host: str = "127.0.0.1", seconds: int = 120) -> None:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if port_open(host, port):
            return
        time.sleep(0.5)
    raise HarnessFailure(f"local service did not start listening at {host}:{port}")


def preflight(harness: Harness, profile: LocalProfile) -> None:
    for service in REQUIRED_ENDPOINTS:
        endpoint = profile.url(service)
        for name in profile.endpoints[service].env:
            resolved = harness.env.get(name)
            if resolved != endpoint:
                raise HarnessFailure(f"{name} is {resolved!r}; the harness must own it ({endpoint})")
    print(
        "  PASS  harness owns every endpoint override (DynamoDB, KMS, STS, S3, SQS) "
        "and the static dummy credentials"
    )

    port = int(harness.ports["http"])
    if port_open("127.0.0.1", port):
        raise HarnessFailure(
            f"port {port} (http) is already in use; stop the process that holds it"
        )
    print("  PASS  the multi-tenant example's HTTP port is free")

    flags: list[str] = []
    for service in REQUIRED_ENDPOINTS:
        flags.extend([f"-{service}", profile.url(service)])
    probe = harness.run(
        ["go", "run", "./scripts/local/cmd/examples-local-preflight", *flags],
        timeout=300,
    )
    for line in probe.stdout.strip().splitlines():
        print(f"  PASS  {line.removeprefix('preflight: ')}")


def pip_wheelhouse() -> Path | None:
    """The directory pip installs from when the run has no index.

    The contained path serves wheels from the replay authority, so it needs no
    wheelhouse. A host run has no authority, so the provisioning phase collects
    the same distributions into the policy's declared cache directory and the
    execution phase resolves from it with the index disabled.
    """
    cache = (os.environ.get("PIP_CACHE_DIR") or "").strip()
    if not cache:
        return None
    path = Path(cache).parent / "wheelhouse"
    path.mkdir(parents=True, exist_ok=True)
    return path


def python_handler_projects() -> list[tuple[Path, list[str]]]:
    """Each Python handler project and the runtime dependencies it declares.

    Read from the projects' own ``pyproject.toml`` files rather than restated
    here: the same files the runtime driver installs from are the ones the
    provisioning phase collects wheels for, so a changed pin changes both. They
    are kept per project because two examples pin different versions of the same
    distribution, and one resolution over the union would refuse both.
    """
    projects: list[tuple[Path, list[str]]] = []
    for manifest in sorted((ROOT / "examples").rglob("pyproject.toml")):
        try:
            declared = tomllib.loads(manifest.read_text(encoding="utf-8"))
        except (OSError, tomllib.TOMLDecodeError) as exc:
            raise HarnessFailure(f"cannot read {manifest}: {exc}") from exc
        dependencies = [
            str(item) for item in (declared.get("project") or {}).get("dependencies") or []
        ]
        if dependencies:
            projects.append((manifest.parent, dependencies))
    return projects


def prepare(harness: Harness, install: bool = True) -> None:
    """Install and prove the toolchains the rows need.

    ``install`` is what separates the two phases of a host run from a run that
    was handed a clean, already-provisioned workspace. In the provisioning phase
    the install is unconditional: a checkout can carry a ``node_modules`` from an
    earlier run on another platform, and "the directory exists" is not the same
    statement as "these are this platform's binaries". A contained run always
    starts from a fresh clone, so it takes the conditional path.
    """
    tsx = ROOT / "ts" / "node_modules" / ".bin" / "tsx"
    if install or not tsx.exists():
        print("  ... installing the TypeScript example toolchain (npm ci)")
        harness.run(["npm", "--prefix", "ts", "ci", "--ignore-scripts"], timeout=1800)
    if not tsx.exists():
        raise HarnessFailure(f"TypeScript runner is still missing after npm ci: {tsx}")

    # The cdk-multilang Node and archive handlers import the built TypeScript
    # runtime (ts/dist), exactly as the deployed bundles do. A clean checkout has
    # only the sources, so build the package before any handler is bundled.
    ts_dist = ROOT / "ts" / "dist" / "index.js"
    if install or not ts_dist.exists():
        print("  ... building the TypeScript runtime (npm run build)")
        harness.run(["npm", "--prefix", "ts", "run", "build"], timeout=1800)
    if not ts_dist.exists():
        raise HarnessFailure(f"TypeScript runtime build produced no {ts_dist}")

    # The cdk-multilang Node reader resolves @aws-sdk/client-dynamodb from the
    # example's own dependency tree, which a clean checkout does not have.
    example_sdk = (
        ROOT / "examples" / "cdk-multilang" / "node_modules" / "@aws-sdk" / "client-dynamodb"
    )
    if install or not example_sdk.is_dir():
        print("  ... installing the cdk-multilang example toolchain (npm ci)")
        harness.run(
            ["npm", "--prefix", "examples/cdk-multilang", "ci", "--ignore-scripts"],
            timeout=1800,
        )
    if not example_sdk.is_dir():
        raise HarnessFailure(f"cdk-multilang dependencies are still missing after npm ci: {example_sdk}")

    if install:
        # Python is the third package manager in the tree. ``uv`` rows resolve the
        # ``py`` project's own lock into ``py/.venv``; the cdk-multilang handler
        # projects declare runtime dependencies that the harness installs into a
        # per-run target directory. Both are downloads, so both happen here, in
        # the phase that may resolve names, and are handed to the execution phase
        # as a synced project and a wheelhouse.
        print("  ... syncing the Python project (uv sync)")
        # `--all-extras` is what the `py` gate's own sync asks for, and the dev
        # extra is what carries `ruff` and `pytest`. Syncing the library alone
        # would leave a workspace whose environment the lint and format gates
        # then refuse to re-sync, because a `.venv` already exists.
        harness.run(["uv", "--directory", "py", "sync", "--all-extras"], timeout=1800)
        wheelhouse = pip_wheelhouse()
        if wheelhouse is not None:
            for project, dependencies in python_handler_projects():
                print(f"  ... collecting handler wheels for {project.relative_to(ROOT)}")
                harness.run(
                    [
                        "python3",
                        "-m",
                        "pip",
                        "download",
                        "--quiet",
                        "--disable-pip-version-check",
                        "--only-binary=:all:",
                        "--dest",
                        str(wheelhouse),
                        *dependencies,
                    ],
                    timeout=1800,
                )

    if install:
        # Every module in the tree, not just the one the preflight imports: the
        # examples include their own modules (``examples/blog`` replaces the root
        # module and resolves its own graph), and a row that needs a package the
        # provisioning phase never fetched would fail in the execution phase with
        # the resolver's refusal rather than a test result.
        for module in sorted({ROOT, *(path.parent for path in ROOT.glob("examples/**/go.mod"))}):
            print(f"  ... populating the module cache for {module.relative_to(ROOT) or '.'}")
            harness.run(
                ["go", "mod", "download", "all"],
                cwd=module,
                timeout=1800,
            )

    # Provision the envelope key and prove the local KMS wraps and unwraps a
    # data key with the framework's EncryptionContext before any example runs.
    key = harness.run(
        ["go", "run", "./scripts/local/cmd/examples-local-kms-key"],
        timeout=300,
    )
    key_arn = key.stdout.strip().splitlines()[-1] if key.stdout.strip() else ""
    if not key_arn.startswith("arn:"):
        raise HarnessFailure("the local KMS did not return a key ARN", _combined_output(key))
    harness.env["KMS_KEY_ARN"] = key_arn
    print(f"  PASS  local KMS envelope key ready ({key_arn})")


# --- runners ----------------------------------------------------------------


def run_go_encryption(harness: Harness) -> str:
    result = harness.run(
        ["go", "run", "./examples/encryption"],
        env={"DYNAMORM_ENCRYPTION_CREATE_TABLE": "1"},
    )
    output = _combined_output(result)
    label = "examples/encryption"
    expect_output(
        output,
        [
            'decrypted secret: "hello from theorydb"',
            'plaintext round-trip: "hello from theorydb" == "hello from theorydb"',
            "stored attribute is ciphertext: envelope v=2",
            "OK: KMS envelope round-trip encrypted on write and decrypted on read",
        ],
        label,
    )
    reject_output(
        output,
        ["decrypt assertion failed", "stored ciphertext contains the plaintext"],
        label,
    )
    return "real KMS GenerateDataKey/Decrypt; plaintext round-trip and stored-ciphertext assertions"


def run_go_local_quickstart(harness: Harness) -> str:
    result = harness.run(["go", "run", "./examples/local-quickstart"])
    expect_output(
        result.stdout,
        [
            "created note NOTE#local",
            'read note: title="Hello TableTheory" value=42',
            'updated note: title="Hello TableTheory (updated)"',
            "deleted note NOTE#local",
            "OK: TableTheory Go quickstart CRUD against DynamoDB Local succeeded",
        ],
        "local-quickstart",
    )
    return "5 CRUD output checks"


def run_shell_cdk_multilang_local(harness: Harness) -> str:
    result = harness.run(["bash", "examples/cdk-multilang/local/run-local.sh"])
    expect_output(
        result.stdout,
        [
            "go: wrote demo#1/v1 (lang=go, secret encrypted)",
            "node: read demo#1/v1 value=shared-value lang=go secret=<decrypted>",
            "python: read demo#1/v1 value='shared-value' lang='go' secret=<decrypted>",
            "LOCAL CROSS-LANGUAGE NO-DRIFT: PASS",
        ],
        "cdk-multilang local",
    )
    return "drift check + Go/TS/Py round-trip with a decrypted KMS secret"


def run_ts_local(harness: Harness) -> str:
    tsx = ROOT / "ts" / "node_modules" / ".bin" / "tsx"
    result = harness.run([str(tsx), "ts/examples/local.ts"])
    expect_output(
        result.stdout,
        [
            "created:",
            "query page1:",
            "nickname: 'Alice'",
            "query page2: []",
            "updated:",
            "nickname: 'Alicia'",
            "version: '1'",
            "deleted",
        ],
        "ts/examples/local.ts",
    )
    return "create/get/query/update/delete checks"


def _run_scripted_cli(
    harness: Harness,
    example: str,
    expected: list[str],
    *,
    env: dict | None = None,
) -> str:
    transcript_path = ROOT / "examples" / "basic" / example / "transcript.txt"
    if not transcript_path.is_file():
        raise HarnessFailure(f"missing scripted transcript: {transcript_path}")
    transcript = transcript_path.read_text(encoding="utf-8")
    result = harness.run(
        ["go", "run", "."],
        cwd=ROOT / "examples" / "basic" / example,
        input=transcript,
        env=env,
    )
    output = _combined_output(result)
    label = f"examples/basic/{example}"
    expect_output(output, expected, label)
    reject_output(
        output,
        ["Error:", "panic:", "exit status", "Failed to initialize app"],
        label,
    )
    return output


def run_basic_todo(harness: Harness) -> str:
    output = _run_scripted_cli(
        harness,
        "todo",
        [
            "🚀 Welcome to TableTheory Todo App!",
            "✅ Created todo: Ship the local harness",
            "✅ Created todo: Verify GSIs in notes and contacts",
            "1. [ ] Ship the local harness",
            "1. [✓] Ship the local harness",
            "2. [ ] Verify GSIs in notes and contacts",
            "✅ Todo deleted successfully",
            "👋 Goodbye!",
        ],
    )
    deleted_tail = _after(output, "✅ Todo deleted successfully", "todo transcript")
    expect_output(
        deleted_tail,
        ["1. [✓] Ship the local harness"],
        "todo transcript after delete",
    )
    reject_output(
        deleted_tail,
        ["Verify GSIs in notes and contacts"],
        "todo transcript after delete",
    )
    return "8 transcript checks (create/list/update/delete)"


def run_basic_notes(harness: Harness) -> str:
    output = _run_scripted_cli(
        harness,
        "notes",
        [
            "🗒️  Welcome to TableTheory Notes App!",
            "Logged in as: harness-user",
            "✅ Created note: TableTheory local notes",
            "✅ Created note: Personal note",
            "Notes in 'work' (1 notes):",
            "TableTheory local notes (work)",
            "Notes tagged 'golang' (1 notes):",
            "Notes from last 1 days (2 notes):",
            "✅ Note updated successfully",
            "Total Notes: 2",
            "Total Words: 9",
            "Average Words/Note: 4",
            "Pinned Notes: 1",
            "✅ Note deleted successfully",
            "Your Notes (1 notes):",
            "👋 Goodbye!",
        ],
        env={"USER": "harness-user"},
    )
    # The gsi-user and gsi-category reads must not bring the personal note into
    # the work category listing.
    work_section = output.split("Notes in 'work'", 1)[1].split("Notes tagged", 1)[0]
    expect_output(work_section, ["TableTheory local notes"], "notes work category")
    reject_output(work_section, ["Personal note"], "notes work category")

    deleted_tail = _after(output, "✅ Note deleted successfully", "notes transcript")
    expect_output(
        deleted_tail,
        ["Your Notes (1 notes):", "TableTheory local notes"],
        "notes transcript after delete",
    )
    reject_output(deleted_tail, ["Personal note"], "notes transcript after delete")
    return "15 transcript checks (CRUD + gsi-user + gsi-category)"


def run_basic_contacts(harness: Harness) -> str:
    output = _run_scripted_cli(
        harness,
        "contacts",
        [
            "📇 Welcome to TableTheory Contacts App!",
            "Organization: org-harness",
            "✅ Created contact: Jane Doe",
            "Contact found (1 contacts):",
            "   📧 jane@example.com | 📱 5550101",
            "Contacts with phone 555-0101 (1 contacts):",
            "Contacts named 'Doe Jane' (1 contacts):",
            "1. ⭐ Jane Doe at Acme Corp",
            "Favorite Contacts (1 contacts):",
            "✅ Contact deleted successfully",
        ],
        env={"ORG_ID": "org-harness"},
    )
    deleted_tail = _after(output, "✅ Contact deleted successfully", "contacts transcript")
    expect_output(deleted_tail, ["No contacts found"], "contacts transcript after delete")
    reject_output(deleted_tail, ["jane@example.com"], "contacts transcript after delete")
    return "11 transcript checks (CRUD + gsi-email + gsi-phone + gsi-name)"


def _after(output: str, marker: str, label: str) -> str:
    if marker not in output:
        raise HarnessFailure(f"{label}: expected marker not observed: {marker!r}", output)
    return output.split(marker, 1)[1]


def run_py_local_crud(harness: Harness) -> str:
    result = harness.run(
        ["uv", "--directory", "py", "run", "python", "examples/local_crud.py"]
    )
    expect_output(
        result.stdout,
        [
            "get: Note(pk='A', sk='010', value=Decimal('10'))",
            "query begins_with('0'):",
            "sk='001', value=Decimal('1')",
            "sk='010', value=Decimal('10')",
        ],
        "py/examples/local_crud.py",
    )
    query_line = next(
        (line for line in result.stdout.splitlines() if line.startswith("query begins_with('0'):")),
        "",
    )
    if "sk='100'" in query_line:
        raise HarnessFailure(
            "py/examples/local_crud.py: begins_with query returned a sort key outside the prefix",
            query_line,
        )
    return "put/get/begins_with checks"


def run_go_initialization_local(harness: Harness) -> str:
    result = harness.run(["go", "run", "./examples/initialization", "-mode", "local"])
    endpoint = harness.env["DYNAMODB_ENDPOINT"]
    expect_output(
        result.stdout,
        [
            "1. Local Development (DynamoDB Local)",
            f"✓ Initialized successfully against {endpoint}",
            "✓ real round-trip: wrote and read INIT#local#",
        ],
        "examples/initialization",
    )
    reject_output(
        result.stdout,
        ["AWS Environment", "AWS init failed", "✗"],
        "examples/initialization",
    )
    return "real local write + read; cloud modes excluded"


def run_go_typed(harness: Harness) -> str:
    result = harness.run(["go", "run", "./examples/typed-go"])
    expect_output(
        result.stdout,
        [
            "OK: typed-go typedFlow wrote and updated TENANT#demo/USER#ada",
            'name="Ada Lovelace"',
            "matches=1",
        ],
        "examples/typed-go",
    )
    return "create/get/update/query through the typed API"


def run_go_loose_examples(harness: Harness) -> str:
    result = harness.run(["go", "run", "./examples/drivers"])
    expect_output(
        result.stdout,
        [
            "List operations demonstrated successfully!",
            "Found 1 customers for tenant",
            "Customer has 1 orders",
            (
                "OK: loose examples drove conditional helpers, transaction builder, "
                + "batch get (4 invoices), list operations (5 tags), embedded structs "
                + "(1 orders) and the FaceTheory TTL cache on DynamoDB Local"
            ),
        ],
        "examples/drivers",
    )
    return "6 loose snippets with seeded rows and read-back assertions"


RELEASE_STATE_LINE = (
    "release-state: actual=RELEASE#service-a/ACTUAL version=8 status=active "
    "event=EVENT#2026-04-24T19:00:00Z#rel_002 outbox=OUTBOX#lambda-alias#rel_002"
)


def _expect_release_state(output: str, label: str) -> str:
    expect_output(output, [RELEASE_STATE_LINE], label)
    reject_output(output, ["want ", "Error", "panic"], label)
    return "real TransactWrite + read-back + stale-version refusal"


def run_go_release_state(harness: Harness) -> str:
    result = harness.run(["go", "run", "./examples/release-state"])
    return _expect_release_state(result.stdout, "examples/release-state")


def run_go_atomic_primitives(harness: Harness) -> str:
    result = harness.run(["go", "run", "./examples/atomic-primitives"])
    expect_output(
        result.stdout,
        [
            "timestamps: created_at_kept=true updated_at_advanced=true owned_at_kept=true",
            "increment: sequence=[1 2 3]",
            "advance: first=true backward_no_advance=true held=1767225600",
            (
                "OK: TableTheory opt-in timestamps, atomic increment and "
                + "monotonic advance against DynamoDB Local"
            ),
        ],
        "examples/atomic-primitives",
    )
    reject_output(result.stdout, ["FAIL", "panic"], "examples/atomic-primitives")
    return "real PutItem/UpdateItem round trips: opt-in timestamps, atomic increment, monotonic advance"


def run_ts_release_state(harness: Harness) -> str:
    tsx = ROOT / "ts" / "node_modules" / ".bin" / "tsx"
    result = harness.run([str(tsx), "ts/examples/release-state.ts"])
    return _expect_release_state(result.stdout, "ts/examples/release-state.ts")


def run_py_release_state(harness: Harness) -> str:
    result = harness.run(
        ["uv", "--directory", "py", "run", "python", "examples/release_state.py"]
    )
    return _expect_release_state(result.stdout, "py/examples/release_state.py")


def run_py_gsi_query(harness: Harness) -> str:
    result = harness.run(
        ["uv", "--directory", "py", "run", "python", "examples/gsi_query.py"]
    )
    expect_output(
        result.stdout,
        ["gsi_items=1 email=ada@example.com"],
        "py/examples/gsi_query.py",
    )
    return "real GSI query returning only the matching partition"


def run_go_library_demos(harness: Harness) -> str:
    planner = harness.run(["go", "run", "./examples/optimization"])
    expect_output(
        planner.stdout,
        [
            "=== TableTheory Query Optimizer Examples ===",
            "Example 1: Efficient Query with Partition Key",
            "Operation: Query",
            "Optimization Hints:",
            "Example 8: Adaptive Optimization Demo",
            "Query Statistics:",
            "Executions: 20",
            "After clearing cache:",
        ],
        "examples/optimization",
    )

    expected = {
        "TestGetUser",
        "TestGetUser_NotFound",
        "TestGetActiveUsers",
        "TestCreateUser",
        "TestDeactivateUser",
        "TestWithMatchedBy",
    }
    _, passed, _ = _go_test_json(
        harness, ["./examples/testing"], cwd=ROOT, label="examples/testing"
    )
    missing = sorted(expected - passed)
    if missing:
        raise HarnessFailure(
            f"examples/testing: tests did not run: {', '.join(missing)}"
        )
    return f"query-planner demo + {len(expected)} mock-based tests passed"


def run_multi_tenant_token(harness: Harness) -> str:
    base, process, log = _start_multi_tenant_server(harness)
    try:
        _wait_for_health(harness, process, base)
        slug = f"token-{uuid.uuid4().hex[:12]}"
        status, body = http_request(
            "POST",
            f"{base}/organizations",
            payload={
                "name": "Token Corp",
                "slug": slug,
                "owner_email": "owner@token.example.test",
                "owner_password": TOKEN_ROW_PASSWORD,
            },
        )
        expect_status(status, 200, "POST /organizations before the token CLI", body)

        result = harness.run(
            [
                "go",
                "run",
                "./cmd/token",
                "-base-url",
                base,
                "-org",
                slug,
                "-email",
                "owner@token.example.test",
                "-password",
                TOKEN_ROW_PASSWORD,
            ],
            cwd=MULTI_TENANT,
        )
        lines = [line.strip() for line in result.stdout.splitlines() if line.strip()]
        if not lines:
            raise HarnessFailure("cmd/token produced no token", _combined_output(result))
        token = lines[-1]
        if not token.startswith("eyJ"):
            raise HarnessFailure(f"cmd/token printed something that is not a JWT: {token[:16]!r}", token)

        header, payload = decode_jwt(token)
        if header.get("alg") != "HS256":
            raise HarnessFailure(f"cmd/token: expected HS256, got {header.get('alg')!r}", token)
        if payload.get("iss") != MULTI_TENANT_ISSUER or payload.get("aud") != MULTI_TENANT_AUDIENCE:
            raise HarnessFailure(
                "cmd/token: the issued token must name this service's issuer and audience", token
            )
        if not payload.get("jti"):
            raise HarnessFailure("cmd/token: the issued token must name its session", token)
        for claim in ("sub", "org"):
            if not payload.get(claim):
                raise HarnessFailure(f"cmd/token: claim {claim} is missing", token)
        if not isinstance(payload.get("iat"), int) or not isinstance(payload.get("exp"), int):
            raise HarnessFailure("cmd/token: iat/exp claims are not integers", token)
        if payload["exp"] <= payload["iat"]:
            raise HarnessFailure("cmd/token: exp must be after iat", token)

        # The CLI cannot mint: it has no secret, and the client refuses to run
        # with incomplete arguments.
        refusal = harness.run(["go", "run", "./cmd/token"], cwd=MULTI_TENANT, check=False)
        if refusal.returncode == 0:
            raise HarnessFailure(
                "cmd/token: incomplete arguments exited 0; the CLI must refuse them",
                _combined_output(refusal),
            )
        expect_output(
            _combined_output(refusal),
            ["usage: token -base-url <url> -org <slug> -email <email> -password <password>"],
            "cmd/token refusal",
        )

        wrong_password = harness.run(
            [
                "go",
                "run",
                "./cmd/token",
                "-base-url",
                base,
                "-org",
                slug,
                "-email",
                "owner@token.example.test",
                "-password",
                "not-the-password",
            ],
            cwd=MULTI_TENANT,
            check=False,
        )
        if wrong_password.returncode == 0:
            raise HarnessFailure(
                "cmd/token: a wrong password exited 0; the exchange must refuse it",
                _combined_output(wrong_password),
            )
        return "server-issued token claims + client refusals"
    finally:
        _stop_multi_tenant_server(process, log)


def _go_test_json(
    harness: Harness, args: list[str], *, cwd: Path, label: str
) -> tuple[subprocess.CompletedProcess, set[str], set[str]]:
    result = harness.run(
        ["go", "test", "-count=1", "-json", *args],
        cwd=cwd,
        timeout=harness.timeout,
        check=False,
    )
    passed: set[str] = set()
    skipped: set[str] = set()
    for line in result.stdout.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        action = event.get("Action")
        test = event.get("Test")
        if action == "pass" and test:
            passed.add(test)
        elif action == "skip" and test:
            skipped.add(test)

    if skipped:
        raise HarnessFailure(
            f"{label}: {len(skipped)} test(s) skipped; a skip is a failure: {', '.join(sorted(skipped))}",
            _combined_output(result),
        )
    if result.returncode != 0:
        raise HarnessFailure(f"{label}: go test exited {result.returncode}", _combined_output(result))
    return result, passed, skipped


def run_multi_tenant_lambda(harness: Harness) -> str:
    expected = {
        "TestAPIGatewayRouteMatrix",
        "TestLocalHTTPRouteMatrix",
        "TestWarmWrongSecretsReuseTheCachedVerifier",
    }
    pattern = "^(" + "|".join(sorted(expected)) + ")$"
    _, passed, _ = _go_test_json(
        harness,
        ["-run", pattern, "./cmd/lambda"],
        cwd=MULTI_TENANT,
        label="multi-tenant route matrix",
    )
    missing = sorted(expected - passed)
    if missing:
        raise HarnessFailure(f"multi-tenant route matrix: tests did not run: {', '.join(missing)}")
    return f"{len(expected)} route-matrix tests passed"


def run_multi_tenant_module_tests(harness: Harness) -> str:
    for required in ("auth", "handlers", "cmd/lambda", "cmd/local", "tests"):
        if not (MULTI_TENANT / required).is_dir():
            raise HarnessFailure(f"multi-tenant module is missing package {required}")
    # One package at a time. The module's packages share the example's table
    # names and each package deletes the tables it created when it finishes
    # (internal/testdb provisions them through the create identity and never
    # deletes a table it merely adopted), so two packages at once would have one
    # delete a table the other is still using. The repository's example-
    # integration lane runs the module the same way.
    _, passed, _ = _go_test_json(
        harness, ["-p", "1", "./..."], cwd=MULTI_TENANT, label="multi-tenant module tests"
    )
    required_tests = {
        "TestAPIGatewayRouteMatrix",
        "TestLocalHTTPRouteMatrix",
        "TestWarmWrongSecretsReuseTheCachedVerifier",
        "TestCreateOrganization",
    }
    missing = sorted(required_tests - passed)
    if missing:
        raise HarnessFailure(
            f"multi-tenant module tests: tests did not run: {', '.join(missing)}"
        )
    return f"{len(passed)} tests passed across the module"


def run_multi_tenant_http(harness: Harness) -> str:
    base, process, log = _start_multi_tenant_server(harness)
    try:
        _wait_for_health(harness, process, base)
        status, body = http_request("GET", f"{base}/health")
        expect_status(status, 200, "GET /health", body)
        if body.strip() != "OK":
            raise HarnessFailure(f"GET /health returned {body!r}, expected 'OK'")

        missing_org = urllib.parse.quote("org#missing", safe="")
        status, body = http_request("GET", f"{base}/organizations/{missing_org}/users")
        expect_status(status, 401, "unauthenticated request", body)

        wrong_secret = forge_token(
            {
                "sub": "user#forged",
                "org": "org#forged",
                "iss": MULTI_TENANT_ISSUER,
                "aud": MULTI_TENANT_AUDIENCE,
                "jti": "forged-session",
                "exp": int(time.time()) + 3600,
            },
            "not-the-server-secret",
        )
        status, body = http_request(
            "GET", f"{base}/organizations/{missing_org}/users", token=wrong_secret
        )
        expect_status(status, 401, "request with a token signed by another secret", body)

        slug = f"harness-{uuid.uuid4().hex[:12]}"
        status, body = http_request(
            "POST",
            f"{base}/organizations",
            payload={
                "name": "Harness Corp",
                "slug": slug,
                "owner_email": "owner@harness.example.test",
                "owner_password": HTTP_ROW_PASSWORD,
            },
        )
        expect_status(status, 200, "POST /organizations", body)
        org = _json_body(body, "POST /organizations")
        org_id = str(org.get("id", ""))
        owner_id = str(org.get("owner_id", ""))
        if not org_id.startswith("org#") or not owner_id.startswith("user#"):
            raise HarnessFailure("POST /organizations: response is missing id/owner_id", body)
        if org.get("slug") != slug or org.get("status") != "active":
            raise HarnessFailure("POST /organizations: response does not carry the created state", body)

        # Even holding the server's own signing secret is not identity: a token
        # that names no session the server created is refused.
        own_secret_forgery = forge_token(
            {
                "sub": owner_id,
                "org": org_id,
                "iss": MULTI_TENANT_ISSUER,
                "aud": MULTI_TENANT_AUDIENCE,
                "jti": "session-the-server-never-issued",
                "exp": int(time.time()) + 3600,
            },
            harness.jwt_secret,
        )
        quoted_org = urllib.parse.quote(org_id, safe="")
        status, body = http_request(
            "GET", f"{base}/organizations/{quoted_org}", token=own_secret_forgery
        )
        expect_status(status, 401, "forgery signed with the server's own secret", body)

        owner_token = sign_in(base, slug, "owner@harness.example.test", HTTP_ROW_PASSWORD)

        status, body = http_request("GET", f"{base}/organizations/{quoted_org}", token=owner_token)
        expect_status(status, 200, "GET /organizations/{id} as its owner", body)
        fetched = _json_body(body, "GET /organizations/{id}")
        if fetched.get("id") != org_id or fetched.get("slug") != slug:
            raise HarnessFailure("GET /organizations/{id}: stored organization does not match", body)

        status, body = http_request(
            "GET", f"{base}/organizations/{quoted_org}/users", token=owner_token
        )
        expect_status(status, 200, "GET /organizations/{id}/users as its owner", body)
        users = _json_body(body, "GET /organizations/{id}/users")
        if not isinstance(users, list) or not any(
            user.get("user_id") == owner_id and user.get("role") == "owner" for user in users
        ):
            raise HarnessFailure("GET /organizations/{id}/users: owner is not listed", body)

        other_org = urllib.parse.quote("org#other", safe="")
        status, body = http_request(
            "GET", f"{base}/organizations/{other_org}/users", token=owner_token
        )
        expect_status(status, 404, "cross-tenant read", body)

        # A foreign tenant's organization must not appear in this caller's
        # listing: the listing is scoped to the caller's own memberships.
        status, body = http_request("GET", f"{base}/organizations", token=owner_token)
        expect_status(status, 200, "GET /organizations", body)
        listed = _json_body(body, "GET /organizations")
        if not isinstance(listed, list) or not any(item.get("id") == org_id for item in listed):
            raise HarnessFailure("GET /organizations: created organization is not listed", body)
        if any(item.get("id") != org_id for item in listed):
            raise HarnessFailure(
                "GET /organizations: the listing must contain only the caller's organizations", body
            )

        # Revocation ends the session: the same token stops being identity.
        status, body = http_request(
            "DELETE", f"{base}/sessions/current", token=owner_token
        )
        expect_status(status, 204, "DELETE /sessions/current", body)
        status, body = http_request("GET", f"{base}/organizations/{quoted_org}", token=owner_token)
        expect_status(status, 401, "read with a revoked session", body)

        # The credential still works: a fresh exchange issues a new session.
        sign_in(base, slug, "owner@harness.example.test", HTTP_ROW_PASSWORD)
        return "13 HTTP assertions"
    finally:
        _stop_multi_tenant_server(process, log)


def _start_multi_tenant_server(harness: Harness):
    """Start the multi-tenant local server for one row.

    The server's signing secret is the run's generated value, so the harness
    holds it only in memory and every row that starts a server shares it.
    """
    port = int(harness.ports["http"])
    base = f"http://127.0.0.1:{port}"
    env = dict(harness.env)
    env.update(
        {
            "JWT_SECRET": harness.jwt_secret,
            "MULTI_TENANT_LISTEN_ADDR": f"127.0.0.1:{port}",
        }
    )
    log = tempfile.NamedTemporaryFile(prefix="tabletheory-multi-tenant-", suffix=".log", delete=False)
    process = subprocess.Popen(
        ["go", "run", "./cmd/local"],
        cwd=str(MULTI_TENANT),
        env=env,
        stdout=log,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    return base, process, log


def _stop_multi_tenant_server(process: subprocess.Popen, log) -> None:
    """Stop one row's server and assert the startup banner it must have logged."""
    _stop_process(process)
    log.flush()
    log.close()
    with open(log.name, encoding="utf-8", errors="replace") as handle:
        server_log = handle.read()
    try:
        os.unlink(log.name)
    except FileNotFoundError:
        pass
    expect_output(
        server_log,
        ["Tables created successfully", "Multi-tenant SaaS API starting on 127.0.0.1:"],
        "multi-tenant server startup",
    )


def _json_body(body: str, label: str):
    try:
        return json.loads(body)
    except json.JSONDecodeError as exc:
        raise HarnessFailure(f"{label}: response is not JSON: {exc}", body) from exc


def _wait_for_health(harness: Harness, process: subprocess.Popen, base: str) -> None:
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise HarnessFailure(f"multi-tenant server exited early (code {process.returncode})")
        try:
            status, _ = http_request("GET", f"{base}/health", timeout=2)
        except HarnessFailure:
            status = 0
        if status == 200:
            return
        time.sleep(0.25)
    raise HarnessFailure(f"multi-tenant server did not become healthy at {base}")


def _stop_process(process: subprocess.Popen) -> None:
    if process.poll() is not None:
        return
    try:
        os.killpg(os.getpgid(process.pid), signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        process.wait(timeout=15)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(process.pid), signal.SIGKILL)
        except ProcessLookupError:
            # The process group can exit between the wait timeout and this kill;
            # SIGKILL then has no target, which is the outcome it was sent for.
            pass
        process.wait(timeout=15)


# --- Lambda runtime rows -----------------------------------------------------


PAYMENT_JWT_SECRET = "tabletheory-local-payment-secret"
PAYMENT_MERCHANT = "merchant_local"
PAYMENT_QUERY_MERCHANT = "merchant_query"
PAYMENT_WEBHOOK_URL = "https://127.0.0.1:8443/hook"
LAMBDA_PARTNER_ROLE = "arn:aws:iam::123456789012:role/TableTheoryPartner1Role"
LAMBDA_PARTNER_EXTERNAL_ID = "tabletheory-local-external-id"


def _lambda_runtime(harness: Harness) -> lambda_runtime.LambdaRuntime:
    runtime = harness.runtime
    if not isinstance(runtime, lambda_runtime.LambdaRuntime):
        raise HarnessFailure("the Lambda runtime was not started")
    return runtime


def _fixture(harness: Harness, mode: str, **options: str) -> str:
    argv = ["go", "run", "./scripts/local/cmd/examples-local-payment-fixtures", "-mode", mode]
    for key, value in options.items():
        argv.extend([f"-{key.replace('_', '-')}", str(value)])
    result = harness.run(argv, timeout=300)
    return result.stdout.strip()


def _fixture_json(harness: Harness, mode: str, **options: str) -> dict:
    output = _fixture(harness, mode, **options)
    lines = [line for line in output.splitlines() if line.strip()]
    if not lines:
        raise HarnessFailure(f"fixture {mode} produced no output")
    try:
        return json.loads(lines[-1])
    except json.JSONDecodeError as exc:
        raise HarnessFailure(f"fixture {mode} output is not JSON: {exc}", output) from exc


STREAM_ARN_RE = re.compile(r"^arn:aws:dynamodb:[^:]+:\d{12}:table/.+/stream/.+$")
STREAM_EVENT_ID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)
S3_NOTIFICATION_EVENT_NAME = "ObjectCreated:Put"


def _stream_records(harness: Harness, mode: str, **options: object) -> dict:
    """Run the stream reader and return its last JSON line.

    The reader performs the write (and, for ``ttl-remove``, the delete) and
    reads the resulting records from DynamoDB Local Streams. A tool that prints
    a record without a real stream ARN, event id or sequence number is rejected
    by ``require_real_stream_event`` below.
    """
    argv = [
        "go",
        "run",
        "./scripts/local/cmd/examples-local-stream-event",
        "-mode",
        mode,
    ]
    for key, value in options.items():
        argv.extend([f"-{key.replace('_', '-')}", str(value)])
    result = harness.run(argv, timeout=300)
    lines = [line for line in result.stdout.splitlines() if line.strip()]
    if not lines:
        raise HarnessFailure(f"stream reader {mode} produced no output", _combined_output(result))
    try:
        return json.loads(lines[-1])
    except json.JSONDecodeError as exc:
        raise HarnessFailure(f"stream reader {mode} output is not JSON: {exc}", result.stdout) from exc


def require_real_stream_event(
    payload: dict,
    *,
    expected_event_name: str,
    pk: str | None = None,
    sk: str | None = None,
    pk_name: str = "pk",
    sk_name: str = "sk",
    label: str,
) -> dict:
    """Fail closed unless the record came from a real DynamoDB stream.

    The source marker, the stream ARN DescribeTable reported, the record's
    eventSourceARN, its event id and its sequence number must all be present and
    consistent. This is what keeps a resurrected fabricator from passing.
    """
    if not isinstance(payload, dict):
        raise HarnessFailure(f"{label}: stream reader returned {type(payload).__name__}")
    if payload.get("source") != "dynamodb-streams":
        raise HarnessFailure(
            f"{label}: the record was not read from DynamoDB Streams", json.dumps(payload)
        )
    stream_arn = payload.get("stream_arn") or ""
    if not STREAM_ARN_RE.match(stream_arn):
        raise HarnessFailure(f"{label}: stream ARN {stream_arn!r} is not a DynamoDB stream ARN")

    event = payload.get("event") or {}
    records = event.get("Records") or []
    if len(records) != 1:
        raise HarnessFailure(f"{label}: expected one stream record, got {len(records)}")
    record = records[0]
    if record.get("eventName") != expected_event_name:
        raise HarnessFailure(
            f"{label}: expected {expected_event_name}, got {record.get('eventName')!r}",
            json.dumps(record),
        )
    if record.get("eventSourceARN") != stream_arn:
        raise HarnessFailure(
            f"{label}: record eventSourceARN does not match the table's stream ARN",
            json.dumps(record),
        )
    event_id = record.get("eventID") or ""
    if not STREAM_EVENT_ID_RE.match(event_id) or event_id.startswith(("local-", "ttl-")):
        raise HarnessFailure(f"{label}: event id {event_id!r} is not a real stream event id")
    sequence = (record.get("dynamodb") or {}).get("SequenceNumber") or ""
    if not sequence:
        raise HarnessFailure(f"{label}: record has no stream sequence number")
    if payload.get("event_id") != event_id or payload.get("sequence_number") != sequence:
        raise HarnessFailure(f"{label}: reader metadata does not match its record")

    if pk is not None:
        keys = (record.get("dynamodb") or {}).get("Keys") or {}
        if (keys.get(pk_name) or {}).get("S") != pk:
            raise HarnessFailure(f"{label}: record partition key does not match {pk!r}")
    if sk is not None:
        keys = (record.get("dynamodb") or {}).get("Keys") or {}
        if (keys.get(sk_name) or {}).get("S") != sk:
            raise HarnessFailure(f"{label}: record sort key does not match {sk!r}")
    return record


def require_real_s3_notification(
    payload: dict,
    *,
    bucket: str,
    key: str,
    label: str,
) -> dict:
    """Fail closed unless a real S3 notification was delivered to a queue.

    The notification must carry the SQS message id, the dropped s3:TestEvent
    id, and the documented record shape. moto omits sequencer/userIdentity/
    requestParameters/responseElements, which the docs record as a local
    deviation; the fields the handler consumes are asserted.
    """
    if not isinstance(payload, dict):
        raise HarnessFailure(f"{label}: notification fixture returned {type(payload).__name__}")
    if payload.get("source") != "moto-s3-notification":
        raise HarnessFailure(f"{label}: the event was not an S3 notification")
    if not payload.get("message_id") or not payload.get("test_event_id"):
        raise HarnessFailure(
            f"{label}: missing SQS message id or the dropped s3:TestEvent id",
            json.dumps(payload),
        )

    notification = payload.get("notification") or {}
    records = notification.get("Records") or []
    if len(records) != 1:
        raise HarnessFailure(f"{label}: expected one S3 record, got {len(records)}")
    record = records[0]
    if record.get("eventSource") != "aws:s3":
        raise HarnessFailure(f"{label}: unexpected eventSource {record.get('eventSource')!r}")
    if record.get("eventName") != S3_NOTIFICATION_EVENT_NAME:
        raise HarnessFailure(
            f"{label}: expected {S3_NOTIFICATION_EVENT_NAME}, got {record.get('eventName')!r}"
        )

    entity = record.get("s3") or {}
    if entity.get("s3SchemaVersion") != "1.0":
        raise HarnessFailure(f"{label}: unexpected s3SchemaVersion {entity.get('s3SchemaVersion')!r}")
    bucket_block = entity.get("bucket") or {}
    if bucket_block.get("name") != bucket:
        raise HarnessFailure(f"{label}: notification names bucket {bucket_block.get('name')!r}")
    if bucket_block.get("arn") != f"arn:aws:s3:::{bucket}":
        raise HarnessFailure(f"{label}: notification bucket ARN is {bucket_block.get('arn')!r}")
    object_block = entity.get("object") or {}
    encoded_key = object_block.get("key") or ""
    if urllib.parse.unquote_plus(encoded_key) != key:
        raise HarnessFailure(
            f"{label}: notification key {encoded_key!r} does not decode to {key!r}"
        )
    if int(object_block.get("size") or 0) <= 0:
        raise HarnessFailure(f"{label}: notification object has no size")
    if not object_block.get("eTag"):
        raise HarnessFailure(f"{label}: notification object has no eTag")
    return record


def _api_event(
    path: str,
    method: str,
    token: str | None = None,
    body: dict | None = None,
    query: dict | None = None,
) -> dict:
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    return {
        "resource": path,
        "path": path,
        "httpMethod": method,
        "headers": headers,
        "queryStringParameters": query,
        "body": json.dumps(body) if body is not None else "",
        "isBase64Encoded": False,
    }


def _b64url_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def _claim_token(merchant_id: str, permissions: list[str]) -> str:
    now = int(time.time())
    header = _b64url_encode(
        json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode()
    )
    claims = {
        "merchant_id": merchant_id,
        "permissions": permissions,
        "iat": now,
        "exp": now + 3600,
    }
    payload = _b64url_encode(json.dumps(claims, separators=(",", ":")).encode())
    signature = hmac.new(
        PAYMENT_JWT_SECRET.encode(), f"{header}.{payload}".encode(), hashlib.sha256
    ).digest()
    return f"{header}.{payload}.{_b64url_encode(signature)}"


def _response_body(response: object, label: str) -> dict:
    if not isinstance(response, dict):
        raise HarnessFailure(f"{label}: response is not an object", json.dumps(response))
    body = response.get("body")
    if not isinstance(body, str):
        raise HarnessFailure(f"{label}: response has no string body", json.dumps(response))
    try:
        decoded = json.loads(body)
    except json.JSONDecodeError as exc:
        raise HarnessFailure(f"{label}: response body is not JSON: {exc}", body) from exc
    if not isinstance(decoded, dict):
        raise HarnessFailure(f"{label}: response body is not an object", body)
    return decoded


def _expect_status_code(response: object, expected: int, label: str) -> None:
    actual = response.get("statusCode") if isinstance(response, dict) else None
    if actual != expected:
        raise HarnessFailure(
            f"{label}: expected statusCode {expected}, got {actual}", json.dumps(response)
        )


def _require(condition: object, message: str, output: object = "") -> None:
    if not condition:
        raise HarnessFailure(message, output if isinstance(output, str) else json.dumps(output))


def run_lambda_go(harness: Harness) -> str:
    _fixture(harness, "provision")
    function = _lambda_runtime(harness).start_go(
        "lambda-go",
        "./examples/lambda",
        {
            "PARTNER1_ROLE_ARN": LAMBDA_PARTNER_ROLE,
            "PARTNER1_EXTERNAL_ID": LAMBDA_PARTNER_EXTERNAL_ID,
            "PARTNER1_REGION": "us-east-1",
            "PARTNER2_ROLE_ARN": LAMBDA_PARTNER_ROLE,
            "PARTNER2_EXTERNAL_ID": LAMBDA_PARTNER_EXTERNAL_ID,
            "PARTNER2_REGION": "us-east-1",
        },
    )

    base = function.invoke(
        {
            "partnerId": "",
            "action": "createPayment",
            "data": {"amount": 100.5, "currency": "USD", "partnerId": "base-partner"},
        }
    )
    _require(base.get("success") is True, "base createPayment failed", base)
    base_payment = base.get("data") or {}
    _require(base_payment.get("partner_id") == "base-partner", "base payment partner mismatch", base)
    _require(base_payment.get("amount") == 10050, "base payment amount mismatch", base)

    base_get = function.invoke(
        {
            "partnerId": "",
            "action": "getPayment",
            "data": {"paymentId": base_payment.get("id")},
        }
    )
    _require(base_get.get("success") is True, "base getPayment failed", base_get)
    _require((base_get.get("data") or {}).get("id") == base_payment.get("id"), "base get mismatch", base_get)

    partner = function.invoke(
        {
            "partnerId": "partner1",
            "action": "createPayment",
            "data": {"amount": 42.25, "currency": "EUR", "partnerId": "partner1"},
        }
    )
    _require(partner.get("success") is True, "partner createPayment failed", partner)
    partner_payment = partner.get("data") or {}
    _require(partner_payment.get("partner_id") == "partner1", "partner payment mismatch", partner)

    partner_get = function.invoke(
        {
            "partnerId": "partner1",
            "action": "getPayment",
            "data": {"paymentId": partner_payment.get("id")},
        }
    )
    _require(partner_get.get("success") is True, "partner getPayment failed", partner_get)
    _require(
        (partner_get.get("data") or {}).get("id") == partner_payment.get("id"),
        "partner get mismatch",
        partner_get,
    )

    unknown_action = function.invoke({"partnerId": "", "action": "deleteEverything", "data": {}})
    _require(unknown_action.get("success") is False, "unknown action was accepted", unknown_action)
    _require(unknown_action.get("error") == "unknown action", "unknown action error mismatch", unknown_action)

    unknown_partner = function.invoke(
        {"partnerId": "not-a-partner", "action": "getPayment", "data": {"paymentId": "missing"}}
    )
    _require(unknown_partner.get("success") is False, "unknown partner was accepted", unknown_partner)
    _require(
        "invalid partner" in str(unknown_partner.get("error", "")),
        "unknown partner error mismatch",
        unknown_partner,
    )

    return "base create/get + partner AssumeRole create/get + 2 refusals"


def run_payment_process(harness: Harness) -> str:
    _fixture(harness, "seed-merchant", merchant=PAYMENT_MERCHANT, webhook_url=PAYMENT_WEBHOOK_URL)
    function = _lambda_runtime(harness).start_go(
        "payment-process",
        "./examples/payment/lambda/process",
        {"JWT_SECRET": PAYMENT_JWT_SECRET},
    )
    token = _claim_token(PAYMENT_MERCHANT, ["payments:write"])

    function.mark_logs()
    response = function.invoke(
        _api_event(
            "/payments",
            "POST",
            token,
            {
                "amount": 12500,
                "currency": "USD",
                "payment_method": "card",
                "user_id": "user_local",
                "idempotency_key": f"idem-{uuid.uuid4().hex[:12]}",
            },
        )
    )
    _expect_status_code(response, 201, "process payment")
    body = _response_body(response, "process payment")
    _require(body.get("success") is True, "process payment did not succeed", body)
    payment = body.get("data") or {}
    _require(payment.get("status") == "succeeded", "payment status is not succeeded", body)
    _require(payment.get("amount") == 12500, "payment amount mismatch", body)
    _require(payment.get("merchant_id") == PAYMENT_MERCHANT, "payment merchant mismatch", body)

    logs = function.new_logs()
    expect_output(
        logs,
        ["refusing webhook destination", "address 127.0.0.1 is not public"],
        "payment webhook destination refusal",
    )

    denied = function.invoke(
        _api_event(
            "/payments",
            "POST",
            _claim_token(PAYMENT_MERCHANT, ["payments:read"]),
            {
                "amount": 12500,
                "currency": "USD",
                "payment_method": "card",
                "user_id": "user_local",
                "idempotency_key": f"idem-{uuid.uuid4().hex[:12]}",
            },
        )
    )
    _expect_status_code(denied, 403, "payment without the write permission")
    _require(
        _response_body(denied, "payment without the write permission").get("error") == "Payment not permitted",
        "permission denial message mismatch",
        denied,
    )

    unauthenticated = function.invoke(
        _api_event(
            "/payments",
            "POST",
            None,
            {
                "amount": 12500,
                "currency": "USD",
                "payment_method": "card",
                "user_id": "user_local",
            },
        )
    )
    _expect_status_code(unauthenticated, 401, "payment without a token")

    verify = _fixture_json(harness, "verify-payment", merchant=PAYMENT_MERCHANT)
    _require(verify.get("payments") == 1, "a refused request left a payment behind", verify)
    _require(verify.get("transactions") == 1, "transaction count mismatch", verify)
    _require(verify.get("webhooks") == 0, "a refused webhook destination left a record", verify)
    _require(verify.get("usage_counters") == 2, "usage counters were not written", verify)
    _require(sorted(verify.get("usage_counts") or []) == [1, 1], "usage counts mismatch", verify)
    _require(verify.get("idempotency_records") == 1, "idempotency record count mismatch", verify)

    return "201 process + 403/401 refusals + webhook refusal + atomic counters"


def run_payment_query(harness: Harness) -> str:
    _fixture(
        harness,
        "seed-merchant",
        merchant=PAYMENT_QUERY_MERCHANT,
        webhook_url=PAYMENT_WEBHOOK_URL,
    )
    runtime = _lambda_runtime(harness)
    seed = runtime.start_go(
        "payment-query-seed",
        "./examples/payment/lambda/process",
        {"JWT_SECRET": PAYMENT_JWT_SECRET},
    )
    token = _claim_token(PAYMENT_QUERY_MERCHANT, ["payments:write"])
    created = seed.invoke(
        _api_event(
            "/payments",
            "POST",
            token,
            {
                "amount": 12500,
                "currency": "USD",
                "payment_method": "card",
                "user_id": "user_local",
                "idempotency_key": f"idem-{uuid.uuid4().hex[:12]}",
            },
        )
    )
    _expect_status_code(created, 201, "query seed payment")
    payment_id = (_response_body(created, "query seed payment").get("data") or {}).get("id")
    _require(payment_id, "query seed payment has no id", created)
    seed.stop()
    runtime.functions.pop("payment-query-seed", None)

    query = runtime.start_go(
        "payment-query",
        "./examples/payment/lambda/query",
        {"JWT_SECRET": PAYMENT_JWT_SECRET},
    )

    listed = query.invoke(_api_event("/payments", "GET", token, query={"limit": "20"}))
    _expect_status_code(listed, 200, "list payments")
    listing = _response_body(listed, "list payments").get("data") or {}
    _require(listing.get("total") == 1, "list payments total mismatch", listed)
    _require(
        any(item.get("id") == payment_id for item in listing.get("payments") or []),
        "list payments does not contain the payment",
        listed,
    )

    fetched = query.invoke(_api_event(f"/payments/{payment_id}", "GET", token))
    _expect_status_code(fetched, 200, "get payment")
    detail = _response_body(fetched, "get payment").get("data") or {}
    _require((detail.get("payment") or {}).get("id") == payment_id, "get payment id mismatch", fetched)
    _require(len(detail.get("transactions") or []) == 1, "get payment transactions mismatch", fetched)

    summary_response = query.invoke(_api_event("/payments/summary", "GET", token))
    _expect_status_code(summary_response, 200, "payment summary")
    summary = _response_body(summary_response, "payment summary").get("data") or {}
    _require(summary.get("total_count") == 1, "summary total_count mismatch", summary_response)
    _require(summary.get("total_amount") == 12500, "summary total_amount mismatch", summary_response)
    _require((summary.get("by_status") or {}).get("succeeded") == 1, "summary by_status mismatch", summary_response)

    export = query.invoke(_api_event("/payments/export", "POST", token))
    _expect_status_code(export, 202, "payment export")
    export_data = _response_body(export, "payment export").get("data") or {}
    _require(str(export_data.get("export_id", "")).startswith("export-"), "export id mismatch", export)
    _require(export_data.get("status") == "pending", "export status mismatch", export)

    _expect_status_code(
        query.invoke(_api_event("/payments", "GET", None)), 401, "query without a token"
    )

    verify = _fixture_json(harness, "verify-payment", merchant=PAYMENT_QUERY_MERCHANT)
    _require(verify.get("export_jobs") == 1, "export job was not stored", verify)
    _require(verify.get("payments") == 1, "unexpected payment count", verify)

    return "list/get/summary/export + 401 refusal"


RECONCILE_BUCKET = "reconciliation-local"
RECONCILE_KEY = "reconciliation/merchant-1/2026-11-01.csv"


def run_payment_reconcile(harness: Harness) -> str:
    _fixture(harness, "provision")
    runtime = _lambda_runtime(harness)
    # The profile's default S3 is s3proxy (no notifications). This row uses the
    # profile's moto S3, which delivers a real bucket notification to moto SQS;
    # the other S3 rows keep s3proxy.
    moto_host = runtime.profile.url("kms")
    moto_container = runtime.container_url("moto")
    published = _fixture_json(
        harness,
        "publish-reconcile-notification",
        bucket=RECONCILE_BUCKET,
        key=RECONCILE_KEY,
        endpoint=moto_host,
    )
    record = require_real_s3_notification(
        published,
        bucket=RECONCILE_BUCKET,
        key=RECONCILE_KEY,
        label="payment reconcile",
    )
    function = runtime.start_go(
        "payment-reconcile",
        "./examples/payment/lambda/reconcile",
        {
            "AWS_ENDPOINT_URL_S3": moto_container,
            "S3_ENDPOINT": moto_container,
            "AWS_ENDPOINT_URL_SQS": moto_container,
            "SQS_ENDPOINT": moto_container,
        },
    )

    function.mark_logs()
    result = function.invoke(published["notification"])
    _require(result is None, "reconcile handler returned a value", result)
    logs = function.new_logs()
    expect_output(logs, ["Reconciliation completed: 2 processed, 0 errors"], "reconcile")
    reject_output(logs, ["Error processing"], "reconcile")

    verify = _fixture_json(harness, "verify-payment", merchant="merchant-1")
    _require(verify.get("settlements", 0) >= 1, "reconcile stored no settlement", verify)
    _require(verify.get("audit_logs", 0) >= 2, "reconcile stored no audit entries", verify)

    return (
        f"real S3 notification {published['message_id']} ({record['eventName']}) "
        f"from {RECONCILE_BUCKET}/{RECONCILE_KEY}; dropped s3:TestEvent "
        f"{published['test_event_id']}; object read + 2 rows + settlement/audit writes"
    )


def run_ts_lambda(harness: Harness) -> str:
    _fixture(harness, "seed-user")
    seeded = _fixture_json(harness, "verify-user")
    _require(seeded.get("found") is True, "lambda_users seed is missing", seeded)
    _require(seeded.get("nickname") == "Alice", "lambda_users seed has the wrong nickname", seeded)
    function = _lambda_runtime(harness).start_node(
        "ts-lambda",
        ROOT / "ts" / "examples" / "lambda" / "handler.ts",
        {"USERS_TABLE": "lambda_users"},
    )

    response = function.invoke({"pk": "USER#local", "sk": "PROFILE"})
    _require(response.get("ok") is True, "TypeScript handler did not report ok", response)
    item = response.get("item") or {}
    _require(item.get("nickname") == "Alice", "TypeScript handler read the wrong item", response)
    _require(item.get("PK") == "USER#local", "TypeScript handler read the wrong key", response)

    return "real handler read"


def run_py_lambda_stream(harness: Harness) -> str:
    pk = f"NOTE#{uuid.uuid4().hex[:12]}"
    stream = _stream_records(
        harness,
        "insert",
        table="lambda_stream_notes",
        pk=pk,
        sk="META",
        value=42,
    )
    record = require_real_stream_event(
        stream,
        expected_event_name="INSERT",
        pk=pk,
        sk="META",
        label="Python stream handler",
    )
    function = _lambda_runtime(harness).start_python(
        "py-lambda-stream", ROOT / "py" / "examples" / "lambda_stream_handler.py"
    )

    function.mark_logs()
    result = function.invoke(stream["event"])
    _require(result is None, "Python stream handler returned a value", result)
    logs = function.new_logs()
    expect_output(
        logs,
        [f"note: Note(pk='{pk}', sk='META', value=Decimal('42'))"],
        "Python stream handler",
    )

    return (
        f"real INSERT {record['eventID']} sequence {record['dynamodb']['SequenceNumber']} "
        f"read from {stream['stream_arn']}"
    )


# --- Blog rows --------------------------------------------------------------

BLOG_METHOD_ARN = "arn:aws:execute-api:us-east-1:123456789012:blog-api/dev/POST/posts"


def _blog_token(
    subject: str,
    role: str = "author",
    *,
    secret: str = BLOG_JWT_SECRET,
    expires_in: int = 3600,
    algorithm: str = "HS256",
) -> str:
    """Mint the HS256 bearer token the example's authorizer verifies."""
    header = _b64url_encode(
        json.dumps({"alg": algorithm, "typ": "JWT"}, separators=(",", ":")).encode()
    )
    claims = {
        "sub": subject,
        "role": role,
        "exp": int(time.time()) + expires_in,
    }
    payload = _b64url_encode(json.dumps(claims, separators=(",", ":")).encode())
    if algorithm != "HS256":
        return f"{header}.{payload}.{_b64url_encode(b'invalid-signature')}"
    signature = hmac.new(secret.encode(), f"{header}.{payload}".encode(), hashlib.sha256).digest()
    return f"{header}.{payload}.{_b64url_encode(signature)}"


def _blog_authorizer_event(
    token: str | None,
    *,
    method_arn: str = BLOG_METHOD_ARN,
    headers: dict | None = None,
) -> dict:
    request_headers = {"Content-Type": "application/json"}
    if token:
        request_headers["Authorization"] = f"Bearer {token}"
    if headers:
        request_headers.update(headers)
    return {
        "type": "REQUEST",
        "methodArn": method_arn,
        "resource": "/posts",
        "path": "/posts",
        "httpMethod": "POST",
        "headers": request_headers,
        "queryStringParameters": {},
        "pathParameters": {},
        "stageVariables": {},
        "requestContext": {},
    }


def _blog_event(
    method: str,
    path: str,
    *,
    authorizer: dict | None = None,
    body: dict | None = None,
    path_params: dict | None = None,
    query: dict | None = None,
    headers: dict | None = None,
) -> dict:
    return {
        "resource": path,
        "path": path,
        "httpMethod": method,
        "headers": headers or {"Content-Type": "application/json"},
        "queryStringParameters": query,
        "pathParameters": path_params,
        "body": json.dumps(body) if body is not None else "",
        "isBase64Encoded": False,
        "requestContext": {"authorizer": authorizer or {}},
    }


def _assert_function_env_unset(function, name: str, label: str) -> None:
    """Prove a security-off switch is absent from the running function.

    The environment is read from the process the emulator started, not from the
    mapping this harness built: what matters is what the operating system handed
    the handler, so a switch that leaked in from anywhere still fails the check.
    """
    names = function.environment_names()
    _require(
        all(entry != name for entry in names),
        f"{label}: {name} must be unset in the function process",
        names,
    )


def _blog_setup(harness: Harness) -> None:
    result = harness.run(
        ["go", "run", "./cmd/local", "-mode", "setup"],
        cwd=BLOG,
        env={"ENVIRONMENT": BLOG_ENVIRONMENT},
        timeout=300,
    )
    output = _combined_output(result)
    for table in BLOG_TABLES:
        expect_output(output, [f"table: {table}"], "blog setup")
    expect_output(output, ['"ok":true'], "blog setup")


def _blog_authorizer_contexts(
    harness: Harness,
    identities: list[tuple[str, str]],
    *,
    name: str = "blog-authorizer",
    secret: str = BLOG_JWT_SECRET,
) -> list[dict]:
    """Run the real authorizer and return the contexts it emits."""
    runtime = _lambda_runtime(harness)
    function = runtime.start_go(
        name,
        "./authorizer",
        {"JWT_SECRET": secret, "ENVIRONMENT": BLOG_ENVIRONMENT},
        cwd=BLOG,
    )
    try:
        contexts = []
        for subject, role in identities:
            response = function.invoke(
                _blog_authorizer_event(_blog_token(subject, role, secret=secret))
            )
            _require(isinstance(response, dict), "authorizer response is not an object", response)
            _require(
                response.get("principalId") == subject,
                f"authorizer principal mismatch for {subject}",
                response,
            )
            context = response.get("context") or {}
            _require(
                context.get("authorId") == subject,
                f"authorizer context authorId mismatch for {subject}",
                response,
            )
            _require(
                context.get("role") == role,
                f"authorizer context role mismatch for {subject}",
                response,
            )
            contexts.append(context)
        return contexts
    finally:
        runtime.stop(name)


def _expect_authorizer_denied(function, event: dict, label: str) -> None:
    try:
        response = function.invoke(event)
    except lambda_runtime.LambdaFailure as failure:
        expect_output(failure.output, ["Unauthorized"], label)
        return
    raise HarnessFailure(f"{label}: authorizer accepted the request", json.dumps(response))


def run_blog_authorizer(harness: Harness) -> str:
    _blog_setup(harness)
    runtime = _lambda_runtime(harness)
    function = runtime.start_go(
        "blog-authorizer",
        "./authorizer",
        {"JWT_SECRET": BLOG_JWT_SECRET, "ENVIRONMENT": BLOG_ENVIRONMENT},
        cwd=BLOG,
    )
    try:
        token = _blog_token("author#1", "admin")
        response = function.invoke(_blog_authorizer_event(token))
        _require(isinstance(response, dict), "authorizer response is not an object", response)
        _require(response.get("principalId") == "author#1", "authorizer principal mismatch", response)
        context = response.get("context") or {}
        _require(context.get("authorId") == "author#1", "authorizer authorId mismatch", response)
        _require(context.get("role") == "admin", "authorizer role mismatch", response)
        policy = response.get("policyDocument") or {}
        statements = policy.get("Statement") or []
        _require(len(statements) == 1, "authorizer policy statement count mismatch", response)
        _require(statements[0].get("Effect") == "Allow", "authorizer policy is not Allow", response)
        _require(
            statements[0].get("Resource") == [BLOG_METHOD_ARN],
            "authorizer policy resource mismatch",
            response,
        )

        _expect_authorizer_denied(
            function, _blog_authorizer_event(None), "authorizer without a credential"
        )
        _expect_authorizer_denied(
            function,
            _blog_authorizer_event(_blog_token("author#1", "author", secret="wrong-secret")),
            "authorizer with a tampered signature",
        )
        _expect_authorizer_denied(
            function,
            _blog_authorizer_event(_blog_token("author#1", "author", expires_in=-60)),
            "authorizer with an expired token",
        )
        _expect_authorizer_denied(
            function,
            _blog_authorizer_event(_blog_token("author#1", "author", algorithm="none")),
            "authorizer with alg=none",
        )
        _expect_authorizer_denied(
            function,
            _blog_authorizer_event(_blog_token("", "author")),
            "authorizer without a subject",
        )
    finally:
        runtime.stop("blog-authorizer")

    no_secret = runtime.start_go(
        "blog-authorizer-no-secret",
        "./authorizer",
        {"JWT_SECRET": "", "ENVIRONMENT": BLOG_ENVIRONMENT},
        cwd=BLOG,
    )
    try:
        _expect_authorizer_denied(
            no_secret,
            _blog_authorizer_event(_blog_token("author#1", "author")),
            "authorizer without a configured secret",
        )
    finally:
        runtime.stop("blog-authorizer-no-secret")

    return "HS256 allow + 6 refusal paths through the real authorizer"


def run_blog_posts(harness: Harness) -> str:
    _blog_setup(harness)
    owner, other = _blog_authorizer_contexts(
        harness, [("author#1", "author"), ("author#2", "author")]
    )
    runtime = _lambda_runtime(harness)
    function = runtime.start_go(
        "blog-posts", "./cmd/posts", {"ENVIRONMENT": BLOG_ENVIRONMENT}, cwd=BLOG
    )
    try:
        _assert_function_env_unset(function, "BLOG_ALLOW_HEADER_IDENTITY", "blog posts")
        response = function.invoke(
            _blog_event("POST", "/posts", body={"title": "No auth", "content": "x"})
        )
        _expect_status_code(response, 401, "create post without a credential")
        response = function.invoke(
            _blog_event(
                "POST",
                "/posts",
                body={"title": "Spoofed", "content": "x"},
                headers={"X-Author-ID": "author#1", "X-Author-Role": "admin"},
            )
        )
        _expect_status_code(response, 401, "create post with spoofed identity headers")

        response = function.invoke(
            _blog_event(
                "POST",
                "/posts",
                authorizer=owner,
                body={
                    "title": "Local Harness Post",
                    "content": "published body",
                    "excerpt": "published excerpt",
                    "status": "published",
                    "tags": ["local", "harness"],
                },
            )
        )
        _expect_status_code(response, 201, "create published post")
        published = _response_body(response, "create published post")["data"]
        _require(published.get("status") == "published", "created post is not published", published)

        response = function.invoke(
            _blog_event(
                "POST",
                "/posts",
                authorizer=owner,
                body={"title": "Local Draft Post", "content": "draft body", "status": "draft"},
            )
        )
        _expect_status_code(response, 201, "create draft post")
        draft = _response_body(response, "create draft post")["data"]
        _require(draft.get("status") == "draft", "created draft is not a draft", draft)

        response = function.invoke(_blog_event("GET", "/posts", query={"limit": "20"}))
        _expect_status_code(response, 200, "public list")
        listed = _response_body(response, "public list")["data"]
        ids = {post.get("id") for post in listed.get("posts") or []}
        _require(published.get("id") in ids, "published post missing from the public list", listed)
        _require(draft.get("id") not in ids, "draft post leaked into the public list", listed)

        response = function.invoke(
            _blog_event("GET", "/posts/{slug}", path_params={"slug": published.get("slug")})
        )
        _expect_status_code(response, 200, "public post by slug")
        fetched = _response_body(response, "public post by slug")["data"]
        _require(fetched["post"].get("id") == published.get("id"), "slug read mismatch", fetched)
        response = function.invoke(
            _blog_event("GET", "/posts/{slug}", path_params={"slug": draft.get("slug")})
        )
        _expect_status_code(response, 404, "draft post by slug")

        response = function.invoke(
            _blog_event(
                "PUT",
                "/posts/{id}",
                path_params={"id": published.get("id")},
                body={"content": "spoofed update"},
                headers={"X-Author-ID": "author#1", "X-Author-Role": "admin"},
            )
        )
        _expect_status_code(response, 401, "update with spoofed identity headers")
        response = function.invoke(
            _blog_event(
                "PUT",
                "/posts/{id}",
                authorizer=other,
                path_params={"id": published.get("id")},
                body={"content": "not the owner"},
            )
        )
        _expect_status_code(response, 403, "update by a non-owner")
        response = function.invoke(
            _blog_event(
                "PUT",
                "/posts/{id}",
                authorizer=owner,
                path_params={"id": published.get("id")},
                body={"content": "updated body"},
            )
        )
        _expect_status_code(response, 200, "update by the owner")
        updated = _response_body(response, "update by the owner")["data"]
        _require(updated.get("content") == "updated body", "update did not change content", updated)

        response = function.invoke(
            _blog_event(
                "DELETE",
                "/posts/{id}",
                authorizer=other,
                path_params={"id": draft.get("id")},
            )
        )
        _expect_status_code(response, 403, "delete by a non-owner")
        for post_id, label in ((draft.get("id"), "delete the draft"), (published.get("id"), "delete the post")):
            response = function.invoke(
                _blog_event("DELETE", "/posts/{id}", authorizer=owner, path_params={"id": post_id})
            )
            _expect_status_code(response, 200, label)
        response = function.invoke(
            _blog_event("GET", "/posts/{slug}", path_params={"slug": published.get("slug")})
        )
        _expect_status_code(response, 404, "deleted post by slug")
    finally:
        runtime.stop("blog-posts")

    return "create/get/list/update/delete + public draft hiding + 4 refusals"


def run_blog_comments(harness: Harness) -> str:
    _blog_setup(harness)
    owner, other, admin = _blog_authorizer_contexts(
        harness,
        [("author#1", "author"), ("author#2", "author"), ("admin#9", "admin")],
    )
    runtime = _lambda_runtime(harness)
    posts = runtime.start_go(
        "blog-comments-posts", "./cmd/posts", {"ENVIRONMENT": BLOG_ENVIRONMENT}, cwd=BLOG
    )
    try:
        response = posts.invoke(
            _blog_event(
                "POST",
                "/posts",
                authorizer=owner,
                body={
                    "title": "Commented Local Post",
                    "content": "body",
                    "status": "published",
                },
            )
        )
        _expect_status_code(response, 201, "create commented post")
        post_id = _response_body(response, "create commented post")["data"]["id"]
    finally:
        runtime.stop("blog-comments-posts")

    comments = runtime.start_go(
        "blog-comments", "./cmd/comments", {"ENVIRONMENT": BLOG_ENVIRONMENT}, cwd=BLOG
    )
    try:
        _assert_function_env_unset(comments, "BLOG_ALLOW_HEADER_IDENTITY", "blog comments")
        path = "/posts/{postId}/comments"
        response = comments.invoke(
            _blog_event(
                "POST",
                path,
                path_params={"postId": post_id},
                body={
                    "author_name": "Reader",
                    "author_email": "reader@example.com",
                    "content": "anonymous comment",
                },
            )
        )
        _expect_status_code(response, 201, "anonymous comment")
        anonymous = _response_body(response, "anonymous comment")["data"]["comment"]
        _require(
            anonymous.get("status") == "pending",
            "an anonymous comment must await moderation",
            anonymous,
        )
        _require(
            "parent_id" not in anonymous,
            "a root comment must not expose the stored parent sentinel",
            anonymous,
        )

        response = comments.invoke(
            _blog_event("GET", path, path_params={"postId": post_id})
        )
        _expect_status_code(response, 200, "public comment list")
        listed = _response_body(response, "public comment list")["data"]
        _require(listed.get("total_count") == 0, "pending comment leaked into the public list", listed)

        response = comments.invoke(
            _blog_event(
                "POST",
                path,
                authorizer=owner,
                path_params={"postId": post_id},
                body={
                    "author_name": "Author",
                    "author_email": "author@example.com",
                    "content": "authenticated comment",
                },
            )
        )
        _expect_status_code(response, 201, "authenticated comment")
        authenticated = _response_body(response, "authenticated comment")["data"]["comment"]
        _require(
            authenticated.get("status") == "approved",
            "an authenticated comment must be auto-approved",
            authenticated,
        )
        _require(
            authenticated.get("author_id") == "author#1",
            "comment identity did not come from the authorizer context",
            authenticated,
        )

        moderate_path = "/comments/{commentId}/moderate"
        response = comments.invoke(
            _blog_event(
                "PUT",
                moderate_path,
                path_params={"commentId": anonymous.get("id")},
                body={"status": "approved"},
                headers={"X-Author-Role": "admin"},
            )
        )
        _expect_status_code(response, 403, "moderate with a spoofed role header")
        response = comments.invoke(
            _blog_event(
                "PUT",
                moderate_path,
                authorizer=owner,
                path_params={"commentId": anonymous.get("id")},
                body={"status": "approved"},
            )
        )
        _expect_status_code(response, 403, "moderate as a non-admin")
        response = comments.invoke(
            _blog_event(
                "PUT",
                moderate_path,
                authorizer=admin,
                path_params={"commentId": anonymous.get("id")},
                body={"status": "approved"},
            )
        )
        _expect_status_code(response, 200, "moderate as an admin")

        response = comments.invoke(
            _blog_event("GET", path, path_params={"postId": post_id})
        )
        _expect_status_code(response, 200, "public comment list after moderation")
        listed = _response_body(response, "public comment list after moderation")["data"]
        _require(listed.get("total_count") == 2, "approved comments missing from the public list", listed)
        _require(listed.get("comment_count") == 2, "comment count mismatch", listed)

        delete_path = "/comments/{commentId}"
        response = comments.invoke(
            _blog_event(
                "DELETE",
                delete_path,
                authorizer=other,
                path_params={"commentId": authenticated.get("id")},
            )
        )
        _expect_status_code(response, 403, "delete a comment as a non-owner")
        response = comments.invoke(
            _blog_event(
                "DELETE",
                delete_path,
                authorizer=owner,
                path_params={"commentId": authenticated.get("id")},
            )
        )
        _expect_status_code(response, 200, "delete a comment as the owner")
        response = comments.invoke(
            _blog_event("GET", path, path_params={"postId": post_id})
        )
        _expect_status_code(response, 200, "public comment list after delete")
        listed = _response_body(response, "public comment list after delete")["data"]
        _require(listed.get("total_count") == 1, "deleted comment is still listed", listed)

        response = comments.invoke(
            _blog_event(
                "POST",
                path,
                authorizer=owner,
                path_params={"postId": post_id},
                body={
                    "author_name": "Author",
                    "author_email": "author@example.com",
                    "content": "reply comment",
                    "parent_id": anonymous.get("id"),
                },
            )
        )
        _expect_status_code(response, 201, "reply comment")
        reply = _response_body(response, "reply comment")["data"]["comment"]
        _require(
            reply.get("parent_id") == anonymous.get("id"),
            "a reply must keep its real parent comment id",
            reply,
        )
    finally:
        runtime.stop("blog-comments")

    return "anonymous pending + authenticated approved + admin moderation + 3 refusals"


# --- cdk-multilang rows -----------------------------------------------------


def _cdk_fixture(harness: Harness, mode: str, **options: str) -> dict:
    argv = ["go", "run", "./scripts/local/cmd/examples-local-cdk-fixtures", "-mode", mode]
    for key, value in options.items():
        argv.extend([f"-{key}", str(value)])
    result = harness.run(argv, timeout=300)
    lines = [line for line in result.stdout.splitlines() if line.strip()]
    if not lines:
        raise HarnessFailure(f"cdk fixture {mode} produced no output")
    try:
        return json.loads(lines[-1])
    except json.JSONDecodeError as exc:
        raise HarnessFailure(f"cdk fixture {mode} output is not JSON: {exc}", result.stdout) from exc


def _cdk_provision(harness: Harness) -> dict:
    provisioned = _cdk_fixture(harness, "provision")
    _require(
        provisioned.get("demo_table") == CDK_DEMO_TABLE,
        "demo table name drifted from the harness constant",
        provisioned,
    )
    _require(
        provisioned.get("evidence_table") == CDK_EVIDENCE_TABLE,
        "evidence table name drifted from the harness constant",
        provisioned,
    )
    _require(
        provisioned.get("archive_bucket") == CDK_ARCHIVE_BUCKET,
        "archive bucket name drifted from the harness constant",
        provisioned,
    )
    _require(
        str(provisioned.get("evidence_stream_arn", "")).startswith("arn:aws:dynamodb:"),
        "evidence table has no real DynamoDB stream",
        provisioned,
    )
    return provisioned


def _cdk_dms_b64() -> str:
    demo = CDK_MULTILANG / "dms" / "demo.yml"
    return base64.b64encode(demo.read_bytes()).decode()


def _cdk_env() -> dict:
    return {
        "TABLE_NAME": CDK_DEMO_TABLE,
        "DMS_MODEL_B64": _cdk_dms_b64(),
    }


def _function_url_event(
    method: str,
    path: str,
    *,
    body: dict | None = None,
    query: dict | None = None,
) -> dict:
    event = {
        "rawPath": path,
        "headers": {"content-type": "application/json"},
        "requestContext": {"http": {"method": method, "path": path}},
    }
    if body is not None:
        event["body"] = json.dumps(body)
    if query is not None:
        event["queryStringParameters"] = query
    return event


def _function_response(response: object, label: str) -> tuple[int, dict]:
    if not isinstance(response, dict):
        raise HarnessFailure(f"{label}: response is not an object", json.dumps(response))
    status = response.get("statusCode")
    body = response.get("body")
    if not isinstance(body, str):
        raise HarnessFailure(f"{label}: response has no string body", json.dumps(response))
    try:
        decoded = json.loads(body)
    except json.JSONDecodeError as exc:
        raise HarnessFailure(f"{label}: response body is not JSON: {exc}", body) from exc
    if not isinstance(decoded, dict):
        raise HarnessFailure(f"{label}: response body is not an object", body)
    return int(status or 0), decoded


def _expect_function_status(response: object, expected: int, label: str) -> dict:
    status, body = _function_response(response, label)
    if status != expected:
        raise HarnessFailure(
            f"{label}: expected statusCode {expected}, got {status}", json.dumps(body)
        )
    return body


def _verify_envelope(harness: Harness, pk: str, sk: str, plaintext: str) -> dict:
    envelope = _cdk_fixture(
        harness, "verify-envelope", pk=pk, sk=sk, plaintext=plaintext
    )
    _require(envelope.get("found") is True, f"stored item {pk}/{sk} is missing", envelope)
    _require(
        envelope.get("envelope_version") in (1, 2),
        "stored secret is not a versioned envelope",
        envelope,
    )
    for metric in ("edk_bytes", "nonce_bytes", "ct_bytes"):
        _require(int(envelope.get(metric, 0)) > 0, f"envelope {metric} is empty", envelope)
    return envelope


def run_cdk_multilang_go(harness: Harness) -> str:
    _cdk_provision(harness)
    runtime = _lambda_runtime(harness)
    function = runtime.start_go(
        "cdk-go", "./examples/cdk-multilang/lambdas/go", _cdk_env()
    )
    pk, sk, secret = "demo#go", "v1", "go-secret"
    try:
        body = _expect_function_status(
            function.invoke(
                _function_url_event(
                    "PUT", "/", body={"pk": pk, "sk": sk, "value": "go-value", "secret": secret}
                )
            ),
            200,
            "Go PUT /",
        )
        item = body.get("item") or {}
        _require(item.get("secret") == secret, "Go write did not return the decrypted secret", body)
        _require(item.get("lang") == "go", "Go write did not set lang=go", body)

        body = _expect_function_status(
            function.invoke(_function_url_event("GET", "/", query={"pk": pk, "sk": sk})),
            200,
            "Go GET /",
        )
        _require((body.get("item") or {}).get("secret") == secret, "Go read lost the secret", body)

        _expect_function_status(
            function.invoke(_function_url_event("GET", "/batch")), 405, "Go GET /batch"
        )
        _expect_function_status(
            function.invoke(_function_url_event("GET", "/", query={"pk": pk})),
            400,
            "Go GET without a sort key",
        )
        _expect_function_status(
            function.invoke(
                _function_url_event("GET", "/", query={"pk": "demo#missing", "sk": "v1"})
            ),
            404,
            "Go GET a missing item",
        )

        body = _expect_function_status(
            function.invoke(
                _function_url_event(
                    "POST",
                    "/batch",
                    body={"pk": "demo#go-batch", "count": 3, "value": "batch", "secret": "batch-secret"},
                )
            ),
            200,
            "Go POST /batch",
        )
        _require(body.get("count") == 3, "Go batch write count mismatch", body)
        _require(len(body.get("items") or []) == 3, "Go batch read count mismatch", body)

        body = _expect_function_status(
            function.invoke(
                _function_url_event(
                    "POST",
                    "/tx",
                    body={"pk": "demo#go-tx", "value": "tx", "secret": "tx-secret"},
                )
            ),
            200,
            "Go POST /tx",
        )
        _require(body.get("count") == 2, "Go transaction write count mismatch", body)
    finally:
        runtime.stop("cdk-go")

    envelope = _verify_envelope(harness, pk, sk, secret)
    return (
        "Function URL PUT/GET + batch + transaction + 3 refusals; "
        f"stored envelope v{envelope.get('envelope_version')}"
    )


def run_cdk_multilang_node(harness: Harness) -> str:
    _cdk_provision(harness)
    runtime = _lambda_runtime(harness)
    pk, sk, secret = "demo#cross", "v1", "cross-secret"

    go_function = runtime.start_go(
        "cdk-node-go", "./examples/cdk-multilang/lambdas/go", _cdk_env()
    )
    try:
        _expect_function_status(
            go_function.invoke(
                _function_url_event(
                    "PUT", "/", body={"pk": pk, "sk": sk, "value": "cross-value", "secret": secret}
                )
            ),
            200,
            "Go PUT the cross-language item",
        )
    finally:
        runtime.stop("cdk-node-go")

    function = runtime.start_node(
        "cdk-node", CDK_MULTILANG / "lambdas" / "node" / "handler.ts", _cdk_env()
    )
    try:
        body = _expect_function_status(
            function.invoke(_function_url_event("GET", "/", query={"pk": pk, "sk": sk})),
            200,
            "Node GET the Go item",
        )
        item = body.get("item") or {}
        _require(item.get("secret") == secret, "Node did not decrypt the Go secret", body)
        _require(item.get("lang") == "go", "Node read the wrong item", body)

        body = _expect_function_status(
            function.invoke(
                _function_url_event(
                    "POST",
                    "/batch",
                    body={"pk": "demo#node-batch", "count": 3, "value": "batch", "secret": "batch-secret"},
                )
            ),
            200,
            "Node POST /batch",
        )
        _require(body.get("count") == 3, "Node batch write count mismatch", body)
        _require(
            all((entry.get("lang") == "ts") for entry in body.get("items") or []),
            "Node batch items did not record lang=ts",
            body,
        )

        body = _expect_function_status(
            function.invoke(
                _function_url_event(
                    "POST",
                    "/tx",
                    body={"pk": "demo#node-tx", "value": "tx", "secret": "tx-secret"},
                )
            ),
            200,
            "Node POST /tx",
        )
        _require(body.get("count") == 2, "Node transaction write count mismatch", body)

        _expect_function_status(
            function.invoke(_function_url_event("GET", "/batch")), 405, "Node GET /batch"
        )
        _expect_function_status(
            function.invoke(_function_url_event("GET", "/", query={"pk": pk})),
            400,
            "Node GET without a sort key",
        )
        _expect_function_status(
            function.invoke(
                _function_url_event("GET", "/", query={"pk": "demo#missing", "sk": "v1"})
            ),
            404,
            "Node GET a missing item",
        )
    finally:
        runtime.stop("cdk-node")

    envelope = _verify_envelope(harness, "demo#node-batch", "BATCH#1", "batch-secret")
    return (
        "cross-language GET + batch + transaction + 3 refusals; "
        f"stored envelope v{envelope.get('envelope_version')}"
    )


def run_cdk_multilang_python(harness: Harness) -> str:
    _cdk_provision(harness)
    runtime = _lambda_runtime(harness)
    function = runtime.start_python(
        "cdk-python",
        CDK_MULTILANG / "lambdas" / "python" / "handler.py",
        _cdk_env(),
        requirements=CDK_MULTILANG / "lambdas" / "python",
    )
    pk, sk, secret = "demo#py", "v1", "py-secret"
    try:
        body = _expect_function_status(
            function.invoke(
                _function_url_event(
                    "PUT", "/", body={"pk": pk, "sk": sk, "value": "py-value", "secret": secret}
                )
            ),
            200,
            "Python PUT /",
        )
        _require(
            (body.get("item") or {}).get("secret") == secret,
            "Python write did not return the decrypted secret",
            body,
        )
        _require((body.get("item") or {}).get("lang") == "py", "Python did not set lang=py", body)

        body = _expect_function_status(
            function.invoke(_function_url_event("GET", "/", query={"pk": pk, "sk": sk})),
            200,
            "Python GET /",
        )
        item = body.get("item") or {}
        _require(item.get("secret") == secret, "Python read lost the secret", body)
        _require(item.get("lang") == "py", "Python read the wrong item", body)

        body = _expect_function_status(
            function.invoke(
                _function_url_event(
                    "POST",
                    "/batch",
                    body={"pk": "demo#py-batch", "count": 3, "value": "batch", "secret": "batch-secret"},
                )
            ),
            200,
            "Python POST /batch",
        )
        _require(body.get("count") == 3, "Python batch write count mismatch", body)
        _require(
            all((entry.get("lang") == "py") for entry in body.get("items") or []),
            "Python batch items did not record lang=py",
            body,
        )

        body = _expect_function_status(
            function.invoke(
                _function_url_event(
                    "POST",
                    "/tx",
                    body={"pk": "demo#py-tx", "value": "tx", "secret": "tx-secret"},
                )
            ),
            200,
            "Python POST /tx",
        )
        _require(body.get("count") == 2, "Python transaction write count mismatch", body)

        _expect_function_status(
            function.invoke(_function_url_event("GET", "/batch")), 405, "Python GET /batch"
        )
        _expect_function_status(
            function.invoke(_function_url_event("GET", "/", query={"pk": pk})),
            400,
            "Python GET without a sort key",
        )
        _expect_function_status(
            function.invoke(
                _function_url_event("GET", "/", query={"pk": "demo#missing", "sk": "v1"})
            ),
            404,
            "Python GET a missing item",
        )
    finally:
        runtime.stop("cdk-python")

    envelope = _verify_envelope(harness, pk, sk, secret)
    return (
        "Python PUT/GET + batch + transaction + 3 refusals; "
        f"stored envelope v{envelope.get('envelope_version')}"
    )


def _start_archive_function(
    runtime: lambda_runtime.LambdaRuntime, prefix: str
) -> lambda_runtime.LambdaFunction:
    return runtime.start_node(
        "cdk-archive",
        CDK_MULTILANG / "lambdas" / "archive" / "handler.ts",
        {
            "ARCHIVE_BUCKET_NAME": CDK_ARCHIVE_BUCKET,
            "ARCHIVE_PREFIX": prefix,
            "TTL_ATTRIBUTE_NAME": CDK_TTL_ATTRIBUTE,
        },
    )


def _archive_stream_records(
    harness: Harness, pk: str, *, label: str
) -> tuple[dict, dict]:
    stream = _stream_records(
        harness,
        "ttl-remove",
        table=CDK_EVIDENCE_TABLE,
        pk=pk,
        sk="ttl-1",
        ttl_attribute=CDK_TTL_ATTRIBUTE,
    )
    remove = require_real_stream_event(
        stream,
        expected_event_name="REMOVE",
        pk=pk,
        sk="ttl-1",
        label=label,
    )
    _require(
        stream.get("ttl_identity_added") is True
        and (remove.get("userIdentity") or {}).get("type") == "Service"
        and (remove.get("userIdentity") or {}).get("principalId") == "dynamodb.amazonaws.com",
        "the REMOVE record does not carry the documented TTL service identity",
        remove,
    )
    modify = stream.get("modify") or {}
    _require(
        modify.get("eventName") == "MODIFY"
        and modify.get("eventSourceARN") == stream["stream_arn"]
        and modify.get("eventID"),
        "the stream read did not include a real MODIFY record",
        stream,
    )
    return stream, remove


def run_cdk_multilang_archive(harness: Harness) -> str:
    _cdk_provision(harness)
    runtime = _lambda_runtime(harness)
    function = _start_archive_function(runtime, CDK_ARCHIVE_PREFIX)
    try:
        stream, remove = _archive_stream_records(harness, "evidence#local", label="archive")
        response = function.invoke({"Records": [stream["modify"]]})
        _require(response == {"batchItemFailures": []}, "non-TTL record was not skipped", response)
        response = function.invoke(stream["event"])
        _require(
            response == {"batchItemFailures": []},
            "archive handler reported a batch item failure",
            response,
        )
    finally:
        runtime.stop("cdk-archive")

    archived = _cdk_fixture(
        harness, "verify-archive", bucket=CDK_ARCHIVE_BUCKET, prefix=CDK_ARCHIVE_PREFIX
    )
    _require(int(archived.get("objects", 0)) == 1, "archive wrote an unexpected object count", archived)
    _require(
        archived.get("event_id") == remove["eventID"],
        "archived event id does not match the real stream record",
        archived,
    )
    _require(
        archived.get("event_source") == stream["stream_arn"],
        "archived stream ARN does not match the real table stream",
        archived,
    )
    _require(
        archived.get("ttl_value") == stream.get("old_ttl_value"),
        "archived TTL value does not match the real stored image",
        archived,
    )
    _require(
        archived.get("ttl_attribute") == CDK_TTL_ATTRIBUTE,
        "archived TTL attribute mismatch",
        archived,
    )
    return (
        f"real REMOVE {remove['eventID']} sequence {remove['dynamodb']['SequenceNumber']} "
        f"read from {stream['stream_arn']}; TTL identity added because DynamoDB Local does not "
        "run the TTL sweeper; real S3 PutObject/GetObject"
    )


def run_cdk_multilang_smoke_local(harness: Harness) -> str:
    _cdk_provision(harness)
    runtime = _lambda_runtime(harness)
    functions = {
        "go": runtime.start_go("cdk-smoke-go", "./examples/cdk-multilang/lambdas/go", _cdk_env()),
        "node": runtime.start_node(
            "cdk-smoke-node", CDK_MULTILANG / "lambdas" / "node" / "handler.ts", _cdk_env()
        ),
        "python": runtime.start_python(
            "cdk-smoke-python",
            CDK_MULTILANG / "lambdas" / "python" / "handler.py",
            _cdk_env(),
            requirements=CDK_MULTILANG / "lambdas" / "python",
        ),
    }
    archive = _start_archive_function(runtime, CDK_SMOKE_ARCHIVE_PREFIX)
    try:
        result = harness.run(
            ["bash", "examples/cdk-multilang/scripts/smoke-local.sh"],
            env={
                "CDK_GO_URL": functions["go"].url,
                "CDK_NODE_URL": functions["node"].url,
                "CDK_PY_URL": functions["python"].url,
                "TABLE_NAME": CDK_DEMO_TABLE,
            },
            timeout=300,
        )
        output = _combined_output(result)
        expect_output(output, ["smoke-local: PASS"], "cdk-multilang smoke-local")
        reject_output(output, ["smoke-local: FAIL", "FAIL:"], "cdk-multilang smoke-local")

        # The archive event source is part of the deployed smoke's subject; the
        # local row exercises it with the same real stream reader as the archive
        # row, against the real evidence table stream.
        stream, remove = _archive_stream_records(harness, "evidence#smoke", label="smoke archive")
        response = archive.invoke(stream["event"])
        _require(
            response == {"batchItemFailures": []},
            "smoke archive handler reported a batch item failure",
            response,
        )
        archived = _cdk_fixture(
            harness,
            "verify-archive",
            bucket=CDK_ARCHIVE_BUCKET,
            prefix=CDK_SMOKE_ARCHIVE_PREFIX,
        )
        _require(int(archived.get("objects", 0)) == 1, "smoke archive object count mismatch", archived)
        _require(
            archived.get("event_id") == remove["eventID"],
            "smoke archive event id does not match the real stream record",
            archived,
        )
    finally:
        runtime.stop("cdk-archive")
        for name in ("cdk-smoke-go", "cdk-smoke-node", "cdk-smoke-python"):
            runtime.stop(name)
    return (
        "smoke.sh journeys (encryption, raw envelope, batch, tx) against the local handlers; "
        f"real stream REMOVE {remove['eventID']} through the archive handler"
    )


def _synth_assertions(template: dict, repo_root: Path) -> dict:
    text = json.dumps(template, sort_keys=True)
    for needle in (str(repo_root), "/Users/", "/home/", "/private/", "file://"):
        _require(needle not in text, f"synthesized template contains a host path: {needle}", text[:2000])
    _require(
        re.search(r"\b\d{12}\b", text) is None,
        "synthesized template contains a fixed account id",
        text[:2000],
    )

    resources = template.get("Resources") or {}
    counts: dict[str, int] = {}
    functions: list[dict] = []
    tables: list[dict] = []
    urls: list[dict] = []
    buckets: list[dict] = []
    keys: list[dict] = []
    for resource in resources.values():
        kind = resource.get("Type")
        counts[kind] = counts.get(kind, 0) + 1
        properties = resource.get("Properties") or {}
        if kind == "AWS::Lambda::Function":
            functions.append(properties)
        elif kind == "AWS::DynamoDB::Table":
            tables.append(properties)
        elif kind == "AWS::Lambda::Url":
            urls.append(properties)
        elif kind == "AWS::S3::Bucket":
            buckets.append(properties)
        elif kind == "AWS::KMS::Key":
            keys.append(properties)

    expected_counts = {
        "AWS::Lambda::Function": 5,
        "AWS::Lambda::Url": 3,
        "AWS::DynamoDB::Table": 2,
        "AWS::S3::Bucket": 1,
        "AWS::KMS::Key": 1,
        "AWS::Lambda::EventSourceMapping": 1,
    }
    for kind, expected in expected_counts.items():
        _require(
            counts.get(kind) == expected,
            f"synthesized stack has {counts.get(kind)} {kind}, want {expected}",
            counts,
        )

    handlers = sorted(
        (properties.get("Runtime"), properties.get("Handler")) for properties in functions
    )
    _require(
        handlers.count(("provided.al2023", "bootstrap")) == 1,
        "the Go function is not a provided.al2023 bootstrap",
        handlers,
    )
    _require(
        handlers.count(("python3.14", "handler.handler")) == 1,
        "the Python function is not python3.14 handler.handler",
        handlers,
    )
    _require(
        sum(1 for runtime, handler in handlers if runtime == "nodejs24.x" and handler == "index.handler") == 3,
        "the Node, archive and custom-resource functions are not nodejs24.x",
        handlers,
    )
    _require(
        all(properties.get("AuthType") == "AWS_IAM" for properties in urls),
        "a Function URL is not IAM-authenticated",
        urls,
    )
    _require(
        any(
            (properties.get("TimeToLiveSpecification") or {}).get("AttributeName") == "expires_at"
            and (properties.get("StreamSpecification") or {}).get("StreamViewType")
            == "NEW_AND_OLD_IMAGES"
            for properties in tables
        ),
        "the evidence table is missing its TTL attribute or stream",
        tables,
    )
    _require(
        all(
            (properties.get("KeySchema") or [])[:1] == [{"AttributeName": "PK", "KeyType": "HASH"}]
            for properties in tables
        ),
        "a demo table does not use PK as its partition key",
        tables,
    )
    _require(
        any(
            len(properties.get("KeySchema") or []) > 1
            and (properties.get("KeySchema") or [])[1].get("AttributeName") == "SK"
            for properties in tables
        ),
        "a demo table does not use SK as its sort key",
        tables,
    )
    _require(
        any(properties.get("LifecycleConfiguration") for properties in buckets),
        "the archive bucket has no lifecycle configuration",
        buckets,
    )
    _require(
        all(properties.get("EnableKeyRotation") is True for properties in keys),
        "the KMS key does not enable rotation",
        keys,
    )
    outputs = set((template.get("Outputs") or {}).keys())
    _require(
        outputs
        == {
            "TableName",
            "EvidenceArchiveTableName",
            "EvidenceArchiveBucketName",
            "KmsKeyArn",
            "GoFunctionUrl",
            "NodeFunctionUrl",
            "PythonFunctionUrl",
        },
        "stack outputs changed",
        sorted(outputs),
    )
    return counts


def run_cdk_multilang_synth(harness: Harness) -> str:
    tsx = CDK_MULTILANG / "node_modules" / ".bin" / "tsx"
    if not tsx.exists():
        raise HarnessFailure(f"the cdk-multilang toolchain is missing {tsx}")
    scratch = SCRATCH_ROOT / f"cdk-synth-{os.getpid()}"
    templates: list[dict] = []
    try:
        for index, cwd in enumerate((CDK_MULTILANG, ROOT), start=1):
            outdir = scratch / f"run-{index}"
            cleanup_safety.safe_rmtree(outdir, SCRATCH_ROOT, label="CDK synth output directory")
            harness.run(
                [str(tsx), str(CDK_MULTILANG / "bin" / "app.ts")],
                cwd=cwd,
                env={
                    "CDK_OUTDIR": str(outdir),
                    "CDK_SYNTH_NO_BUNDLING": "1",
                    # Any SDK call during synth must fail fast: no AWS is reachable.
                    "AWS_ENDPOINT_URL": "http://127.0.0.1:1",
                },
                timeout=300,
            )
            template_path = outdir / "TheorydbMultilangDemoStack.template.json"
            if not template_path.is_file():
                raise HarnessFailure(f"synth produced no template at {template_path}")
            templates.append(json.loads(template_path.read_text(encoding="utf-8")))
        _require(
            templates[0] == templates[1],
            "the synthesized template depends on the working directory",
        )
        counts = _synth_assertions(templates[0], ROOT)
    finally:
        cleanup_safety.safe_rmtree(scratch, SCRATCH_ROOT, label="CDK synth scratch directory")
    return (
        "synth from two working directories is identical and path-free; "
        f"{counts['AWS::Lambda::Function']} functions, {counts['AWS::DynamoDB::Table']} tables, "
        f"{counts['AWS::Lambda::Url']} IAM Function URLs"
    )


def run_blog_module_tests(harness: Harness) -> str:
    for required in ("authorizer", "cmd/posts", "cmd/comments", "handlers", "models", "tests"):
        if not (BLOG / required).exists():
            raise HarnessFailure(f"blog module is missing {required}")
    _, passed, _ = _go_test_json(harness, ["./..."], cwd=BLOG, label="blog module tests")
    required_tests = {
        "TestModelTableNamesMatchTemplate",
        "TestDeclaredAuthorizerAcceptsDeliveredREQUESTEvent",
        "TestDeclaredAuthorizerDeniesTamperedDeliveredREQUESTEvent",
        "TestProtectedPostUpdateRejectsSpoofedIdentityHeaders",
        "TestCommentAuthorIdentityComesOnlyFromAuthorizerContext",
    }
    missing = sorted(required_tests - passed)
    if missing:
        raise HarnessFailure(f"blog module tests: tests did not run: {', '.join(missing)}")
    return f"{len(passed)} tests passed across the module"


def run_blog_local_tables(harness: Harness) -> str:
    _blog_setup(harness)
    result = harness.run(
        ["go", "run", "./cmd/local", "-mode", "verify"],
        cwd=BLOG,
        env={"ENVIRONMENT": BLOG_ENVIRONMENT},
        timeout=300,
    )
    lines = [line for line in result.stdout.splitlines() if line.strip()]
    try:
        verified = json.loads(lines[-1])
    except (IndexError, json.JSONDecodeError) as exc:
        raise HarnessFailure(f"blog verify did not print JSON: {exc}", result.stdout) from exc
    counts = verified.get("counts") or {}
    _require(
        set(counts) == set(BLOG_TABLES),
        "blog verify did not report every template table",
        verified,
    )
    return f"template-named tables provisioned and counted ({', '.join(BLOG_TABLES)})"


RUNNERS: dict[str, Callable[[Harness], str]] = {
    "go-local-quickstart": run_go_local_quickstart,
    "go-encryption": run_go_encryption,
    "shell-cdk-multilang-local": run_shell_cdk_multilang_local,
    "ts-local": run_ts_local,
    "py-local-crud": run_py_local_crud,
    "go-basic-todo": run_basic_todo,
    "go-basic-notes": run_basic_notes,
    "go-basic-contacts": run_basic_contacts,
    "go-initialization-local": run_go_initialization_local,
    "go-typed-go": run_go_typed,
    "go-loose-examples": run_go_loose_examples,
    "go-release-state": run_go_release_state,
    "go-atomic-primitives": run_go_atomic_primitives,
    "ts-release-state": run_ts_release_state,
    "py-release-state": run_py_release_state,
    "py-gsi-query": run_py_gsi_query,
    "go-library-demos": run_go_library_demos,
    "multi-tenant-token": run_multi_tenant_token,
    "multi-tenant-lambda": run_multi_tenant_lambda,
    "multi-tenant-module-tests": run_multi_tenant_module_tests,
    "multi-tenant-http": run_multi_tenant_http,
    "lambda-go": run_lambda_go,
    "payment-process": run_payment_process,
    "payment-query": run_payment_query,
    "payment-reconcile": run_payment_reconcile,
    "ts-lambda": run_ts_lambda,
    "py-lambda-stream": run_py_lambda_stream,
    "blog-authorizer": run_blog_authorizer,
    "blog-posts": run_blog_posts,
    "blog-comments": run_blog_comments,
    "blog-local-tables": run_blog_local_tables,
    "blog-module-tests": run_blog_module_tests,
    "cdk-multilang-go": run_cdk_multilang_go,
    "cdk-multilang-node": run_cdk_multilang_node,
    "cdk-multilang-python": run_cdk_multilang_python,
    "cdk-multilang-archive": run_cdk_multilang_archive,
    "cdk-multilang-smoke-local": run_cdk_multilang_smoke_local,
    "cdk-multilang-synth": run_cdk_multilang_synth,
}


# --- reporting --------------------------------------------------------------


def print_failure(label: str, failure: HarnessFailure) -> None:
    print(f"        {failure.message}")
    if failure.output.strip():
        for line in _tail(failure.output).splitlines():
            print(f"        | {line}")


SUMMARY_GAP_INDENT = 34


def summary_lines(entries: list[Entry], results: dict[str, tuple[str, str]]) -> list[str]:
    """Render the per-row summary, including each row's named gap.

    ``results`` remains the only source of an outcome, so adding a gap line
    cannot change pass/fail semantics. A row with a manifest ``gap`` gets one
    indented line beneath it, which keeps the fidelity limit next to the result.
    """
    lines = [f"  {'result':<8} {'class':<22} example"]
    for entry in entries:
        if entry.pending:
            lines.append(f"  {'PENDING':<8} {'PENDING-MILESTONE ' + entry.pending:<22} {entry.key}")
            continue
        result, detail = results.get(entry.key, ("FAIL", "row did not run"))
        suffix = f"  ({detail})" if detail else ""
        if entry.covered_by:
            suffix = f"  (via {entry.covered_by})"
        lines.append(f"  {result:<8} {entry.class_name:<22} {entry.key}{suffix}")
        if entry.gap:
            lines.append(" " * SUMMARY_GAP_INDENT + f"gap: {entry.gap}")
    return lines


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run every classified TableTheory example against the local profile."
    )
    parser.add_argument(
        "--run-id",
        default="",
        help="reproducible run id mixed into the run's project name (default: random per run)",
    )
    parser.add_argument(
        "--provision-only",
        action="store_true",
        help="prepare-and-prove phase: install the example toolchains against the "
        "declared topology, prove the backends answer, and stop before running an "
        "example. It performs exactly the work the preflight phase performs, so the "
        "packages and module caches it leaves behind are the ones a later no-egress "
        "run needs; it never reports a row result.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        raw_profile, entries = load_manifest(MANIFEST_PATH)
    except HarnessFailure as failure:
        print(f"examples-local: {failure.message}", file=sys.stderr)
        return 2

    discovered = discover(ROOT)
    errors = validate_manifest(ROOT, MANIFEST_PATH, raw_profile, entries, discovered, RUNNERS)
    if errors:
        print("examples-local: manifest validation failed", file=sys.stderr)
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 2

    try:
        endpoints = declared_endpoints()
    except HarnessFailure as failure:
        print(f"examples-local: {failure.message}", file=sys.stderr)
        return 2

    run_id = args.run_id or f"{os.getpid()}-{uuid.uuid4().hex[:8]}"
    try:
        profile = build_profile(raw_profile, ROOT, run_id, endpoints)
    except (KeyError, TypeError, ValueError) as exc:
        print(f"examples-local: invalid profile: {exc}", file=sys.stderr)
        return 2

    taken: set[int] = set()
    harness = Harness(env=dict(os.environ), ports={"http": free_port(taken)})

    print("TableTheory local examples harness")
    print(f"  repository: {ROOT}")
    print(f"  profile:    {raw_profile['composeFile']} (declared topology)")
    print(f"  project:    {profile.project} (run id {run_id})")
    print(f"  discovered: {len(discovered)} entrypoints; manifest entries: {len(entries)}")
    print()
    print("preflight")

    try:
        verify_topology(harness, profile)
        harness.env = build_env(profile)
        for service in REQUIRED_ENDPOINTS:
            print(f"          {service:<9} {profile.url(service)}")
        try:
            preflight(harness, profile)
            prepare(harness, install=args.provision_only)
            if args.provision_only:
                # The provisioning phase of a host run: install the toolchains,
                # build the TypeScript runtime, provision the envelope key and warm
                # the module caches, then stop. Nothing is claimed about a row, and
                # the DNS assertion below is deliberately not made here: this phase
                # is the one that may resolve names, so asking "is real AWS
                # unreachable?" would fail for the right reason and prove nothing.
                print()
                print("RESULT: PASS (provisioning phase only; no example was run)")
                return 0
            harness.runtime = lambda_runtime.LambdaRuntime(
                harness, profile, SCRATCH_ROOT / profile.project
            )
            harness.runtime.preflight()
            print(
                "  PASS  Lambda function preflight: DynamoDB, KMS, STS, S3 and SQS "
                "resolve to the profile and real AWS DNS is blocked"
            )
        except lambda_runtime.LambdaFailure as failure:
            print_failure("preflight", HarnessFailure(failure.message, failure.output))
            print()
            print("RESULT: FAIL (preflight)")
            return 1
        except HarnessFailure as failure:
            print_failure("preflight", failure)
            print()
            print("RESULT: FAIL (preflight)")
            return 1

        executed = [entry for entry in entries if entry.runner]
        results: dict[str, tuple[str, str]] = {}
        failures: list[tuple[Entry, HarnessFailure]] = []

        print()
        total = len(executed)
        for index, entry in enumerate(executed, start=1):
            print(
                f"  [{index:>2}/{total}] {entry.label:<58} {entry.class_name:<3} RUN",
                flush=True,
            )
            try:
                detail = RUNNERS[entry.runner](harness)
                results[entry.key] = ("PASS", detail)
                print(f"  [{index:>2}/{total}] {entry.label:<58} {entry.class_name:<3} PASS  {detail}")
            except HarnessFailure as failure:
                results[entry.key] = ("FAIL", failure.message)
                failures.append((entry, failure))
                print(f"  [{index:>2}/{total}] {entry.label:<58} {entry.class_name:<3} FAIL")
                print_failure(entry.label, failure)
            except lambda_runtime.LambdaFailure as failure:
                failure = HarnessFailure(failure.message, failure.output)
                results[entry.key] = ("FAIL", failure.message)
                failures.append((entry, failure))
                print(f"  [{index:>2}/{total}] {entry.label:<58} {entry.class_name:<3} FAIL")
                print_failure(entry.label, failure)
            except Exception as exc:  # noqa: BLE001 - a harness bug must fail the row, not abort the run
                failure = HarnessFailure(f"{type(exc).__name__}: {exc}", traceback.format_exc())
                results[entry.key] = ("FAIL", failure.message)
                failures.append((entry, failure))
                print(f"  [{index:>2}/{total}] {entry.label:<58} {entry.class_name:<3} FAIL")
                print_failure(entry.label, failure)

        for entry in entries:
            if not entry.covered_by:
                continue
            target = results.get(entry.covered_by)
            if target is None:
                results[entry.key] = ("FAIL", f"covered row {entry.covered_by} did not run")
                failures.append((entry, HarnessFailure(results[entry.key][1])))
            else:
                results[entry.key] = target

        pending = [entry for entry in entries if entry.pending]
        print()
        print("pending milestones (reported, never counted as pass)")
        if pending:
            for entry in pending:
                print(f"  {entry.key:<58} PENDING-MILESTONE {entry.pending}")
        else:
            print("  (none)")

        print()
        print("summary")
        for line in summary_lines(entries, results):
            print(line)

        passed = sum(
            1
            for entry in entries
            if not entry.pending and results.get(entry.key, ("FAIL", ""))[0] == "PASS"
        )
        failed = sum(1 for entry in entries if not entry.pending) - passed

        print()
        print(f"counts: {passed} passed, {failed} failed, {len(pending)} pending-milestone")
        if failures:
            print("RESULT: FAIL")
            return 1
        print("RESULT: PASS")
        return 0
    finally:
        if harness.runtime is not None:
            try:
                harness.runtime.close()
            except lambda_runtime.LambdaFailure as exc:
                print(f"  WARN  could not stop a Lambda function process: {exc.message}")
            except OSError as exc:
                print(f"  WARN  could not remove Lambda scratch files: {exc}")


if __name__ == "__main__":
    sys.exit(main())
