#!/usr/bin/env python3
"""Report release-lane verifier-pin wiring problems, or nothing when intact.

The release lane's checks execute from the pull request tree, so row 13's
protection is the pin guard: it must run in the lane, only for a lane run, and
before the lane's own verdicts, and it must compare the pull request base with
its head so a candidate cannot pick the comparison. This asserts the wiring; the
guard's own `--self-test` proves each pinned path.
"""

from __future__ import annotations

from pathlib import Path

GUARD = "bash scripts/verify-protected-verifier-pin.sh --base"
LANE = "steps.lane.outputs.release_lane == 'true'"
BASE_ENV = "BASE_SHA: ${{ github.event.pull_request.base.sha }}"
LANE_VERDICT = "bash scripts/verify-promotion-release-driver.sh"


def main() -> int:
    text = Path(".github/workflows/release-hygiene.yml").read_text(encoding="utf-8")
    problems = []
    if GUARD not in text:
        problems.append("the release lane never consults the protected verifier pin")
    else:
        window = text.split(GUARD)[-1][:900]
        if LANE not in window:
            problems.append("the pin guard is not gated on the release lane")
        if BASE_ENV not in window:
            problems.append("the pin guard does not compare the pull request base with its head")
        if text.find(GUARD) > text.find(LANE_VERDICT):
            problems.append("the pin guard runs after the lane's own verdicts")
    print("; ".join(problems))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
