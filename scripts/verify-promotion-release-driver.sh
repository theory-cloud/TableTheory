#!/usr/bin/env bash
set -euo pipefail

# Read-only fact guard for release-lane promotions.
#
# The code-owner approval is the release intent. This guard verifies only the
# *facts* a promotion must satisfy: which head may target which base, the
# release-cycle state at the source (the single release-please manifest), the
# release-eligible conventional commits staging actually carries, and the
# monotonic published-release floor. It never reads a pull request's title, body
# text, version shape or Release-As footer: a promotion is a pair of refs and a
# repository state, and a lane that matches a name refuses correct releases for
# reasons that carry no release meaning.
#
# Release-please's own output -- tag_name, release_created, the generated release
# PR's number and the version it carries -- is verified where the lane holds it:
# scripts/verify-prerelease-pr-postcondition.sh and
# scripts/verify-main-release-pr-postcondition.sh read the generated pull
# request and cross-check the version it names against the single manifest at its
# head.

# Refuse to run on an interpreter too old to execute this driver. Stock macOS
# /bin/bash is 3.2, where the empty `"${commit_messages[@]}"` expansion at the
# first python3 call is a fatal unbound-variable error under `set -u` and the
# EXIT trap's successful `rm -f` then supplies exit status 0, so an input that
# must fail reports a false pass. Bash 5 is the minimum this driver is tested
# on. PROMOTION_RELEASE_DRIVER_MIN_BASH_MAJOR exists so a control can prove this
# refusal from a modern shell; it may only raise the floor, never lower it.
min_bash_major=5
requested_min_bash_major="${PROMOTION_RELEASE_DRIVER_MIN_BASH_MAJOR:-}"
if [[ "${requested_min_bash_major}" =~ ^[0-9]+$ ]] &&
  ((requested_min_bash_major > min_bash_major)); then
  min_bash_major="${requested_min_bash_major}"
fi
if ((BASH_VERSINFO[0] < min_bash_major)); then
  echo "promotion-release-driver: FAIL (requires bash >= ${min_bash_major}; found bash ${BASH_VERSION}, which is too old to run this driver -- refusing instead of reporting a false pass)" >&2
  exit 1
fi

usage() {
  cat <<'USAGE'
Usage: bash scripts/verify-promotion-release-driver.sh [options]

Options:
  --repo OWNER/REPO      GitHub repository. Defaults to $GITHUB_REPOSITORY or theory-cloud/TableTheory.
  --base BRANCH          PR base branch. Defaults to $GITHUB_BASE_REF.
  --head BRANCH          PR head branch. Defaults to $GITHUB_HEAD_REF.
  --pr NUMBER            Pull request number for the read-only commit lookup.
  --commit-message MSG   Local/test fallback commit message; repeatable.
  --published-baseline V
                         Highest published release (X.Y.Z or vX.Y.Z). When set,
                         every next-version candidate this driver derives must be
                         strictly greater than it. A premain -> main promotion
                         requires the baseline; an empty value means no release
                         has been published yet.
  --dry-run              Print that local read-only mode is being used.
  -h, --help             Show this help.

This command reads the checked-out release-please manifest, the commits the
promotion carries, and the configured published-release baseline. It never
creates, updates, merges, tags, publishes, uploads, deletes, resets, or pushes.

It deliberately takes no --title or --body: a release-lane guard that matches
pull-request text refuses correct releases for reasons that carry no release
meaning, and the code-owner approval is the release intent.
USAGE
}

repo="${GITHUB_REPOSITORY:-theory-cloud/TableTheory}"
base="${GITHUB_BASE_REF:-}"
head="${GITHUB_HEAD_REF:-}"
pr_number="${PR_NUMBER:-}"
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
  echo "promotion-release-driver: remediation: fix the repository state the promotion would carry -- staging/premain content, the release-please manifest, or the published-release baseline -- through normal PR flow; do not use tags, resets, manual manifests, package-version edits, or GitHub release mutations." >&2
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
      --json commits >"${metadata_file}"; then
      rm -f "${metadata_file}"
      metadata_file=""
      if [[ "${dry_run}" -ne 1 ]]; then
        fail "could not read PR #${pr_number} commits"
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

python3 - "${fallback_file}" "${commit_messages[@]}" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

path, *commits = sys.argv[1:]
if not commits:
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
    json.dumps({"commits": commits}),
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

# Release-please's own generated branches. A promotion verifies which head may
# target which base; the generated release pull request's own output is verified
# by the postcondition scripts, which hold the generated pull request and the
# manifest at its head.
GENERATED_PREMAIN_HEAD = "release-please--branches--premain"
GENERATED_MAIN_HEAD = "release-please--branches--main"


def fail(message: str) -> None:
    print(f"promotion-release-driver: FAIL ({message})", file=sys.stderr)
    print(
        "promotion-release-driver: remediation: fix the repository state the "
        "promotion would carry -- staging/premain content, the release-please "
        "manifest, or the published-release baseline -- through normal PR flow; "
        "do not use tags, resets, manual manifests, package-version edits, "
        "or GitHub release mutations.",
        file=sys.stderr,
    )
    raise SystemExit(1)


def read_commits() -> list[str]:
    """The commit messages the promotion carries, and nothing else.

    A title or a body is text someone typed about a promotion; a commit message
    is the history release-please actually parses. Only the second is a fact
    about the release.
    """
    data = json.loads(metadata_path.read_text(encoding="utf-8"))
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
    return commits


def release_eligible_driver(commits: list[str]) -> str | None:
    """Name the conventional commit that makes release-please compute a version.

    Release-please derives the next version from the conventional-commit types
    it reads on the source branch, so "staging carries no release-eligible
    commit" is the fact behind a 'No user facing commits' gate failure. The
    types are the tool's contract, not a rule of ours.
    """
    release_types = {"feat", "fix", "perf"}
    for message in commits:
        for line in message.splitlines():
            stripped = line.strip()
            match = re.match(r"^([a-z][a-z0-9-]*)(?:\([^)]+\))?(!)?:\s+\S", stripped)
            if not match:
                continue
            commit_type, bang = match.group(1), match.group(2)
            if commit_type in release_types or bang:
                return stripped
    for message in commits:
        breaking = re.search(r"(?im)^[ \t]*BREAKING[ -]CHANGE:[ \t]*\S", message)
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
    """The RC the single release-please manifest carries at the promotion source.

    This is the release-cycle state a premain -> main promotion can drive, read
    from the repository rather than from anything written about the promotion.
    """
    manifest = read_json(".release-please-manifest.json").get(".", "")

    if not isinstance(manifest, str) or not rc_version_re.match(manifest):
        fail(
            "premain -> main promotion must carry a single-manifest RC "
            f"with X.Y.Z-rc or X.Y.Z-rc.N syntax; .release-please-manifest.json is {manifest!r}"
        )
    return manifest


commits = read_commits()

if base == "premain":
    if head == GENERATED_PREMAIN_HEAD:
        print(
            "promotion-release-driver: PASS "
            "(generated premain release-please PR; the generated pull request's "
            "version is verified against the manifest at its head by "
            "scripts/verify-prerelease-pr-postcondition.sh)"
        )
        raise SystemExit(0)
    if head != "staging":
        fail(f"premain promotion PR head must be staging, got {head!r}")
    driver = release_eligible_driver(commits)
    if driver:
        print(
            "promotion-release-driver: PASS "
            f"(staging -> premain release-eligible driver {driver!r})"
        )
        raise SystemExit(0)
    fail(
        "staging -> premain promotion lacks a release-eligible conventional "
        "commit; release-please would be allowed to report "
        "'No user facing commits'"
    )

if base == "main":
    if head == GENERATED_MAIN_HEAD:
        print(
            "promotion-release-driver: PASS "
            "(generated main release-please PR; the generated pull request's "
            "version is verified against the single-manifest RC baseline by "
            "scripts/verify-main-release-pr-postcondition.sh)"
        )
        raise SystemExit(0)
    if head != "premain":
        fail(f"main promotion PR head must be premain, got {head!r}")
    pending_rc = pending_stable_promotion_version()
    pending_stable = pending_rc.split("-", 1)[0]
    # The next-version candidate must be strictly greater than the highest
    # published release: the single manifest carries the premain RC, and it is
    # the whole candidate.
    enforce_published_baseline(
        pending_rc, "premain -> main manifest", required=True
    )
    print(
        "promotion-release-driver: PASS "
        f"(premain -> main pending stable promotion {pending_rc} -> {pending_stable}; manifest-derived stable Release-As)"
    )
    raise SystemExit(0)

fail(f"unsupported promotion base branch {base!r}")
PY
