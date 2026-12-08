#!/usr/bin/env python3
"""Guard the example-integration lane against a silently omitted example module.

``examples/multi-tenant`` is its own Go module. Its suites provision the example's
real tables against DynamoDB Local, and the root module's integration test list
(``go list ./tests/integration/...``) never mentions it — which is how
``make integration`` reported success for a release cycle while those suites had
not run at all (THE-3822).

This checker derives, from the tree itself, the example modules that carry
DynamoDB-backed tests, and requires each one to be either

  * a lane in ``scripts/example-integration-lanes.txt``, which
    ``scripts/verify-example-integration.sh`` runs and ``make integration``
    invokes, or
  * an exemption in ``scripts/example-integration-exemptions.txt`` carrying a
    written reason.

It also fails a lane that has nothing to run and an exemption that names a
missing module, so a lane cannot claim coverage it does not have and an
exemption cannot outlive the thing it excused.

Usage:
  scripts/example_integration_lanes.py [--root DIR] [--lanes FILE]
                                       [--exemptions FILE] [--manifest-name NAME]
                                       [--test-suffix SUFFIX]

Exit codes: 0 the lane set matches the tree; 1 a module is unaccounted for.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

DEFAULT_LANES = "scripts/example-integration-lanes.txt"
DEFAULT_EXEMPTIONS = "scripts/example-integration-exemptions.txt"

# A test that reaches a live DynamoDB names the endpoint it dials, or asks the
# shared probe whether that endpoint is speaking DynamoDB. Anything else in an
# example test is an in-memory fixture and needs no lane.
LIVE_DYNAMODB_MARKERS = (
    "DYNAMODB_ENDPOINT",
    "AWS_ENDPOINT_URL",
    "dynamodbprobe",
)


def fail(message: str) -> None:
    print(f"example-integration-lane: FAIL ({message})", file=sys.stderr)
    raise SystemExit(1)


def read_entries(path: Path, label: str) -> list[tuple[str, str]]:
    """Return (entry, reason) pairs from a lane or exemption file.

    Entries are repository-relative directories. Blank lines and ``#`` comments
    are skipped. An exemption entry carries ``path|reason``; a lane entry carries
    the path alone, because running it is the reason.
    """
    if not path.is_file():
        fail(f"the {label} file is missing: {path}")
    entries: list[tuple[str, str]] = []
    for number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if label == "exemptions":
            if "|" not in line:
                fail(f"{path}:{number}: an exemption must be 'path|reason', got {line!r}")
            entry, reason = (part.strip() for part in line.split("|", 1))
            if not reason:
                fail(f"{path}:{number}: the exemption for {entry!r} carries no reason")
            entries.append((normalize(entry), reason))
            continue
        entries.append((normalize(line), ""))
    return entries


def normalize(entry: str) -> str:
    cleaned = entry.strip().strip("/")
    if not cleaned or cleaned.startswith("/") or ".." in Path(cleaned).parts:
        fail(f"{entry!r} is not a repository-relative directory")
    return cleaned


def example_modules(root: Path, manifest_name: str) -> dict[str, Path]:
    """Every example module, keyed by its repository-relative directory.

    An example module is a directory under ``examples/`` that declares its own
    manifest. Modules may sit one or two levels down (``examples/blog`` and
    ``examples/basic/notes``), which is why the walk is not a fixed depth.
    """
    modules: dict[str, Path] = {}
    examples = root / "examples"
    if not examples.is_dir():
        return modules
    for manifest in sorted(examples.rglob(manifest_name)):
        if "node_modules" in manifest.parts:
            continue
        directory = manifest.parent
        modules[directory.relative_to(root).as_posix()] = directory
    return modules


def dynamodb_tests(directory: Path, test_suffix: str) -> list[str]:
    """The module's test files that reach a live DynamoDB endpoint."""
    return sorted(
        path.relative_to(directory).as_posix()
        for path in directory.rglob(f"*{test_suffix}")
        if "node_modules" not in path.parts
        and any(marker in path.read_text(encoding="utf-8", errors="replace") for marker in LIVE_DYNAMODB_MARKERS)
    )


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--lanes", default=DEFAULT_LANES)
    parser.add_argument("--exemptions", default=DEFAULT_EXEMPTIONS)
    parser.add_argument(
        "--manifest-name",
        default="go.mod",
        help="module manifest name; the policy self-test uses a .fixture suffix so no fixture is a tracked manifest",
    )
    parser.add_argument(
        "--test-suffix",
        default="_test.go",
        help="test file suffix; the policy self-test uses a .fixture suffix for the same reason",
    )
    args = parser.parse_args(argv)

    root = args.root.resolve()
    lanes = read_entries(root / args.lanes, "lanes")
    exemptions = read_entries(root / args.exemptions, "exemptions")

    lane_paths = {entry for entry, _ in lanes}
    exemption_paths = {entry for entry, _ in exemptions}

    if not lane_paths:
        fail("the lane list is empty: no example module would run in the integration target")

    overlap = lane_paths & exemption_paths
    if overlap:
        fail(f"{sorted(overlap)} is both a lane and an exemption; a module runs or it does not")

    modules = example_modules(root, args.manifest_name)
    problems: list[str] = []

    for lane in sorted(lane_paths):
        directory = modules.get(lane)
        if directory is None:
            problems.append(f"lane {lane!r} declares no example module: {lane}/{args.manifest_name} does not exist")
            continue
        if not dynamodb_tests(directory, args.test_suffix):
            problems.append(
                f"lane {lane!r} has no DynamoDB-backed test, so it claims integration coverage it does not provide"
            )

    for exempt in sorted(exemption_paths):
        if exempt not in modules:
            problems.append(f"exemption {exempt!r} names no example module that still exists")

    declared = lane_paths | exemption_paths
    for module, directory in sorted(modules.items()):
        tests = dynamodb_tests(directory, args.test_suffix)
        if not tests:
            continue
        if module in declared:
            continue
        problems.append(
            f"{module} has DynamoDB-backed tests ({', '.join(tests)}) that no integration lane runs: "
            f"add it to {args.lanes} or exempt it with a reason in {args.exemptions}"
        )

    if problems:
        for problem in problems:
            print(f"example-integration-lane: FAIL ({problem})", file=sys.stderr)
        return 1

    covered = ", ".join(sorted(lane_paths))
    print(
        "example-integration-lane: PASS "
        f"({len(lane_paths)} lane(s): {covered}; {len(exemption_paths)} exemption(s); "
        f"{len(modules)} example module(s) reviewed)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
