#!/usr/bin/env python3
"""Report release-evidence wiring problems, or nothing when the wiring is intact.

Both release workflows must bind the released content to a verified protected
attestation before they apply a release note or publish an asset, and they must
only do it for a release they created. This is the structural half of the
control; `scripts/attestation/release-evidence.sh` is the behaviour.
"""

from __future__ import annotations

from pathlib import Path

REQUIRED_MARKERS = (
    "release-evidence.sh --release-commit",
    "Bind release evidence to the released tree",
)


def main() -> int:
    problems = []
    for name in ("release.yml", "prerelease.yml"):
        path = Path(".github/workflows") / name
        if not path.is_file():
            problems.append("missing:" + name)
            continue
        text = path.read_text(encoding="utf-8")
        for marker in REQUIRED_MARKERS:
            if marker not in text:
                problems.append("unwired:%s:%s" % (name, marker))
        if "actions: read" not in text:
            problems.append("no-actions-read:" + name)
        if "release-evidence.sh" in text:
            following = text.split("Bind release evidence to the released tree")[-1][:400]
            if "release_created == 'true'" not in following:
                problems.append("unguarded:" + name)
        # The binding must come before a release note is applied, or it would be
        # a statement about a publication that already happened.
        if text.find("Bind release evidence to the released tree") > text.find(
            "Apply curated release notes"
        ):
            problems.append("after-notes:" + name)
    print(",".join(problems))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
