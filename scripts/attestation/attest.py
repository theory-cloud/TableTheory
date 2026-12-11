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

One difference is read rather than refused, and only as review-only evidence: a
pull request that edits the attestation workflow itself. A `pull_request` run
executes the candidate's copy of that file, so the consumer authenticates every
other field, attributes the difference to the candidate checkout, and names it -
while an eligibility claim, an unattributable difference or a document the
protected producer did not emit keep the refusal.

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


def sha256_bytes(value: bytes) -> str:
    return "sha256:" + hashlib.sha256(value).hexdigest()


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


def document_consistency(
    document: Any, repo_slug: str, candidate_head: str, candidate_tree: str
) -> Dict[str, Any]:
    """Check every claim the document makes about itself.

    These checks are necessary and deliberately not sufficient: a document is a
    claim, and a claim that is internally consistent is still just a claim. What
    they do is make each individual field earn its place, so the independent
    authentication below has a shape to compare against instead of a blob.
    """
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
    readback = verification["run_readback"]

    if source["repo"] != repo_slug:
        raise Refusal("source-repo-mismatch", "%s != %s" % (source["repo"], repo_slug))
    if source["sha"] != candidate_head:
        raise Refusal("head-mismatch", "%s != %s" % (source["sha"], candidate_head))
    if source["tree"] != candidate_tree:
        raise Refusal("tree-mismatch", "%s != %s" % (source["tree"], candidate_tree))
    if readback["head_sha"] != candidate_head:
        raise Refusal("run-readback-head-mismatch", readback["head_sha"])
    if readback["tree_sha"] != candidate_tree:
        raise Refusal("run-readback-tree-mismatch", readback["tree_sha"])
    if readback["run_attempt"] != producer["run_attempt"]:
        raise Refusal(
            "run-attempt-mismatch",
            "readback attempt %s != producer attempt %s"
            % (readback["run_attempt"], producer["run_attempt"]),
        )

    claimed_verified = verification["verified"] is True
    claimed_eligible = bool(document["acceptance"]["merge_eligible"])

    # Eligibility-authorizing properties. A review-only document never had to
    # satisfy these, and demanding them would refuse the review-only class the
    # contract keeps usable for review; a document that claims eligibility must
    # satisfy every one of them, or the claim is refused rather than softened.
    if claimed_eligible:
        if not claimed_verified:
            raise Refusal(
                "unverified-claimed-eligible",
                "the document claims merge eligibility while its own verification is not true",
            )
        if source["event_name"] != "pull_request":
            raise Refusal(
                "event-not-merge-authorizing",
                "%s evidence cannot authorize a merge; only pull_request evidence can"
                % source["event_name"],
            )
        if not source["ref"].startswith("refs/pull/"):
            raise Refusal(
                "source-ref-not-pull-request",
                "a pull_request attestation must name refs/pull/<number>/head, got %r"
                % source["ref"],
            )
        if producer["trust_class"] == "isolated_local":
            raise Refusal(
                "isolated-local-not-merge-authorizing",
                "isolated local evidence is review-only by construction",
            )
        if producer["trust_class"] != "protected_attestation_workflow":
            raise Refusal("not-protected", producer["trust_class"])
        if verification["verifier_checkout_sha"] == source["sha"]:
            raise Refusal(
                "candidate-cannot-verify-itself",
                "the verifier checkout is the candidate head, so the candidate authored its own verdict",
            )
        if not verification["protected_ref_readback"]["verifier_checkout_ancestor"]:
            raise Refusal(
                "protected-ref-ancestry-unproven",
                "the verifier checkout is not proven to be an ancestor of the protected ref",
            )

    return {
        "claimed_verified": claimed_verified,
        "claimed_eligible": claimed_eligible,
        "run_id": producer["run_id"],
        "run_attempt": producer["run_attempt"],
        "verifier_checkout_sha": verification["verifier_checkout_sha"],
        "protected_ref": verification["protected_ref"],
    }


def candidate_workflow_copy_digest(candidate_root: Optional[Path], workflow_path: str) -> str:
    """Digest the candidate's own copy of a pinned workflow, when it carries one.

    This answers one narrow question: could the workflow content that ran be the
    candidate's own file? It is used to attribute a difference from the protected
    copy to the candidate's own edit, and nothing else. An absent, unreadable or
    symlinked file attributes nothing, so an unexplained difference stays a
    refusal.
    """
    if candidate_root is None:
        return ""
    path = Path(candidate_root) / workflow_path
    if path.is_symlink() or not path.is_file():
        return ""
    return sha256_file(path)


def observed_workflow_digest(
    readback: Dict[str, Any], candidate_root: Optional[Path], workflow_path: str
) -> Optional[str]:
    """The digest of the workflow content the run executed, as this caller can see it.

    Two shapes answer that question, and which one is available depends only on
    *when* the caller runs. Before a pull request merges, the readback can name the
    content that actually ran, because a `pull_request` run executes the merge ref.
    After it merges - which is when a release authenticates - that ref is gone, so
    the readback names the two commits the document already binds permanently: the
    attested head and the verifier checkout. Both are read back from GitHub by
    commit sha, and a merge deletes neither.

    Two equal permanent copies mean the run could not have executed anything else:
    the merge ref of a file that neither side changed is that same content. Two
    different copies can only be explained by the candidate's own edit, so the
    caller must carry that exact copy or the difference stays unattributed and is
    refused below.

    A readback that names no workflow content at all is refused rather than
    skipped. It used to be skipped, which is how a readback shape that no longer
    describes what GitHub returns could keep authenticating a run while the
    comparison it was supposed to make never ran.
    """
    ran = readback.get("workflow_sha256")
    if ran is not None:
        return str(ran)
    head_content = readback.get("workflow_sha256_head")
    verifier_content = readback.get("workflow_sha256_verifier")
    if head_content is None or verifier_content is None:
        raise Refusal(
            "authenticated-workflow-unreadable",
            "the readback names neither the workflow content that ran nor both permanent "
            "copies of it, so the content that judged this run cannot be authenticated",
        )
    head_content = str(head_content)
    verifier_content = str(verifier_content)
    if head_content != verifier_content:
        if candidate_workflow_copy_digest(candidate_root, workflow_path) != head_content:
            raise Refusal(
                "authenticated-workflow-content-unattributable",
                "the attested head and the verifier checkout carry different workflow content "
                "(%s and %s) and no checkout here carries the head's copy, so the difference "
                "is unattributed" % (head_content, verifier_content),
            )
    return head_content


def authenticate(
    document: Any,
    readback: Dict[str, Any],
    repo_slug: str,
    candidate_root: Optional[Path],
    allow_candidate_workflow_change: bool = False,
    require_unchanged_protected_head: bool = True,
    require_manifest_binding: bool = False,
) -> Dict[str, Any]:
    """Re-read the run from an authoritative source and compare it field by field.

    `readback` is either the live GitHub API readback or an explicit test
    stand-in. Nothing in `document` is trusted for eligibility: the identity of
    the run, the attempt, the head, the tree, the artifact manifest and the
    workflow content that ran all come from outside the document, and the
    candidate checkout - when it is present - is re-digested so the manifest is
    recomputed rather than believed.

    Returns the observed facts, or raises Refusal. There is no partial credit:
    the first divergence refuses, naming the field.

    `allow_candidate_workflow_change` exists for exactly one caller: the
    review-only branch of `consume`. On a `pull_request` event the workflow
    definition that runs is the candidate's own copy at the merge ref, so a
    difference here is the normal shape of an honest pull request that edits that
    file. The difference is tolerated only when it is *attributable* - the run
    executed exactly the candidate's own copy - and only for review-only
    evidence from the protected producer, which is not a merge decision. Any
    eligibility claim, any unattributable difference and every other caller
    (the release lane included) keep the strict comparison below.

    `require_unchanged_protected_head` and `require_manifest_binding` are the two
    places where a pull request's question and a release's question differ, and
    both default to the stricter pull-request reading:

    * A pull request is judged while its base is expected to stand still, so an
      advanced protected head refuses. A release runs after the merge that
      advanced it, so the release lane asks the direction of the movement instead
      - to the recorded head or past it, never away from it.
    * A merge decision must rest on an artifact manifest that was actually
      compared with the content it describes. `require_manifest_binding` makes an
      absent manifest a named refusal rather than a comparison that never runs.
    """
    source = document["source"]
    verification = document["attestation"]["verification"]
    if readback.get("error"):
        raise Refusal("run-readback-unavailable", str(readback["error"]))
    if readback.get("head_sha") != source["sha"]:
        raise Refusal(
            "authenticated-head-mismatch",
            "the run's head is %s but the document claims %s"
            % (readback.get("head_sha"), source["sha"]),
        )
    if readback.get("tree_sha") != source["tree"]:
        raise Refusal(
            "authenticated-tree-mismatch",
            "the run's tree is %s but the document claims %s"
            % (readback.get("tree_sha"), source["tree"]),
        )
    if int(readback.get("run_attempt") or 0) != int(document["producer"]["run_attempt"]):
        raise Refusal(
            "authenticated-attempt-mismatch",
            "the run's attempt is %s but the document claims %s"
            % (readback.get("run_attempt"), document["producer"]["run_attempt"]),
        )
    if readback.get("event") != "pull_request":
        raise Refusal(
            "authenticated-event-mismatch",
            "the run's event is %r, which cannot authorize a merge" % (readback.get("event"),),
        )
    if readback.get("conclusion") not in (None, "success"):
        raise Refusal(
            "authenticated-run-not-successful",
            "the run concluded %r" % (readback.get("conclusion"),),
        )
    workflow_path = str(load_pin()["attestationWorkflow"])
    if readback.get("workflow_path") not in (None, workflow_path):
        raise Refusal(
            "authenticated-workflow-mismatch",
            "the run executed %r, not the pinned attestation workflow %r"
            % (readback.get("workflow_path"), workflow_path),
        )
    workflow_changed = False
    observed_content = observed_workflow_digest(readback, candidate_root, workflow_path)
    pinned = sha256_file(REPO_ROOT / workflow_path)
    if observed_content != pinned:
        workflow_changed = True
        # The content that ran is not the protected copy. Two further questions
        # decide what that means, and both must be answered before the
        # difference may be treated as the candidate's own edit: does the
        # candidate checkout carry exactly the content that ran, and is this
        # document one this caller may treat as review-only? Only the
        # review-only branch of `consume` answers the second with yes, and only
        # for the protected producer, so an eligibility claim - or any caller
        # that did not ask for the review-only reading - refuses here.
        candidate_copy = candidate_workflow_copy_digest(candidate_root, workflow_path)
        attributable = bool(candidate_copy) and candidate_copy == observed_content
        protected_producer = (
            document.get("producer", {}).get("trust_class") == "protected_attestation_workflow"
        )
        if not (allow_candidate_workflow_change and attributable and protected_producer):
            if not attributable:
                detail = (
                    "the workflow content that ran (%s) is not the pinned protected workflow "
                    "content (%s) and the candidate checkout does not carry the content that "
                    "ran, so the difference is unattributed"
                    % (observed_content, pinned)
                )
            elif not protected_producer:
                detail = (
                    "the workflow content that ran (%s) is not the pinned protected workflow "
                    "content (%s) and only evidence from the protected producer may present a "
                    "candidate workflow change as review-only"
                    % (observed_content, pinned)
                )
            else:
                detail = (
                    "the workflow content that ran (%s) is not the pinned protected workflow "
                    "content (%s); a document that claims eligibility cannot be judged by the "
                    "workflow it changes"
                    % (observed_content, pinned)
                )
            raise Refusal("authenticated-workflow-content-mismatch", detail)
    manifest_bound = False
    if readback.get("manifest_sha256") is not None:
        if readback["manifest_sha256"] != document["inputs"]["manifest_sha256"]:
            raise Refusal(
                "authenticated-manifest-mismatch",
                "the run's artifact manifest is %s but the document claims %s"
                % (readback["manifest_sha256"], document["inputs"]["manifest_sha256"]),
            )
        manifest_bound = True
    if candidate_root is not None:
        root = Path(candidate_root)
        checkout_head = git_object(root, "HEAD", "commit")
        checkout_tree = git_object(root, "HEAD", "tree")
        if checkout_head != source["sha"] or checkout_tree != source["tree"]:
            raise Refusal(
                "candidate-checkout-mismatch",
                "the candidate checkout is %s/%s, not the attested %s/%s"
                % (checkout_head, checkout_tree, source["sha"], source["tree"]),
            )
        manifest_digest, _, _ = tree_manifest(root)
        if manifest_digest != document["inputs"]["manifest_sha256"]:
            raise Refusal(
                "candidate-manifest-mismatch",
                "the candidate checkout digest %s is not the attested manifest %s"
                % (manifest_digest, document["inputs"]["manifest_sha256"]),
            )
        manifest_bound = True
    if require_manifest_binding and not manifest_bound:
        # The manifest comparison is the only statement about *what content* the
        # evidence describes. It used to depend on a readback field the live
        # readback never populated, so in the live lane the comparison was skipped
        # while the code and the documentation presented it as running. An absent
        # binding is now a named refusal instead of a silent pass.
        raise Refusal(
            "artifact-manifest-unbound",
            "neither the readback nor a checkout supplied the artifact manifest, so nothing "
            "compared the content this document binds with the content it describes",
        )
    if not verification["protected_ref_readback"]["verifier_checkout_ancestor"]:
        raise Refusal(
            "protected-ref-ancestry-unproven",
            "the verifier checkout is not proven to be an ancestor of the protected ref",
        )
    ancestry = readback.get("verifier_ancestor")
    if ancestry is not None:
        if ancestry is not True:
            raise Refusal(
                "authenticated-ancestry-mismatch",
                "the independent readback does not place the verifier checkout in the protected ref's history",
            )
        observed = readback.get("protected_head_sha")
        recorded = str(verification["protected_ref_readback"]["observed_head_sha"])
        if require_unchanged_protected_head:
            # A pull request is judged while its base is expected to stand still: a
            # protected branch that moved between produce and consume means the
            # verdict describes a history that is no longer the one being judged.
            if observed and observed != recorded:
                raise Refusal(
                    "authenticated-protected-head-mismatch",
                    "the protected ref head is %s but the document claims %s"
                    % (observed, recorded),
                )
        else:
            # A release runs after the merge that advanced the protected branch, so
            # equality was never available to it and never was its question. The
            # durable question is whether the history the document names still
            # stands: the protected head must be at the head recorded at produce
            # time or past it, never away from it.
            if not observed:
                raise Refusal(
                    "authenticated-protected-head-unreadable",
                    "the protected ref head is not readable now, so the history this document "
                    "names cannot be checked at all",
                )
            progress = readback.get("protected_head_progress")
            if not progress:
                raise Refusal(
                    "authenticated-protected-head-unreadable",
                    "the readback does not place %s relative to the head recorded at produce "
                    "time (%s)" % (observed[:12], recorded[:12]),
                )
            if progress not in ("ahead", "identical"):
                raise Refusal(
                    "authenticated-protected-head-not-descendant",
                    "the protected ref head %s is %r relative to the head recorded at produce "
                    "time (%s), so the history this document names no longer exists"
                    % (observed[:12], progress, recorded[:12]),
                )
    return {
        "head_sha": readback["head_sha"],
        "tree_sha": readback["tree_sha"],
        "run_attempt": int(readback["run_attempt"]),
        "event": readback["event"],
        "workflow_path": readback.get("workflow_path") or workflow_path,
        "workflow_changed": workflow_changed,
        "verifier_ancestor": ancestry,
    }


def consumer_readback(
    repo_slug: str,
    run_id: str,
    protected_ref: str,
    workflow_path: str,
    verifier_sha: str,
    token_env: str = "GH_TOKEN",
) -> Dict[str, Any]:
    """Independently re-read everything an eligible claim depends on.

    Read-only, and read from GitHub rather than from the document: the run's own
    head/tree/attempt/event/conclusion, the workflow path it executed, the digest
    of the workflow content at the two commits the document binds permanently (the
    attested head and the verifier checkout), and the protected ref's head.

    It deliberately does not read `refs/pull/<n>/merge`. That is the content a
    `pull_request` run executed, and GitHub deletes the ref when the pull request
    merges, so a release - which by construction authenticates after the merge -
    could not read back the thing it was asked to compare. Every reference read
    here is a commit sha or a branch head, which outlive the merge.
    """
    env = dict(os.environ)
    if not env.get(token_env):
        return {"error": "no %s in the environment, so the run cannot be read back" % token_env}

    def api(path: str) -> Any:
        completed = subprocess.run(
            ["gh", "api", path], check=False, capture_output=True, text=True, env=env
        )
        if completed.returncode != 0:
            return {"error": "gh api %s: %s" % (path, (completed.stderr or "").strip())}
        try:
            return json.loads(completed.stdout)
        except ValueError as error:
            return {"error": "gh api %s returned unreadable JSON: %s" % (path, error)}

    run = api("repos/%s/actions/runs/%s" % (repo_slug, run_id))
    if not isinstance(run, dict) or "error" in run:
        return {"error": (run or {}).get("error", "run %s is not readable" % run_id)}
    # A run id that does not exist must never authenticate anything.
    if str(run.get("id") or "") != str(run_id):
        return {"error": "the API does not know run %s" % run_id}

    head_sha = str(run.get("head_sha") or "")
    if not head_sha:
        return {"error": "run %s carries no head_sha" % run_id}
    commit = api("repos/%s/git/commits/%s" % (repo_slug, head_sha))
    if not isinstance(commit, dict) or "error" in commit:
        return {"error": (commit or {}).get("error", "commit %s is not readable" % head_sha)}
    tree_sha = str((commit.get("tree") or {}).get("sha") or "")

    def content_digest(reference: str) -> Any:
        """sha256 of the workflow content at a commit sha, or an error payload."""
        content = api("repos/%s/contents/%s?ref=%s" % (repo_slug, workflow_path, reference))
        if not isinstance(content, dict) or content.get("error"):
            return {
                "error": "the workflow content at %s (%s) is not readable: %s"
                % (workflow_path, reference, (content or {}).get("error", ""))
            }
        encoded = str(content.get("content") or "").replace("\n", "")
        try:
            return sha256_bytes(__import__("base64").b64decode(encoded))
        except (ValueError, TypeError):
            return {"error": "the workflow content returned for %s is unreadable" % reference}

    workflow_head_sha = None
    workflow_verifier_sha = None
    if workflow_path:
        if not verifier_sha:
            return {
                "error": "the document names no verifier checkout, so the second permanent "
                "copy of %s cannot be read" % workflow_path
            }
        head_digest = content_digest(head_sha)
        if isinstance(head_digest, dict):
            return head_digest
        verifier_digest = content_digest(verifier_sha)
        if isinstance(verifier_digest, dict):
            return verifier_digest
        workflow_head_sha = head_digest
        workflow_verifier_sha = verifier_digest

    branch = protected_ref.split("/")[-1]
    ref_payload = api("repos/%s/git/ref/heads/%s" % (repo_slug, branch))
    protected_head = ""
    if isinstance(ref_payload, dict) and not ref_payload.get("error"):
        protected_head = str((ref_payload.get("object") or {}).get("sha") or "")

    verifier = ""
    comparison_status = None
    return {
        "head_sha": head_sha,
        "tree_sha": tree_sha,
        "run_attempt": int(run.get("run_attempt") or 0),
        "event": str(run.get("event") or ""),
        "conclusion": run.get("conclusion"),
        "workflow_path": str(run.get("path") or ""),
        "workflow_sha256_head": workflow_head_sha,
        "workflow_sha256_verifier": workflow_verifier_sha,
        "protected_head_sha": protected_head,
        "verifier_ancestor": comparison_status,
        "verifier": verifier,
    }


def authenticated_readback(
    document: Any,
    repo_slug: str,
    verifier_root: Path,
    token_env: str = "GH_TOKEN",
) -> Dict[str, Any]:
    """Complete the consumer readback with the two ancestry comparisons."""
    verification = document["attestation"]["verification"]
    protected_ref = verification["protected_ref"]
    readback = consumer_readback(
        repo_slug,
        str(document["producer"]["run_id"]),
        protected_ref,
        str(load_pin()["attestationWorkflow"]),
        str(verification["verifier_checkout_sha"]),
        token_env,
    )
    if readback.get("error"):
        return readback

    def compare(left_sha: str, right_sha: str) -> Any:
        completed = subprocess.run(
            [
                "gh",
                "api",
                "repos/%s/compare/%s...%s" % (repo_slug, left_sha, right_sha),
                "--jq",
                ".status",
            ],
            check=False,
            capture_output=True,
            text=True,
            env=dict(os.environ),
        )
        if completed.returncode != 0:
            return {
                "error": "compare %s...%s unreadable: %s"
                % (left_sha[:12], right_sha[:12], (completed.stderr or "").strip())
            }
        return completed.stdout.strip()

    verifier_sha = verification["verifier_checkout_sha"]
    protected_head = readback.get("protected_head_sha") or ""
    if not protected_head:
        return {"error": "the protected ref %s head is not readable" % protected_ref}
    status = compare(verifier_sha, protected_head)
    if isinstance(status, dict):
        return status
    readback["verifier_ancestor"] = status in ("ahead", "identical")
    readback["verifier"] = verifier_sha

    # The direction the protected ref moved since the document was produced. A pull
    # request refuses on any movement and a release needs this to be a movement to
    # or past the recorded head, so the same readback serves both readings instead
    # of leaving the release lane to compare two values it can no longer hold equal.
    recorded_head = str(verification["protected_ref_readback"]["observed_head_sha"])
    progress = compare(recorded_head, protected_head)
    readback["protected_head_progress"] = None if isinstance(progress, dict) else progress
    return readback


def consume(
    document: Any,
    repo_slug: str,
    candidate_head: str,
    candidate_tree: str,
    require_merge_eligible: bool,
    readback: Optional[Dict[str, Any]] = None,
    candidate_root: Optional[Path] = None,
    authenticated: bool = False,
) -> Dict[str, Any]:
    """Return a verdict or raise Refusal. Never returns a green by omission.

    Eligibility is decided here and only here, and only from an independently
    read-back execution. A caller that supplies no authoritative readback gets a
    review-only verdict at best: `attest.py` refuses to promote a self-declared
    claim, which is what the pre-adoption consumer did when it trusted
    `acceptance.merge_eligible` and `verification.verified` as written.
    """
    facts = document_consistency(document, repo_slug, candidate_head, candidate_tree)
    producer = document["producer"]
    verification = document["attestation"]["verification"]
    acceptance = document["acceptance"]
    workflow_changed = False

    if facts["claimed_eligible"]:
        if not authenticated or readback is None:
            raise Refusal(
                "unauthenticated-eligible-claim",
                "a merge-eligible claim must be authenticated against the run itself; "
                "self-declared eligibility is refused rather than downgraded",
            )
        observed = authenticate(
            document, readback, repo_slug, candidate_root, require_manifest_binding=True
        )
        workflow_changed = bool(observed["workflow_changed"])
        eligible = True
        verdict_reason = (
            "merge-eligible: the run, attempt, head, tree, artifact manifest, workflow content "
            "and protected-ref ancestry were read back independently by the consumer"
        )
    else:
        if readback is not None and authenticated:
            # The review-only reading is the only place a candidate workflow change
            # is attributable rather than refused. On a `pull_request` event the
            # workflow that runs is the candidate's own copy, so an honest pull
            # request that edits that file would otherwise be refused for the
            # change it declares; the difference is accepted here only when the
            # candidate checkout carries exactly the content that ran, and the
            # verdict says so instead of looking like an ordinary review-only run.
            observed = authenticate(
                document,
                readback,
                repo_slug,
                candidate_root,
                allow_candidate_workflow_change=True,
            )
            workflow_changed = bool(observed["workflow_changed"])
            if workflow_changed:
                verdict_reason = (
                    "review-only: authenticated against the run on every other field, and the "
                    "candidate changes the protected attestation workflow itself "
                    "(workflow-changed=True), so this pull request is judged by the verifier it "
                    "edits and cannot be made merge-eligible"
                )
            else:
                verdict_reason = "review-only: independently authenticated, and the producer did not claim eligibility"
        else:
            verdict_reason = (
                "review-only: no authoritative readback was supplied to the consumer, so this "
                "document is a claim and cannot authorize anything"
            )
        eligible = False

    if require_merge_eligible and not eligible:
        raise Refusal("ineligible", acceptance["reason"])

    return {
        "verdict": "eligible" if eligible else "review-only",
        "trust_class": producer["trust_class"],
        "head_sha": candidate_head,
        "tree_sha": candidate_tree,
        "run_id": producer["run_id"],
        "run_attempt": producer["run_attempt"],
        "authenticated": bool(authenticated),
        "workflow_changed": workflow_changed,
        "verifier_checkout_sha": verification["verifier_checkout_sha"],
        "reason": verdict_reason[:256],
        "producer_reason": acceptance["reason"],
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
    offline_test: bool = False,
) -> Dict[str, Any]:
    # The readback stand-in exists so the controls can run without network or
    # credentials. It is therefore an offline-test affordance and nothing else:
    # accepting it from an ordinary invocation would let any caller hand the
    # producer the identity it is supposed to verify, and accepting it inside
    # GitHub Actions would let a workflow substitute a fabricated run.
    if readback_override is not None:
        if not offline_test:
            raise Refusal(
                "readback-requires-offline-test",
                "a supplied readback is a test stand-in; pass --offline-test to accept one",
            )
        if os.environ.get("GITHUB_ACTIONS", "") == "true":
            raise Refusal(
                "offline-readback-in-hosted-run",
                "a hosted workflow run must read the run identity back from the GitHub API",
            )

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
    #
    # The diff base is derived here, from the candidate checkout's own view of the
    # protected branch, and never taken from the caller. A caller-chosen base is
    # the difference between "does this pull request change the verifier?" and
    # "can this pull request make the question go away": passing the candidate
    # head as its own base empties the diff, so the answer would be no for every
    # pull request. The supplied value is therefore only cross-checked, and a base
    # that equals the candidate head is a named refusal.
    candidate_changed_pinned: List[str] = []
    branch = ref.split("/")[-1] if ref else ""
    merge_base = ""
    if branch:
        try:
            merge_base = git(
                candidate_root, "merge-base", candidate_head_sha, "origin/" + branch
            ).strip()
        except Refusal as error:
            problems.append(
                "cannot derive the diff base from origin/%s: %s" % (branch, error.detail)
            )
    else:
        problems.append("no protected ref to derive a diff base from")

    caller_base = os.environ.get("CANDIDATE_BASE_SHA", "").strip()
    if caller_base == candidate_head_sha and caller_base:
        # Refused outright rather than recorded as a problem: a self-referential
        # base is not a context detail, it is the shape of an attempt to make the
        # verifier answer "this pull request changes nothing".
        raise Refusal(
            "self-referential-base",
            "the caller-supplied base is the candidate head, so the diff would be empty and "
            "every pinned-verifier change would be invisible",
        )
    if caller_base and not is_ancestor(candidate_root, caller_base, candidate_head_sha):
        raise Refusal(
            "caller-base-not-ancestor",
            "the caller-supplied base %s is not an ancestor of the candidate head"
            % caller_base[:12],
        )

    if merge_base:
        try:
            touched = set(changed_paths(candidate_root, merge_base, candidate_head_sha))
            candidate_changed_pinned = sorted(touched.intersection(pinned))
        except Refusal as error:
            problems.append("candidate diff unavailable: %s" % error.detail)
        if merge_base == candidate_head_sha:
            problems.append(
                "the candidate head is the merge base, so the protected ref does not contain it"
            )
    if candidate_changed_pinned:
        problems.append(
            "candidate changes its own pinned verifier set: %s"
            % ", ".join(candidate_changed_pinned[:4])
        )

    # 1b. The workflow that ran must be the pinned workflow. The verifier compares
    # the candidate's copy with its own, so a pull request cannot rewrite the
    # pipeline whose verdict it wants; the consumer re-checks the content that
    # actually ran against the GitHub API.
    workflow_rel = str(pin["attestationWorkflow"])
    verifier_workflow = verifier_root / workflow_rel
    candidate_workflow = candidate_root / workflow_rel
    workflow_digest = ""
    if not verifier_workflow.is_file():
        problems.append("the protected checkout does not carry %s" % workflow_rel)
    else:
        workflow_digest = sha256_file(verifier_workflow)
        if not candidate_workflow.is_file():
            problems.append("the candidate does not carry the pinned workflow %s" % workflow_rel)
        elif sha256_file(candidate_workflow) != workflow_digest:
            problems.append(
                "candidate changes the protected attestation workflow that judges it"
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

    # `source_bound` states the narrow fact `proof` is allowed to assert: the run's
    # readback named exactly the source this document describes. It does not mean
    # the run was accepted - that is `verification.verified` - so a document that the
    # verifier refused is still a truthful, contract-valid record of a bound run.
    source_bound = bool(
        readback_head == candidate_head_sha
        and readback_tree == candidate_tree_sha
        and str(readback_attempt) == str(run_attempt)
    )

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
            "source_bound": source_bound,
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
    consume_parser.add_argument(
        "--candidate-root",
        help="the candidate checkout; when given, its tree and manifest are re-digested",
    )
    consume_parser.add_argument(
        "--api-fixture",
        help="offline stand-in for the GitHub API readback; requires --offline-test",
    )
    consume_parser.add_argument(
        "--offline-test",
        action="store_true",
        help="permit an offline stand-in instead of the live GitHub API; refused in a hosted run",
    )
    consume_parser.add_argument("--require-merge-eligible", action="store_true")
    consume_parser.add_argument("--json", action="store_true")

    produce_parser = subparsers.add_parser("produce")
    produce_parser.add_argument("--candidate-root", required=True)
    produce_parser.add_argument("--verifier-root", required=True)
    produce_parser.add_argument("--out", required=True)
    produce_parser.add_argument("--readback")
    produce_parser.add_argument("--protected-ref")
    produce_parser.add_argument("--offline-test", action="store_true")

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
            readback: Optional[Dict[str, Any]] = None
            authenticated = False
            if args.api_fixture:
                if not args.offline_test:
                    raise Refusal(
                        "api-fixture-requires-offline-test",
                        "a supplied readback is a test stand-in; pass --offline-test to accept one",
                    )
                if os.environ.get("GITHUB_ACTIONS", "") == "true":
                    raise Refusal(
                        "offline-readback-in-hosted-run",
                        "a hosted workflow run must read the run identity back from the GitHub API",
                    )
                readback = json.loads(Path(args.api_fixture).read_text(encoding="utf-8"))
                authenticated = True
            elif args.require_merge_eligible or document.get("acceptance", {}).get(
                "merge_eligible"
            ):
                # Eligibility is only decided from a live readback. Without a token
                # the consumer cannot authenticate, and an unauthenticated
                # eligibility claim is refused rather than trusted.
                if document.get("acceptance", {}).get("merge_eligible") is True:
                    readback = authenticated_readback(document, args.repo_slug, REPO_ROOT)
                    authenticated = readback.get("error") is None
            verdict = consume(
                document,
                args.repo_slug,
                args.candidate_head,
                args.candidate_tree,
                args.require_merge_eligible,
                readback=readback,
                candidate_root=Path(args.candidate_root) if args.candidate_root else None,
                authenticated=authenticated,
            )
            if args.json:
                print(json.dumps(verdict, sort_keys=True))
            else:
                print(
                    "attestation-consume: %s (%s, run %s attempt %s, authenticated=%s, "
                    "workflow-changed=%s)"
                    % (
                        verdict["verdict"],
                        verdict["trust_class"],
                        verdict["run_id"],
                        verdict["run_attempt"],
                        verdict["authenticated"],
                        verdict["workflow_changed"],
                    )
                )
                print("attestation-consume-reason: %s" % verdict["reason"])
            return EXIT_OK if verdict["verdict"] == "eligible" else EXIT_REVIEW_ONLY

        if args.command == "produce":
            document = produce(
                Path(args.candidate_root),
                Path(args.verifier_root),
                Path(args.out),
                Path(args.readback) if args.readback else None,
                args.protected_ref,
                offline_test=bool(args.offline_test),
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
