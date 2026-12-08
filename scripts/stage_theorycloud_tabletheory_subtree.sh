#!/usr/bin/env bash
set -euo pipefail

python3 - "$@" <<'PY'
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.parse
from collections import OrderedDict
from datetime import datetime, timezone
from pathlib import Path

MODULE_NAME = "theorycloud"
SUBTREE_NAME = "tabletheory"
DEFAULT_SOURCE_REPO = "theory-cloud/TableTheory"

SURFACES = (
    {
        "root": "docs",
        "stage_prefix": "",
        "exclusions": (
            "development/**",
            "planning/**",
            "internal/**",
            "archive/**",
            "_contract.yaml",
            "development-guidelines.md",
            "PAY_THEORY_DOCUMENTATION_GUIDE.md",
        ),
    },
    {
        "root": "ts/docs",
        "stage_prefix": "ts",
        "exclusions": (
            "development/**",
            "planning/**",
            "internal/**",
            "archive/**",
            "_contract.yaml",
            "development-guidelines.md",
        ),
    },
    {
        "root": "py/docs",
        "stage_prefix": "py",
        "exclusions": (
            "development/**",
            "planning/**",
            "internal/**",
            "archive/**",
            "_contract.yaml",
            "development-guidelines.md",
        ),
    },
)


def fail(message: str) -> None:
    print(f"stage-theorycloud-tabletheory-subtree: FAIL ({message})", file=sys.stderr)
    raise SystemExit(1)


def run_git(repo_root: Path, *args: str) -> str:
    result = subprocess.run(
        ["git", *args],
        cwd=repo_root,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    return result.stdout.strip()


GITHUB_IDENTITY_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})/[A-Za-z0-9._-]{1,100}$")


def parse_remote_identity(value: str | None, default: str = DEFAULT_SOURCE_REPO) -> str:
    """Return a validated ``owner/repository`` identity from a git remote URL.

    Any URL userinfo (``https://user:token@github.com/...``) is parsed and then
    discarded, so a credential embedded in the remote URL can never reach the
    staged manifest. An unrecognized remote falls back to ``default`` rather
    than echoing the raw value.
    """
    if not value:
        return default

    raw = value.strip()
    if not raw:
        return default

    if "://" not in raw:
        # scp-like syntax: [user@]host:owner/repo(.git)
        scp = re.match(r"^(?:[^@/]+@)?(?P<host>[^:/]+):(?P<path>.+)$", raw)
        if scp is None or scp.group("host").lower() != "github.com":
            return default
        path = scp.group("path")
    else:
        parsed = urllib.parse.urlsplit(raw)
        if parsed.hostname is None or parsed.hostname.lower() != "github.com":
            return default
        # parsed.username / parsed.password (userinfo) are intentionally ignored.
        path = parsed.path.lstrip("/")

    path = urllib.parse.unquote(path).strip().removesuffix(".git").strip("/")
    if GITHUB_IDENTITY_RE.match(path):
        return path
    return default


def is_excluded(rel_path: str, exclusions: tuple[str, ...]) -> bool:
    path = Path(rel_path)
    parts = path.parts

    if "_contract.yaml" in exclusions and path.name == "_contract.yaml":
        return True
    if "development-guidelines.md" in exclusions and path.name == "development-guidelines.md":
        return True
    if "PAY_THEORY_DOCUMENTATION_GUIDE.md" in exclusions and path.name == "PAY_THEORY_DOCUMENTATION_GUIDE.md":
        return True
    if "development/**" in exclusions and parts and parts[0] == "development":
        return True
    if "planning/**" in exclusions and parts and parts[0] == "planning":
        return True
    if "internal/**" in exclusions and parts and parts[0] == "internal":
        return True
    if "archive/**" in exclusions and parts and parts[0] == "archive":
        return True

    return False


def stage_rel_path(stage_prefix: str, rel_path: str) -> str:
    if not stage_prefix:
        return rel_path
    return f"{stage_prefix}/{rel_path}"


def resolve_within_repo(repo_root: Path, path: Path, label: str) -> Path:
    try:
        resolved = path.resolve(strict=True)
    except FileNotFoundError:
        fail(f"{label} {path} does not exist")
    except OSError as exc:
        fail(f"unable to resolve {label} {path}: {exc}")

    try:
        resolved.relative_to(repo_root)
    except ValueError:
        fail(f"{label} {path} resolves outside repo root: {resolved}")

    return resolved


def collect_surface(repo_root: Path, root: str, stage_prefix: str, exclusions: tuple[str, ...]) -> tuple[list[tuple[Path, str]], list[str]]:
    surface_root = repo_root / root
    if not surface_root.is_dir():
        fail(f"docs root {surface_root} does not exist")
    if surface_root.is_symlink():
        fail(f"docs root {surface_root} must not be a symlink")

    surface_root = resolve_within_repo(repo_root, surface_root, "docs root")

    included: list[tuple[Path, str]] = []
    excluded: list[str] = []

    for current_root, dirnames, filenames in os.walk(surface_root, topdown=True, followlinks=False):
        current_path = Path(current_root)

        safe_dirnames: list[str] = []
        for dirname in sorted(dirnames):
            dir_path = current_path / dirname
            if dir_path.is_symlink():
                fail(f"symlinked docs input {dir_path.relative_to(repo_root)} is not allowed")
            resolve_within_repo(repo_root, dir_path, "docs directory")
            safe_dirnames.append(dirname)
        dirnames[:] = safe_dirnames

        for filename in sorted(filenames):
            path = current_path / filename
            if path.is_symlink():
                fail(f"symlinked docs input {path.relative_to(repo_root)} is not allowed")

            resolved_path = resolve_within_repo(repo_root, path, "docs input")
            rel_path = path.relative_to(surface_root).as_posix()
            staged_path = stage_rel_path(stage_prefix, rel_path)
            if is_excluded(rel_path, exclusions):
                excluded.append(staged_path)
                continue
            included.append((resolved_path, staged_path))

    return included, excluded


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", required=True, help="Directory where the tabletheory subtree should be staged")
    parser.add_argument("--repo-root", default=".", help="TableTheory repository root")
    parser.add_argument("--source-repo", default=None, help="Override source_repo in the subtree manifest")
    parser.add_argument(
        "--source-revision",
        default=None,
        help="Override source_revision in the subtree manifest (defaults to current git HEAD)",
    )
    args = parser.parse_args()

    repo_root = Path(args.repo_root).resolve()
    output_root = Path(args.output).resolve()

    # Ownership proof for the one tree this script removes. The guard lives with
    # the other cleanup helpers so shell, Node and Python tooling share one rule
    # set (scripts/lib/cleanup_safety.py).
    sys.path.insert(0, str(repo_root / "scripts" / "lib"))
    import cleanup_safety

    if not (repo_root / ".git").exists():
        fail(f"repo root {repo_root} is not a git repository")

    included: list[tuple[Path, str]] = []
    excluded: list[str] = []

    for surface in SURFACES:
        surface_included, surface_excluded = collect_surface(
            repo_root,
            surface["root"],
            surface["stage_prefix"],
            surface["exclusions"],
        )
        included.extend(surface_included)
        excluded.extend(surface_excluded)

    staged_rel_paths = [staged_rel for _, staged_rel in included]
    duplicates = sorted({path for path in staged_rel_paths if staged_rel_paths.count(path) > 1})
    if duplicates:
        fail(f"staged path collision(s): {duplicates}")

    try:
        remote_url = run_git(repo_root, "config", "--get", "remote.origin.url")
    except subprocess.CalledProcessError:
        remote_url = DEFAULT_SOURCE_REPO
    source_repo = parse_remote_identity(args.source_repo or os.environ.get("SOURCE_REPO") or remote_url)

    try:
        source_revision = args.source_revision or os.environ.get("SOURCE_REVISION") or run_git(repo_root, "rev-parse", "HEAD")
    except subprocess.CalledProcessError as exc:
        fail(f"unable to determine source revision: {exc.stderr.strip()}")

    generated_at = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")

    # The staging root is a predictable shared path (default
    # /tmp/theorycloud-tabletheory-source). Create it and everything under it
    # private (0o700 dirs, 0o600 files) so no other local user can read the
    # manifest, which must never carry a credential.
    # The staging root is caller-controlled (``--output``, or
    # THEORYCLOUD_TABLETHEORY_SUBTREE_OUTPUT_DIR through the Makefile) and is a
    # predictable shared path by default, so both the directory this script
    # re-modes and the tree it removes are proved to be owned first. A value
    # that resolves onto the checkout, the home directory, the filesystem root
    # or a shared ancestor is refused instead of followed: ``--output ..`` from
    # a checkout on a case-insensitive volume used to resolve onto the checkout
    # itself, and ignore_errors hid the fact that anything went wrong.
    output_root.mkdir(parents=True, exist_ok=True)
    try:
        output_root = cleanup_safety.resolve_run_root(output_root, label="staging output directory")
    except cleanup_safety.UnsafeCleanup as exc:
        fail(
            f"{exc}; stage into the repository or a directory this run created under the "
            "temporary directory (the documented default is /tmp/theorycloud-tabletheory-source)"
        )

    subtree_root = output_root / SUBTREE_NAME
    if subtree_root.is_symlink():
        fail(f"staging target {subtree_root} is a symlink; refusing to follow it")
    if subtree_root.exists():
        cleanup_safety.safe_rmtree_run_root(subtree_root, label="staged subtree root")
    os.chmod(output_root, 0o700)
    subtree_root.mkdir(parents=True, exist_ok=True)
    os.chmod(subtree_root, 0o700)

    for source_path, staged_rel in included:
        destination_path = subtree_root / staged_rel
        destination_path.parent.mkdir(parents=True, exist_ok=True)
        os.chmod(destination_path.parent, 0o700)
        shutil.copy2(source_path, destination_path, follow_symlinks=False)
        os.chmod(destination_path, 0o600)

    manifest = OrderedDict(
        [
            ("module", MODULE_NAME),
            ("subtree", SUBTREE_NAME),
            ("source_repo", source_repo),
            ("source_revision", source_revision),
            ("generated_at", generated_at),
            ("included_file_count", len(included)),
            ("excluded_file_count", len(excluded)),
            (
                "exclusion_rules",
                [
                    "development/**",
                    "planning/**",
                    "internal/**",
                    "archive/**",
                    "_contract.yaml",
                    "development-guidelines.md",
                    "PAY_THEORY_DOCUMENTATION_GUIDE.md",
                    "ts/_contract.yaml",
                    "ts/development-guidelines.md",
                    "py/_contract.yaml",
                    "py/development-guidelines.md",
                ],
            ),
        ]
    )
    manifest_path = subtree_root / "source-manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    os.chmod(manifest_path, 0o600)

    print(
        f"stage-theorycloud-tabletheory-subtree: PASS (output={subtree_root}; included={len(included)}; excluded={len(excluded)})"
    )


if __name__ == "__main__":
    main()
PY
