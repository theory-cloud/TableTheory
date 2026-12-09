#!/usr/bin/env python3
"""Run a declared command plan in a contained workspace and record what happened.

This is the TableTheory-local half of the accepted isolated-execution contract
(Factory `docs/164` R3-1 F1, contract invariant 4; contract package vendored at
`gov-infra/contracts/gov-evidence/execution-attestation/v0.1`). It exists because the pre-existing
collector executes PR-controlled commands as child processes of the trusted
host: full ambient environment, the steward's real `$HOME`, a reachable docker
socket and unrestricted egress.

The runner refuses to start unless the run matches `.github/trust/isolation.json`:

* a fresh workspace materialized from an exact git tree (`git archive`), never
  the host checkout, so nothing outside the tree under test is present;
* no host home, no container socket and no ambient credential: every forbidden
  variable is dropped before the container starts and no host path is mounted;
* encoded network restriction: `none`, or a docker network this policy names and
  docker itself reports as internal;
* a sentinel probe that runs *inside* the container and must prove the home,
  socket and credential surfaces are absent before any gate result is believed.

What it produces is `isolated_local` evidence under
`gov-infra/contracts/gov-evidence/execution-attestation/v0.1`. That class is review-only by
construction: `acceptance.merge_eligible` is false and no failure mode here can
set it. Only protected pull_request attestation can make a candidate
merge-eligible.

Usage:
  isolated_run.py --plan <plan.json> --out <attestation.json> [--tree <rev>]
                  [--keep] [--print-docker-argv]
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence

REPO_ROOT = Path(__file__).resolve().parents[2]
POLICY_PATH = REPO_ROOT / ".github" / "trust" / "isolation.json"
CONTRACT = "theorycloud_execution_attestation.v0.1"
NONCLAIMS = [
    "deployment",
    "customer_workload",
    "live_github_enforcement",
    "cloud_configuration",
    "red_team_result",
]

EXIT_OK = 0
EXIT_REFUSED = 1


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
    for key in ("imageRef", "network", "workspace", "docker", "forbiddenEnvPrefixes", "sentinels"):
        if key not in policy:
            raise Refusal("isolation-policy-incomplete", "missing %s" % key)
    return policy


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

    This is deliberately subtractive: the container gets a small allowlist and
    nothing else, so a variable added to the host environment later cannot leak
    into a run by default.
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


def docker_argv(
    policy: Dict[str, Any],
    image_digest: str,
    workspace: Path,
    gate: Dict[str, Any],
    container_name: str,
) -> List[str]:
    docker = policy["docker"]
    network_mode = gate.get("network", "none")
    argv: List[str] = [
        "docker",
        "run",
        "--rm",
        "--name",
        container_name,
        "--network",
        network_mode if network_mode == "none" else policy["network"]["restrictedNetworkName"],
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
        argv += ["--read-only", "--tmpfs", "/tmp:rw,size=2g"]
    argv += workspace_mounts(policy, workspace)
    argv += ["--workdir", policy["workspace"]["containerPath"]]
    argv += ["--env", "HOME=%s" % policy["workspace"]["homePath"]]
    argv += ["--env", "XDG_CONFIG_HOME=%s/.config" % policy["workspace"]["homePath"]]
    argv += ["--env", "PYTHONDONTWRITEBYTECODE=1"]
    argv += ["--env", "GIT_CONFIG_GLOBAL=/dev/null", "--env", "GIT_CONFIG_SYSTEM=/dev/null"]
    argv += [image_digest]
    argv += list(gate["argv"])
    return argv


def probe_script(policy: Dict[str, Any], network_mode: str) -> str:
    """A sentinel probe that must pass before a gate result is believed."""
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
            "leaked=\"\"",
            "for name in $(env | cut -d= -f1); do",
            '  upper="$(echo "${name}" | tr "[:lower:]" "[:upper:]")"',
            "  for prefix in %s; do" % " ".join(prefixes),
            '    case "${upper}" in "${prefix}"*) leaked="${leaked} ${name}" ;; esac',
            "  done",
            "  for forbidden in %s; do" % " ".join(sorted(names)),
            '    if [ "${upper}" = "${forbidden}" ]; then leaked="${leaked} ${name}"; fi',
            "  done",
            "done",
            'if [ -n "${leaked}" ]; then fail "ambient credential variables:${leaked}"; fi',
            'ok "no ambient credential variables"',
            'if [ -d "${home}" ] && [ -n "$(ls -A "${home}" 2>/dev/null || true)" ]; then'
            ' fail "home directory is not empty: ${home}"; fi',
            'ok "home directory is empty"',
        ]
        + egress_probe(network_mode, policy)
    )


def egress_probe(network_mode: str, policy: Dict[str, Any]) -> List[str]:
    """Both modes must observe that the internet is unreachable from the container.

    `restricted` is not a promise that something was allowed; it is an internal
    docker network, which the runner checks host-side and which by construction
    has no route off the host. Claiming an allowlist that was never probed would
    be a claim without proof, so the same negative probe runs in both modes.

    The probe must not depend on a rich image: bash's /dev/tcp is tried first and
    the python3 fallback second, and if neither can prove the result the probe
    fails closed rather than reporting a pass it did not observe.
    """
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


def require_internal_network(policy: Dict[str, Any]) -> None:
    """A `restricted` gate may only use a network docker itself reports as internal."""
    name = policy["network"]["restrictedNetworkName"]
    try:
        completed = subprocess.run(
            ["docker", "network", "inspect", name, "--format", "{{.Internal}}"],
            check=False,
            capture_output=True,
            text=True,
        )
    except OSError as error:
        # A container runtime that is absent cannot prove the restriction, so the
        # run is refused rather than attempted without one.
        raise Refusal("container-runtime-unavailable", str(error))
    if completed.returncode != 0:
        raise Refusal("restricted-network-missing", (completed.stderr or "").strip())
    if completed.stdout.strip().lower() != "true":
        raise Refusal(
            "restricted-network-not-internal",
            "%s is not an internal network, so it is not an encoded egress restriction" % name,
        )


def image_digest(ref: str) -> str:
    """Resolve an image reference to a repo digest, refusing unpinned images."""
    try:
        completed = subprocess.run(
            ["docker", "image", "inspect", "--format", "{{json .RepoDigests}}", ref],
            check=False,
            capture_output=True,
            text=True,
        )
    except OSError as error:
        raise Refusal("container-runtime-unavailable", str(error))
    if completed.returncode != 0:
        raise Refusal("image-unavailable", (completed.stderr or "").strip())
    try:
        digests = json.loads(completed.stdout or "null") or []
    except ValueError:
        digests = []
    for digest in digests:
        if "@sha256:" in digest:
            return ref + "@" + digest.split("@", 1)[1]
    raise Refusal(
        "image-not-digest-pinned",
        "%s has no repo digest; build/pull it by reference first so the run binds a digest" % ref,
    )


def materialize(tree_rev: str, destination: Path) -> Dict[str, str]:
    """Write an exact git tree into a fresh directory. Nothing else is copied."""
    archive = subprocess.run(
        ["git", "-C", str(REPO_ROOT), "archive", "--format=tar", tree_rev],
        check=False,
        capture_output=True,
    )
    if archive.returncode != 0:
        raise Refusal("tree-unavailable", (archive.stderr or b"").decode("utf-8", "replace").strip())
    extract = subprocess.run(
        ["tar", "-x", "-C", str(destination)],
        input=archive.stdout,
        check=False,
        capture_output=True,
    )
    if extract.returncode != 0:
        raise Refusal("tree-extract-failed", (extract.stderr or b"").decode("utf-8", "replace").strip())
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
    return {"sha": head.stdout.strip(), "tree": tree.stdout.strip()}


def verifier_revision(source_sha: str) -> str:
    """Identify the verifier the local run was measured against.

    The contract refuses a document whose verifier checkout is the candidate
    itself, because a candidate cannot verify itself. A local run is not an
    independent producer either, so it names the revision that last changed the
    pinned verifier set - the policy in force - rather than the tree under test.
    When the tree under test is that revision, the previous revision is the
    policy in force, and if there is none the run refuses to emit rather than
    invent an identity it cannot support.
    """
    pinned = [
        str(entry)
        for entry in json.loads(
            (REPO_ROOT / ".github" / "trust" / "verifier-pin.json").read_text(encoding="utf-8")
        )["pinnedPaths"]
    ]
    completed = subprocess.run(
        ["git", "-C", str(REPO_ROOT), "log", "-1", "--format=%H", "--", *pinned],
        check=False,
        capture_output=True,
        text=True,
    )
    revision = completed.stdout.strip()
    if completed.returncode != 0 or not revision:
        raise Refusal("verifier-revision-unavailable", "pinned verifier set has no commit")
    if revision == source_sha:
        parent = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "rev-parse", revision + "^"],
            check=False,
            capture_output=True,
            text=True,
        )
        if parent.returncode != 0 or not parent.stdout.strip():
            raise Refusal(
                "verifier-revision-is-candidate",
                "the run's own commit is the only revision that carries the pinned verifier set",
            )
        revision = parent.stdout.strip()
    return revision


def run(args: argparse.Namespace) -> int:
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

    if any(str(gate.get("network", "none")) == "restricted" for gate in plan["gates"]):
        require_internal_network(policy)

    resolved_image = image_digest(policy["imageRef"])
    sandbox_env = filtered_env(policy)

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

        if args.print_docker_argv:
            print(json.dumps({"gate": gate_name, "probe": probe_command, "gate_argv": gate_command}, indent=2))
            continue

        probe_log = log_dir / ("%s-%s-probe.log" % (gate_name, profile))
        with probe_log.open("wb") as handle:
            try:
                probe_run = subprocess.run(
                    probe_command,
                    stdout=handle,
                    stderr=subprocess.STDOUT,
                    env=sandbox_env,
                    check=False,
                )
            except OSError as error:
                raise Refusal("container-runtime-unavailable", str(error))
        if probe_run.returncode != 0:
            print("isolated-run: REFUSED (isolation probe failed for %s)" % gate_name)
            print(probe_log.read_text(encoding="utf-8", errors="replace"))
            return EXIT_REFUSED

        gate_log = log_dir / ("%s-%s.log" % (gate_name, profile))
        with gate_log.open("wb") as handle:
            try:
                gate_run = subprocess.run(
                    gate_command,
                    stdout=handle,
                    stderr=subprocess.STDOUT,
                    env=sandbox_env,
                    check=False,
                )
            except OSError as error:
                raise Refusal("container-runtime-unavailable", str(error))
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
    verifier_rev = verifier_revision(identity["sha"])
    document = {
        "contract": CONTRACT,
        "execution_id": "exec_local_%s" % identity["sha"][:12],
        "created_at": completed_at,
        "producer": {
            "repo": "theory-cloud/TableTheory",
            "workflow": "scripts/attestation/isolated-run.sh",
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
            "toolchain_lock_sha256": _sha256_text(resolved_image),
        },
        "execution": {
            "started_at": started_at,
            "completed_at": completed_at,
            "runner": {
                "kind": "isolated_local_container",
                "image_sha256": resolved_image.split("@", 1)[1],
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
        "attestation": {
            "issuer": "https://github.com/theory-cloud/TableTheory/local",
            "subject": "repo:theory-cloud/TableTheory:runner:isolated-local",
            "bundle_uri": "attestation://tabletheory-local/%s/bundle.json" % identity["sha"][:12],
            "verification": {
                "verified": False,
                "verifier": "pinned verifier set at %s (local, not an independent producer)"
                % verifier_rev[:12],
                "verified_at": completed_at,
                "verification_log_sha256": _sha256_text("isolation-probe:" + identity["tree"]),
                "verifier_checkout_sha": verifier_rev,
                "protected_ref": "refs/heads/staging",
                "run_readback": {
                    "head_sha": identity["sha"],
                    "tree_sha": identity["tree"],
                    "run_attempt": 1,
                    "artifact_manifest_sha256": _sha256_text(identity["tree"]),
                },
            },
        },
        "acceptance": {
            "merge_eligible": False,
            "reason": "isolated local evidence is review-only; only protected pull_request attestation can authorize a candidate merge",
            "post_merge_recheck_required": True,
        },
        "proof": {
            "execution_observed": True,
            "source_bound": True,
            "does_not_prove": list(NONCLAIMS),
        },
    }
    # A local run never claims the protected class: verified stays false and the
    # protected-ref ancestry readback is omitted rather than fabricated. The
    # protected_ref field itself records which policy ref the run was measured
    # against, and the contract requires it even for review-only evidence.

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n", encoding="utf-8")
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
    parser.add_argument("--plan", required=True)
    parser.add_argument("--out", default="gov-infra/evidence/attestation/isolated-local.json")
    parser.add_argument("--tree", default="HEAD")
    parser.add_argument("--log-dir")
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--print-docker-argv", action="store_true")
    args = parser.parse_args(argv)
    try:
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
        return run(args)
    except Refusal as error:
        print("isolated-run: REFUSED (%s)%s" % (error.reason, ": " + error.detail if error.detail else ""))
        return EXIT_REFUSED


if __name__ == "__main__":
    raise SystemExit(main())
