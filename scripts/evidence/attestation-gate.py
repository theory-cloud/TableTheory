#!/usr/bin/env python3
"""Fail-closed gate over TableTheory evidence attestations.

Two jobs, both refusals rather than promises:

`legacy` — sweep every committed file under the evidence root and refuse a
document that mixes the two generations: a file that names the attestation
contract must validate against it, and a file that carries the pre-attestation
record model (`schemaVersion`/`verdict`/`scope`) must not claim the attestation
contract at all. Existing records keep being verified by their own gate; they
simply never become an execution attestation. That is the explicit migration
boundary the contract requires, enforced instead of documented.

`consume` — decide a candidate from an attestation document. Exit 0 only for a
merge-eligible protected attestation that matches the exact candidate head and
tree. A valid review-only document exits 3. Everything else exits 1.

Exit codes: 0 eligible/clean, 3 valid-but-review-only, 1 refused.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence

sys.path.insert(0, str(Path(__file__).resolve().parent))

import attest as trust  # noqa: E402  (local sibling module)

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
        if document.get("contract") == trust.CONTRACT:
            errors = trust.contract_errors(document)
            if errors:
                problems.append("%s: claims the attestation contract but fails it (%s)" % (path, errors[0]))
            continue
        if document.get("contract"):
            problems.append(
                "%s: unknown evidence contract %r" % (path, document.get("contract"))
            )
            continue
        # A pre-attestation record is legitimate here. It becomes a problem only
        # if it presents attestation-shaped eligibility.
        if any(marker in document for marker in trust.LEGACY_MARKERS):
            acceptance = document.get("acceptance")
            if isinstance(acceptance, dict) and "merge_eligible" in acceptance:
                problems.append(
                    "%s: legacy record carries attestation acceptance fields" % path
                )
            if document.get("trust_class") or (document.get("producer") or {}).get("trust_class"):
                problems.append("%s: legacy record claims a trust class" % path)
    return problems


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    legacy = subparsers.add_parser("legacy")
    legacy.add_argument("--evidence-root", default=str(EVIDENCE_ROOT))

    consume = subparsers.add_parser("consume")
    consume.add_argument("--attestation", required=True)
    consume.add_argument("--repo-slug", default="theory-cloud/TableTheory")
    consume.add_argument("--candidate-head", required=True)
    consume.add_argument("--candidate-tree", required=True)
    consume.add_argument("--require-merge-eligible", action="store_true")
    consume.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)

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
        verdict = trust.consume(
            document,
            args.repo_slug,
            args.candidate_head,
            args.candidate_tree,
            args.require_merge_eligible,
        )
    except trust.Refusal as error:
        print("attestation-consume: REFUSED (%s)%s" % (error.reason, ": " + error.detail if error.detail else ""))
        return EXIT_REFUSED
    except (OSError, ValueError) as error:
        print("attestation-consume: REFUSED (unreadable-input): %s" % error)
        return EXIT_REFUSED

    if args.json:
        print(json.dumps(verdict, sort_keys=True))
    else:
        print(
            "attestation-consume: %s (trust %s, run %s attempt %s)"
            % (verdict["verdict"], verdict["trust_class"], verdict["run_id"], verdict["run_attempt"])
        )
    return EXIT_OK if verdict["verdict"] == "eligible" else EXIT_REVIEW_ONLY


if __name__ == "__main__":
    raise SystemExit(main())
