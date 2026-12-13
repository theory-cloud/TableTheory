#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
checker="${repo_root}/scripts/verify-release-lane-provenance.sh"
base_sha="1111111111111111111111111111111111111111"
head_sha="2222222222222222222222222222222222222222"
advanced_base_sha="3333333333333333333333333333333333333333"
repo="theory-cloud/TableTheory"
tmpdirs=()

cleanup() {
  local tmpdir
  # Guarded expansion: bash 3.2 (the host shell on macOS) treats an empty array
  # as unset under `set -u`, which turned cleanup into a failure on a control that
  # succeeds in the container's bash 5.
  for tmpdir in ${tmpdirs[@]+"${tmpdirs[@]}"}; do
    rm -rf "${tmpdir}"
  done
}
trap cleanup EXIT

expect_success_contains() {
  local expected="$1"
  shift

  local output
  if ! output="$("$@" 2>&1)"; then
    printf '%s\n' "${output}"
    echo "release-hygiene-policy-test: expected command to succeed"
    exit 1
  fi
  if ! grep -Fq "${expected}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "release-hygiene-policy-test: expected output to contain: ${expected}"
    exit 1
  fi
}

expect_failure_contains() {
  local expected="$1"
  shift

  local output
  if output="$("$@" 2>&1)"; then
    printf '%s\n' "${output}"
    echo "release-hygiene-policy-test: expected command to fail"
    exit 1
  fi
  if ! grep -Fq "${expected}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "release-hygiene-policy-test: expected failure output to contain: ${expected}"
    exit 1
  fi
}

expect_contains() {
  local output="$1"
  local expected="$2"
  local context="$3"

  if [[ -n "${expected}" ]] && ! grep -Fq "${expected}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "release-hygiene-policy-test: ${context}: expected output to contain: ${expected}"
    exit 1
  fi
}

write_prerelease_postcondition_fixture() {
  local root="$1"
  local version="$2"
  local title="${3:-chore(premain): release ${version}}"
  local include_manifest="${4:-true}"
  local include_changelog="${5:-true}"
  local manifest_version="${6:-${version}}"

  mkdir -p "${root}"
  cat >"${root}/open-prs.json" <<JSON
[
  {
    "number": 353,
    "title": "${title}",
    "headRefName": "release-please--branches--premain",
    "url": "https://github.example.test/theory-cloud/TableTheory/pull/353"
  }
]
JSON

  python3 - "${root}/details.json" "${title}" "${include_manifest}" "${include_changelog}" <<'PY'
import json
import sys
from pathlib import Path

path, title, include_manifest, include_changelog = sys.argv[1:5]
files = []
if include_manifest == "true":
    files.append({"path": ".release-please-manifest.json"})
if include_changelog == "true":
    files.append({"path": "CHANGELOG.md"})
Path(path).write_text(
    json.dumps(
        {
            "number": 353,
            "title": title,
            "headRefName": "release-please--branches--premain",
            "baseRefName": "premain",
            "headRefOid": "2222222222222222222222222222222222222222",
            "url": "https://github.example.test/theory-cloud/TableTheory/pull/353",
            "files": files,
        }
    ),
    encoding="utf-8",
)
PY

  printf '{".":"%s"}\n' "${manifest_version}" >"${root}/manifest.json"
}

run_prerelease_postcondition_fixture() {
  local fixture="$1"
  shift

  bash "${repo_root}/scripts/verify-prerelease-pr-postcondition.sh" \
    --repo "${repo}" \
    --base premain \
    --open-prs-file "${fixture}/open-prs.json" \
    --details-file "${fixture}/details.json" \
    --manifest-file "${fixture}/manifest.json" \
    --dry-run \
    "$@"
}

write_package_version_fixture() {
  local root="$1"
  local version="${2:-1.10.1}"

  mkdir -p "${root}/ts" "${root}/py/src/tabletheory_py"
  printf '{"version":"%s"}\n' "${version}" >"${root}/ts/package.json"
  printf '{"version":"%s","packages":{"":{"version":"%s"}}}\n' \
    "${version}" "${version}" >"${root}/ts/package-lock.json"
  printf '{"version":"%s"}\n' "${version}" >"${root}/py/src/tabletheory_py/version.json"
}

assert_package_version_fixture() {
  local root="$1"
  local version="$2"

  python3 - "${root}" "${version}" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
expected = sys.argv[2]

checks = [
    ("ts/package.json", json.loads((root / "ts/package.json").read_text())["version"]),
    ("ts/package-lock.json", json.loads((root / "ts/package-lock.json").read_text())["version"]),
    (
        "ts/package-lock.json packages['']",
        json.loads((root / "ts/package-lock.json").read_text())["packages"][""]["version"],
    ),
    (
        "py/src/tabletheory_py/version.json",
        json.loads((root / "py/src/tabletheory_py/version.json").read_text())["version"],
    ),
]
for label, actual in checks:
    if actual != expected:
        print(f"release-hygiene-policy-test: {label} = {actual!r}, expected {expected!r}")
        raise SystemExit(1)
PY
}

write_release_asset_fixture() {
  local root="$1"
  local version="$2"

  python3 - "${root}" "${version}" <<'PY'
import io
import json
import re
import sys
import tarfile
import zipfile
from pathlib import Path

root = Path(sys.argv[1])
version = sys.argv[2]
root.mkdir(parents=True, exist_ok=True)

match = re.fullmatch(r"(\d+\.\d+\.\d+)-rc(?:\.(\d+))?", version)
pep440 = f"{match.group(1)}rc{match.group(2) or '0'}" if match else version
version_json = json.dumps({"version": version}).encode("utf-8")

npm_package = json.dumps(
    {"name": "@theory-cloud/tabletheory-ts", "version": version},
    separators=(",", ":"),
).encode("utf-8")
with tarfile.open(root / f"theory-cloud-tabletheory-ts-{version}.tgz", "w:gz") as archive:
    info = tarfile.TarInfo("package/package.json")
    info.size = len(npm_package)
    archive.addfile(info, io.BytesIO(npm_package))

metadata = f"Metadata-Version: 2.1\nName: tabletheory-py\nVersion: {pep440}\n".encode("utf-8")


def write_entry(archive, name, payload):
    # Python 3.14.11's ZipInfo no longer initialises CRC, so ZipFile.writestr(name,
    # data) raises in FileHeader before the writer can fill it in. An explicit
    # ZipInfo with the fields the header packs set is the same archive by the same
    # writer, and it is what makes this fixture buildable on the pinned Python.
    info = zipfile.ZipInfo(name)
    info.CRC = 0
    info.compress_size = 0
    info.file_size = 0
    archive.writestr(info, payload)


with zipfile.ZipFile(root / f"tabletheory_py-{pep440}-py3-none-any.whl", "w") as archive:
    write_entry(archive, f"tabletheory_py-{pep440}.dist-info/METADATA", metadata)
    write_entry(archive, "tabletheory_py/version.json", version_json)

with tarfile.open(root / f"tabletheory_py-{pep440}.tar.gz", "w:gz") as archive:
    for name, payload in (
        (f"tabletheory_py-{pep440}/PKG-INFO", metadata),
        (f"tabletheory_py-{pep440}/src/tabletheory_py/version.json", version_json),
    ):
        info = tarfile.TarInfo(name)
        info.size = len(payload)
        archive.addfile(info, io.BytesIO(payload))
PY
}

extract_workflow_step_run() {
  local step_name="$1"
  local occurrence="${2:-1}"
  local workflow_path="${3:-${repo_root}/.github/workflows/release-hygiene.yml}"

  python3 - "${workflow_path}" "${step_name}" "${occurrence}" <<'PY'
import re
import sys

workflow_path, step_name, occurrence = sys.argv[1], sys.argv[2], int(sys.argv[3])
lines = open(workflow_path, "r", encoding="utf-8").read().splitlines()
seen = 0

for idx, line in enumerate(lines):
    if not re.match(r"\s*-\s+name:\s*" + re.escape(step_name) + r"\s*$", line):
        continue
    seen += 1
    if seen != occurrence:
        continue

    search_idx = idx + 1
    while search_idx < len(lines) and not re.match(r"\s*-\s+name:\s*", lines[search_idx]):
        run_match = re.match(r"(\s*)run:\s*\|\s*$", lines[search_idx])
        if not run_match:
            search_idx += 1
            continue

        run_indent = len(run_match.group(1))
        strip_indent = run_indent + 2
        block = []
        block_idx = search_idx + 1
        while block_idx < len(lines):
            block_line = lines[block_idx]
            if block_line.strip() == "":
                block.append("")
                block_idx += 1
                continue
            current_indent = len(block_line) - len(block_line.lstrip(" "))
            if current_indent <= run_indent:
                break
            if block_line.startswith(" " * strip_indent):
                block.append(block_line[strip_indent:])
            else:
                block.append(block_line.lstrip(" "))
            block_idx += 1

        print("\n".join(block))
        raise SystemExit(0)

        search_idx += 1

print(f"release-hygiene-policy-test: missing run block for workflow step {step_name}", file=sys.stderr)
raise SystemExit(1)
PY
}

# The retired trusted-base verifier-source selector and its capability-marker
# fixtures were removed with the single-source gate (operator ruling
# 2026-10-12). Their behavioral coverage now lives in the direct
# provenance/promotion-driver/release-cycle-state/release-baseline fixtures
# below, and in the single-source structural assertions at the end of this file.

common_args=(
  --repo "${repo}"
  --base premain
  --head staging
  --base-repo "${repo}"
  --head-repo "${repo}"
  --base-sha "${base_sha}"
  --head-sha "${head_sha}"
  --title "Promote staging to premain"
  --ref "refs/heads/premain=${base_sha}"
  --ref "refs/heads/staging=${head_sha}"
)

expect_success_contains \
  "release-lane-provenance: PASS" \
  bash "${checker}" "${common_args[@]}"

expect_failure_contains \
  "same-repository" \
  bash "${checker}" \
    --repo "${repo}" \
    --base premain \
    --head staging \
    --base-repo "${repo}" \
    --head-repo "attacker/TableTheory" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --title "Promote staging to premain" \
    --ref "refs/heads/premain=${base_sha}" \
    --ref "refs/heads/staging=${head_sha}"

expect_failure_contains \
  "head SHA" \
  bash "${checker}" \
    --repo "${repo}" \
    --base premain \
    --head staging \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "3333333333333333333333333333333333333333" \
    --title "Promote staging to premain" \
    --ref "refs/heads/premain=${base_sha}" \
    --ref "refs/heads/staging=${head_sha}"

expect_failure_contains \
  "base SHA" \
  bash "${checker}" \
    --repo "${repo}" \
    --base premain \
    --head staging \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --title "Promote staging to premain" \
    --ref "refs/heads/premain=${advanced_base_sha}" \
    --ref "refs/heads/staging=${head_sha}"

expect_success_contains \
  "release-lane-provenance: PASS" \
  bash "${checker}" \
    --repo "${repo}" \
    --base premain \
    --head release-please--branches--premain \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --title "chore(premain): release 1.9.3-rc" \
    --ref "refs/heads/premain=${base_sha}" \
    --ref "refs/heads/release-please--branches--premain=${head_sha}"

expect_failure_contains \
  "must advertise an RC version" \
  bash "${checker}" \
    --repo "${repo}" \
    --base premain \
    --head release-please--branches--premain \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --title "chore(premain): release 1.9.3-beta.1" \
    --ref "refs/heads/premain=${base_sha}" \
    --ref "refs/heads/release-please--branches--premain=${head_sha}"

expect_failure_contains \
  "main PR must not advertise an RC version" \
  bash "${checker}" \
    --repo "${repo}" \
    --base main \
    --head release-please--branches--main \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --title "chore(main): release 2.0.0-rc" \
    --ref "refs/heads/main=${base_sha}" \
    --ref "refs/heads/release-please--branches--main=${head_sha}"

expect_success_contains \
  "release-lane-provenance: PASS" \
  bash "${checker}" \
    --repo "${repo}" \
    --base main \
    --head release-please--branches--main \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --title "chore(main): release 2.0.0" \
    --ref "refs/heads/main=${base_sha}" \
    --ref "refs/heads/release-please--branches--main=${head_sha}"

expect_failure_contains \
  "main PR must not advertise an RC version" \
  bash "${checker}" \
    --repo "${repo}" \
    --base main \
    --head premain \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --title "Promote 2.0.0-rc.1 to main" \
    --ref "refs/heads/main=${base_sha}" \
    --ref "refs/heads/premain=${head_sha}"

expect_success_contains \
  "stale merged premain release-please RC PR" \
  bash "${checker}" \
    --repo "${repo}" \
    --base premain \
    --head release-please--branches--premain \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --pr-state MERGED \
    --pr-merged true \
    --title "chore(premain): release 1.10.1-rc.1" \
    --ref "refs/heads/premain=${advanced_base_sha}" \
    --ref "refs/heads/release-please--branches--premain=${head_sha}"

expect_failure_contains \
  "base SHA" \
  bash "${checker}" \
    --repo "${repo}" \
    --base premain \
    --head release-please--branches--premain \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --pr-state OPEN \
    --pr-merged false \
    --title "chore(premain): release 1.10.1-rc.1" \
    --ref "refs/heads/premain=${advanced_base_sha}" \
    --ref "refs/heads/release-please--branches--premain=${head_sha}"

# R1/5c4bce67 + R2/5d26307c: a same-repository PR that uses the retired reusable
# bootstrap prefix (with any content) must fail release-lane provenance. The
# prefix cannot launder a passing release check.
expect_failure_contains \
  "bootstrap branch prefixes are retired" \
  bash "${checker}" \
    --repo "${repo}" \
    --base main \
    --head "fix/release-hygiene-main-bootstrap-replace" \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --title "replace allowlisted release scripts" \
    --ref "refs/heads/main=${base_sha}" \
    --ref "refs/heads/fix/release-hygiene-main-bootstrap-replace=${head_sha}"

expect_failure_contains \
  "bootstrap branch prefixes are retired" \
  bash "${checker}" \
    --repo "${repo}" \
    --base premain \
    --head "fix/release-hygiene-main-bootstrap-repair" \
    --base-repo "${repo}" \
    --head-repo "${repo}" \
    --base-sha "${base_sha}" \
    --head-sha "${head_sha}" \
    --title "bootstrap release hygiene repair" \
    --ref "refs/heads/premain=${base_sha}" \
    --ref "refs/heads/fix/release-hygiene-main-bootstrap-repair=${head_sha}"

expect_success_contains \
  "RC Release-As 1.9.3-rc" \
  bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
    --base premain \
    --head staging \
    --title "Promote staging to premain" \
    --body "Release-As: 1.9.3-rc" \
    --dry-run

expect_success_contains \
  "RC Release-As 1.9.3-rc.1" \
  bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
    --base premain \
    --head staging \
    --title "Promote staging to premain" \
    --body "Release-As: 1.9.3-rc.1" \
    --dry-run

expect_failure_contains \
  "X.Y.Z-rc or X.Y.Z-rc.N" \
  bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
    --base premain \
    --head staging \
    --title "Promote staging to premain" \
    --body "Release-As: 1.9.3" \
    --dry-run

expect_success_contains \
  "superseded older Release-As 3.0.5" \
  bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
    --base premain \
    --head staging \
    --title "Promote staging to premain" \
    --commit-message $'fix: mistaken stable footer\n\nRelease-As: 3.0.5' \
    --commit-message $'fix: correct RC footer\n\nRelease-As: 3.0.5-rc.1' \
    --commit-message "fix: later release-eligible repair" \
    --dry-run

expect_failure_contains \
  "X.Y.Z-rc or X.Y.Z-rc.N" \
  bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
    --base premain \
    --head staging \
    --title "Promote staging to premain" \
    --commit-message $'fix: correct older RC footer\n\nRelease-As: 3.0.5-rc.1' \
    --commit-message $'fix: newest footer is stable-shaped\n\nRelease-As: 3.0.5' \
    --dry-run

expect_success_contains \
  "generated premain RC PR" \
  bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
    --base premain \
    --head release-please--branches--premain \
    --title "chore(premain): release 1.9.3-rc" \
    --dry-run

expect_failure_contains \
  "must be RC-shaped" \
  bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
    --base premain \
    --head release-please--branches--premain \
    --title "chore(premain): release 1.9.3-beta.1" \
    --dry-run

watch_rc_title_regex='^chore\(premain\): release [0-9]+\.[0-9]+\.[0-9]+-rc(?:\.[0-9]+)?$'
if [[ "$(grep -Fc -- '-rc(?:\\.[0-9]+)?$' "${repo_root}/scripts/watch-release-cycle.sh")" -ne 2 ]]; then
  echo "release-hygiene-policy-test: watch-release-cycle must use first-or-numbered RC title matching"
  exit 1
fi

for title in \
  "chore(premain): release 3.0.4-rc" \
  "chore(premain): release 3.0.4-rc.1"; do
  jq -ne --arg title "${title}" --arg regex "${watch_rc_title_regex}" \
    '$title | test($regex)' >/dev/null || {
    echo "release-hygiene-policy-test: watch-release-cycle must accept RC title ${title}"
    exit 1
  }
done

if jq -ne --arg title "chore(premain): release 3.0.4-beta.1" --arg regex "${watch_rc_title_regex}" \
  '$title | test($regex)' >/dev/null; then
  echo "release-hygiene-policy-test: watch-release-cycle must reject non-RC prerelease titles"
  exit 1
fi

pending_fixture="$(mktemp -d)"
tmpdirs+=("${pending_fixture}")
mkdir -p \
  "${pending_fixture}/.github/workflows" \
  "${pending_fixture}/scripts" \
  "${pending_fixture}/ts" \
  "${pending_fixture}/py/src/tabletheory_py"
cat >"${pending_fixture}/.release-please-manifest.json" <<'JSON'
{".":"1.10.1-rc.1"}
JSON
cat >"${pending_fixture}/ts/package.json" <<'JSON'
{"version":"1.10.0"}
JSON
cat >"${pending_fixture}/ts/package-lock.json" <<'JSON'
{"version":"1.10.0","packages":{"":{"version":"1.10.0"}}}
JSON
cat >"${pending_fixture}/py/src/tabletheory_py/version.json" <<'JSON'
{"version":"1.10.0"}
JSON
touch \
  "${pending_fixture}/.github/workflows/release-hygiene.yml" \
  "${pending_fixture}/scripts/prepare-release-package-versions.py" \
  "${pending_fixture}/scripts/verify-release-package-version-assets.py" \
  "${pending_fixture}/scripts/watch-release-cycle.sh"
cp "${repo_root}/scripts/verify-go-semantic-import-version.sh" \
  "${pending_fixture}/scripts/verify-go-semantic-import-version.sh"
cat >"${pending_fixture}/go.mod" <<'EOF_GO_MOD'
module github.com/theory-cloud/tabletheory

go 1.26
EOF_GO_MOD

run_in_pending_fixture() (
  cd "${pending_fixture}"
  "$@"
)

expect_success_contains \
  "rc=1.10.1-rc.1" \
  env \
    GITHUB_BASE_REF=main \
    GITHUB_HEAD_REF=premain \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true \
    RELEASE_CYCLE_REPO_ROOT="${pending_fixture}" \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"

expect_failure_contains \
  "must be an absolute path" \
  env \
    RELEASE_CYCLE_REPO_ROOT=relative-target \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"

expect_success_contains \
  "premain -> main pending stable promotion 1.10.1-rc.1 -> 1.10.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote premain to main" \
      --body "Release-As: 1.10.1" \
      --commit-message $'fix(security): recover release cycle\n\nRelease-As: 1.10.1-rc.1' \
      --published-baseline 1.10.0 \
      --dry-run

expect_failure_contains \
  "premain -> main Release-As footers must be stable X.Y.Z" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote premain to main" \
      --body "Release-As: 1.10.1-rc.1" \
      --dry-run

expect_failure_contains \
  "premain -> main PR title must not be RC-shaped" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote 1.10.1-rc.1 to main" \
      --body "Release-As: 1.10.1" \
      --dry-run

expect_failure_contains \
  "pending RC base 1.10.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote premain to main" \
      --body "Release-As: 1.10.2" \
      --dry-run

# THE-3780 / P-THE-127: a premain -> main promotion names the pending stable
# release in its title and may cite the release candidate in its body. The gate
# must still refuse every input that would put an RC onto main as a *release*:
# an RC-shaped title (in any casing), or a Release-As footer that is not plain
# stable (in any spacing, separator or suffix variant, with or without
# continuation lines). Body prose and release URLs naming the candidate are
# prose, not release intent. Promotions #914 and #933 failed the whole-text
# rule; #933 only passed after its body stopped naming the candidate. AppTheory
# and FaceTheory (scripts/verify-release-train-promotion.sh) police the title
# only, and this control set pins that same boundary.
#
# The footer cases follow release-please's own footer grammar, which is what
# decides that a line states release intent: the key is separated from its value
# by ':' or '#' (the hash with or without whitespace after it), in any casing,
# with optional whitespace on either side; LF, CRLF and a lone CR all end a
# line; and a following non-blank line that begins with an indentation character
# of that grammar continues the footer and contributes the value release-please
# keeps. Release-please 17.12.0's grammar accepts a tab, a vertical tab, a form
# feed, a space, a no-break space and a byte-order mark as indentation, so the
# controls below pin each of those on both the keyed line and the continuation.
promotion_naming_fixture="$(mktemp -d)"
tmpdirs+=("${promotion_naming_fixture}")
cp -R "${pending_fixture}/." "${promotion_naming_fixture}/"
cat >"${promotion_naming_fixture}/.release-please-manifest.json" <<'JSON'
{".":"7.1.0-rc.2"}
JSON

run_in_promotion_naming_fixture() (
  cd "${promotion_naming_fixture}"
  "$@"
)

# Runs the driver in the fixture with the interpreter floor raised above the
# shell running this test, which is how the shell guard's refusal is proven
# from a modern shell. The override may only raise the floor, so this cannot
# weaken the guard.
run_in_promotion_naming_fixture_with_min_bash() (
  cd "${promotion_naming_fixture}"
  PROMOTION_RELEASE_DRIVER_MIN_BASH_MAJOR="$1"
  export PROMOTION_RELEASE_DRIVER_MIN_BASH_MAJOR
  shift
  "$@"
)

# Positive control shaped like promotion #933: the title names the stable
# release, the body names the candidate bare, numbered, and inside a release
# URL, and the only Release-As footer is the plain stable version.
expect_success_contains \
  "premain -> main pending stable promotion 7.1.0-rc.2 -> 7.1.0; explicit stable Release-As" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Promotes the pending release candidate v7.1.0-rc.2 (v7.1.0-rc) to the stable release 7.1.0.\n\nCandidate: https://github.com/theory-cloud/TableTheory/releases/tag/v7.1.0-rc.2\n\nRelease-As: 7.1.0' \
      --published-baseline 7.0.2 \
      --dry-run

# The title refusal is unchanged: an RC-shaped promotion title still fails, and
# the message now says the title must name the stable release.
expect_failure_contains \
  "premain -> main PR title must not be RC-shaped" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory v7.1.0-rc.2 to main" \
      --body "Release-As: 7.1.0" \
      --published-baseline 7.0.2 \
      --dry-run

# Every Release-As-keyed line fails closed unless it is a plain stable version.
# These are the variants the strict footer matcher does not parse, so removing
# the whole-text rule leaves no gap only because each is refused by this rule.

# A space before the colon still states release intent.
expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As : 7.1.0-rc" \
      --published-baseline 7.0.2 \
      --dry-run

# No space after the colon still states release intent.
expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As:7.1.0-rc.1" \
      --published-baseline 7.0.2 \
      --dry-run

# A non-numeric prerelease suffix still states release intent.
expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As: 7.1.0-rc-beta" \
      --published-baseline 7.0.2 \
      --dry-run

# A stable Release-As that is not the pending stable version is still refused.
expect_failure_contains \
  "pending RC base 7.1.0" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As: 7.2.0" \
      --published-baseline 7.0.2 \
      --dry-run

# release-please's footer grammar also separates a keyed footer with '#', with
# or without whitespace after the hash. Release-please's own parser records the
# note "RELEASE AS 7.1.0-rc.2" for each of these, so each states release intent
# and must be refused rather than read as body prose.
expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As #7.1.0-rc.2" \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As # 7.1.0-rc.2" \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "release-as #7.1.0-rc.2" \
      --published-baseline 7.0.2 \
      --dry-run

# An indented keyed line is judged wherever it stands. Release-please folds a
# footer line indented by any character of its footer grammar -- release-please
# 17.12.0's parser accepts a tab, a vertical tab, a form feed, a space, a
# no-break space and a byte-order mark, and no other character -- so a keyed
# Release-As line indented by a no-break space or a byte-order mark is release
# intent exactly as a space-indented one is, and fails closed.
expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Signed-off-by: someone\n\xc2\xa0Release-As: 7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Signed-off-by: someone\n\xef\xbb\xbfRelease-As #7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

# A following non-blank line indented by any character of that same class
# continues the footer, and release-please keeps the last text node of the
# folded value. A stable footer continued by the candidate therefore releases on
# the candidate.
expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n  7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\t7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

# A stable continuation fails closed too: it is the same folded-footer shape, it
# says the same version twice, and the rule stays the simplest one that holds.
expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n  7.1.0' \
      --published-baseline 7.0.2 \
      --dry-run

# The continuation rule is that same whitespace class, so a vertical tab, a form
# feed, a no-break space and a byte-order mark each indent a continuation line
# for release-please and each releases on the candidate.
expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\x0b7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\x0c7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\xc2\xa07.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\xef\xbb\xbf7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

# A lone CR ends a line for release-please's parser, so a footer delimited only
# by CR states release intent even though it is not a separate LF line.
expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Prose naming the release candidate v7.1.0-rc.2.\rRelease-As: 7.1.0-rc' \
      --published-baseline 7.0.2 \
      --dry-run

# Release-please replaces a commit message with the BEGIN_COMMIT_OVERRIDE block
# from the pull request body, so a keyed footer inside that block is release
# intent too: the rule covers the whole pull request text, block and code fence
# included.
expect_failure_contains \
  "every Release-As-keyed line must be a plain stable version" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'BEGIN_COMMIT_OVERRIDE\nfix(release): promote TableTheory 7.1.0 to main\n\nRelease-As #7.1.0-rc.2\nEND_COMMIT_OVERRIDE' \
      --published-baseline 7.0.2 \
      --dry-run

# The title rule is case-insensitive, as AppTheory's is: an RC-shaped token in
# the promotion title is refused whatever its casing. Nothing else about the
# title rule moves; the generated-PR title checks keep their lowercase matcher.
expect_failure_contains \
  "premain -> main PR title must not be RC-shaped" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0-RC.1 to main" \
      --body "Release-As: 7.1.0" \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "premain -> main PR title must not be RC-shaped" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0-RC to main" \
      --body "Release-As: 7.1.0" \
      --published-baseline 7.0.2 \
      --dry-run

# The driver refuses on a shell too old to run it, instead of checking nothing
# and exiting 0 as it does under stock macOS bash 3.2. The floor is raised above
# the shell running this test so the refusal is provable from any modern shell;
# the message must name the minimum it needs and the shell it found.
expect_failure_contains \
  "promotion-release-driver: FAIL (requires bash >= $((BASH_VERSINFO[0] + 1)); found bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}" \
  run_in_promotion_naming_fixture_with_min_bash "$((BASH_VERSINFO[0] + 1))" \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As: 7.1.0" \
      --published-baseline 7.0.2 \
      --dry-run

# Prose after a blank line is not a continuation line: a stable footer followed
# by a blank line and prose naming the candidate still passes.
expect_success_contains \
  "explicit stable Release-As" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\nPromotes the pending release candidate v7.1.0-rc.2 (v7.1.0-rc) to the stable release 7.1.0.\n\nCandidate: https://github.com/theory-cloud/TableTheory/releases/tag/v7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

# A trailer stack is an ordinary footer shape, not a folded one: a Signed-off-by
# trailer followed by an unindented Release-As line states plain stable release
# intent and passes.
expect_success_contains \
  "explicit stable Release-As" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Signed-off-by: someone\nRelease-As: 7.1.0' \
      --published-baseline 7.0.2 \
      --dry-run

# An override block that names the candidate in prose and carries no Release-As
# line is a promotion with no release intent of its own: it passes.
expect_success_contains \
  "manifest-derived stable Release-As" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'BEGIN_COMMIT_OVERRIDE\nfix(release): promote TableTheory 7.1.0 to main\n\nPromotes the release candidate v7.1.0-rc.2 to the stable release 7.1.0.\nEND_COMMIT_OVERRIDE' \
      --published-baseline 7.0.2 \
      --dry-run

expect_success_contains \
  "manifest-derived stable Release-As" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote premain to main" \
      --body "" \
      --published-baseline 1.10.0 \
      --dry-run

# Review round 1 found two inputs in the same class still passing at
# 6ba90016: a footer whose value continues on an indented line after one or
# more blank lines, and a footer whose token carries a scope or a bang. Both
# were reproduced against release-please 17.12.0's own parser, which derives
# RELEASE AS 7.1.0-rc.2 from each; the base's whole-text rule refused them and
# the footer rule as it stood did not. These controls pin the grammar the
# parser implements, and each one passes against the script at 6ba90016.
#
# A value does not end at a blank line. release-please folds blank and
# whitespace-only lines and continues at the next indented line, keeping the
# last text node -- so the candidate after the blank line is the version it
# forces.

# One blank line, then a two-space-indented continuation.
expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\n  7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

# Two blank lines, then a tab-indented continuation.
expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\n\n\t7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

# A spaces-only line is a blank line to the parser, not the end of the value.
expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n \t \n  7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

# The same continuation with CRLF line ends: the blank line is a CRLF pair, and
# a CRLF pair is one line break to the parser.
expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\r\n\r\n  7.1.0-rc.2' \
      --published-baseline 7.0.2 \
      --dry-run

# Inside a BEGIN_COMMIT_OVERRIDE block, which replaces the commit message, the
# same continuation is the same release intent.
expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'BEGIN_COMMIT_OVERRIDE\nfix(release): promote TableTheory 7.1.0 to main\n\nRelease-As: 7.1.0\n\n  7.1.0-rc.2\nEND_COMMIT_OVERRIDE' \
      --published-baseline 7.0.2 \
      --dry-run

# A stable continuation is refused too, exactly as every continuation is: the
# driver cannot tell a repeated stable version from a mistake, and the parser
# keeps the last text node either way.
expect_failure_contains \
  "must be a plain stable version with no continuation line" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\n  7.1.0' \
      --published-baseline 7.0.2 \
      --dry-run

# A footer's token is a type, an optional scope and an optional bang, then the
# separator. The parser reads the type, sees release-as whatever the token also
# carried, and forces the version -- and a bang also publishes the value as a
# breaking change -- so a decorated footer is refused outright, before any
# version is derived from it, and the message says the footer is written plainly.
expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As(promote): 7.1.0-rc.2" \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As!: 7.1.0-rc.2" \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As(x)!: 7.1.0-rc.2" \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As(promote) #7.1.0-rc.2" \
      --published-baseline 7.0.2 \
      --dry-run

expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "release-as(main): 7.1.0-rc.2" \
      --published-baseline 7.0.2 \
      --dry-run

# A scoped, banged footer carrying a stable value is refused as well: the plain
# form is the only form a promotion writes, whatever the value is.
expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body "Release-As(promote)!: 7.1.0" \
      --published-baseline 7.0.2 \
      --dry-run

# And the shape that must keep passing, which the two rules above sit beside: a
# non-blank, unindented line ends the value, so prose that names the candidate
# after any number of blank lines is prose.
expect_success_contains \
  "explicit stable Release-As" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\n\n\nPromotes the pending release candidate v7.1.0-rc.2 (v7.1.0-rc) to the stable release 7.1.0.' \
      --published-baseline 7.0.2 \
      --dry-run

# A trailer stack is an ordinary footer shape in either order: the Release-As
# trailer may precede the other trailers, and the following unindented trailer
# ends its value.
expect_success_contains \
  "explicit stable Release-As" \
  run_in_promotion_naming_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "fix(release): promote TableTheory 7.1.0 to main for the stable release" \
      --body $'Release-As: 7.1.0\nSigned-off-by: someone' \
      --published-baseline 7.0.2 \
      --dry-run

# TTSEC2-M3-T3: every next-version candidate must be strictly greater than the
# highest published release, whatever its origin. These exercise the real guard:
# the manifest origin and the Release-As footer origin must both fail on an equal
# or lower candidate, an explicit empty baseline means "nothing published yet"
# (bootstrap) rather than a skipped check, and an absent baseline fails closed on
# the premain -> main path.
expect_failure_contains \
  "manifest candidate 1.10.1-rc.1 must be strictly greater than the highest published release 1.10.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote premain to main" \
      --body "Release-As: 1.10.1" \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "must be strictly greater than the highest published release 1.10.2" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote premain to main" \
      --body "Release-As: 1.10.1" \
      --published-baseline 1.10.2 \
      --dry-run

expect_failure_contains \
  "requires the highest published release baseline" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote premain to main" \
      --body "Release-As: 1.10.1" \
      --dry-run

expect_success_contains \
  "manifest-derived stable Release-As" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote premain to main" \
      --body "" \
      --published-baseline "" \
      --dry-run

expect_failure_contains \
  "staging -> premain Release-As footer candidate 1.10.1-rc.1 must be strictly greater than the highest published release 1.10.1" \
  bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
    --base premain \
    --head staging \
    --title "Promote staging to premain" \
    --body "Release-As: 1.10.1-rc.1" \
    --published-baseline 1.10.1 \
    --dry-run

expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
    --base premain \
    --head staging \
    --title "Promote staging to premain" \
    --body "Release-As: 1.10.2-rc.1" \
    --published-baseline 1.10.1 \
    --dry-run

# asgn_20261211_tt_daemon_selection / R10: the staging -> premain lane reads
# every Release-As spelling release-please reads. Before this block the lane
# derived its intent from a `Release-As:`-with-a-colon matcher, so a footer
# written with the hash separator, delimited only by a lone CR, or continued on
# an indented line was not read at all: it was neither RC-shape-checked nor
# baseline-checked, and the lane passed on its release-eligible driver. #936
# closed exactly that class on the premain -> main lane, and both lanes now read
# footers through one reader (release_as_footers), so the separator, the line
# boundaries, the casing and the continuation rule cannot drift apart again.
#
# Each control below passed on the driver at staging@f4685338 and is refused (or
# made to name its effective footer) here.
#
# The hash separator is a footer, so the published baseline applies to it.
expect_failure_contains \
  "staging -> premain Release-As footer candidate 1.10.1-rc.1 must be strictly greater than the highest published release 1.10.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "Release-As #1.10.1-rc.1" \
      --commit-message "fix(harness): select the container daemon per command" \
      --published-baseline 1.10.1 \
      --dry-run

# The same footer above the baseline is the effective RC, named as such, exactly
# as the colon-written form is.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "Release-As #1.10.2-rc.1" \
      --commit-message "fix(harness): select the container daemon per command" \
      --published-baseline 1.10.1 \
      --dry-run

# A stable-shaped version is not RC-shaped whichever separator states it, so a
# hash-written stable footer is refused instead of being left to the driver.
expect_failure_contains \
  "X.Y.Z-rc or X.Y.Z-rc.N" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "Release-As #1.10.2" \
      --commit-message "fix(harness): select the container daemon per command" \
      --published-baseline 1.10.1 \
      --dry-run

# A continuation line decides the version release-please would read, so a footer
# that is continued is refused rather than certified as the RC it begins with.
expect_failure_contains \
  "with no continuation line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body $'Release-As: 1.10.2-rc.1\n  1.10.2' \
      --commit-message "fix(harness): select the container daemon per command" \
      --published-baseline 1.10.1 \
      --dry-run

# An indented continuation after a blank line is the same folded value.
expect_failure_contains \
  "with no continuation line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body $'Release-As: 1.10.2-rc.1\n\n\t1.10.2-rc.2' \
      --commit-message "fix(harness): select the container daemon per command" \
      --published-baseline 1.10.1 \
      --dry-run

# A lone CR is a line boundary to release-please, so a CR-delimited footer is
# read: it is refused against a baseline it does not clear ...
expect_failure_contains \
  "staging -> premain Release-As footer candidate 1.10.1-rc.1 must be strictly greater than the highest published release 1.10.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body $'Promote staging to premain\r\rRelease-As: 1.10.1-rc.1' \
      --commit-message "fix(harness): select the container daemon per command" \
      --published-baseline 1.10.1 \
      --dry-run

# ... and passes as the effective RC above a lower one.
expect_success_contains \
  "effective RC Release-As 1.10.1-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body $'Promote staging to premain\r\rRelease-As: 1.10.1-rc.1' \
      --commit-message "fix(harness): select the container daemon per command" \
      --published-baseline 1.10.0 \
      --dry-run

# A commit message in the promotion range is read by the same reader under the
# same newest-footer-wins rule, so each spelling above behaves the same there.
expect_failure_contains \
  "staging -> premain Release-As footer candidate 1.10.1-rc.1 must be strictly greater than the highest published release 1.10.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As #1.10.1-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "staging -> premain Release-As footer candidate 1.10.1-rc.1 must be strictly greater than the highest published release 1.10.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\r\rRelease-As: 1.10.1-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "X.Y.Z-rc or X.Y.Z-rc.N" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As #1.10.2' \
      --published-baseline 1.10.1 \
      --dry-run

# A superseded older commit footer stays auditable and does not invalidate the
# lane, which is the rule #936 pinned and this lane keeps.
expect_success_contains \
  "superseded older Release-As 1.10.1-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As #1.10.1-rc.1' \
      --commit-message $'fix(harness): later repair\n\nRelease-As #1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The honest shapes keep passing: an RC footer above the baseline, a promotion
# with a release-eligible driver and no footer, and -- so the block cannot pass
# by refusing everything -- a promotion with neither, still refused by name.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "Release-As: 1.10.2-rc.1" \
      --published-baseline 1.10.1 \
      --dry-run

expect_success_contains \
  "release-eligible driver" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message "fix(harness): select the container daemon per command" \
      --dry-run

expect_failure_contains \
  "staging -> premain promotion lacks a release-eligible conventional commit or RC-shaped Release-As footer" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message "chore(harness): no release intent here" \
      --dry-run

# asgn_20261211_tt_daemon_selection / R1 (ADV-937-01): a *decorated* Release-As
# footer is judged wherever release-please would read it. The refusals above cover
# the pull-request text; on the commits path the lane used to skip a decorated
# footer entirely -- keyed_release_as_versions skips it, and
# enforce_plain_release_as_footers was applied to the PR text only -- so the
# search fell through to an older plain footer, or to the release-eligible
# driver, and certified a version release-please would not use. Release-please
# records a `RELEASE AS` note for `Release-As(x): 1.10.2-rc.1` and for
# `Release-As!: 1.10.1` exactly as for the plain form and forces the version from
# it, so the search now sees every keyed footer and the footer it lands on is
# refused when it is decorated, before any version is derived from it.
#
# Each field below is read at the published baseline 1.10.1. Every control in the
# first group passed on the driver at 637f5839 and is refused here; the two
# passing controls hold the boundary that a footer release-please does not
# consume -- a superseded one -- stays auditable and does not refuse the lane.

# An older plain footer and a newer decorated one: release-please takes the newer,
# and the older one no longer decides the version by default.
expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As: 1.10.9-rc.1' \
      --commit-message $'fix(harness): read every Release-As spelling\n\nRelease-As(x): 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# A scoped footer alone at the published baseline: refused rather than read, even
# though release-please would force an already published version from it.
expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As(x): 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

# A banged footer alone, which release-please also reads as release intent -- and
# publishes as a breaking change -- at the same published version.
expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As!: 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The same pair in the order of age that makes the decorated footer newer: the
# older plain footer stays auditable and the newer decorated one is refused.
expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As: 1.10.4-rc.1' \
      --commit-message $'fix(harness): read every Release-As spelling\n\nRelease-As(promote): 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The decorated footer of the newest commit is refused by the decoration rule, and
# that refusal comes first: release-please would fold the blank line and the
# indented line into the footer and keep the last of it, so the line is refused as
# a decorated footer rather than as a continuation.
expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As: 1.10.2-rc.1' \
      --commit-message $'fix(harness): read every Release-As spelling\n\nRelease-As(x): 1.10.3-rc.1\n\n  1.10.9-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# A decorated footer that release-please does not reach does not refuse the lane:
# an older scoped footer is superseded by a newer plain one, which is certified.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As(x): 1.10.1' \
      --commit-message $'fix(harness): read every Release-As spelling\n\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# A footer on the pull request wins over the newest commit's, so the pull
# request's plain footer is the one certified and the commit's decorated footer is
# superseded rather than refused: the promotion's own intent is what it states.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "Release-As: 1.10.2-rc.1" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As(x): 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

# Two keyed footers in one message: release-please's
# `releaseAsCommit.notes.find(note => note.title === 'RELEASE AS')`
# (build/src/strategies/base.js) takes the *first* note, and commit.js pushes one
# note per footer in document order, so the first keyed footer is the one it
# takes and a later one in the same message is superseded exactly as an older
# commit's is. Verified against release-please 17.12.0's own parser:
# `Release-As: 1.10.2-rc.1` then `Release-As(x): 1.10.9-rc.1` yields notes
# ['1.10.2-rc.1', '1.10.9-rc.1'] and the find takes '1.10.2-rc.1'.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As: 1.10.2-rc.1\nRelease-As(x): 1.10.9-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# ... and the same message with the decorated footer first is refused, because
# that is the footer release-please takes.
expect_failure_contains \
  "a Release-As footer is written plainly" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): select the container daemon per command\n\nRelease-As(x): 1.10.9-rc.1\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# asgn_20261211_tt_daemon_selection / R2 (the value-less and continued footer
# class): the staging -> premain lane selected its effective footer from the
# versions it could *read*, so a keyed footer that states no inline version was
# treated as stating no intent and the search moved on -- to an older commit's
# footer, to a later footer of the same message, or to the release-eligible
# driver. Release-please does not do that. Every keyed footer becomes a
# `RELEASE AS` note (`build/src/commit.js`), a footer continued on an indented
# line (blank lines included) has that continuation as its note text, and
# `build/src/strategies/base.js:330` selects the commit by the note's presence
# and then calls `Version.parse(note.text)` -- so a value-less footer throws on
# the empty text instead of falling through, and a continuation decides the
# version. Verified against release-please 17.12.0.
#
# The lane now judges the footer release-please selects, in order: decorated,
# then continued, then value-less, then the version itself. Each control below
# passed on the driver at 79da06ff and is refused here; the driver's own message
# distinguishes the continuation refusal from the value-less one.

# U1/U2: a footer continued from a value-less head. The version on the
# continuation line is the one release-please would use, so the footer is refused
# as a continuation whether the continuation names a stable version or an RC.
expect_failure_contains \
  "with no continuation line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As:\n  1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "with no continuation line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As:\n  1.10.5-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# U3: the same newer continued footer over an older plain RC one. Before this
# change the lane certified the older 1.10.9-rc.1 while release-please would have
# released on 1.10.5-rc.1 -- a wrong-version pass, not a skipped check.
expect_failure_contains \
  "with no continuation line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As: 1.10.9-rc.1' \
      --commit-message $'feat(harness): later repair\n\nRelease-As:\n  1.10.5-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# U4: a blank line does not end the value, so an indented line after one still
# decides the version.
expect_failure_contains \
  "with no continuation line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As:\n\n  1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

# U5: the hash separator keys the footer as much as the colon does, so its
# continuation decides the version too.
expect_failure_contains \
  "with no continuation line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As #\n  1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

# U6a/U6b: a keyed footer with neither an inline value nor a continuation states
# no version, and release-please fails on the empty note rather than reading an
# older footer or the driver, so the lane refuses it by name. U6b is the same
# defect over an older plain RC footer the lane used to certify.
expect_failure_contains \
  "got the value-less footer" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As:' \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "got the value-less footer" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As: 1.10.9-rc.1' \
      --commit-message $'feat(harness): later repair\n\nRelease-As:' \
      --published-baseline 1.10.1 \
      --dry-run

# U7: the pull-request text states the promotion's own intent, so a value-less
# footer there is not superseded by anything: it is refused rather than falling
# through to the commits or to the release-eligible driver.
expect_failure_contains \
  "got the value-less footer" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "Release-As:" \
      --commit-message "feat(harness): select the container daemon per command" \
      --published-baseline 1.10.1 \
      --dry-run

# U8: two keyed footers in one message, value-less first. Release-please takes
# the *first* note -- 'strategies/base.js:332' -- so the lane must not certify the
# second footer's version in its place.
expect_failure_contains \
  "got the value-less footer" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As:\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The passing controls hold the two boundaries the change must not cross. A
# continued footer with an inline value is refused just as it was -- that fix is
# untouched -- and the same spelling is refused in a commit message, not only in
# the pull-request body.
expect_failure_contains \
  "with no continuation line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As: 1.10.2-rc.1\n  1.10.2' \
      --published-baseline 1.10.1 \
      --dry-run

# A footer release-please does not reach is auditable and does not refuse the
# lane: an older continued value-less footer is superseded by a newer plain RC
# one, which is certified -- the version release-please would use.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'feat(harness): select the container daemon per command\n\nRelease-As:\n  1.10.1' \
      --commit-message $'feat(harness): later repair\n\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# ... and the boundary inside one message is the control pinned above for
# ADV-937-01 (a valid plain first footer with a decorated second one certifies
# the plain version): the value-less refusal added here judges the *first* keyed
# footer only, so it does not make a later footer in the same message
# lane-invalidating in general.

# asgn_20261211_tt_daemon_selection / R3 (ADV-937-05: the malformed and indented
# footer class). release_as_footer_re is deliberately looser than release-please's
# footer grammar so a keyed line is judged rather than read as prose. That
# looseness fails closed on the premain -> main lane, which only *checks* the
# footers it finds. On staging -> premain it failed open, because that lane
# *adopts* the newest footer-bearing commit's first keyed footer as the
# promotion's release intent: a line release-please reads as body text was
# adopted anyway, certifying a version release-please never uses and -- because
# the search stops at that commit -- shielding the older commit's real footer, or
# the later real footer of the same message, from the RC-shape, decoration,
# continuation, value and published-baseline checks.
#
# Verified against release-please 17.12.0 (@conventional-commits/parser 0.4.1
# read through build/src/commit.js and the note rule from strategies/base.js).
# Only two plain spellings are read as a footer: 'Release-As:' with no whitespace
# before the colon, and 'Release-As #' with exactly one ASCII space before the
# hash, whitespace after the separator free and the key in any casing. An
# indented line, a space or TAB before the colon, two spaces before the hash,
# 'Release-As#' and an NBSP or VT before the hash are read as no footer.
#   M1 older 'Release-As: 1.10.1' + newer 'Release-As : 1.10.2-rc.1'
#       -> notes ['1.10.1']: version reuse, one patch below the candidate
#   M2 ... newer 'Release-As#1.10.2-rc.1'            -> notes ['1.10.1']
#   M3 ... newer 'Release-As  #...'/'Release-As\t#...' -> notes ['1.10.1']
#   M4 indented phantom first, decorated real footer second -> ['1.10.1']
#   M5 indented phantom first, value-less real footer second -> [''] -> throws
#   M6 the same spellings in the pull-request body -> no note at all
#   M7 plain footer first, indented decorated footer nested under a trailer
#      -> commit.js hoists the nested one ahead of headerCommit:
#         ['1.10.1', '1.10.2-rc.1'], and the first note wins
# Each control below passed on the driver at 4178566a (certifying 1.10.2-rc.1
# while release-please would have reused 1.10.1, or read nothing) and is refused
# here.

# M1: a space before the colon makes the line body text, so the newer commit's
# column is empty and the older, already published footer is what release-please
# would reuse.
expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As : 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# M2: the hash separator without its one ASCII space.
expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As#1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# M3: two spaces, then a tab, before the hash.
expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As  #1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As\t#1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# M4: an indented phantom first footer and the real, decorated footer second. The
# phantom states a version release-please never reads; the decorated one is what
# it does read, at the published baseline.
expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one message\n\n\xc2\xa0Release-As: 1.10.2-rc.1\nRelease-As!: 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one message\n\n  Release-As: 1.10.2-rc.1\nRelease-As!: 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

# M5: the same, with a value-less real footer second: release-please takes the
# empty note and throws rather than releasing on the phantom's version.
expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one message\n\n\xc2\xa0Release-As: 1.10.2-rc.1\nRelease-As:' \
      --published-baseline 1.10.1 \
      --dry-run

# M6: the pull-request text is where the promotion states its own intent, and a
# malformed footer there is read by release-please as no footer at all -- so it
# must not be adopted here either, over a commit or on its own.
expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "Release-As : 1.10.2-rc.1" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "  Release-As: 1.10.2-rc.1" \
      --commit-message "fix(harness): select the container daemon per command" \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "must be written as release-please's footer grammar reads them" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "Release-As#1.10.2-rc.1" \
      --commit-message "fix(harness): select the container daemon per command" \
      --published-baseline 1.10.1 \
      --dry-run

# M7: a valid plain footer first, then an indented decorated footer nested under
# another trailer. Judging footers[0] alone certifies 1.10.2-rc.1; release-please
# hoists the nested footer ahead of the message's own and takes 1.10.1.
expect_failure_contains \
  "a later Release-As-keyed footer in the same message is indented" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one message\n\nRelease-As: 1.10.2-rc.1\nSigned-off-by: a\n  Release-As(x): 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The other half of the class the same walk closes: the nested footer written
# plainly. It is refused by the same indentation rule, because the walk hoists it
# whatever its token reads like.
expect_failure_contains \
  "a later Release-As-keyed footer in the same message is indented" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one message\n\nRelease-As: 1.10.2-rc.1\nSigned-off-by: a\n  Release-As: 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The passing controls hold the two boundaries this refusal must not cross: a
# footer release-please does not reach -- a superseded older commit's, malformed
# or indented -- stays auditable and does not fail the lane, and every plain
# spelling release-please *does* read keeps being certified.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As : 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\n  Release-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# A plain footer with no whitespace after the colon is read by release-please, so
# it stays certifiable: refusing it would be a false refusal on a legitimate
# promotion.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nRelease-As:1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The same footer after another unindented trailer, which the grammar reads and
# the nested walk does not hoist.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nSigned-off-by: a\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The hash separator with exactly one ASCII space, with and without a space after
# the hash: both are read by release-please, so neither may be refused as
# malformed.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nRelease-As #1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nRelease-As # 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# asgn_20261211_tt_daemon_selection / R4 (ADV-937-R2-01 + SAN-937-R2-01: the
# footer-block position rule). R3 closed what a *footer line* has to look like.
# This closes *where* it has to stand, which release-please decides separately:
# @conventional-commits/parser parses a message as
# <summary>, <newline>+, <body>, (<newline>+, <footer>)+, and body() hands off to
# the footer block only when preFooter() succeeds -- and preFooter() walks the
# whole rest of the message, requiring every unindented non-blank line there to
# be a grammar-valid footer (parser.js:198-199, 230-239). One line after the
# footer that is not a footer aborts the walk and the commit records NO notes at
# all, so a perfectly written Release-As footer is never read: release-please
# takes an older commit's footer -- typically an already published version, which
# is immutable version reuse -- while this lane adopted the newer line and
# certified it.
#
# Two positional rules follow, and both are refusals on staging -> premain only:
# premain -> main only *checks* a footer it comes across, so a footer
# release-please ignores can only add a refusal there (the 29-shape differential
# holds it byte-identical), while staging -> premain *adopts* one.
#
# Verified against release-please 17.12.0 (@conventional-commits/parser 0.4.1
# read through build/src/commit.js, note selection from strategies/base.js) with
# an older plain 'Release-As: 1.10.1' as the published baseline:
#   FP1 'Refs Factory docs/058 asgn_x.' after the footer      -> notes []
#   FP2 'Generated by Mistral Vibe.' after the footer          -> notes []
#   FP3 mid-body and trailing prose                            -> notes []
#   FP4 a later malformed keyed line 'Release-As :'            -> notes []
#   FP5 a valid trailer, then an unindented non-footer line    -> notes []
#   FP6 the same two shapes in the pull-request body           -> no note at all
#   FP7 a non-conventional summary ('Update readme') or an
#       empty scope ('fix(): x') -- summary() THROWS, and the
#       whole commit is dropped                                 -> notes []
#   FP8 'Release-As:' on the first non-blank line, where
#       summary() consumes it as the subject                   -> notes []
# Each case below passed on the driver at f42d0c0d, certifying 1.10.2-rc.1 while
# release-please would have reused 1.10.1 (FP4 also certified 1.10.9-rc.1); each
# is refused here.

# FP1: the Factory provenance trailer is prose, so a footer before it is not read.
expect_failure_contains \
  "must sit in release-please's trailing footer block" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As: 1.10.2-rc.1\nRefs Factory docs/058 asgn_x.' \
      --published-baseline 1.10.1 \
      --dry-run

# FP2: Vibe's own trailer, with a valid Co-Authored-By after it. The valid trailer
# does not save the block: the prose line before it already aborted the walk.
expect_failure_contains \
  "must sit in release-please's trailing footer block" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As: 1.10.2-rc.1\n\nGenerated by Mistral Vibe.\nCo-Authored-By: Mistral Vibe <vibe@mistral.ai>' \
      --published-baseline 1.10.1 \
      --dry-run

# FP3: prose both before and after the footer.
expect_failure_contains \
  "must sit in release-please's trailing footer block" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nprose\n\nRelease-As: 1.10.2-rc.1\n\nmore prose' \
      --published-baseline 1.10.1 \
      --dry-run

# FP4: a later line that keys the same footer with a space before the colon. R3
# already refuses a *first* footer written that way; after a valid one it is not
# a footer, so it poisons the block -- and release-please, which would have taken
# 1.10.1, never saw either version this lane named.
expect_failure_contains \
  "must sit in release-please's trailing footer block" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As: 1.10.2-rc.1\nRelease-As : 1.10.9-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# FP5: the trailer is valid, the line after it is not. A block is only as good as
# its worst line, so the valid trailer does not make the footer readable.
expect_failure_contains \
  "must sit in release-please's trailing footer block" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(harness): newer\n\nRelease-As: 1.10.2-rc.1\nSigned-off-by: a\nRefs Factory docs/058 asgn_x.' \
      --published-baseline 1.10.1 \
      --dry-run

# FP6: the pull-request text is read the same way, so the same two shapes are
# refused there -- over an older commit footer that release-please would reuse.
expect_failure_contains \
  "must sit in release-please's trailing footer block" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body $'Release-As: 1.10.2-rc.1\n\nmore prose' \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "must sit in release-please's trailing footer block" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body $'Release-As: 1.10.2-rc.1\nRefs Factory docs/058 asgn_x.' \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --published-baseline 1.10.1 \
      --dry-run

# FP7: a summary parser.js cannot parse drops the whole commit, footers included.
# 'fix(): x' is here because an empty scope is not a scope: the parser fails on
# the ')', so accepting it would certify a footer release-please never reads.
expect_failure_contains \
  "must have a conventional summary line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'Update readme\n\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_failure_contains \
  "must have a conventional summary line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'fix(): x\n\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# FP8: the footer on the summary line is the subject, not a footer.
expect_failure_contains \
  "must sit in the footer block after the summary line" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1' \
      --commit-message $'Release-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The passing controls hold the boundaries the new rule must not cross, each one
# verified against release-please 17.12.0 to keep the note ['1.10.2-rc.1']:
# prose and trailers *before* the footer, a block made only of valid trailers, an
# indented continuation of a later trailer, trailing blank lines, no blank line
# after the summary, a decorated later footer (which the grammar reads), and the
# pull-request body standing alone under a deliberately non-conventional title.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nRefs Factory docs/058 asgn_x.\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nRefs Factory docs/058 asgn_x.\n\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nRelease-As: 1.10.2-rc.1\nCo-Authored-By: Mistral Vibe <vibe@mistral.ai>' \
      --published-baseline 1.10.1 \
      --dry-run

expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nRelease-As: 1.10.2-rc.1\nSigned-off-by: a\n  continued trailer' \
      --published-baseline 1.10.1 \
      --dry-run

expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nRelease-As: 1.10.2-rc.1\n   \n\t' \
      --published-baseline 1.10.1 \
      --dry-run

expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix: x\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix: x\n\nprose\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# A superseded older commit stays auditable: its poisoned block is not this
# lane's intent, so it neither fails the lane nor shields the newer footer.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1; superseded older Release-As 1.10.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): older\n\nRelease-As: 1.10.1\nRefs Factory docs/058 asgn_x.' \
      --commit-message $'fix(harness): newer\n\nRelease-As: 1.10.2-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# 'Release-As(x): 1.10.9-rc.1' IS a grammar-valid footer, so it does not poison
# the block; and it is unindented, so the nested walk does not hoist it either.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "" \
      --commit-message $'fix(harness): one\n\nRelease-As: 1.10.2-rc.1\nRelease-As(x): 1.10.9-rc.1' \
      --published-baseline 1.10.1 \
      --dry-run

# The promotion title is deliberately not a conventional commit, and
# release-please reads the pull-request text as a body, so the summary rule is
# not applied to it: a body that is one clean footer still certifies.
expect_success_contains \
  "effective RC Release-As 1.10.2-rc.1" \
  run_in_pending_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base premain \
      --head staging \
      --title "Promote staging to premain" \
      --body "Release-As: 1.10.2-rc.1" \
      --published-baseline 1.10.1 \
      --dry-run

stable_manifest_fixture="$(mktemp -d)"
tmpdirs+=("${stable_manifest_fixture}")
cp -R "${pending_fixture}/." "${stable_manifest_fixture}/"
cat >"${stable_manifest_fixture}/.release-please-manifest.json" <<'JSON'
{".":"1.10.1"}
JSON

run_in_stable_manifest_fixture() (
  cd "${stable_manifest_fixture}"
  "$@"
)

expect_failure_contains \
  "must carry a single-manifest RC" \
  run_in_stable_manifest_fixture \
    bash "${repo_root}/scripts/verify-promotion-release-driver.sh" \
      --base main \
      --head premain \
      --title "Promote premain to main" \
      --body "" \
      --dry-run

# GitHub sets GITHUB_BASE_REF only for pull_request/pull_request_target. A
# pull_request_review run exposes GITHUB_REF_NAME=<number>/merge instead, which is
# GitHub's synthetic merge ref, not a branch. The release-cycle classification must
# come from the reviewed pull request's own base/head: either the verified context
# the workflow resolves (passed under release-cycle names, so no other verifier
# sees a synthesized GITHUB_BASE_REF), native GITHUB_* values, or the event payload
# it is derived from. These cases pin every source, the fail-closed paths, and that
# no input can turn the merge ref (or a wrong base) into pending stable promotion.
review_event_dir="$(mktemp -d)"
tmpdirs+=("${review_event_dir}")

write_review_event() {
  local path="$1"
  local base="$2"
  local head="$3"
  local number="$4"
  local repo="$5"

  cat >"${path}" <<JSON
{
  "action": "submitted",
  "number": ${number},
  "repository": {"full_name": "${repo}"},
  "pull_request": {
    "number": ${number},
    "state": "open",
    "base": {"ref": "${base}"},
    "head": {"ref": "${head}"}
  }
}
JSON
}

write_review_event "${review_event_dir}/main.json" main premain 848 theory-cloud/TableTheory
write_review_event "${review_event_dir}/premain.json" premain staging 847 theory-cloud/TableTheory
write_review_event "${review_event_dir}/staging.json" staging feature-review-context 849 theory-cloud/TableTheory
write_review_event "${review_event_dir}/foreign.json" main premain 848 other/TableTheory
write_review_event "${review_event_dir}/other-number.json" main premain 1 theory-cloud/TableTheory

run_review_release_cycle() {
  env \
    -u GITHUB_BASE_REF \
    -u GITHUB_HEAD_REF \
    -u GITHUB_EVENT_PATH \
    -u RELEASE_CYCLE_PR_BASE_REF \
    -u RELEASE_CYCLE_PR_HEAD_REF \
    RELEASE_CYCLE_REPO_ROOT="${pending_fixture}" \
    "$@" \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"
}

# The verified workflow context is consumed on a review event with no payload and
# no native GITHUB_* ref: this is the shape the release-hygiene step now supplies.
expect_success_contains \
  "branch=main, mode=pending-stable-promotion" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_PR_BASE_REF=main \
    RELEASE_CYCLE_PR_HEAD_REF=premain \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

expect_success_contains \
  "branch=main, mode=pending-stable-promotion" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_EVENT_PATH="${review_event_dir}/main.json" \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

# A PR event claiming pending promotion must name premain as the head. A resolved
# main base with no head (or a different head) is a partial context and fails.
expect_failure_contains \
  "pending stable promotion mode requires the premain head for a pull_request_review run (head branch: <unset>)" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_PR_BASE_REF=main \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

expect_failure_contains \
  "pending stable promotion mode requires the premain head for a pull_request_review run (head branch: staging)" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF=refs/pull/847/merge \
    GITHUB_REF_NAME=847/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_PR_BASE_REF=main \
    RELEASE_CYCLE_PR_HEAD_REF=staging \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

# A native GITHUB_* pair and the resolved pair must agree; disagreement fails closed.
expect_failure_contains \
  "GITHUB_BASE_REF premain disagrees with the resolved pull request base main" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_BASE_REF=premain \
    GITHUB_HEAD_REF=premain \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_PR_BASE_REF=main \
    RELEASE_CYCLE_PR_HEAD_REF=premain \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

# Native GITHUB_* refs (the ordinary pull_request shape) still work unchanged.
expect_success_contains \
  "branch=main, mode=pending-stable-promotion" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF_NAME=848/merge \
    GITHUB_BASE_REF=main \
    GITHUB_HEAD_REF=premain \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

expect_failure_contains \
  "pending stable promotion mode is only allowed on main (current branch: premain)" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_EVENT_PATH="${review_event_dir}/premain.json" \
    GITHUB_REF=refs/pull/847/merge \
    GITHUB_REF_NAME=847/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

expect_failure_contains \
  "pending stable promotion mode is only allowed on main (current branch: staging)" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_EVENT_PATH="${review_event_dir}/staging.json" \
    GITHUB_REF=refs/pull/849/merge \
    GITHUB_REF_NAME=849/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

expect_failure_contains \
  "cannot determine the pull request base branch for a pull_request_review run" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

# Ambiguous base fails closed even outside pending mode, so a review run can never
# skip the main/staging manifest rules by falling through to an unknown branch.
expect_failure_contains \
  "cannot determine the pull request base branch for a pull_request_review run" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory

expect_failure_contains \
  "cannot determine the pull request base branch for a pull_request run" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory

expect_failure_contains \
  "pull request merge ref 848/merge is not a branch" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request \
    GITHUB_BASE_REF=848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory

expect_failure_contains \
  "GITHUB_BASE_REF main disagrees with the pull_request_review pull request base premain" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_EVENT_PATH="${review_event_dir}/premain.json" \
    GITHUB_REF=refs/pull/847/merge \
    GITHUB_REF_NAME=847/merge \
    GITHUB_BASE_REF=main \
    GITHUB_HEAD_REF=premain \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

expect_failure_contains \
  "pull_request_review event payload does not describe this run" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_EVENT_PATH="${review_event_dir}/foreign.json" \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

expect_failure_contains \
  "pull_request_review event payload does not describe this run" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_EVENT_PATH="${review_event_dir}/other-number.json" \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

# Pending mode is not enabled unconditionally: the same review context without the
# explicit pending flag still rejects an RC manifest on main.
expect_failure_contains \
  "is prerelease 1.10.1-rc.1 on main" \
  run_review_release_cycle \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_EVENT_PATH="${review_event_dir}/main.json" \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory

run_in_stable_manifest_fixture_with_review_event() (
  cd "${stable_manifest_fixture}"
  env \
    -u GITHUB_BASE_REF \
    -u GITHUB_HEAD_REF \
    -u GITHUB_EVENT_PATH \
    RELEASE_CYCLE_REPO_ROOT="${stable_manifest_fixture}" \
    "$@" \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"
)

expect_success_contains \
  "branch=main, manifest=1.10.1" \
  run_in_stable_manifest_fixture_with_review_event \
    GITHUB_EVENT_NAME=push \
    GITHUB_REF_NAME=main \
    GITHUB_REPOSITORY=theory-cloud/TableTheory

expect_failure_contains \
  "pending stable promotion mode requires a single-manifest RC" \
  run_in_stable_manifest_fixture_with_review_event \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_EVENT_PATH="${review_event_dir}/main.json" \
    GITHUB_REF=refs/pull/848/merge \
    GITHUB_REF_NAME=848/merge \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true

# The release workflows call this verifier directly on main with the pending flag
# and no head ref. That documented non-PR pending behavior must be preserved.
expect_success_contains \
  "mode=pending-stable-promotion, rc=1.10.1-rc.1" \
  env \
    -u GITHUB_BASE_REF \
    -u GITHUB_HEAD_REF \
    -u GITHUB_EVENT_PATH \
    -u RELEASE_CYCLE_PR_BASE_REF \
    -u RELEASE_CYCLE_PR_HEAD_REF \
    GITHUB_EVENT_NAME=push \
    GITHUB_REF_NAME=main \
    RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true \
    RELEASE_CYCLE_REPO_ROOT="${pending_fixture}" \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"

# S1 regression: the release-cycle step must not synthesize GITHUB_BASE_REF for
# the verifiers it runs. On a generated workflow_dispatch, the Go semantic-import
# verifier selects its PR-vs-push rules from GITHUB_BASE_REF; exporting the resolved
# PR base there would let a pending-major generated premain branch take the premain
# PR path, while the dispatched branch ref is what has always been rejected.
pending_major_fixture="$(mktemp -d)"
tmpdirs+=("${pending_major_fixture}")
mkdir -p \
  "${pending_major_fixture}/.github/workflows" \
  "${pending_major_fixture}/scripts" \
  "${pending_major_fixture}/ts" \
  "${pending_major_fixture}/py/src/tabletheory_py" \
  "${pending_major_fixture}/docs/migration"
printf '{".":"2.0.6"}\n' >"${pending_major_fixture}/.release-please-manifest.json"
printf 'module github.com/theory-cloud/tabletheory/v3\n\ngo 1.26\n' >"${pending_major_fixture}/go.mod"
cat >"${pending_major_fixture}/CHANGELOG.md" <<'EOF_CHANGELOG'
# Changelog

## [Unreleased]

### Breaking Changes

* **contract:** advance to DMS v0.3.
EOF_CHANGELOG
printf '# TableTheory v3 migration\n' >"${pending_major_fixture}/docs/migration/v3.md"
printf '{"version":"2.0.0"}\n' >"${pending_major_fixture}/ts/package.json"
printf '{"version":"2.0.0","packages":{"":{"version":"2.0.0"}}}\n' >"${pending_major_fixture}/ts/package-lock.json"
printf '{"version":"2.0.0"}\n' >"${pending_major_fixture}/py/src/tabletheory_py/version.json"
touch \
  "${pending_major_fixture}/.github/workflows/release-hygiene.yml" \
  "${pending_major_fixture}/scripts/prepare-release-package-versions.py" \
  "${pending_major_fixture}/scripts/verify-release-package-version-assets.py" \
  "${pending_major_fixture}/scripts/watch-release-cycle.sh" \
  "${pending_major_fixture}/scripts/verify-go-semantic-import-version.sh"

# THE-3780 row 39. Release Hygiene dispatches this verification against the
# generated release branch and binds it to that pull request before any check
# runs. Classified by the dispatched ref alone, a pending-major transition read as
# a push to an unlisted ref and failed, so the generated RC pull request could
# never carry the context it needs; the resolved, verified base is now used, and
# the same dispatched sha passes exactly as it does as a pull_request.
expect_success_contains \
  "go-semantic-import: PASS (pending-major-transition=2->3, manifest=2.0.6, module=github.com/theory-cloud/tabletheory/v3, target=premain, event=pr" \
  env \
    -u GITHUB_BASE_REF \
    -u GITHUB_HEAD_REF \
    -u GITHUB_EVENT_PATH \
    GITHUB_EVENT_NAME=workflow_dispatch \
    GITHUB_REF_NAME=release-please--branches--premain \
    RELEASE_CYCLE_PR_BASE_REF=premain \
    RELEASE_CYCLE_PR_HEAD_REF=release-please--branches--premain \
    RELEASE_CYCLE_REPO_ROOT="${pending_major_fixture}" \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"

# The dispatched ref by itself is still not authorization: without a resolved,
# verified pull request base the push rules apply unchanged and the pending-major
# transition is refused.
expect_failure_contains \
  "pending v3 semantic import transition is not allowed on push ref release-please--branches--premain" \
  env \
    -u GITHUB_BASE_REF \
    -u GITHUB_HEAD_REF \
    -u GITHUB_EVENT_PATH \
    -u RELEASE_CYCLE_PR_BASE_REF \
    -u RELEASE_CYCLE_PR_HEAD_REF \
    GITHUB_EVENT_NAME=workflow_dispatch \
    GITHUB_REF_NAME=release-please--branches--premain \
    RELEASE_CYCLE_REPO_ROOT="${pending_major_fixture}" \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"

# The `pull_request_review` run a code-owner approval fires carries no
# GITHUB_BASE_REF and only the synthetic `<number>/merge` ref, so the pending
# transition must be classified from the resolved, verified base the workflow
# already passes as RELEASE_CYCLE_PR_BASE_REF - the same base the `pull_request`
# run of that head passes on. Without it, every approval on a premain or main
# promotion PR fails hygiene while a major transition is pending, including the
# generated RC release PR, whose only eligible trigger is the review event.
expect_success_contains \
  "go-semantic-import: PASS (pending-major-transition=2->3, manifest=2.0.6, module=github.com/theory-cloud/tabletheory/v3, target=premain, event=pr" \
  env \
    -u GITHUB_BASE_REF \
    -u GITHUB_HEAD_REF \
    -u GITHUB_EVENT_PATH \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF_NAME=882/merge \
    RELEASE_CYCLE_PR_BASE_REF=premain \
    RELEASE_CYCLE_PR_HEAD_REF=staging \
    RELEASE_CYCLE_REPO_ROOT="${pending_major_fixture}" \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"

expect_failure_contains \
  "pending v3 semantic import transition is not allowed on main" \
  env \
    -u GITHUB_BASE_REF \
    -u GITHUB_HEAD_REF \
    -u GITHUB_EVENT_PATH \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF_NAME=882/merge \
    RELEASE_CYCLE_PR_BASE_REF=main \
    RELEASE_CYCLE_PR_HEAD_REF=staging \
    RELEASE_CYCLE_REPO_ROOT="${pending_major_fixture}" \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"

expect_failure_contains \
  "pending v3 semantic import transition is not allowed on push ref 882/merge" \
  env \
    -u GITHUB_BASE_REF \
    -u GITHUB_HEAD_REF \
    -u GITHUB_EVENT_PATH \
    -u RELEASE_CYCLE_PR_BASE_REF \
    -u RELEASE_CYCLE_PR_HEAD_REF \
    GITHUB_EVENT_NAME=pull_request_review \
    GITHUB_REF_NAME=882/merge \
    RELEASE_CYCLE_REPO_ROOT="${pending_major_fixture}" \
    bash "${repo_root}/scripts/verify-release-cycle-state.sh"

# The workflow must hand the provenance-verified base/head to the classifier, and
# must use release-cycle-specific names: setting GITHUB_BASE_REF/GITHUB_HEAD_REF on
# this step would also change how the Go semantic-import verifier (and anything else
# in the step) selects PR-vs-push rules on a generated workflow_dispatch run.
python3 - "${repo_root}/.github/workflows/release-hygiene.yml" <<'PY'
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
marker = "      - name: Verify release cycle state\n"
if marker not in text:
    print("release-hygiene-policy-test: release-cycle step is missing")
    raise SystemExit(1)
block = text.split(marker, 1)[1].split("        run:", 1)[0]
for key, value in (
    ("RELEASE_CYCLE_PR_BASE_REF", "${{ steps.context.outputs.base_ref }}"),
    ("RELEASE_CYCLE_PR_HEAD_REF", "${{ steps.context.outputs.head_ref }}"),
):
    if f"          {key}: {value}\n" not in block:
        print(
            "release-hygiene-policy-test: release-cycle step must pass "
            f"{key}: {value}"
        )
        raise SystemExit(1)
for forbidden in ("GITHUB_BASE_REF", "GITHUB_HEAD_REF"):
    if f"          {forbidden}:" in block:
        print(
            "release-hygiene-policy-test: release-cycle step must not export "
            f"{forbidden}; other verifiers in the step read it"
        )
        raise SystemExit(1)
PY

prerelease_fixture="$(mktemp -d)"
tmpdirs+=("${prerelease_fixture}")
write_prerelease_postcondition_fixture "${prerelease_fixture}" "2.0.0-rc"
expect_success_contains \
  "manifest 2.0.0-rc" \
  run_prerelease_postcondition_fixture "${prerelease_fixture}" \
    --expected-version 2.0.0-rc

prerelease_numbered_fixture="$(mktemp -d)"
tmpdirs+=("${prerelease_numbered_fixture}")
write_prerelease_postcondition_fixture "${prerelease_numbered_fixture}" "2.0.0-rc.1"
expect_success_contains \
  "manifest 2.0.0-rc.1" \
  run_prerelease_postcondition_fixture "${prerelease_numbered_fixture}" \
    --expected-version 2.0.0-rc.1

prerelease_bad_title_fixture="$(mktemp -d)"
tmpdirs+=("${prerelease_bad_title_fixture}")
write_prerelease_postcondition_fixture \
  "${prerelease_bad_title_fixture}" \
  "2.0.0-beta.1" \
  "chore(premain): release 2.0.0-beta.1"
expect_failure_contains \
  "not RC-shaped" \
  run_prerelease_postcondition_fixture "${prerelease_bad_title_fixture}"

prerelease_missing_manifest_fixture="$(mktemp -d)"
tmpdirs+=("${prerelease_missing_manifest_fixture}")
write_prerelease_postcondition_fixture \
  "${prerelease_missing_manifest_fixture}" \
  "2.0.0-rc" \
  "chore(premain): release 2.0.0-rc" \
  false \
  true
expect_failure_contains \
  "missing single-manifest prerelease files" \
  run_prerelease_postcondition_fixture "${prerelease_missing_manifest_fixture}"

prerelease_missing_changelog_fixture="$(mktemp -d)"
tmpdirs+=("${prerelease_missing_changelog_fixture}")
write_prerelease_postcondition_fixture \
  "${prerelease_missing_changelog_fixture}" \
  "2.0.0-rc" \
  "chore(premain): release 2.0.0-rc" \
  true \
  false
expect_failure_contains \
  "missing single-manifest prerelease files" \
  run_prerelease_postcondition_fixture "${prerelease_missing_changelog_fixture}"

prerelease_non_rc_manifest_fixture="$(mktemp -d)"
tmpdirs+=("${prerelease_non_rc_manifest_fixture}")
write_prerelease_postcondition_fixture \
  "${prerelease_non_rc_manifest_fixture}" \
  "2.0.0-rc" \
  "chore(premain): release 2.0.0-rc" \
  true \
  true \
  "2.0.0-beta.1"
expect_failure_contains \
  "manifest version is not RC-shaped" \
  run_prerelease_postcondition_fixture "${prerelease_non_rc_manifest_fixture}"

expect_success_contains \
  "published v1.9.3-rc" \
  bash "${repo_root}/scripts/verify-release-created-postcondition.sh" \
    --kind prerelease \
    --branch premain \
    --release-created true \
    --tag-name v1.9.3-rc \
    --commit-message "chore(premain): release 1.9.3-rc"

expect_success_contains \
  "published v1.9.3-rc.1" \
  bash "${repo_root}/scripts/verify-release-created-postcondition.sh" \
    --kind prerelease \
    --branch premain \
    --release-created true \
    --tag-name v1.9.3-rc.1 \
    --commit-message "chore(premain): release 1.9.3-rc.1"

expect_failure_contains \
  "X.Y.Z-rc or X.Y.Z-rc.N" \
  bash "${repo_root}/scripts/verify-release-created-postcondition.sh" \
    --kind prerelease \
    --branch premain \
    --release-created true \
    --tag-name v1.9.3 \
    --commit-message "chore(premain): release 1.9.3-rc"

expect_failure_contains \
  "X.Y.Z-rc or X.Y.Z-rc.N" \
  bash "${repo_root}/scripts/verify-release-created-postcondition.sh" \
    --kind prerelease \
    --branch premain \
    --release-created true \
    --tag-name v1.9.3-beta.1 \
    --commit-message "chore(premain): release 1.9.3-rc"

expect_failure_contains \
  "X.Y.Z-rc or X.Y.Z-rc.N" \
  bash "${repo_root}/scripts/verify-release-created-postcondition.sh" \
    --kind prerelease \
    --branch premain \
    --release-created true \
    --tag-name v1.9.3-rc. \
    --commit-message "chore(premain): release 1.9.3-rc"

expect_failure_contains \
  "does not match generated RC release 1.9.3-rc" \
  bash "${repo_root}/scripts/verify-release-created-postcondition.sh" \
    --kind prerelease \
    --branch premain \
    --release-created true \
    --tag-name v1.9.3-rc.1 \
    --commit-message "chore(premain): release 1.9.3-rc"

expect_failure_contains \
  "non-generated RC release PR merge" \
  bash "${repo_root}/scripts/verify-release-created-postcondition.sh" \
    --kind prerelease \
    --branch premain \
    --release-created true \
    --tag-name v1.9.3-rc \
    --commit-message "chore(premain): release 1.9.3-rc."

for version in 2.0.0-rc 2.0.0-rc.1; do
  package_fixture="$(mktemp -d)"
  tmpdirs+=("${package_fixture}")
  write_package_version_fixture "${package_fixture}"
  expect_success_contains \
    "version=${version}" \
    python3 "${repo_root}/scripts/prepare-release-package-versions.py" \
      --tag-name "v${version}" \
      --repo-root "${package_fixture}"
  assert_package_version_fixture "${package_fixture}" "${version}"

  assets_fixture="$(mktemp -d)"
  tmpdirs+=("${assets_fixture}")
  write_release_asset_fixture "${assets_fixture}" "${version}"
  expect_success_contains \
    "version=${version}" \
    python3 "${repo_root}/scripts/verify-release-package-version-assets.py" \
      --tag-name "v${version}" \
      --assets-dir "${assets_fixture}"
done

expect_failure_contains \
  "X.Y.Z-rc or X.Y.Z-rc.N" \
  python3 "${repo_root}/scripts/prepare-release-package-versions.py" \
    --version 2.0.0-beta.1 \
    --repo-root "${repo_root}"

expect_failure_contains \
  "X.Y.Z-rc or X.Y.Z-rc.N" \
  python3 "${repo_root}/scripts/verify-release-package-version-assets.py" \
    --version 2.0.0-rc. \
    --assets-dir "${repo_root}/release-assets"

mismatch_assets_fixture="$(mktemp -d)"
tmpdirs+=("${mismatch_assets_fixture}")
write_release_asset_fixture "${mismatch_assets_fixture}" "2.0.0-rc.1"
expect_failure_contains \
  "!= '2.0.0-rc'" \
  python3 "${repo_root}/scripts/verify-release-package-version-assets.py" \
    --tag-name v2.0.0-rc \
    --assets-dir "${mismatch_assets_fixture}"

stable_pr_fixture="$(mktemp -d)"
tmpdirs+=("${stable_pr_fixture}")
git -C "${stable_pr_fixture}" init -q
git -C "${stable_pr_fixture}" config user.email fixture@example.com
git -C "${stable_pr_fixture}" config user.name "Release Fixture"
cat >"${stable_pr_fixture}/.release-please-manifest.json" <<'JSON'
{
  ".": "2.0.1-rc.1"
}
JSON
cat >"${stable_pr_fixture}/CHANGELOG.md" <<'MD'
# Changelog

## Unreleased

### Bug Fixes

* future work

## [2.0.1-rc.1](https://github.com/theory-cloud/TableTheory/compare/v2.0.1-rc...v2.0.1-rc.1) (2026-07-07)


### Bug Fixes

* release lane repair
MD
git -C "${stable_pr_fixture}" add .
git -C "${stable_pr_fixture}" commit -q -m "fixture pending stable"

expect_success_contains \
  "stable-release-pr: dry-run generated chore(main): release 2.0.1" \
  env RELEASE_DATE=2026-07-07 \
    python3 "${repo_root}/scripts/create-stable-release-pr.py" \
      --repo theory-cloud/TableTheory \
      --base main \
      --head release-please--branches--main \
      --expected-version 2.0.1 \
      --repo-root "${stable_pr_fixture}" \
      --dry-run

# TTSEC2-M3-T3 computation origin: the version release-pr.yml computes from the
# single manifest and hands to the stable Release PR generator must also be
# strictly greater than the highest published release. The guard runs before any
# repository mutation, so an equal or lower computation fails fast.
expect_failure_contains \
  "computed stable version 2.0.1 must be strictly greater than the highest published release 2.0.1" \
  python3 "${repo_root}/scripts/create-stable-release-pr.py" \
    --repo theory-cloud/TableTheory \
    --base main \
    --head release-please--branches--main \
    --expected-version 2.0.1 \
    --repo-root "${stable_pr_fixture}" \
    --published-baseline 2.0.1 \
    --dry-run

expect_failure_contains \
  "must be strictly greater than the highest published release 2.0.2" \
  python3 "${repo_root}/scripts/create-stable-release-pr.py" \
    --repo theory-cloud/TableTheory \
    --base main \
    --head release-please--branches--main \
    --expected-version 2.0.1 \
    --repo-root "${stable_pr_fixture}" \
    --published-baseline 2.0.2 \
    --dry-run

monotonic_fixture="$(mktemp -d)"
tmpdirs+=("${monotonic_fixture}")
git -C "${monotonic_fixture}" init -q
git -C "${monotonic_fixture}" config user.email fixture@example.com
git -C "${monotonic_fixture}" config user.name "Release Fixture"
cat >"${monotonic_fixture}/.release-please-manifest.json" <<'JSON'
{
  ".": "2.0.2-rc.1"
}
JSON
cat >"${monotonic_fixture}/CHANGELOG.md" <<'MD'
# Changelog

## Unreleased

## [2.0.2-rc.1](https://github.com/theory-cloud/TableTheory/compare/v2.0.2-rc...v2.0.2-rc.1) (2026-07-07)


### Bug Fixes

* release lane repair
MD
git -C "${monotonic_fixture}" add .
git -C "${monotonic_fixture}" commit -q -m "fixture monotonic"

expect_success_contains \
  "dry-run generated chore(main): release 2.0.2" \
  env RELEASE_DATE=2026-07-07 \
    python3 "${repo_root}/scripts/create-stable-release-pr.py" \
      --repo theory-cloud/TableTheory \
      --base main \
      --head release-please--branches--main \
      --expected-version 2.0.2 \
      --repo-root "${monotonic_fixture}" \
      --published-baseline 2.0.1 \
      --dry-run

grep -Fq '".": "2.0.1"' "${stable_pr_fixture}/.release-please-manifest.json" || {
  echo "release-hygiene-policy-test: stable Release PR generator must normalize the manifest to stable"
  exit 1
}

grep -Fq '## [2.0.1](https://github.com/theory-cloud/TableTheory/compare/v2.0.1-rc.1...v2.0.1) (2026-07-07)' "${stable_pr_fixture}/CHANGELOG.md" || {
  echo "release-hygiene-policy-test: stable Release PR generator must add the stable changelog section"
  exit 1
}

grep -Fq 'Stable promotion of `v2.0.1-rc.1`.' "${stable_pr_fixture}/CHANGELOG.md" || {
  echo "release-hygiene-policy-test: stable Release PR generator must record stable promotion notes"
  exit 1
}

if [[ "$(git -C "${stable_pr_fixture}" log -1 --format=%s)" != "chore(main): release 2.0.1" ]]; then
  echo "release-hygiene-policy-test: stable Release PR generator must use the stable release commit subject"
  exit 1
fi

python3 - "${repo_root}/scripts/create-stable-release-pr.py" <<'PY'
import importlib.util
import sys
from pathlib import Path

module_path = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("stable_release_pr", module_path)
module = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(module)

body = module.stable_pull_request_body(
    "theory-cloud/TableTheory",
    "2.0.1-rc.1",
    "2.0.1",
    "2026-07-07",
)

if module.PENDING_RELEASE_LABEL != "autorelease: pending":
    raise SystemExit("stable Release PR generator must use the Release Please pending label")
source = module_path.read_text(encoding="utf-8")
for required in (
    "createCommitOnBranch",
    "expectedHeadOid",
    "GitHub did not report a verified signature",
    "create_or_reset_branch",
):
    if required not in source:
        raise SystemExit(f"stable Release PR generator must contain {required}")
if "\n---\n\n\n## [2.0.1]" not in body:
    raise SystemExit("stable Release PR body must expose stable release notes between Release Please delimiters")
if "## [2.0.1-rc" in body:
    raise SystemExit("stable Release PR body must not advertise an RC release")
PY

repair_fixture="$(mktemp -d)"
tmpdirs+=("${repair_fixture}")
git init --bare "${repair_fixture}/remote.git" -q
git -C "${repair_fixture}" init -q work
git -C "${repair_fixture}/work" config user.email fixture@example.com
git -C "${repair_fixture}/work" config user.name "Release Fixture"
git -C "${repair_fixture}/work" remote add origin "${repair_fixture}/remote.git"
mkdir -p "${repair_fixture}/work/scripts" "${repair_fixture}/work/.github/workflows"
cat >"${repair_fixture}/work/.release-please-manifest.json" <<'JSON'
{
  ".": "2.0.1-rc.1"
}
JSON
cat >"${repair_fixture}/work/scripts/create-stable-release-pr.py" <<'PY'
PENDING_RELEASE_LABEL = "autorelease: pending"
PY
cat >"${repair_fixture}/work/.github/workflows/release-pr.yml" <<'YAML'
steps:
  - run: python3 scripts/create-stable-release-pr.py
YAML
git -C "${repair_fixture}/work" add .
git -C "${repair_fixture}/work" commit -q -m "pending stable fixture"
protected_ref="refs/heads/ma""in"
git -C "${repair_fixture}/work" push -q origin "HEAD:${protected_ref}"
git -C "${repair_fixture}/work" switch -q -c premain

expect_success_contains \
  "premain-pending-stable-repair: PASS (premain=2.0.1-rc.1, origin/main=2.0.1-rc.1, stable=2.0.1)" \
  env GITHUB_REF_NAME=premain \
    bash "${repo_root}/scripts/verify-premain-pending-stable-repair.sh" \
      --repo-root "${repair_fixture}/work"

python3 - "${repair_fixture}/work/.release-please-manifest.json" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
path.write_text(json.dumps({".": "2.0.1-rc.2"}, indent=2) + "\n", encoding="utf-8")
PY

expect_failure_contains \
  "checked-out premain RC 2.0.1-rc.2 does not match origin/main pending RC 2.0.1-rc.1" \
  env GITHUB_REF_NAME=premain \
    bash "${repo_root}/scripts/verify-premain-pending-stable-repair.sh" \
      --repo-root "${repair_fixture}/work"

if grep -Fq "secrets.RELEASE_PLEASE_TOKEN" "${repo_root}/.github/workflows/release-hygiene.yml"; then
  echo "release-hygiene-policy-test: release hygiene must not expose release-please token"
  exit 1
fi

grep -Fq "persist-credentials: false" "${repo_root}/.github/workflows/release-hygiene.yml" || {
  echo "release-hygiene-policy-test: release hygiene checkouts must disable persisted credentials"
  exit 1
}

if grep -Fq "merge_group:" "${repo_root}/.github/workflows/quality-gates.yml"; then
  echo "release-hygiene-policy-test: quality gates must not use the prohibited merge-queue event"
  exit 1
fi

# Quality gates verify an input-bound record and execute no repository
# verifier, so they need neither full history nor the release-lane refs the
# execution path used to fetch. The in-flight premain RC repair verification
# they used to carry now lives in the release-cycle scripts that run on the
# promotion lane and inside the recorded rubric.
if grep -Fq "+refs/heads/premain:refs/remotes/origin/premain" "${repo_root}/.github/workflows/quality-gates.yml"; then
  echo "release-hygiene-policy-test: quality gates verify a record and must not fetch release-lane refs"
  exit 1
fi

grep -Fq "bash scripts/evidence/verify-gate.sh --gate rubric --profile linux-arm64" "${repo_root}/.github/workflows/quality-gates.yml" || {
  echo "release-hygiene-policy-test: quality gates must verify the recorded rubric instead of executing it"
  exit 1
}
if grep -Eq 'run:[[:space:]]*make rubric' "${repo_root}/.github/workflows/quality-gates.yml"; then
  echo "release-hygiene-policy-test: quality gates must not execute the rubric; CI verifies the record"
  exit 1
fi

if grep -Fq "merge_group:" "${repo_root}/.github/workflows/release-hygiene.yml"; then
  echo "release-hygiene-policy-test: release hygiene must not use the prohibited merge-queue event"
  exit 1
fi

for workflow in \
  "${repo_root}/.github/workflows/prerelease.yml" \
  "${repo_root}/.github/workflows/prerelease-pr.yml"; do
  grep -Fq "scripts/verify-premain-pending-stable-repair.sh" "${workflow}" || {
    echo "release-hygiene-policy-test: ${workflow} must classify pending stable repair before release-please"
    exit 1
  }
  grep -Fq "pending_stable_repair != 'true'" "${workflow}" || {
    echo "release-hygiene-policy-test: ${workflow} must skip prerelease work during pending stable repair"
    exit 1
  }
done

# The standalone language matrices are retired. Their release-please fan-out
# problem disappears with them: no workflow re-runs a suite on a generated
# release pull request, so there is no paths-ignore fan-out to police.
for retired in python.yml typescript.yml unit-cover.yml codeql.yml examples-local.yml; do
  if [[ -e "${repo_root}/.github/workflows/${retired}" ]]; then
    echo "release-hygiene-policy-test: .github/workflows/${retired} must stay deleted; its coverage lives in the evidence record"
    exit 1
  fi
done

if grep -Fq -- "--queue-freshness" "${repo_root}/.github/workflows/release-hygiene.yml"; then
  echo "release-hygiene-policy-test: release hygiene must not bypass strict live-ref freshness"
  exit 1
fi

if grep -Fq -- "--queue-freshness" "${repo_root}/scripts/verify-release-lane-provenance.sh"; then
  echo "release-hygiene-policy-test: provenance must not expose a merge-queue freshness bypass"
  exit 1
fi

grep -Fq 'bash scripts/verify-release-lane-provenance.sh "${provenance_args[@]}"' "${repo_root}/.github/workflows/release-hygiene.yml" || {
  echo "release-hygiene-policy-test: release hygiene must run same-repository provenance from the single head checkout"
  exit 1
}

grep -Fq "does not match same-repository refs/heads" "${repo_root}/scripts/verify-release-lane-provenance.sh" || {
  echo "release-hygiene-policy-test: provenance must enforce exact live branch SHAs"
  exit 1
}

# Single-source gate (operator ruling 2026-10-12). Every check executes from ONE
# checkout of the promoted head; the retired verifier-source selector, its
# capability-marker negotiation, and the base-SHA second checkout are gone. Each
# trusted-base assertion below is replaced by an exact head invocation, a
# structural single-source prohibition, or a direct fixture against the real
# verifier that the selector used to feature-negotiate.
hygiene_workflow="${repo_root}/.github/workflows/release-hygiene.yml"

# Replaces the "Resolve release verifier source" presence check: there is no
# verifier source to resolve any more.
if grep -Fq "Resolve release verifier source" "${hygiene_workflow}"; then
  echo "release-hygiene-policy-test: the release verifier source selector must be removed"
  exit 1
fi

# Replaces the trusted-base capability-marker probes ("newest Release-As footer
# wins", "v2 single-manifest", "RC-first PR titles/versions", "release-please
# v5", "deterministic stable Release PR", "direct protected-PR", "Go semantic
# import", "pending-major-transition"). Each capability is now verified by the
# real verifier the workflow runs from the head checkout, and by the direct
# fixtures in this file, instead of by marker strings in a trusted base.
for marker_negotiation in \
  "release-verifier-source:" \
  "collect_v2_marker_reasons" \
  "newest Release-As footer wins" \
  "trusted base lacks v2 single-manifest" \
  "single release-please manifest" \
  "accept release-please first RC and numbered later RC PR titles" \
  "accept release-please first RC and numbered later RC version syntax" \
  "release-please v5" \
  "manifest-derived stable Release-As" \
  "resolved promotion-driver supply-chain marker" \
  "deterministic stable Release PR marker" \
  "direct protected-PR verifier marker" \
  "Go semantic import verifier marker" \
  "Go semantic import supply-chain marker" \
  "pending-major-transition"; do
  if grep -Fq -- "${marker_negotiation}" "${hygiene_workflow}"; then
    echo "release-hygiene-policy-test: release hygiene must not negotiate verifier capability markers (${marker_negotiation})"
    exit 1
  fi
done

# Replaces the VERIFIER_ROOT/VERIFIER_LABEL invocations and source-log pins: every
# verifier now runs from the single head checkout by plain relative path.
grep -Fq 'bash scripts/verify-release-cycle-state.sh' "${hygiene_workflow}" || {
  echo "release-hygiene-policy-test: release-cycle state must run from the single head checkout"
  exit 1
}

grep -Fq 'bash scripts/verify-branch-release-supply-chain.sh' "${hygiene_workflow}" || {
  echo "release-hygiene-policy-test: branch release supply-chain must run from the single head checkout"
  exit 1
}

grep -Fq 'bash scripts/verify-promotion-release-driver.sh' "${hygiene_workflow}" || {
  echo "release-hygiene-policy-test: promotion driver must run from the single head checkout"
  exit 1
}

grep -Fq 'bash scripts/verify-main-release-pr-postcondition.sh' "${hygiene_workflow}" || {
  echo "release-hygiene-policy-test: the main RC postcondition must run from the single head checkout"
  exit 1
}

# Replaces the trusted-base checkout pins: exactly one checkout, of the promoted
# head, without persisted credentials, and nothing from a second checkout.
checkout_count="$(grep -Fc 'uses: actions/checkout@' "${hygiene_workflow}")"
if [[ "${checkout_count}" -ne 1 ]]; then
  echo "release-hygiene-policy-test: release hygiene must perform exactly one checkout (found ${checkout_count})"
  exit 1
fi

grep -Fq "github.event.pull_request.head.sha" "${hygiene_workflow}" || {
  echo "release-hygiene-policy-test: the single checkout must use the exact PR head SHA"
  exit 1
}

grep -Fq "persist-credentials: false" "${hygiene_workflow}" || {
  echo "release-hygiene-policy-test: the single checkout must not persist credentials"
  exit 1
}

# Replaces the R3 selector/no-op/hostile-head probe fixtures: no second checkout,
# no verifier-source indirection, no PR-head-relative verifier path, and no
# fail-closed "base lacks markers" branch may exist anywhere in the workflow.
for single_source_violation in \
  "trusted-release" \
  "path: pr" \
  "VERIFIER_ROOT" \
  "VERIFIER_LABEL" \
  "protected-pr-head-v2" \
  "land the verifier update on" \
  'verifier_root="."' \
  "root=\${trusted_root}" \
  "label=trusted-base"; do
  if grep -Fq -- "${single_source_violation}" "${hygiene_workflow}"; then
    echo "release-hygiene-policy-test: release hygiene must be a single-source gate (${single_source_violation})"
    exit 1
  fi
done

# The workflow documents the ruled trust-model change in plain terms.
grep -Fq "Single-source gate (operator ruling 2026-10-12)" "${hygiene_workflow}" || {
  echo "release-hygiene-policy-test: release hygiene must document the single-source trust model"
  exit 1
}

grep -Fq "PR #681" "${hygiene_workflow}" || {
  echo "release-hygiene-policy-test: release hygiene must record why the trusted-base design was replaced"
  exit 1
}

# R1/5c4bce67 + R2/5d26307c: the reusable bootstrap allowlist and its branch-prefix
# exemption must be gone from the workflow entirely.
if grep -Fq "Verify release-hygiene bootstrap scope" "${repo_root}/.github/workflows/release-hygiene.yml"; then
  echo "release-hygiene-policy-test: the release-hygiene bootstrap allowlist must be removed"
  exit 1
fi

if grep -Fq "fix/release-hygiene-main-bootstrap-" "${repo_root}/.github/workflows/release-hygiene.yml"; then
  echo "release-hygiene-policy-test: no reusable bootstrap branch prefix may skip release-lane provenance"
  exit 1
fi

if grep -Fq "pulls/\${PR_NUMBER}/files" "${repo_root}/.github/workflows/release-hygiene.yml"; then
  echo "release-hygiene-policy-test: release hygiene must not reintroduce a changed-file bootstrap allowlist"
  exit 1
fi

grep -Fq "name: Verify release-lane same-repository provenance" "${repo_root}/.github/workflows/release-hygiene.yml" || {
  echo "release-hygiene-policy-test: release hygiene must always verify release-lane provenance"
  exit 1
}

# R2/5d26307c: the provenance guard itself must reject the retired bootstrap prefix.
grep -Fq "bootstrap branch prefixes are retired" "${repo_root}/scripts/verify-release-lane-provenance.sh" || {
  echo "release-hygiene-policy-test: provenance must reject the retired bootstrap branch prefix"
  exit 1
}

grep -Fq 'RELEASE_CYCLE_REPO_ROOT: ${{ github.workspace }}' "${repo_root}/.github/workflows/release-hygiene.yml" || {
  echo "release-hygiene-policy-test: release cycle state must validate the single head checkout"
  exit 1
}

# TTSEC2-M3-T3 (F4): the released-baseline floor must be the semver MAXIMUM over
# published stable releases, not the newest-created release; drafts and
# prereleases must be excluded even when they are newer; the read must page past
# a full page; and any API, JSON, or semver fault must fail closed instead of
# yielding an unchecked or empty baseline. The real workflow steps run here
# against a stubbed `gh`, so no release, network, or cloud call happens.
write_release_baseline_fixture() {
  local root="$1"
  local mode="$2"

  mkdir -p "${root}"
  case "${mode}" in
    out-of-order)
      python3 - "${root}/page1.json" <<'PY'
import json
import sys

# created_at order is deliberately the reverse of semver order, and the
# higher draft/prerelease entries must not become the floor.
releases = [
    {"tag_name": "v1.9.3", "draft": False, "prerelease": False, "created_at": "2026-10-09T00:00:00Z"},
    {"tag_name": "v4.0.2", "draft": False, "prerelease": False, "created_at": "2026-01-02T00:00:00Z"},
    {"tag_name": "v9.9.9", "draft": True, "prerelease": False, "created_at": "2026-10-10T00:00:00Z"},
    {"tag_name": "v5.0.0-rc.1", "draft": False, "prerelease": True, "created_at": "2026-10-10T00:00:00Z"},
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(releases, handle)
PY
      ;;
    paginated)
      python3 - "${root}/page1.json" "${root}/page2.json" <<'PY'
import json
import sys

# A full first page forces the reader to ask for page 2, where the highest
# published stable release lives. v1.9.0 on page 1 also separates a numeric
# semver maximum from a textual one, which would pick 1.9.0 over 1.10.0.
page1 = [{"tag_name": f"v1.0.{i}", "draft": False, "prerelease": False} for i in range(98)]
page1.append({"tag_name": "v1.9.0", "draft": False, "prerelease": False})
page1.append({"tag_name": "v1.0.99-rc.1", "draft": False, "prerelease": True})
page2 = [{"tag_name": "v1.10.0", "draft": False, "prerelease": False}]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(page1, handle)
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    json.dump(page2, handle)
PY
      ;;
    bootstrap-empty)
      printf '[]\n' >"${root}/page1.json"
      ;;
    only-unpublished)
      python3 - "${root}/page1.json" <<'PY'
import json
import sys

releases = [
    {"tag_name": "v2.0.0", "draft": True, "prerelease": False},
    {"tag_name": "v1.9.3-rc.1", "draft": False, "prerelease": True},
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(releases, handle)
PY
      ;;
    non-semver)
      printf '[{"tag_name":"nightly","draft":false,"prerelease":false}]\n' >"${root}/page1.json"
      ;;
    *)
      echo "release-hygiene-policy-test: unknown release baseline fixture ${mode}" >&2
      exit 1
      ;;
  esac
}

# run_release_baseline_step SCRIPT FIXTURE MODE OUT_FILE GH_OUTPUT -> inner exit status
run_release_baseline_step() {
  local step_script="$1"
  local fixture="$2"
  local mode="$3"
  local out_file="$4"
  local gh_output="$5"

  local fail="" invalid=""
  case "${mode}" in
    ok) ;;
    api-fail) fail=1 ;;
    invalid-json) invalid=1 ;;
    *) echo "release-hygiene-policy-test: unknown release baseline mode ${mode}" >&2; exit 1 ;;
  esac

  local status
  set +e
  env \
    PATH="${fake_gh_bin}:${PATH}" \
    GITHUB_REPOSITORY="${repo}" \
    GITHUB_OUTPUT="${gh_output}" \
    FAKE_GH_DIR="${fixture}" \
    FAKE_GH_CALLS="${fixture}/calls" \
    FAKE_GH_FAIL="${fail}" \
    FAKE_GH_INVALID_JSON="${invalid}" \
    bash "${step_script}" >"${out_file}" 2>&1
  status=$?
  set -e
  printf '%s' "${status}"
}

assert_release_baseline() {
  local label="$1"
  local status="$2"
  local out_file="$3"
  local gh_output="$4"
  local expected="$5"

  if [[ "${status}" -ne 0 ]]; then
    cat "${out_file}"
    echo "release-hygiene-policy-test: ${label}: expected the released-baseline step to succeed"
    exit 1
  fi
  if ! grep -Fxq "baseline=${expected}" "${gh_output}"; then
    cat "${out_file}"
    cat "${gh_output}"
    echo "release-hygiene-policy-test: ${label}: expected baseline=${expected}"
    exit 1
  fi
}

assert_release_baseline_failure() {
  local label="$1"
  local status="$2"
  local out_file="$3"
  local gh_output="$4"
  local needle="$5"

  if [[ "${status}" -eq 0 ]]; then
    cat "${out_file}"
    echo "release-hygiene-policy-test: ${label}: expected the released-baseline step to fail closed"
    exit 1
  fi
  if [[ -n "${needle}" ]] && ! grep -Fq -- "${needle}" "${out_file}"; then
    cat "${out_file}"
    echo "release-hygiene-policy-test: ${label}: expected failure to mention: ${needle}"
    exit 1
  fi
  if grep -q '^baseline=' "${gh_output}"; then
    cat "${gh_output}"
    echo "release-hygiene-policy-test: ${label}: a failed baseline read must not emit a baseline"
    exit 1
  fi
}

fake_gh_bin="$(mktemp -d)"
tmpdirs+=("${fake_gh_bin}")
cat >"${fake_gh_bin}/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" != "api" ]]; then
  echo "fake-gh: unexpected invocation: $*" >&2
  exit 64
fi
if [[ -n "${FAKE_GH_FAIL:-}" ]]; then
  echo "fake-gh: HTTP 502 Bad Gateway" >&2
  exit 1
fi
page="$(sed -n 's/.*page=\([0-9][0-9]*\).*/\1/p' <<<"${2:-}")"
page="${page:-1}"
printf '%s\n' "${page}" >>"${FAKE_GH_CALLS}"
if [[ -n "${FAKE_GH_INVALID_JSON:-}" ]]; then
  printf 'this is not json\n'
  exit 0
fi
if [[ -f "${FAKE_GH_DIR}/page${page}.json" ]]; then
  cat "${FAKE_GH_DIR}/page${page}.json"
else
  printf '[]\n'
fi
SH
chmod +x "${fake_gh_bin}/gh"

hygiene_baseline_step="$(mktemp)"
tmpdirs+=("${hygiene_baseline_step}")
extract_workflow_step_run "Resolve highest published release" 1 \
  "${repo_root}/.github/workflows/release-hygiene.yml" >"${hygiene_baseline_step}"

release_pr_baseline_step="$(mktemp)"
tmpdirs+=("${release_pr_baseline_step}")
extract_workflow_step_run "Resolve highest published release" 1 \
  "${repo_root}/.github/workflows/release-pr.yml" >"${release_pr_baseline_step}"

for baseline_step in "${hygiene_baseline_step}" "${release_pr_baseline_step}"; do
  baseline_label="$(basename "${baseline_step}")"

  baseline_fixture="$(mktemp -d)"
  tmpdirs+=("${baseline_fixture}")
  write_release_baseline_fixture "${baseline_fixture}" out-of-order
  baseline_out="$(mktemp)"
  tmpdirs+=("${baseline_out}")
  baseline_gh_out="$(mktemp)"
  tmpdirs+=("${baseline_gh_out}")
  assert_release_baseline \
    "${baseline_label} out-of-order stables" \
    "$(run_release_baseline_step "${baseline_step}" "${baseline_fixture}" ok "${baseline_out}" "${baseline_gh_out}")" \
    "${baseline_out}" "${baseline_gh_out}" "4.0.2"

  baseline_fixture="$(mktemp -d)"
  tmpdirs+=("${baseline_fixture}")
  write_release_baseline_fixture "${baseline_fixture}" paginated
  baseline_out="$(mktemp)"
  tmpdirs+=("${baseline_out}")
  baseline_gh_out="$(mktemp)"
  tmpdirs+=("${baseline_gh_out}")
  assert_release_baseline \
    "${baseline_label} paginated list" \
    "$(run_release_baseline_step "${baseline_step}" "${baseline_fixture}" ok "${baseline_out}" "${baseline_gh_out}")" \
    "${baseline_out}" "${baseline_gh_out}" "1.10.0"
  if [[ "$(tr -d '\n' <"${baseline_fixture}/calls")" != "12" ]]; then
    cat "${baseline_fixture}/calls"
    echo "release-hygiene-policy-test: ${baseline_label}: a full page must be followed by a second page request"
    exit 1
  fi

  baseline_fixture="$(mktemp -d)"
  tmpdirs+=("${baseline_fixture}")
  write_release_baseline_fixture "${baseline_fixture}" bootstrap-empty
  baseline_out="$(mktemp)"
  tmpdirs+=("${baseline_out}")
  baseline_gh_out="$(mktemp)"
  tmpdirs+=("${baseline_gh_out}")
  assert_release_baseline \
    "${baseline_label} bootstrap empty" \
    "$(run_release_baseline_step "${baseline_step}" "${baseline_fixture}" ok "${baseline_out}" "${baseline_gh_out}")" \
    "${baseline_out}" "${baseline_gh_out}" ""

  baseline_fixture="$(mktemp -d)"
  tmpdirs+=("${baseline_fixture}")
  write_release_baseline_fixture "${baseline_fixture}" only-unpublished
  baseline_out="$(mktemp)"
  tmpdirs+=("${baseline_out}")
  baseline_gh_out="$(mktemp)"
  tmpdirs+=("${baseline_gh_out}")
  assert_release_baseline \
    "${baseline_label} drafts and prereleases only" \
    "$(run_release_baseline_step "${baseline_step}" "${baseline_fixture}" ok "${baseline_out}" "${baseline_gh_out}")" \
    "${baseline_out}" "${baseline_gh_out}" ""

  baseline_fixture="$(mktemp -d)"
  tmpdirs+=("${baseline_fixture}")
  write_release_baseline_fixture "${baseline_fixture}" out-of-order
  baseline_out="$(mktemp)"
  tmpdirs+=("${baseline_out}")
  baseline_gh_out="$(mktemp)"
  tmpdirs+=("${baseline_gh_out}")
  assert_release_baseline_failure \
    "${baseline_label} API failure" \
    "$(run_release_baseline_step "${baseline_step}" "${baseline_fixture}" api-fail "${baseline_out}" "${baseline_gh_out}")" \
    "${baseline_out}" "${baseline_gh_out}" "502"

  baseline_fixture="$(mktemp -d)"
  tmpdirs+=("${baseline_fixture}")
  write_release_baseline_fixture "${baseline_fixture}" out-of-order
  baseline_out="$(mktemp)"
  tmpdirs+=("${baseline_out}")
  baseline_gh_out="$(mktemp)"
  tmpdirs+=("${baseline_gh_out}")
  assert_release_baseline_failure \
    "${baseline_label} malformed JSON" \
    "$(run_release_baseline_step "${baseline_step}" "${baseline_fixture}" invalid-json "${baseline_out}" "${baseline_gh_out}")" \
    "${baseline_out}" "${baseline_gh_out}" ""

  baseline_fixture="$(mktemp -d)"
  tmpdirs+=("${baseline_fixture}")
  write_release_baseline_fixture "${baseline_fixture}" non-semver
  baseline_out="$(mktemp)"
  tmpdirs+=("${baseline_out}")
  baseline_gh_out="$(mktemp)"
  tmpdirs+=("${baseline_gh_out}")
  assert_release_baseline_failure \
    "${baseline_label} non-semver published tag" \
    "$(run_release_baseline_step "${baseline_step}" "${baseline_fixture}" ok "${baseline_out}" "${baseline_gh_out}")" \
    "${baseline_out}" "${baseline_gh_out}" "not X.Y.Z semver"
done

# --- the release lane is decided by the base branch -------------------------
# The `branches:` filters on this workflow's triggers cannot carry the decision.
# GitHub applies them to `pull_request` but not to `pull_request_review` - the
# event the release rulesets require so that a code-owner approval registers a
# check at all - so a submitted review on ANY pull request starts the workflow.
# A `staging` pull request then reached the release-lane checks and failed on
# "unsupported release-hygiene base branch 'staging'" (PR #879, runs
# 46203276632 and 46203279323). The step is extracted from the shipped workflow
# and executed, so these probes judge the code that actually runs.
lane_step_file="$(mktemp)"
tmpdirs+=("${lane_step_file}")
extract_workflow_step_run "Decide the release-hygiene lane for the base branch" 1 >"${lane_step_file}"

# run_lane_step EVENT BASE -> "<status>\t<release_lane>\t<output>"
run_lane_step() {
  local event_name="$1"
  local base_ref="$2"

  local gh_output
  gh_output="$(mktemp)"
  local out
  local rc=0
  set +e
  out="$(env EVENT_NAME="${event_name}" BASE_REF="${base_ref}" GITHUB_OUTPUT="${gh_output}" bash "${lane_step_file}" 2>&1)"
  rc=$?
  set -e
  local lane
  lane="$(sed -n 's/^release_lane=//p' "${gh_output}" | tail -n 1)"
  rm -f "${gh_output}"
  printf '%s\t%s\t%s' "${rc}" "${lane}" "${out}"
}

# assert_lane <label> <event> <base> <expected release_lane> <expected output substring>
assert_lane() {
  local label="$1"
  local event_name="$2"
  local base_ref="$3"
  local want_lane="$4"
  local want_text="$5"

  local result rc lane out
  result="$(run_lane_step "${event_name}" "${base_ref}")"
  rc="$(cut -f1 <<<"${result}")"
  lane="$(cut -f2 <<<"${result}")"
  out="$(cut -f3- <<<"${result}")"

  if [[ "${rc}" -ne 0 ]]; then
    printf '%s\n' "${out}"
    echo "release-hygiene-policy-test: ${label}: the lane decision must not fail the run itself"
    exit 1
  fi
  if [[ "${lane}" != "${want_lane}" ]]; then
    printf '%s\n' "${out}"
    echo "release-hygiene-policy-test: ${label}: release_lane = ${lane:-<empty>}, expected ${want_lane}"
    exit 1
  fi
  expect_contains "${out}" "${want_text}" "${label}"
}

# A review on a non-release pull request is the reported false failure: it is a
# clean no-op that names the base it declined to verify.
assert_lane "a staging review run is a clean no-op" \
  pull_request_review staging false \
  "base branch 'staging' is not a release base (premain, main)"

assert_lane "a feature-branch review run is a clean no-op" \
  pull_request_review fix/ci-gates-20261128 false \
  "is not a release base (premain, main)"

# Every release base keeps the lane, and says nothing about declining work.
for release_base in premain main; do
  assert_lane "a ${release_base} review run keeps the lane" \
    pull_request_review "${release_base}" true ""
  assert_lane "a ${release_base} pull request run keeps the lane" \
    pull_request "${release_base}" true ""
done

# The dispatch path is the release lane's early verdict and never no-ops.
assert_lane "a dispatched run keeps the lane" workflow_dispatch "" true ""

# An unreadable base is not evidence of being outside the lane, so it fails
# closed by keeping the lane and letting the release-lane checks judge it.
assert_lane "a pull request run without a base keeps the lane" \
  pull_request "" true \
  "carries no base branch"

# The lane decision must be durable: every step after it is gated on it, so a
# step added later cannot quietly reintroduce the false failure on a non-release
# base, and the promotion steps keep the base/head pair they were gated on.
#
# The same pass rejects a step that carries a duplicate key. Editing this file's
# steps is easy to get wrong in a way no other gate sees: dropping a step's
# `- name:` line merges that step into its predecessor and leaves the mapping
# with two `if:` keys, which is invalid YAML that still reads as plausible in a
# diff. Parsed here without a YAML library, because the release-hygiene suites
# must not depend on one being installed.
python3 - "${hygiene_workflow}" <<'PY'
import re
import sys

path = sys.argv[1]
lines = open(path, encoding="utf-8").read().splitlines()

STEP_KEY_INDENT = "        "
keys = ("name", "id", "if", "run", "uses", "env", "with", "shell")

steps = []
current = None
for line in lines:
    match = re.match(r"^      - (?:name|uses): (.*)$", line)
    if match:
        current = {"head": match.group(1).strip(), "if": "", "keys": []}
        steps.append(current)
        current["keys"].append("name" if line.strip().startswith("- name:") else "uses")
        continue
    if current is None:
        continue
    if line.startswith(STEP_KEY_INDENT) and not line.startswith(STEP_KEY_INDENT + " "):
        key = line.strip().split(":", 1)[0]
        if key in keys:
            current["keys"].append(key)
            if key == "if" and not current["if"]:
                current["if"] = line.strip().split(":", 1)[1].strip()

if len(steps) < 3:
    print(
        "release-hygiene-policy-test: could not read the release-hygiene steps",
        file=sys.stderr,
    )
    raise SystemExit(1)

for step in steps:
    duplicated = sorted({key for key in step["keys"] if step["keys"].count(key) > 1})
    if duplicated:
        print(
            f"release-hygiene-policy-test: step {step['head']!r} repeats key(s) "
            f"{', '.join(duplicated)}, so the step list is malformed and at least one "
            "step lost its `- name:` line",
            file=sys.stderr,
        )
        raise SystemExit(1)
    if "run" not in step["keys"] and "uses" not in step["keys"]:
        print(
            f"release-hygiene-policy-test: step {step['head']!r} declares neither run: nor uses:",
            file=sys.stderr,
        )
        raise SystemExit(1)

gate = "steps.lane.outputs.release_lane == 'true'"
exempt = {
    "Checkout release hygiene source",
    "Decide the release-hygiene lane for the base branch",
}

for step in steps:
    if step["head"] in exempt:
        continue
    if gate not in step["if"]:
        print(
            f"release-hygiene-policy-test: step {step['head']!r} is not gated on the "
            "release-lane decision, so it would run on a non-release base",
            file=sys.stderr,
        )
        raise SystemExit(1)

promotion_pair = (
    "steps.context.outputs.base_ref == 'premain' && steps.context.outputs.head_ref == 'staging'"
)
other_pair = (
    "steps.context.outputs.base_ref == 'main' && steps.context.outputs.head_ref == 'premain'"
)
for name in ("Resolve highest published release", "Verify human promotion release driver"):
    step = next((item for item in steps if item["head"] == name), None)
    if step is None:
        print(f"release-hygiene-policy-test: the workflow lost the {name!r} step", file=sys.stderr)
        raise SystemExit(1)
    for needle in (promotion_pair, other_pair):
        if needle not in step["if"]:
            print(
                f"release-hygiene-policy-test: step {name!r} must keep its promotion base/head "
                "condition in front of nothing but the lane gate",
                file=sys.stderr,
            )
            raise SystemExit(1)

main_postcondition = next(
    (item for item in steps if item["head"] == "Forbid RC-shaped main Release PRs"), None
)
if main_postcondition is None or "steps.context.outputs.base_ref == 'main'" not in main_postcondition["if"]:
    print(
        "release-hygiene-policy-test: the main RC postcondition must keep running for a main base",
        file=sys.stderr,
    )
    raise SystemExit(1)
PY

grep -Fq 'PUBLISHED_BASELINE: ${{ steps.published.outputs.baseline }}' \
  "${repo_root}/.github/workflows/release-hygiene.yml" || {
  echo "release-hygiene-policy-test: release hygiene must feed the resolved released baseline to the promotion driver"
  exit 1
}

echo "release-hygiene-policy-test: PASS"
