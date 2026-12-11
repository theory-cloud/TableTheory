#!/usr/bin/env python3
"""Fail-closed consumer lane over TableTheory execution attestations.

Two jobs, both refusals rather than promises:

`legacy` — sweep every committed document under the evidence root and refuse a
file that mixes the two generations: a document that names the attestation
contract must validate against it, and a file that carries the pre-attestation
record model (`schemaVersion`/`verdict`/`scope`) must not claim attestation
fields at all. Committed records keep being verified by their own gate; they
simply never become an execution attestation, which is the explicit migration
boundary the contract requires, enforced instead of documented.

`consume` — decide a candidate from an attestation document. The consumer
authenticates the document against the run itself: `--api` re-reads
run/attempt/head/tree/manifest/workflow-content/ancestry from GitHub, and
`--api-fixture` is an offline stand-in that is accepted only together with
`--offline-test` and never inside a hosted run. Exit 0 means "merge-eligible and
independently authenticated"; exit 3 means "valid review-only evidence"; exit 1
is a refusal.

The consumer never reads `acceptance.merge_eligible` as authority: that field is
a claim, and a claim without an authentication behind it is refused.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence

sys.path.insert(0, str(Path(__file__).resolve().parent))

# The local sibling module is imported by name only: one style, and every symbol the
# gate judges by (the contract string, the contract validator, the legacy markers, the
# authenticated readback and the consumer) is named here rather than reached through a
# module alias, so a rename in `attest` is a NameError at import instead of a silent
# attribute miss at judge time.
from attest import (  # noqa: E402  (local sibling module)
    CONTRACT,
    LEGACY_MARKERS,
    REPO_ROOT,
    Refusal,
    authenticate,
    authenticated_readback,
    consume,
    contract_errors,
    git_object,
    is_legacy_record,
    tree_manifest,
)

EVIDENCE_ROOT = Path("gov-infra/evidence")
EXIT_OK = 0
EXIT_REFUSED = 1
EXIT_REVIEW_ONLY = 3


def evidence_documents(root: Path) -> List[Path]:
    if not root.is_dir():
        return []
    return sorted(path for path in root.rglob("*.json") if path.is_file())


def legacy_sweep(root: Path) -> List[str]:
    problems: List[str] = []
    for path in evidence_documents(root):
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            problems.append("%s: unreadable (%s)" % (path, error))
            continue
        if not isinstance(document, dict):
            continue
        if document.get("contract") == CONTRACT:
            errors = contract_errors(document)
            if errors:
                problems.append(
                    "%s: claims the attestation contract but fails it (%s)" % (path, errors[0])
                )
            continue
        if document.get("contract"):
            problems.append("%s: unknown evidence contract %r" % (path, document.get("contract")))
            continue
        if any(marker in document for marker in LEGACY_MARKERS):
            acceptance = document.get("acceptance")
            if isinstance(acceptance, dict) and "merge_eligible" in acceptance:
                problems.append("%s: legacy record carries attestation acceptance fields" % path)
            if document.get("trust_class") or (document.get("producer") or {}).get("trust_class"):
                problems.append("%s: legacy record claims a trust class" % path)
    return problems



def release_binding(
    document: Any,
    repo_slug: str,
    released_tree: str,
    released_head: str,
    readback: Optional[Dict[str, Any]],
    candidate_root: Optional[Path],
    released_checkout: Optional[Path] = None,
) -> Dict[str, Any]:
    """Bind release evidence to the exact tree being released.

    A release is not a candidate merge, so merge eligibility is the wrong
    question here: a promotion head legitimately carries the verifier it is
    promoting, and demanding eligibility would deadlock every promotion. The
    question a release-note projection actually needs answered is whether the
    evidence it cites describes *this* content, so the binding is the tree: the
    attestation must name a source tree equal to the released commit's tree,
    must have been verified by the protected producer, and its run must still
    read back the same head/tree/attempt. Anything else - a stale record, a
    legacy record, an attestation for other content, an unverified run - is
    refused instead of reused.

    Two of those readbacks run differently here than they do for a pull request,
    because a release runs *after* the merge:

    * the protected head has necessarily advanced, so the lane asks whether the
      history the document names still stands rather than whether it is unchanged;
    * the artifact manifest is bound by re-digesting the checkout of the released
      commit, because the live readback cannot supply it. A manifest that nothing
      compared is a named refusal, so the comparison cannot quietly not run.
    """
    if is_legacy_record(document):
        raise Refusal(
            "legacy-evidence-not-an-attestation",
            "the pre-attestation record model carries no run/attempt/head/tree binding, so it "
            "cannot describe the content being released",
        )
    errors = contract_errors(document)
    if errors:
        raise Refusal("contract-refused", "; ".join(errors[:6]))
    source = document["source"]
    verification = document["attestation"]["verification"]
    if source["repo"] != repo_slug:
        raise Refusal("source-repo-mismatch", "%s != %s" % (source["repo"], repo_slug))
    if source["tree"] != released_tree:
        raise Refusal(
            "released-tree-mismatch",
            "the evidence describes tree %s but the released commit %s has tree %s"
            % (source["tree"], released_head[:12], released_tree),
        )
    if verification["verified"] is not True:
        raise Refusal(
            "release-evidence-unverified",
            "the producer did not verify this run, so it cannot describe what is being released",
        )
    if verification["verifier_checkout_sha"] == source["sha"]:
        raise Refusal(
            "candidate-cannot-verify-itself",
            "the verifier checkout is the attested head, so the candidate authored its own verdict",
        )

    manifest_bound = False
    if released_checkout is not None:
        checkout_tree = git_object(released_checkout, "HEAD", "tree")
        if checkout_tree != released_tree:
            raise Refusal(
                "released-checkout-tree-mismatch",
                "the checkout supplied for the released commit carries tree %s, not %s"
                % (checkout_tree, released_tree),
            )
        manifest_digest, _, _ = tree_manifest(released_checkout)
        if manifest_digest != document["inputs"]["manifest_sha256"]:
            raise Refusal(
                "released-manifest-mismatch",
                "the released checkout digest %s is not the attested artifact manifest %s"
                % (manifest_digest, document["inputs"]["manifest_sha256"]),
            )
        manifest_bound = True

    if readback is None:
        raise Refusal(
            "release-evidence-unauthenticated",
            "the release lane must read the run back from the GitHub API before citing it",
        )
    authenticate(
        document,
        readback,
        repo_slug,
        candidate_root,
        require_unchanged_protected_head=False,
        require_manifest_binding=not manifest_bound,
    )
    return {
        "verdict": "verified",
        "head_sha": source["sha"],
        "tree_sha": source["tree"],
        "run_id": document["producer"]["run_id"],
        "run_attempt": document["producer"]["run_attempt"],
        "released_head": released_head,
        "reason": "verified evidence bound to the released tree %s" % released_tree,
    }


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    legacy = subparsers.add_parser("legacy")
    legacy.add_argument("--evidence-root", default=str(EVIDENCE_ROOT))

    consume_parser = subparsers.add_parser("consume")
    consume_parser.add_argument("--attestation", required=True)
    consume_parser.add_argument("--repo-slug", default="theory-cloud/TableTheory")
    consume_parser.add_argument("--candidate-head", required=True)
    consume_parser.add_argument("--candidate-tree", required=True)
    consume_parser.add_argument("--candidate-root")
    consume_parser.add_argument("--api", action="store_true")
    consume_parser.add_argument("--api-fixture")
    consume_parser.add_argument("--offline-test", action="store_true")
    consume_parser.add_argument("--require-merge-eligible", action="store_true")
    consume_parser.add_argument("--json", action="store_true")

    release_parser = subparsers.add_parser("release")
    release_parser.add_argument("--attestation", required=True)
    release_parser.add_argument("--repo-slug", default="theory-cloud/TableTheory")
    release_parser.add_argument("--released-head", required=True)
    release_parser.add_argument("--released-tree", required=True)
    release_parser.add_argument("--candidate-root")
    release_parser.add_argument(
        "--released-checkout",
        help="a checkout of the released commit; its manifest is re-digested and compared "
        "with the document's, so the artifact binding runs in the release lane too",
    )
    release_parser.add_argument("--api", action="store_true")
    release_parser.add_argument("--api-fixture")
    release_parser.add_argument("--offline-test", action="store_true")
    release_parser.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)

    if args.command == "release":
        try:
            document = json.loads(Path(args.attestation).read_text(encoding="utf-8"))
            readback: Optional[Dict[str, Any]] = None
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
            elif args.api:
                readback = authenticated_readback(document, args.repo_slug, REPO_ROOT)
                if readback.get("error"):
                    raise Refusal("run-readback-unavailable", str(readback["error"]))
            verdict = release_binding(
                document,
                args.repo_slug,
                args.released_tree,
                args.released_head,
                readback,
                Path(args.candidate_root) if args.candidate_root else None,
                Path(args.released_checkout) if args.released_checkout else None,
            )
        except Refusal as error:
            print(
                "attestation-release: REFUSED (%s)%s"
                % (error.reason, ": " + error.detail if error.detail else "")
            )
            return EXIT_REFUSED
        except (OSError, ValueError) as error:
            print("attestation-release: REFUSED (unreadable-input): %s" % error)
            return EXIT_REFUSED
        if args.json:
            print(json.dumps(verdict, sort_keys=True))
        else:
            print(
                "attestation-release: PASS (run %s attempt %s bound to tree %s)"
                % (verdict["run_id"], verdict["run_attempt"], verdict["tree_sha"][:12])
            )
        return EXIT_OK

    if args.command == "legacy":
        problems = legacy_sweep(Path(args.evidence_root))
        if problems:
            print("attestation-legacy: REFUSED")
            for problem in problems[:20]:
                print("  %s" % problem)
            return EXIT_REFUSED
        count = len(evidence_documents(Path(args.evidence_root)))
        print(
            "attestation-legacy: PASS (%d committed evidence document(s); none mixes the "
            "legacy record model with attestation eligibility)" % count
        )
        return EXIT_OK

    try:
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
        elif args.api or args.require_merge_eligible:
            readback = authenticated_readback(document, args.repo_slug, REPO_ROOT)
            if readback.get("error"):
                # An unreadable API is a refusal, not a quiet downgrade to
                # review-only: review-only is a verdict about evidence the consumer
                # could read and agree with, and this one could not be read at all.
                raise Refusal("run-readback-unavailable", str(readback["error"]))
            authenticated = True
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
    except Refusal as error:
        print(
            "attestation-consume: REFUSED (%s)%s"
            % (error.reason, ": " + error.detail if error.detail else "")
        )
        return EXIT_REFUSED
    except (OSError, ValueError) as error:
        print("attestation-consume: REFUSED (unreadable-input): %s" % error)
        return EXIT_REFUSED

    if args.json:
        print(json.dumps(verdict, sort_keys=True))
    else:
        print(
            "attestation-consume: %s (trust %s, run %s attempt %s, authenticated=%s, "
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
        # The verdict reason states what was authenticated and what was not, so a
        # reviewer reads the decision in the log instead of inferring it from a
        # green tick.
        print("attestation-consume-reason: %s" % verdict["reason"])
    return EXIT_OK if verdict["verdict"] == "eligible" else EXIT_REVIEW_ONLY


if __name__ == "__main__":
    raise SystemExit(main())
