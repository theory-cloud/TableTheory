#!/usr/bin/env python3
"""Select the container daemon the local harness runs on, and apply it per command.

A local harness must not depend on which Docker context the last session left
active on the host, and it must not fix that by changing the host's setting.
Every proof profile in ``scripts/evidence/validation-gates.json`` declares
``linux``/``arm64``, and every toolchain image is built ``--platform
linux/arm64``. Nothing in the harness used to say so: ``docker`` read whatever
context was current, so a session that left an x86_64 daemon active silently put
every container under emulation. Under emulation the container's own probe still
reports ``aarch64`` (binfmt presents the guest architecture), so the collector's
after-the-fact architecture refusal could not even see it -- a green record on
the wrong daemon is not the evidence the profile claims.

This module makes the choice a decision the harness states, proves and logs:

* it **discovers** every daemon it can reach -- the registered ``docker``
  contexts, an ambient ``DOCKER_HOST`` when one is set, and the running
  ``colima`` profiles, which are frequently *not* registered as contexts;
* it **asks** each daemon for its architecture, never a name: a context called
  ``colima-amd64`` is only known to be amd64 because that daemon said so;
* it **selects exactly one** daemon of the architecture the proof needs (the
  architecture the proof profiles declare, else the host's native one), and it
  refuses -- with the table of what it saw -- when there is none or when several
  distinct native daemons would need a human to choose between them. An explicit
  selection by the caller (an ambient ``DOCKER_HOST``) wins and is verified the
  same way: a caller who names an x86_64 daemon is refused rather than quietly
  given a different one;
* it **applies the selection per command**. The selection reaches only the
  processes the harness starts -- ``DOCKER_HOST`` in that command's environment,
  with ``DOCKER_CONTEXT``, ``DOCKER_TLS_VERIFY`` and ``DOCKER_CERT_PATH`` cleared
  so a stale context or TLS pair cannot outrank or contradict it. A Python caller
  passes the child's environment from ``child_environment``; a shell caller
  evaluates ``shell_assignments``, which *exports* the endpoint rather than
  assigning a shell variable of the same name, so the docker calls it starts
  inherit the selection. ``docker
  context use``, ``colima start`` and ``colima stop`` are never invoked, and no
  file outside the run's own scratch is written, so the operator's next shell
  keeps its own default;
* it **says what it used**: the run's log names the selected endpoint, its
  server architecture and how it was chosen.

The host's *current* context is deliberately never consulted for the decision.
Reading it would make the selection depend on session order again; the choice is
the architecture the proof needs and nothing else.

Usage:
  scripts/contained/docker_profile.py env            # one exporting shell block
  scripts/contained/docker_profile.py env --json     # the record
  scripts/contained/docker_profile.py show           # the run-log line
  scripts/contained/docker_profile.py show --json    # the record
  scripts/contained/docker_profile.py env --architecture amd64
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import shlex
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

SCHEMA = "tabletheory_docker_profile.v1"
ARCHITECTURE_ALIASES = {
    "arm64": "arm64",
    "aarch64": "arm64",
    "armv8": "arm64",
    "armv8l": "arm64",
    "amd64": "amd64",
    "x86_64": "amd64",
    "x64": "amd64",
    "x86-64": "amd64",
}
# The variables that steer the docker CLI, in the order the CLI resolves them.
# ``DOCKER_HOST`` outranks ``DOCKER_CONTEXT``, so a selection made one way has to
# clear the other, and a TLS pair belonging to a different endpoint has to go with
# it: leaving it would ask the selected daemon to present another daemon's
# certificate.
SELECTOR_VARIABLES = ("DOCKER_CONTEXT", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH")
# Every daemon is asked with a bound, so an unreachable or wedged endpoint is one
# row in the table rather than a hung collection.
PROBE_TIMEOUT_SECONDS = 20
REPO_ROOT = Path(__file__).resolve().parents[2]
PROOF_REGISTRY_PATH = REPO_ROOT / "scripts" / "evidence" / "validation-gates.json"


class DockerProfileRefused(RuntimeError):
    """No single daemon of the required architecture could be selected.

    Carries what the resolver saw, so a refusal can print the table a human needs
    to choose from without the caller having to re-run discovery.
    """

    def __init__(
        self,
        message: str,
        observed: Optional[Sequence["Candidate"]] = None,
        required: Optional[str] = None,
    ) -> None:
        super().__init__(message)
        self.observed: List[Candidate] = list(observed or [])
        self.required = required


@dataclass
class Candidate:
    """One reachable daemon, with the architecture that daemon reported."""

    source: str
    name: str
    endpoint: str
    architecture: Optional[str]
    detail: str = ""

    def native(self, required: Optional[str]) -> bool:
        return (
            self.architecture is not None
            and required is not None
            and self.architecture == required
        )

    def as_record(self) -> Dict[str, Any]:
        return {
            "source": self.source,
            "name": self.name,
            "endpoint": self.endpoint,
            "architecture": self.architecture,
            "detail": self.detail,
        }


@dataclass
class Profile:
    """The selection: one candidate plus what a run should export for it."""

    required_architecture: Optional[str]
    required_source: str
    host_architecture: Optional[str]
    candidate: Candidate
    chosen: str
    observed: List[Candidate] = field(default_factory=list)

    def as_record(self) -> Dict[str, Any]:
        return {
            "schema": SCHEMA,
            "requiredArchitecture": self.required_architecture,
            "requiredSource": self.required_source,
            "hostArchitecture": self.host_architecture,
            "chosen": self.chosen,
            "selected": self.candidate.as_record(),
            "observed": [candidate.as_record() for candidate in self.observed],
        }

    def describe(self) -> str:
        selected = self.candidate
        return (
            f"docker-profile: DOCKER_HOST={selected.endpoint} "
            f"architecture={selected.architecture} chosen={self.chosen} "
            f"(required={self.required_architecture} from {self.required_source}; "
            f"discovered as {selected.source}:{selected.name}; "
            f"host native={self.host_architecture or 'unknown'})"
        )


def normalize_architecture(value: Any) -> Optional[str]:
    """Map a machine or daemon architecture onto the two families this repo names.

    A variant suffix (``arm64/v8``, as a container platform spells it) is dropped
    before the lookup: the variant says which arm64 revision, not which family.
    """
    if value is None:
        return None
    raw = str(value).strip().lower()
    if not raw:
        return None
    base = raw.split("/", 1)[0].strip()
    return ARCHITECTURE_ALIASES.get(base)


def host_architecture(machine: Optional[str] = None) -> Optional[str]:
    return normalize_architecture(machine if machine is not None else platform.machine())


def _run(argv: List[str], *, timeout: int = PROBE_TIMEOUT_SECONDS, environ=None):
    """Run one client command, with endpoints as arguments and never a shell."""
    environment = dict(os.environ if environ is None else environ)
    for name in ("DOCKER_HOST",) + SELECTOR_VARIABLES:
        environment.pop(name, None)
    return subprocess.run(
        list(argv),
        check=False,
        capture_output=True,
        text=True,
        timeout=timeout,
        env=environment,
    )


def _first_line(text: str) -> str:
    stripped = (text or "").strip()
    return stripped.splitlines()[0].strip() if stripped else ""


def check_client(runner=None) -> None:
    """Prove the client itself can be executed, before asking any daemon.

    ``docker --version`` needs no daemon, so the only way it fails is that the
    client could not be started at all -- an unexecutable or absent program. A
    caller distinguishes that from "no daemon answered" with this, rather than by
    reading a refusal backwards: the daemon refusals below all mean the client
    ran and the daemons were the problem.
    """
    runner = _run if runner is None else runner
    runner(["docker", "--version"])


def probe_argv(endpoint: str) -> List[str]:
    """The one question asked of a daemon: which architecture do *you* serve?

    The endpoint is a single argument, so a socket path or host string can never
    be read as a flag or as shell text.
    """
    return ["docker", "--host", endpoint, "info", "--format", "{{.Architecture}}"]


def probe(runner, endpoint: str) -> Tuple[Optional[str], str]:
    """Ask one daemon for its architecture; never guess it from a name."""
    try:
        result = runner(probe_argv(endpoint))
    except (OSError, subprocess.SubprocessError) as error:  # pragma: no cover - host dependent
        return None, f"probe failed: {error}"
    if result.returncode != 0:
        return None, "probe failed: " + (_first_line(result.stderr) or "unreachable")
    return normalize_architecture(_first_line(result.stdout)), ""


def ambient_candidate(runner, environ: Dict[str, str]) -> Optional[Candidate]:
    """The daemon the caller's own environment already points at, when it does."""
    host = (environ.get("DOCKER_HOST") or "").strip()
    if not host:
        return None
    architecture, detail = probe(runner, host)
    return Candidate(
        source="ambient",
        name="DOCKER_HOST",
        endpoint=host,
        architecture=architecture,
        detail=detail,
    )


def context_candidates(runner) -> List[Candidate]:
    """Every registered docker context, with the architecture its daemon reports."""
    try:
        listing = runner(["docker", "context", "ls", "--format", "{{.Name}}"])
    except (OSError, subprocess.SubprocessError):  # pragma: no cover - host dependent
        return []
    if listing.returncode != 0:
        return []
    candidates: List[Candidate] = []
    for name in (line.strip() for line in (listing.stdout or "").splitlines()):
        if not name:
            continue
        try:
            inspected = runner(
                [
                    "docker",
                    "context",
                    "inspect",
                    name,
                    "--format",
                    "{{.Endpoints.docker.Host}}",
                ]
            )
        except (OSError, subprocess.SubprocessError):  # pragma: no cover - host dependent
            inspected = None
        endpoint = (
            _first_line(inspected.stdout)
            if inspected is not None and inspected.returncode == 0
            else ""
        )
        architecture, detail = probe(runner, endpoint) if endpoint else (None, "no endpoint")
        candidates.append(
            Candidate(
                source="context",
                name=name,
                endpoint=endpoint or f"context:{name}",
                architecture=architecture,
                detail=detail,
            )
        )
    return candidates


def colima_candidates(runner, home: Optional[Path] = None) -> List[Candidate]:
    """Running colima profiles, which a host often leaves unregistered as contexts.

    Read-only: ``colima list --json`` states the profile and its status, and the
    daemon behind each socket is then asked for its architecture like any other.
    A stopped profile is not a candidate -- starting it is exactly the host change
    this module may not make.
    """
    try:
        listing = runner(["colima", "list", "--json"])
    except (OSError, subprocess.SubprocessError):
        return []
    if listing.returncode != 0 or not (listing.stdout or "").strip():
        return []
    # The CLI emits one JSON object per line; a single array is accepted too so the
    # reader survives either shape without guessing.
    profiles: List[Any] = []
    try:
        document = json.loads(listing.stdout)
    except ValueError:
        document = None
    if isinstance(document, list):
        profiles = list(document)
    else:
        for line in (listing.stdout or "").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                profiles.append(json.loads(line))
            except ValueError:
                continue
    resolved_home = Path(home if home is not None else Path.home())
    candidates: List[Candidate] = []
    for profile in profiles:
        if not isinstance(profile, dict):
            continue
        name = str(profile.get("name") or "").strip()
        status = str(profile.get("status") or "").strip().lower()
        if not name or status != "running":
            continue
        endpoint = f"unix://{resolved_home / '.colima' / name / 'docker.sock'}"
        architecture, detail = probe(runner, endpoint)
        candidates.append(
            Candidate(
                source="colima",
                name=name,
                endpoint=endpoint,
                architecture=architecture,
                detail=detail or f"colima profile {name} reports {profile.get('arch')}",
            )
        )
    return candidates


def discover(
    runner=None,
    environ: Optional[Dict[str, str]] = None,
    home: Optional[Path] = None,
) -> List[Candidate]:
    """Every daemon this host offers, one entry per distinct endpoint."""
    runner = _run if runner is None else runner
    source = dict(os.environ if environ is None else environ)
    observed: List[Candidate] = []
    ambient = ambient_candidate(runner, source)
    if ambient is not None:
        observed.append(ambient)
    observed.extend(context_candidates(runner))
    observed.extend(colima_candidates(runner, home))
    deduplicated: List[Candidate] = []
    seen: Dict[str, Candidate] = {}
    for candidate in observed:
        endpoint = candidate.endpoint.rstrip("/")
        existing = seen.get(endpoint)
        if existing is None:
            seen[endpoint] = candidate
            deduplicated.append(candidate)
            continue
        # One daemon, several names: keep the first (ambient, then context, then
        # colima) and record that the endpoint answered more than once, so two
        # names for one daemon can never look like two daemons needing a choice.
        if candidate.architecture and not existing.architecture:
            existing.architecture = candidate.architecture
        if candidate.detail:
            existing.detail = f"{existing.detail}; {candidate.detail}".strip("; ")
    return deduplicated


def declared_proof_architecture(registry_path: Optional[Path] = None) -> Optional[str]:
    """The architecture the tracked proof profiles declare, when they agree on one.

    The profiles are the declaration the assignment means by "unless declared
    otherwise": every one of them names ``linux``/``arm64``, so a host whose own
    machine architecture is amd64 still needs an arm64 daemon to produce them.
    Zero or several distinct declarations is not a declaration, and the caller
    falls back to the host's native architecture.
    """
    path = Path(registry_path if registry_path is not None else PROOF_REGISTRY_PATH)
    try:
        registry = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    profiles = registry.get("proofProfiles")
    if not isinstance(profiles, dict):
        return None
    declared = set()
    for profile in profiles.values():
        if not isinstance(profile, dict):
            continue
        environment = profile.get("environment")
        if not isinstance(environment, dict):
            continue
        declared_platform = environment.get("platform")
        if not isinstance(declared_platform, dict):
            continue
        architecture = normalize_architecture(declared_platform.get("arch"))
        if architecture:
            declared.add(architecture)
    return declared.pop() if len(declared) == 1 else None


def required_architecture(
    explicit: Optional[str] = None, registry_path: Optional[Path] = None
) -> Tuple[Optional[str], str]:
    """The architecture the proof needs, and how that was decided.

    An explicit request wins, then the tracked profiles' declaration, then the
    host's own architecture. The second step is what keeps the selection a fact
    about the proof rather than about the machine the steward happens to hold.
    """
    if explicit is not None and str(explicit).strip():
        architecture = normalize_architecture(explicit)
        if architecture is None:
            raise DockerProfileRefused(
                "refuse to select a docker daemon: %r is not an architecture this "
                "harness names (arm64 or amd64)" % (explicit,)
            )
        return architecture, "explicit"
    declared = declared_proof_architecture(registry_path)
    if declared is not None:
        return declared, "the proof profiles"
    return host_architecture(), "the host"


def selection_table(observed: Sequence[Candidate], required: Optional[str]) -> str:
    """What the resolver saw, for a human to choose from."""
    rows = [
        (
            candidate.source,
            candidate.name,
            candidate.endpoint,
            candidate.architecture or "unreachable",
            "native" if candidate.native(required) else "",
        )
        for candidate in observed
    ]
    if not rows:
        return "  (no daemon was reachable: no docker context answered, no " \
            "DOCKER_HOST was set and no colima profile was running)"
    widths = [max(len(row[index]) for row in rows) for index in range(len(rows[0]))]
    widths = [
        max(width, len(heading))
        for width, heading in zip(widths, ("SOURCE", "NAME", "ENDPOINT", "ARCH", ""))
    ]
    lines = ["  " + "  ".join(
        heading.ljust(width) for heading, width in zip(("SOURCE", "NAME", "ENDPOINT", "ARCH", ""), widths)
    ).rstrip()]
    for row in rows:
        lines.append(
            "  "
            + "  ".join(value.ljust(width) for value, width in zip(row, widths)).rstrip()
        )
    return "\n".join(lines)


def select(
    required: Optional[str], observed: Sequence[Candidate]
) -> Tuple[Candidate, str]:
    """Pick the one daemon of the required architecture, or refuse.

    The rules are ordered and pure so a control can prove each of them:

    1. the daemon the caller's environment already points at, when it serves the
       required architecture: an explicit choice is not overridden, and it is
       verified like any other;
    2. the single daemon of the required architecture among the rest;
    3. refusal when there is none, when the caller's explicit choice serves
       another architecture, or when more than one distinct daemon would need a
       human to choose between them.

    The host's current context is not an input. It is what made the old behaviour
    depend on session order, and a decision that reads it again would too.
    """
    if required is None:
        raise DockerProfileRefused(
            "refuse to select a docker daemon: this host's architecture is not one "
            "this harness names (arm64 or amd64), and the proof profiles declare none",
            observed,
            required,
        )
    for candidate in observed:
        if candidate.source != "ambient":
            continue
        if candidate.native(required):
            return candidate, "explicit"
        raise DockerProfileRefused(
            "refuse to select a docker daemon: DOCKER_HOST names %s, which serves %s, "
            "but this run needs %s; an explicit selection is verified like any other "
            "rather than quietly replaced"
            % (
                candidate.endpoint,
                candidate.architecture or "nothing reachable",
                required,
            ),
            observed,
            required,
        )
    native = [candidate for candidate in observed if candidate.native(required)]
    if len(native) == 1:
        return native[0], "discovered"
    if native:
        raise DockerProfileRefused(
            "refuse to select a docker daemon: %d distinct %s daemons are reachable "
            "and none was named explicitly (%s); set DOCKER_HOST to the one this run "
            "should use"
            % (
                len(native),
                required,
                ", ".join(
                    "%s:%s" % (candidate.source, candidate.name) for candidate in native
                ),
            ),
            observed,
            required,
        )
    raise DockerProfileRefused(
        "refuse to select a docker daemon: no reachable daemon reports the required "
        "architecture %s; the proof profiles are bound to it and this harness will "
        "not produce them under emulation" % (required,),
        observed,
        required,
    )


def resolve(
    environ: Optional[Dict[str, str]] = None,
    runner=None,
    home: Optional[Path] = None,
    required: Optional[str] = None,
    registry_path: Optional[Path] = None,
) -> Profile:
    """Discover, ask, select -- in one place, with no side effect on the host."""
    runner = _run if runner is None else runner
    architecture, architecture_source = required_architecture(required, registry_path)
    source = dict(os.environ if environ is None else environ)
    observed = discover(runner, source, home)
    candidate, chosen = select(architecture, observed)
    return Profile(
        required_architecture=architecture,
        required_source=architecture_source,
        host_architecture=host_architecture(),
        candidate=candidate,
        chosen=chosen,
        observed=observed,
    )


def environment_updates(profile: Profile) -> Dict[str, Optional[str]]:
    """Exactly what a started command needs, and nothing for the host.

    ``None`` means "unset". The selection is always expressed as ``DOCKER_HOST``,
    so a shell caller has one line to evaluate and no ordering question between
    ``DOCKER_HOST`` and ``DOCKER_CONTEXT``.
    """
    updates: Dict[str, Optional[str]] = {name: None for name in SELECTOR_VARIABLES}
    updates["DOCKER_HOST"] = profile.candidate.endpoint
    return updates


def apply_to_environ(
    environ: Optional[Dict[str, str]] = None,
    runner=None,
    home: Optional[Path] = None,
    required: Optional[str] = None,
    registry_path: Optional[Path] = None,
) -> Profile:
    """Resolve once, then pin the selection in this process's environment.

    Callers that start commands inherit it from here; nothing is written to the
    host's docker configuration, so the operator's next shell is untouched.
    """
    source = os.environ if environ is None else environ
    profile = resolve(dict(source), runner, home, required, registry_path)
    for name, value in environment_updates(profile).items():
        if value is None:
            source.pop(name, None)
        else:
            source[name] = value
    return profile


def child_environment(
    profile: Profile, base: Optional[Dict[str, str]] = None
) -> Dict[str, str]:
    """The environment one started command receives.

    ``DOCKER_HOST`` is the selection; ``DOCKER_CONTEXT``, ``DOCKER_TLS_VERIFY``
    and ``DOCKER_CERT_PATH`` are absent, so a context the operator happened to
    have exported cannot outrank the selection and a TLS pair for another endpoint
    cannot be presented to it.
    """
    environment = dict(os.environ if base is None else base)
    for name, value in environment_updates(profile).items():
        if value is None:
            environment.pop(name, None)
        else:
            environment[name] = value
    return environment


def selection_dict(profile: Profile) -> Dict[str, Any]:
    """The selection as a dict, for a Python caller that is not this process."""
    record = profile.as_record()
    record["environment"] = {
        name: value
        for name, value in environment_updates(profile).items()
        if value is not None
    }
    record["cleared"] = [
        name for name, value in environment_updates(profile).items() if value is None
    ]
    return record


def shell_line(profile: Profile) -> str:
    """One shell-safe assignment line: ``DOCKER_HOST=...``.

    The value is quoted by ``shlex.quote``, so a socket path carrying a space or a
    metacharacter is one assignment and not shell text. ``shell_assignments`` is
    what a caller evaluates: this line on its own is a shell variable, which no
    started command inherits.
    """
    return "DOCKER_HOST=" + shlex.quote(profile.candidate.endpoint)


def shell_assignments(profile: Profile) -> str:
    """The assignment, then an unset for each variable the selection outranks.

    ``export`` is load-bearing, and it is the caller's: a bare assignment evaluated
    into a shell is a shell variable, and only an *exported* one reaches the
    commands the caller starts. A caller therefore evaluates this block as
    ``eval "export ${...}"`` -- the assignment exported, the unsets applied -- and
    a caller that dropped the ``export`` would run its docker calls on whatever
    context the host last had active while its log named the selected endpoint.
    The unsets travel with it for the same reason: a stale ``DOCKER_CONTEXT`` or
    TLS pair the operator had already exported would otherwise be inherited by
    those commands beside the selection.
    """
    lines = [shell_line(profile)]
    for name in SELECTOR_VARIABLES:
        lines.append(f"unset {name}")
    return "\n".join(lines)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Select the container daemon the local harness runs on."
    )
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("env", "show"):
        command = commands.add_parser(name)
        command.add_argument(
            "--json", action="store_true", help="print the profile record instead of a line"
        )
        command.add_argument(
            "--architecture",
            default=None,
            help="the architecture the proof needs (default: the proof profiles' "
            "declaration, else this host's)",
        )
    args = parser.parse_args(argv)
    try:
        profile = resolve(required=args.architecture)
    except DockerProfileRefused as error:
        print(f"docker-profile: {error}", file=sys.stderr)
        if error.observed:
            print("docker-profile: what was discovered:", file=sys.stderr)
            print(selection_table(error.observed, error.required), file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(selection_dict(profile), indent=2, sort_keys=True))
        return 0
    print(shell_assignments(profile) if args.command == "env" else profile.describe())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
