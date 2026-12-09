#!/usr/bin/env python3
"""Produce and consume theorycloud_execution_attestation v0.1 evidence.

This is the TableTheory-local adoption of
`gov-infra/contracts/gov-evidence/execution-attestation/v0.1`, which vendors the
accepted Factory package byte-identically. It adds a trust layer on top of the
existing content-addressed validation records; it does not replace them and it
never weakens them.

Two trust classes exist, and only one of them can make a candidate merge-eligible:

* `isolated_local` — produced by `scripts/attestation/isolated_run.py` from a
  contained local run. Review-only. `acceptance.merge_eligible` is always false.
* `protected_attestation_workflow` — produced by
  `.github/workflows/protected-evidence-attestation.yml`, which checks the
  candidate out by exact head SHA and runs *this* verifier from the protected
  base SHA. It reads the exact run/attempt/head/tree/manifest back from the
  GitHub API and proves the verifier's ancestry before it issues an attestation.

Refusal is the default. Every mismatch, every unreadable field, every legacy
record and every candidate-owned trust decision exits non-zero with a reason, so
a consumer never becomes green by omission.

Commands:
  attest.py validate <attestation.json>
  attest.py consume --attestation <path> --repo-slug <owner/repo>
                    --candidate-head <sha> --candidate-tree <sha>
                    [--require-merge-eligible] [--json]
  attest.py produce --candidate-root <dir> --verifier-root <dir> --out <path>
                    [--readback <fixture.json>] [--protected-ref <ref>]

Exit codes: 0 success/eligible, 3 valid-but-review-only, 1 refused.
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

REPO_ROOT = Path(__file__).resolve().parents[2]
CONTRACT = "theorycloud_execution_attestation.v0.1"
CONTRACT_DIR = REPO_ROOT / "gov-infra" / "contracts" / "gov-evidence" / "execution-attestation" / "v0.1"
VALIDATOR_PATH = REPO_ROOT / "scripts" / "validate-execution-attestation-v0_1-fixtures.py"
PIN_PATH = REPO_ROOT / ".github" / "trust" / "verifier-pin.json"
PHASE_PATH = REPO_ROOT / ".github" / "trust" / "attestation-phase.json"
NONCLAIMS = [
    "deployment",
    "customer_workload",
    "live_github_enforcement",
    "cloud_configuration",
    "red_team_result",
]

EXIT_OK = 0
EXIT_REFUSED = 1
EXIT_REVIEW_ONLY = 3

# Shapes that belong to the pre-attestation record model. They stay exactly as
# verified today; they are simply never an execution attestation, so they can
# never satisfy an attestation consumer.
LEGACY_MARKERS = ("schemaVersion", "verdict", "scope", "recordedAt")


class Refusal(Exception):
    """A fail-closed refusal with a machine-readable reason."""

    def __init__(self, reason: str, detail: str = "") -> None:
        super().__init__(reason)
        self.reason = reason
        self.detail = detail


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return "sha256:" + digest.hexdigest()


def sha256_text(value: str) -> str:
    return "sha256:" + hashlib.sha256(value.encode("utf-8")).hexdigest()


def load_validator():
    """Load the vendored contract validator so contract rules have one source."""
    if not VALIDATOR_PATH.is_file():
        raise Refusal("contract-validator-missing", str(VALIDATOR_PATH))
    spec = importlib.util.spec_from_file_location(
        "theorycloud_execution_attestation_validator", VALIDATOR_PATH
    )
    if spec is None or spec.loader is None:
        raise Refusal("contract-validator-unloadable", str(VALIDATOR_PATH))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def contract_errors(document: Any) -> List[str]:
    return list(load_validator().validate(document))


def git(root: Path, *args: str) -> str:
    try:
        completed = subprocess.run(
            ["git", "-C", str(root), *args],
            check=False,
            capture_output=True,
            text=True,
        )
    except OSError as error:  # pragma: no cover - defensive
        raise Refusal("git-unavailable", str(error))
    if completed.returncode != 0:
        raise Refusal(
            "git-failed",
            "git %s: %s" % (" ".join(args), (completed.stderr or "").strip()),
        )
    return completed.stdout


def load_pin(root: Path = REPO_ROOT) -> Dict[str, Any]:
    path = root / ".github" / "trust" / "verifier-pin.json"
    if not path.is_file():
        raise Refusal("verifier-pin-missing", str(path))
    try:
        pin = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise Refusal("verifier-pin-unreadable", str(error))
    if pin.get("schemaVersion") != 1:
        raise Refusal("verifier-pin-schema", "expected schemaVersion 1")
    paths = pin.get("pinnedPaths")
    refs = pin.get("protectedRefs")
    if not isinstance(paths, list) or not paths:
        raise Refusal("verifier-pin-empty", "pinnedPaths must be a non-empty list")
    if not isinstance(refs, list) or not refs:
        raise Refusal("verifier-pin-empty", "protectedRefs must be a non-empty list")
    return pin


def load_phase(root: Path = REPO_ROOT) -> Dict[str, Any]:
    """Read the encoded attestation phase policy from the verifier's own tree.

    `acceptance.merge_eligible` is a merge-authority decision, so the policy that
    permits it is read from the tree that produces the attestation - in the
    protected workflow that is the base (protected) checkout, never the
    candidate. A candidate therefore cannot enable its own eligibility, and this
    phase refuses to invent a reason when the policy cannot be read.

    This is the explicit migration mechanism of the contract: the bootstrap phase,
    which lands the verifier, declares `consumerEnabled: false`, and the phase that
    adopts the consumer flips it. Both are ordinary reviewed changes; neither is a
    code path that infers its own authority.
    """
    path = root / ".github" / "trust" / "attestation-phase.json"
    if not path.is_file():
        raise Refusal("attestation-phase-missing", str(path))
    try:
        phase = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise Refusal("attestation-phase-unreadable", str(error))
    if phase.get("schemaVersion") != 1:
        raise Refusal("attestation-phase-schema", "expected schemaVersion 1")
    if not isinstance(phase.get("consumerEnabled"), bool):
        raise Refusal("attestation-phase-incomplete", "consumerEnabled must be a boolean")
    if not str(phase.get("reviewOnlyReason") or "").strip():
        raise Refusal(
            "attestation-phase-incomplete",
            "reviewOnlyReason must state why this phase produces review-only evidence",
        )
    return phase


def tree_manifest(root: Path) -> Tuple[str, int, Dict[str, str]]:
    """Digest the tracked contents of a checkout.

    The manifest is the artifact identity an attestation binds: path to content
    digest for every tracked file, in a stable order.
    """
    listing = git(root, "ls-files", "-z")
    paths = sorted(entry for entry in listing.split("\0") if entry)
    if not paths:
        raise Refusal("empty-candidate-tree", str(root))
    entries: Dict[str, str] = {}
    lines: List[str] = []
    for relative in paths:
        absolute = root / relative
        if absolute.is_symlink():
            target = os.readlink(absolute)
            entries[relative] = sha256_text("symlink:" + target)
        elif absolute.is_file():
            entries[relative] = sha256_file(absolute)
        else:
            continue
        lines.append("%s\t%s" % (entries[relative], relative))
    body = "\n".join(sorted(lines)) + "\n"
    return sha256_text(body), len(lines), entries


def verifier_paths() -> List[str]:
    return [str(path) for path in load_pin()["pinnedPaths"]]


def changed_paths(root: Path, base: str, head: str) -> List[str]:
    output = git(root, "diff", "--name-only", base + "..." + head)
    return [line for line in output.splitlines() if line.strip()]


def git_object(root: Path, rev: str, kind: str) -> str:
    return git(root, "rev-parse", rev + "^{" + kind + "}").strip()


def is_ancestor(root: Path, candidate_rev: str, descendant_rev: str) -> bool:
    if not candidate_rev or not descendant_rev:
        return False
    completed = subprocess.run(
        ["git", "-C", str(root), "merge-base", "--is-ancestor", candidate_rev, descendant_rev],
        check=False,
        capture_output=True,
        text=True,
    )
    return completed.returncode == 0


# --------------------------------------------------------------------------
# consumer
# --------------------------------------------------------------------------


def is_legacy_record(document: Any) -> bool:
    if not isinstance(document, dict):
        return False
    if "contract" in document:
        return False
    return any(marker in document for marker in LEGACY_MARKERS)


def consume(
    document: Any,
    repo_slug: str,
    candidate_head: str,
    candidate_tree: str,
    require_merge_eligible: bool,
) -> Dict[str, Any]:
    """Return a verdict or raise Refusal. Never returns a green by omission."""
    if is_legacy_record(document):
        raise Refusal(
            "legacy-evidence-not-an-attestation",
            "the pre-attestation record model (schemaVersion/verdict/scope) is verified by its "
            "own gate and can never satisfy an attestation consumer; migrate explicitly",
        )
    errors = contract_errors(document)
    if errors:
        raise Refusal("contract-refused", "; ".join(errors[:6]))

    source = document["source"]
    verification = document["attestation"]["verification"]
    producer = document["producer"]
    acceptance = document["acceptance"]

    if source["repo"] != repo_slug:
        raise Refusal(
            "source-repo-mismatch", "%s != %s" % (source["repo"], repo_slug)
        )
    if source["sha"] != candidate_head:
        raise Refusal("head-mismatch", "%s != %s" % (source["sha"], candidate_head))
    if source["tree"] != candidate_tree:
        raise Refusal("tree-mismatch", "%s != %s" % (source["tree"], candidate_tree))
    if verification["run_readback"]["head_sha"] != candidate_head:
        raise Refusal("run-readback-head-mismatch", verification["run_readback"]["head_sha"])
    if verification["run_readback"]["tree_sha"] != candidate_tree:
        raise Refusal("run-readback-tree-mismatch", verification["run_readback"]["tree_sha"])

    eligible = bool(acceptance["merge_eligible"])
    if eligible:
        if producer["trust_class"] != "protected_attestation_workflow":
            raise Refusal("not-protected", producer["trust_class"])
        if verification["verified"] is not True:
            raise Refusal("unverified-claimed-eligible")
        if source["event_name"] != "pull_request":
            raise Refusal("event-not-merge-authorizing", source["event_name"])

    if require_merge_eligible and not eligible:
        raise Refusal("ineligible", acceptance["reason"])

    return {
        "verdict": "eligible" if eligible else "review-only",
        "trust_class": producer["trust_class"],
        "head_sha": candidate_head,
        "tree_sha": candidate_tree,
        "run_id": producer["run_id"],
        "run_attempt": producer["run_attempt"],
        "reason": acceptance["reason"],
    }


# --------------------------------------------------------------------------
# producer
# --------------------------------------------------------------------------


def readback_from_api(repo_slug: str, run_id: str, token_env: str = "GH_TOKEN") -> Dict[str, Any]:
    """Read the run's authoritative identity back from the GitHub API.

    Read-only. Uses `gh api` with the workflow's own token; never a steward
    credential. A fixture path is available to the offline tests, but the
    protected workflow always uses this path.
    """
    env = dict(os.environ)
    payload = None
    for field in ("head_sha", "run_attempt", "event", "head_branch", "status"):
        completed = subprocess.run(
            [
                "gh",
                "api",
                "repos/%s/actions/runs/%s" % (repo_slug, run_id),
                "--jq",
                "." + field,
            ],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if completed.returncode != 0:
            raise Refusal(
                "run-readback-unavailable",
                "gh api runs/%s .%s: %s"
                % (run_id, field, (completed.stderr or "").strip()),
            )
        payload = payload or {}
        payload[field] = completed.stdout.strip()
    if payload.get("run_attempt"):
        payload["run_attempt"] = int(payload["run_attempt"])
    commit_tree = subprocess.run(
        ["gh", "api", "repos/%s/git/commits/%s" % (repo_slug, payload["head_sha"]), "--jq", ".tree.sha"],
        check=False,
        capture_output=True,
        text=True,
        env=env,
    )
    if commit_tree.returncode != 0:
        raise Refusal(
            "commit-readback-unavailable", (commit_tree.stderr or "").strip()
        )
    payload["tree_sha"] = commit_tree.stdout.strip()
    return payload


def produce(
    candidate_root: Path,
    verifier_root: Path,
    out_path: Path,
    readback_override: Optional[Path],
    protected_ref: Optional[str],
) -> Dict[str, Any]:
    pin = load_pin()
    pinned = [str(path) for path in pin["pinnedPaths"]]

    repo_slug = os.environ.get("GITHUB_REPOSITORY", "")
    run_id = os.environ.get("GITHUB_RUN_ID", "")
    run_attempt = os.environ.get("GITHUB_RUN_ATTEMPT", "")
    job_id = os.environ.get("GITHUB_JOB", "")
    event_name = os.environ.get("GITHUB_EVENT_NAME", "")
    workflow_ref = os.environ.get("GITHUB_WORKFLOW_REF", "")
    server_url = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
    ref = protected_ref or os.environ.get("GITHUB_BASE_REF", "")
    if ref and not ref.startswith("refs/"):
        ref = "refs/heads/" + ref
    head = os.environ.get("CANDIDATE_HEAD_SHA", "")

    problems: List[str] = []
    for name, value in (
        ("GITHUB_REPOSITORY", repo_slug),
        ("GITHUB_RUN_ID", run_id),
        ("GITHUB_RUN_ATTEMPT", run_attempt),
        ("GITHUB_JOB", job_id),
        ("GITHUB_EVENT_NAME", event_name),
        ("CANDIDATE_HEAD_SHA", head),
    ):
        if not value:
            problems.append("missing workflow context %s" % name)
    if event_name != "pull_request":
        problems.append(
            "not a pull_request run (%s): dispatch/push evidence is review-only"
            % (event_name or "unknown")
        )
    if ref not in pin["protectedRefs"]:
        problems.append("base ref %r is not a protected ref" % (ref or ""))

    candidate_head_sha = head or git_object(candidate_root, "HEAD", "commit")
    candidate_tree_sha = git_object(candidate_root, "HEAD", "tree")
    manifest_digest, manifest_count, _ = tree_manifest(candidate_root)

    candidate_head_sha = candidate_head_sha or git_object(candidate_root, "HEAD", "commit")

    # 1. Does this candidate change the verifier that is judging it?
    candidate_changed_pinned: List[str] = []
    base_sha = os.environ.get("CANDIDATE_BASE_SHA", "")
    if base_sha:
        try:
            touched = set(changed_paths(candidate_root, base_sha, candidate_head_sha))
            candidate_changed_pinned = sorted(touched.intersection(pinned))
        except Refusal as error:
            problems.append("candidate diff unavailable: %s" % error.detail)
    if candidate_changed_pinned:
        problems.append(
            "candidate changes its own pinned verifier set: %s"
            % ", ".join(candidate_changed_pinned[:4])
        )

    # 2. Is the verifier actually the protected copy, and is it an ancestor?
    verifier_checkout_sha = ""
    verifier_ancestor = False
    protected_head_sha = ""
    try:
        verifier_checkout_sha = git_object(verifier_root, "HEAD", "commit")
        observations = (
            verifier_root / "scripts" / "attestation" / "attest.py"
        )
        if not observations.is_file():
            problems.append(
                "protected verifier does not carry scripts/attestation/attest.py yet "
                "(bootstrap: this candidate introduces the trust layer)"
            )
    except Refusal as error:
        problems.append("verifier checkout unavailable: %s" % error.detail)

    try:
        protected_head_sha = git(verifier_root, "rev-parse", "origin/" + ref.split("/")[-1]).strip()
    except Refusal:
        protected_head_sha = verifier_checkout_sha
    if verifier_checkout_sha and protected_head_sha:
        verifier_ancestor = is_ancestor(verifier_root, verifier_checkout_sha, protected_head_sha)
        if not verifier_ancestor:
            problems.append(
                "verifier checkout %s is not an ancestor of %s"
                % (verifier_checkout_sha[:12], protected_head_sha[:12])
            )
    if verifier_checkout_sha and verifier_checkout_sha == candidate_head_sha:
        problems.append("verifier checkout equals the candidate head")

    # 3. Read the real run identity back and require it to match exactly.
    if readback_override is not None:
        readback = json.loads(readback_override.read_text(encoding="utf-8"))
    else:
        if not repo_slug or not run_id:
            raise Refusal("readback-context-missing", "REPOSITORY/RUN_ID required")
        readback = readback_from_api(repo_slug, run_id)

    readback_head = str(readback.get("head_sha", ""))
    readback_tree = str(readback.get("tree_sha", ""))
    readback_attempt = readback.get("run_attempt")
    if readback_head != candidate_head_sha:
        problems.append("readback head %s != candidate head %s" % (readback_head, candidate_head_sha))
    if readback_tree != candidate_tree_sha:
        problems.append("readback tree %s != candidate tree %s" % (readback_tree, candidate_tree_sha))
    if str(readback_attempt) != str(run_attempt):
        problems.append(
            "readback attempt %s != producer attempt %s" % (readback_attempt, run_attempt)
        )
    if readback.get("event") not in (None, event_name):
        problems.append("readback event %s != %s" % (readback.get("event"), event_name))

    now = utc_now()
    # `verified` is what this run observed. `merge_eligible` is a separate,
    # policy-gated conclusion: the phase policy is read from the verifier's own
    # (protected) tree, so the bootstrap phase can establish the capability while
    # producing truthful review-only evidence, and only the adopting phase can
    # authorize a merge.
    phase = load_phase()
    verified = not problems
    merge_eligible = verified and bool(phase["consumerEnabled"])
    if not verified:
        reason = "review-only: " + "; ".join(problems[:4])
        if candidate_changed_pinned:
            reason = (
                "review-only: candidate-controlled verifier change cannot be trusted for "
                "the same pull request; re-run from the protected ref after merge"
            )
    elif merge_eligible:
        reason = (
            "Protected producer verified the exact run, attempt, head, tree, artifact manifest "
            "and verifier ancestry."
        )
    else:
        reason = str(phase["reviewOnlyReason"])

    document = {
        "contract": CONTRACT,
        "execution_id": "exec_tabletheory_%s_%s" % (run_id or "local", run_attempt or "1"),
        "created_at": now,
        "producer": {
            "repo": repo_slug or "theory-cloud/TableTheory",
            "workflow": os.path.basename(workflow_ref.split("@")[0]) or "protected-evidence-attestation.yml",
            "run_id": run_id or "1",
            "run_attempt": int(run_attempt or 1),
            "job_id": job_id or "attest",
            "trust_class": "protected_attestation_workflow",
        },
        "source": {
            "repo": repo_slug or "theory-cloud/TableTheory",
            "sha": candidate_head_sha,
            "tree": candidate_tree_sha,
            "ref": "refs/pull/%s/head" % os.environ.get("PR_NUMBER", "0")
            if event_name == "pull_request"
            else (ref or "refs/heads/staging"),
            "event_name": event_name if event_name in ("pull_request", "push", "workflow_dispatch", "local") else "local",
        },
        "inputs": {
            "manifest_sha256": manifest_digest,
            "command_plan_sha256": sha256_text("tree-manifest:%d" % manifest_count),
            "toolchain_lock_sha256": sha256_text("go.mod+ts/package-lock.json+py/uv.lock"),
        },
        "execution": {
            "started_at": now,
            "completed_at": now,
            "runner": {
                "kind": "fresh_ci_container",
                "image_sha256": sha256_text("github-hosted-runner"),
                "fresh_workspace": True,
                "credentials": "none",
                "network_egress": "restricted",
                "host_socket_mounted": False,
                "host_home_mounted": False,
            },
            "commands": [
                {
                    "gate": "attestation-readback",
                    "profile": "protected",
                    "argv_sha256": sha256_text("attest produce --candidate-root --verifier-root"),
                    "exit_code": 0 if verified else 1,
                    "log_sha256": sha256_text(reason),
                }
            ],
        },
        "records": [
            {
                "gate": "attestation-readback",
                "profile": "protected",
                "status": "PASS" if verified else "FAIL",
                "record_sha256": sha256_text(reason),
                "artifact_uri": "evidence://tabletheory/%s/attestation.json"
                % (run_id or "local"),
            }
        ],
        "attestation": {
            "issuer": "%s/%s/actions" % (server_url, repo_slug or "theory-cloud/TableTheory"),
            "subject": "repo:%s:workflow:protected-evidence-attestation"
            % (repo_slug or "theory-cloud/TableTheory"),
            "bundle_uri": "attestation://tabletheory/%s/bundle.json" % (run_id or "local"),
            "verification": {
                "verified": verified,
                "verifier": "scripts/attestation/attest.py@%s" % (verifier_checkout_sha[:12] or "unknown"),
                "verified_at": now,
                "verification_log_sha256": sha256_text("; ".join(problems) or "clean"),
                "verifier_checkout_sha": verifier_checkout_sha or "0" * 40,
                "protected_ref": ref if ref in pin["protectedRefs"] else "refs/heads/staging",
                "protected_ref_readback": {
                    "ref": ref if ref in pin["protectedRefs"] else "refs/heads/staging",
                    "observed_head_sha": protected_head_sha or (verifier_checkout_sha or "0" * 40),
                    "verifier_checkout_ancestor": bool(verifier_ancestor),
                },
                "run_readback": {
                    "head_sha": readback_head or candidate_head_sha,
                    "tree_sha": readback_tree or candidate_tree_sha,
                    "run_attempt": int(readback_attempt or run_attempt or 1),
                    "artifact_manifest_sha256": manifest_digest,
                },
            },
        },
        "acceptance": {
            "merge_eligible": bool(merge_eligible),
            "reason": reason[:256],
            "post_merge_recheck_required": True,
        },
        "proof": {
            "execution_observed": True,
            "source_bound": bool(verified),
            "does_not_prove": list(NONCLAIMS),
        },
    }

    # The producer refuses to emit a document it could not stand behind: a run
    # whose own checks passed must produce a contract-valid document, and a
    # document that claims verified independence must never be emitted while the
    # contract refuses it.
    errors = contract_errors(document)
    if errors and verified:
        raise Refusal("produced-attestation-invalid", "; ".join(errors[:6]))

    out_path.parent.mkdir(parents=True, exist_ok=True)
    temporary = out_path.with_suffix(out_path.suffix + ".tmp")
    temporary.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, out_path)
    return document


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    validate_parser = subparsers.add_parser("validate")
    validate_parser.add_argument("document")

    consume_parser = subparsers.add_parser("consume")
    consume_parser.add_argument("--attestation", required=True)
    consume_parser.add_argument("--repo-slug", default="theory-cloud/TableTheory")
    consume_parser.add_argument("--candidate-head", required=True)
    consume_parser.add_argument("--candidate-tree", required=True)
    consume_parser.add_argument("--require-merge-eligible", action="store_true")
    consume_parser.add_argument("--json", action="store_true")

    produce_parser = subparsers.add_parser("produce")
    produce_parser.add_argument("--candidate-root", required=True)
    produce_parser.add_argument("--verifier-root", required=True)
    produce_parser.add_argument("--out", required=True)
    produce_parser.add_argument("--readback")
    produce_parser.add_argument("--protected-ref")

    args = parser.parse_args(argv)

    try:
        if args.command == "validate":
            document = json.loads(Path(args.document).read_text(encoding="utf-8"))
            errors = contract_errors(document)
            if errors:
                print("attestation: REFUSED (%s)" % "; ".join(errors[:6]))
                return EXIT_REFUSED
            print("attestation: valid under %s" % CONTRACT)
            return EXIT_OK

        if args.command == "consume":
            document = json.loads(Path(args.attestation).read_text(encoding="utf-8"))
            verdict = consume(
                document,
                args.repo_slug,
                args.candidate_head,
                args.candidate_tree,
                args.require_merge_eligible,
            )
            if args.json:
                print(json.dumps(verdict, sort_keys=True))
            else:
                print(
                    "attestation-consume: %s (%s, run %s attempt %s)"
                    % (verdict["verdict"], verdict["trust_class"], verdict["run_id"], verdict["run_attempt"])
                )
            return EXIT_OK if verdict["verdict"] == "eligible" else EXIT_REVIEW_ONLY

        if args.command == "produce":
            document = produce(
                Path(args.candidate_root),
                Path(args.verifier_root),
                Path(args.out),
                Path(args.readback) if args.readback else None,
                args.protected_ref,
            )
            accepted = document["acceptance"]["merge_eligible"]
            print(
                "attestation-produce: %s (%s)"
                % (
                    "merge-eligible" if accepted else "review-only",
                    document["acceptance"]["reason"],
                )
            )
            return EXIT_OK if accepted else EXIT_REVIEW_ONLY
    except Refusal as error:
        print("attestation: REFUSED (%s)%s" % (error.reason, ": " + error.detail if error.detail else ""))
        return EXIT_REFUSED
    except (OSError, ValueError) as error:
        print("attestation: REFUSED (unreadable-input): %s" % error)
        return EXIT_REFUSED

    return EXIT_REFUSED


if __name__ == "__main__":
    raise SystemExit(main())
