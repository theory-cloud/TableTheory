#!/usr/bin/env bash
set -euo pipefail

# Read-only release-intent guard for human promotion PRs.
# It rejects premain/main promotion PRs that cannot drive the required
# release-please RC/stable path.

usage() {
  cat <<'USAGE'
Usage: bash scripts/verify-promotion-release-driver.sh [options]

Options:
  --repo OWNER/REPO      GitHub repository. Defaults to $GITHUB_REPOSITORY or theory-cloud/TableTheory.
  --base BRANCH         PR base branch. Defaults to $GITHUB_BASE_REF.
  --head BRANCH         PR head branch. Defaults to $GITHUB_HEAD_REF.
  --pr NUMBER           Pull request number for read-only GitHub metadata lookup.
  --title TITLE         PR title fallback when --pr/gh is unavailable.
  --body BODY           PR body fallback when --pr/gh is unavailable.
  --commit-message MSG  Local/test fallback commit message; repeatable.
  --published-baseline V
                        Highest published release (X.Y.Z or vX.Y.Z). When set,
                        every next-version candidate this driver derives must be
                        strictly greater than it. A premain -> main promotion
                        requires the baseline; an empty value means no release
                        has been published yet.
  --dry-run             Print that local read-only mode is being used.
  -h, --help            Show this help.

This command reads PR metadata and checked-out version files only. It never
creates, updates, merges, tags, publishes, uploads, deletes, resets, or pushes.
USAGE
}

repo="${GITHUB_REPOSITORY:-theory-cloud/TableTheory}"
base="${GITHUB_BASE_REF:-}"
head="${GITHUB_HEAD_REF:-}"
pr_number="${PR_NUMBER:-}"
title="${PR_TITLE:-}"
body="${PR_BODY:-}"
dry_run=0
commit_messages=()
published_baseline="${PUBLISHED_RELEASE_BASELINE:-}"
published_baseline_provided=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--repo requires a value)" >&2
        exit 2
      fi
      repo="$2"
      shift 2
      ;;
    --base)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--base requires a value)" >&2
        exit 2
      fi
      base="$2"
      shift 2
      ;;
    --head)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--head requires a value)" >&2
        exit 2
      fi
      head="$2"
      shift 2
      ;;
    --pr)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--pr requires a value)" >&2
        exit 2
      fi
      pr_number="$2"
      shift 2
      ;;
    --title)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--title requires a value)" >&2
        exit 2
      fi
      title="$2"
      shift 2
      ;;
    --body)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--body requires a value)" >&2
        exit 2
      fi
      body="$2"
      shift 2
      ;;
    --commit-message)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--commit-message requires a value)" >&2
        exit 2
      fi
      commit_messages+=("$2")
      shift 2
      ;;
    --published-baseline)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--published-baseline requires a value)" >&2
        exit 2
      fi
      published_baseline="$2"
      published_baseline_provided=1
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "promotion-release-driver: FAIL (unknown argument: $1)" >&2
      usage >&2
      exit 2
      ;;
  esac
done

fail() {
  echo "promotion-release-driver: FAIL ($1)" >&2
  echo "promotion-release-driver: remediation: fix staging/premain content or the promotion PR squash title/body/footer through normal PR flow; do not use tags, resets, manual manifests, package-version edits, or GitHub release mutations." >&2
  exit 1
}

if [[ -z "${base}" || -z "${head}" ]]; then
  fail "missing PR base/head branch"
fi

if [[ "${dry_run}" -eq 1 ]]; then
  echo "promotion-release-driver: dry-run/read-only mode"
fi

metadata_file=""
if [[ -n "${pr_number}" ]]; then
  if ! command -v gh >/dev/null 2>&1; then
    if [[ "${dry_run}" -ne 1 ]]; then
      fail "gh is required when --pr is provided"
    fi
  elif ! gh auth status >/dev/null 2>&1; then
    if [[ "${dry_run}" -ne 1 ]]; then
      fail "gh authentication is required when --pr is provided"
    fi
  else
    metadata_file="$(mktemp)"
    if ! gh pr view "${pr_number}" \
      --repo "${repo}" \
      --json title,body,commits >"${metadata_file}"; then
      rm -f "${metadata_file}"
      metadata_file=""
      if [[ "${dry_run}" -ne 1 ]]; then
        fail "could not read PR #${pr_number} metadata"
      fi
    fi
  fi
fi

fallback_file="$(mktemp)"
cleanup() {
  [[ -z "${metadata_file}" ]] || rm -f "${metadata_file}"
  rm -f "${fallback_file}"
}
trap cleanup EXIT

python3 - "${fallback_file}" "${title}" "${body}" "${commit_messages[@]}" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

path, title, body, *commits = sys.argv[1:]
if not commits and not title.strip() and not body.strip():
    try:
        out = subprocess.check_output(
            ["git", "log", "--format=%s%n%b%x1e", "--max-count=50"],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        commits = [chunk.strip() for chunk in out.split("\x1e") if chunk.strip()]
    except Exception:
        commits = []

Path(path).write_text(
    json.dumps({"title": title, "body": body, "commits": commits}),
    encoding="utf-8",
)
PY

metadata_arg="${metadata_file:-${fallback_file}}"

BASE_REF="${base}" HEAD_REF="${head}" PUBLISHED_BASELINE="${published_baseline}" PUBLISHED_BASELINE_PROVIDED="${published_baseline_provided}" python3 - "${metadata_arg}" <<'PY'
import json
import os
import re
import sys
from pathlib import Path

metadata_path = Path(sys.argv[1])
base = os.environ["BASE_REF"]
head = os.environ["HEAD_REF"]
published_baseline = os.environ.get("PUBLISHED_BASELINE", "").strip()
published_baseline_provided = os.environ.get("PUBLISHED_BASELINE_PROVIDED", "0") == "1"

rc_version_re = re.compile(r"^v?\d+\.\d+\.\d+-rc(?:\.\d+)?$")
stable_version_re = re.compile(r"^v?\d+\.\d+\.\d+$")
rc_title_re = re.compile(r"^chore\(premain\): release \d+\.\d+\.\d+-rc(?:\.\d+)?$")
stable_title_re = re.compile(r"^chore\(main\): release \d+\.\d+\.\d+$")
any_rc_re = re.compile(r"\d+\.\d+\.\d+-rc(?:[.\-\w]*)?")
# Any line that keys a Release-As footer, whatever its spacing or suffix. This
# is deliberately looser than the footer matcher below: a line that keys
# Release-As states release intent even when the strict matcher refuses to parse
# it, so it must fail closed rather than be read as body prose.
release_as_keyed_re = re.compile(r"(?im)^[ \t]*Release-As[ \t]*:(.*)$")


def fail(message: str) -> None:
    print(f"promotion-release-driver: FAIL ({message})", file=sys.stderr)
    print(
        "promotion-release-driver: remediation: fix staging/premain content "
        "or the promotion PR squash title/body/footer through normal PR flow; "
        "do not use tags, resets, manual manifests, package-version edits, "
        "or GitHub release mutations.",
        file=sys.stderr,
    )
    raise SystemExit(1)


def read_metadata() -> tuple[str, str, list[str]]:
    data = json.loads(metadata_path.read_text(encoding="utf-8"))
    title = data.get("title") or ""
    body = data.get("body") or ""
    commits = []
    for entry in data.get("commits") or []:
        if isinstance(entry, str):
            commits.append(entry)
            continue
        if isinstance(entry, dict):
            commits.append(
                "\n".join(
                    part
                    for part in [
                        entry.get("messageHeadline") or entry.get("headline") or "",
                        entry.get("messageBody") or entry.get("body") or "",
                    ]
                    if part
                )
            )
    return title, body, commits


def release_as_versions(text: str) -> list[str]:
    return [
        match.group(1)
        for match in re.finditer(
            r"(?im)^[ \t]*Release-As:[ \t]*v?([0-9]+\.[0-9]+\.[0-9]+(?:-rc(?:\.[0-9]+)?)?)[ \t]*$",
            text,
        )
    ]


def enforce_stable_release_as(text: str) -> None:
    """Every Release-As-keyed line must be a plain stable version.

    A premain -> main promotion promotes a release candidate to stable, so its
    body is free to name the candidate. What it may not do is *release* on one:
    a Release-As footer is release intent, and on this lane that intent must be
    plain stable. Only the strict matcher above is used to derive the version,
    so a line it cannot parse (``Release-As :``, ``Release-As:`` with no space,
    a non-numeric prerelease suffix) would otherwise slip through as prose.
    Every keyed line is therefore checked here, and anything that is not a plain
    stable X.Y.Z fails closed.
    """
    for match in release_as_keyed_re.finditer(text):
        if stable_version_re.match(match.group(1).strip()):
            continue
        fail(
            "premain -> main Release-As footers must be stable X.Y.Z; "
            "every Release-As-keyed line must be a plain stable version "
            "(the title and body may still name the release candidate), got "
            f"{match.group(0).strip()!r}"
        )


def effective_premain_release_as(
    title: str, body: str, commits: list[str]
) -> tuple[list[str], list[str]]:
    """Match release-please's newest Release-As footer wins behavior.

    GitHub returns pull-request commits oldest to newest. A footer on the
    promotion PR itself is the final squash-message override; otherwise the
    newest commit that carries a footer is authoritative. Older footer-bearing
    commits remain auditable but are superseded rather than lane-invalidating.
    """
    pr_versions = release_as_versions("\n\n".join([title, body]))
    commit_versions = [release_as_versions(commit) for commit in commits]

    if pr_versions:
        superseded = [
            version
            for versions in commit_versions
            for version in versions
        ]
        return pr_versions, superseded

    for index in range(len(commit_versions) - 1, -1, -1):
        versions = commit_versions[index]
        if versions:
            superseded = [
                version
                for older_versions in commit_versions[:index]
                for version in older_versions
            ]
            return versions, superseded

    return [], []


def release_eligible_driver(text: str) -> str | None:
    release_types = {"feat", "fix", "perf"}
    for line in text.splitlines():
        stripped = line.strip()
        match = re.match(r"^([a-z][a-z0-9-]*)(?:\([^)]+\))?(!)?:\s+\S", stripped)
        if not match:
            continue
        commit_type, bang = match.group(1), match.group(2)
        if commit_type in release_types or bang:
            return stripped
    breaking = re.search(r"(?im)^[ \t]*BREAKING[ -]CHANGE:[ \t]*\S", text)
    if breaking:
        return "BREAKING CHANGE footer"
    return None


def parse_base(version: str) -> tuple[int, int, int]:
    version = version.strip()
    if version.startswith("v"):
        version = version[1:]
    version = version.split("+", 1)[0].split("-", 1)[0]
    parts = version.split(".")
    if len(parts) != 3:
        fail(f"invalid semver base {version!r}")
    return tuple(int(part) for part in parts)


def enforce_published_baseline(candidate: str, origin: str, *, required: bool) -> None:
    """Reject any next-version candidate that is not strictly newer.

    The highest published release is the monotonicity floor: an equal or lower
    candidate would attempt immutable version reuse. `required` is set for the
    premain -> main promotion, where the workflow always supplies the baseline.
    """
    if not published_baseline:
        if required and not published_baseline_provided:
            fail(
                "premain -> main promotion requires the highest published release "
                "baseline; pass --published-baseline (empty means nothing is published yet)"
            )
        return
    if parse_base(candidate) <= parse_base(published_baseline):
        fail(
            f"{origin} candidate {candidate} must be strictly greater than the highest published release "
            f"{published_baseline}; an equal or lower candidate would attempt to reuse "
            "an already published version"
        )


def read_json(path: str) -> object:
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        fail(f"missing {path}")


def pending_stable_promotion_version() -> str:
    manifest = read_json(".release-please-manifest.json").get(".", "")

    if not isinstance(manifest, str) or not rc_version_re.match(manifest):
        fail(
            "premain -> main promotion must carry a single-manifest RC "
            f"with X.Y.Z-rc or X.Y.Z-rc.N syntax; .release-please-manifest.json is {manifest!r}"
        )
    return manifest


title, body, commits = read_metadata()
aggregate = "\n\n".join([title, body, *commits])
pr_text = "\n\n".join([title, body])

if base == "premain" and head == "release-please--branches--premain":
    if not rc_title_re.fullmatch(title):
        fail(f"generated premain release-please PR must be RC-shaped, got {title!r}")
    print(f"promotion-release-driver: PASS (generated premain RC PR {title!r})")
    raise SystemExit(0)

if base == "main" and head == "release-please--branches--main":
    if not stable_title_re.fullmatch(title) or any_rc_re.search(title):
        fail(f"generated main release-please PR must be stable-shaped, got {title!r}")
    print(f"promotion-release-driver: PASS (generated main stable PR {title!r})")
    raise SystemExit(0)

if base == "premain":
    if head != "staging":
        fail(f"premain promotion PR head must be staging, got {head!r}")
    versions, superseded_versions = effective_premain_release_as(
        title, body, commits
    )
    invalid = [version for version in versions if not rc_version_re.match(version)]
    if invalid:
        fail(
            "staging -> premain Release-As footers must be RC-shaped "
            f"X.Y.Z-rc or X.Y.Z-rc.N, got {', '.join(invalid)}"
        )
    if versions:
        for version in versions:
            enforce_published_baseline(
                version, "staging -> premain Release-As footer", required=False
            )
        superseded = ""
        if superseded_versions:
            superseded = (
                "; superseded older Release-As "
                + ", ".join(superseded_versions)
            )
        print(
            "promotion-release-driver: PASS "
            f"(staging -> premain effective RC Release-As {', '.join(versions)}"
            f"{superseded})"
        )
        raise SystemExit(0)
    driver = release_eligible_driver(aggregate)
    if driver:
        print(
            "promotion-release-driver: PASS "
            f"(staging -> premain release-eligible driver {driver!r})"
        )
        raise SystemExit(0)
    fail(
        "staging -> premain promotion lacks a release-eligible conventional "
        "commit or RC-shaped Release-As footer; release-please would be "
        "allowed to report 'No user facing commits'"
    )

if base == "main":
    if head != "premain":
        fail(f"main promotion PR head must be premain, got {head!r}")
    if any_rc_re.search(title):
        fail(
            "premain -> main PR title must not be RC-shaped, got "
            f"{title!r}; the title must name the stable release (for example "
            "'fix(release): promote TableTheory 7.1.0 to main for the stable "
            "release'), and the body may cite the release candidate"
        )
    # Body prose may name the candidate; a Release-As footer may not release on
    # one. This replaces the whole-text refusal that failed promotions #914 and
    # #933, and closes the same gap for footers the strict matcher cannot parse.
    enforce_stable_release_as(pr_text)
    versions = release_as_versions(pr_text)
    invalid = [
        version
        for version in versions
        if not stable_version_re.match(version) and not rc_version_re.match(version)
    ]
    if invalid:
        fail(f"invalid Release-As footer(s): {', '.join(invalid)}")
    pending_rc = pending_stable_promotion_version()
    pending_stable = pending_rc.split("-", 1)[0]
    if versions:
        mismatched = [version for version in versions if version != pending_stable]
        if mismatched:
            fail(
                "premain -> main stable Release-As footer must match the pending "
                f"RC base {pending_stable}, got {', '.join(mismatched)}"
            )
    # The next-version candidate must be strictly greater than the highest
    # published release, whatever its origin: the single manifest carries the
    # premain RC, and an optional stable Release-As footer names the same base.
    enforce_published_baseline(
        pending_rc, "premain -> main manifest", required=True
    )
    for version in versions:
        enforce_published_baseline(
            version, "premain -> main stable Release-As footer", required=True
        )
    if versions:
        print(
            "promotion-release-driver: PASS "
            f"(premain -> main pending stable promotion {pending_rc} -> {pending_stable}; explicit stable Release-As)"
        )
        raise SystemExit(0)
    print(
        "promotion-release-driver: PASS "
        f"(premain -> main pending stable promotion {pending_rc} -> {pending_stable}; manifest-derived stable Release-As)"
    )
    raise SystemExit(0)

fail(f"unsupported promotion base branch {base!r}")
PY
