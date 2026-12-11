#!/usr/bin/env bash
# Purpose: bind release evidence to the exact content being released.
#
# THE-3780 row 12. The release lane used to reach its conclusions from committed
# validation records, and a record is deliberately content-addressed rather than
# commit-bound: its `source.digest` mismatch is a label, not a failure. Publishing
# a release therefore cited whatever the tree's records said, not what was
# produced for the content being released.
#
# This lane refuses that. It finds the protected attestation produced for the
# pull request whose head is the released content, downloads that run's own
# artifact, and requires the consumer to bind it to the released commit's tree
# with an independent run/attempt/head/tree/ancestry readback. A legacy record, a
# missing artifact, a failed or unverified run, or an attestation describing other
# content is refused with its own reason; nothing is reused by proximity.
#
# Usage:
#   scripts/attestation/release-evidence.sh --release-commit <sha>
#       [--repo-slug owner/repo] [--artifact-dir <dir>]
#       [--released-checkout <dir>]
#   scripts/attestation/release-evidence.sh --release-commit <sha> \
#       --attestation <file> --api-fixture <file> --offline-test
#
# The readback runs after the merge, so it never reads the pull request merge ref
# (GitHub deletes it) and never demands that the protected branch stand still: it
# asks that the history the attestation names still stands, and binds the artifact
# manifest by re-digesting the released checkout.
#
# Exit codes: 0 bound and verified, 1 refused, 2 unusable input.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${repo_root}"

commit=""
repo_slug="${GITHUB_REPOSITORY:-theory-cloud/TableTheory}"
artifact_dir=""
attestation=""
api_fixture=""
offline_test="false"
# The released commit is checked out here (the release job's own workspace), and
# its artifact manifest is re-digested from that checkout. The live GitHub readback
# cannot supply the manifest, so a release that binds none from a checkout refuses
# instead of presenting a comparison that never ran.
released_checkout="."

usage() {
  sed -n '3,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --release-commit) commit="${2:-}"; shift 2 ;;
    --repo-slug) repo_slug="${2:-}"; shift 2 ;;
    --artifact-dir) artifact_dir="${2:-}"; shift 2 ;;
    --attestation) attestation="${2:-}"; shift 2 ;;
    --api-fixture) api_fixture="${2:-}"; shift 2 ;;
    --released-checkout) released_checkout="${2:-}"; shift 2 ;;
    --offline-test) offline_test="true"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "release-evidence: FAIL (unknown argument: $1)" >&2; exit 2 ;;
  esac
done

refuse() { echo "release-evidence: REFUSED ($1)${2:+: $2}" >&2; exit 1; }

if [[ -z "${commit}" ]]; then
  refuse "missing-release-commit" "--release-commit is required"
fi
if ! git cat-file -e "${commit}^{commit}" 2>/dev/null; then
  refuse "release-commit-unknown" "${commit} is not a commit in this checkout"
fi
released_tree="$(git rev-parse "${commit}^{tree}")"
echo "release-evidence: released commit ${commit} tree ${released_tree}"

if [[ -z "${attestation}" ]]; then
  if [[ "${offline_test}" == "true" ]]; then
    refuse "offline-test-needs-attestation" "--offline-test also needs --attestation"
  fi
  if ! command -v gh >/dev/null 2>&1; then
    refuse "gh-unavailable" "the release lane reads the artifact back through gh"
  fi
  work="${artifact_dir:-$(mktemp -d)}"
  mkdir -p "${work}"

  pr_number="$(gh api "repos/${repo_slug}/commits/${commit}/pulls" --jq '.[0].number' 2>/dev/null || true)"
  if [[ -z "${pr_number}" || "${pr_number}" == "null" ]]; then
    refuse "no-pull-request-for-release" \
      "no pull request is associated with ${commit}, so no protected attestation can exist for this content"
  fi
  head_sha="$(gh api "repos/${repo_slug}/pulls/${pr_number}" --jq '.head.sha' 2>/dev/null || true)"
  if [[ -z "${head_sha}" || "${head_sha}" == "null" ]]; then
    refuse "pull-request-head-unreadable" "pull request ${pr_number} has no readable head"
  fi
  run_id="$(gh run list --repo "${repo_slug}" \
    --workflow protected-evidence-attestation.yml --commit "${head_sha}" --limit 20 \
    --json databaseId,event,conclusion \
    --jq '[.[] | select(.event == "pull_request" and .conclusion == "success")][0].databaseId' \
    2>/dev/null || true)"
  if [[ -z "${run_id}" || "${run_id}" == "null" ]]; then
    refuse "no-protected-attestation-run" \
      "pull request ${pr_number} head ${head_sha} has no successful protected attestation run, so there is no evidence to bind"
  fi
  echo "release-evidence: pull request ${pr_number} head ${head_sha} run ${run_id}"
  if ! gh run download "${run_id}" --repo "${repo_slug}" --dir "${work}" >/dev/null 2>&1; then
    refuse "artifact-download-failed" "run ${run_id} produced no downloadable attestation artifact"
  fi
  attestation="$(find "${work}" -name 'execution-attestation.json' -type f | head -n 1)"
  if [[ -z "${attestation}" ]]; then
    refuse "attestation-artifact-missing" "run ${run_id} carries no execution-attestation.json"
  fi
fi

gate_args=(
  --attestation "${attestation}"
  --repo-slug "${repo_slug}"
  --released-head "${commit}"
  --released-tree "${released_tree}"
  --released-checkout "${released_checkout}"
)
if [[ "${offline_test}" == "true" ]]; then
  if [[ -z "${api_fixture}" ]]; then
    refuse "offline-test-needs-fixture" "--offline-test also needs --api-fixture"
  fi
  gate_args+=(--api-fixture "${api_fixture}" --offline-test)
else
  gate_args+=(--api)
fi

python3 scripts/attestation/attestation_gate.py release "${gate_args[@]}"
