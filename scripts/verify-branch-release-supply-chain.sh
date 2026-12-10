#!/usr/bin/env bash
set -euo pipefail

# Verifies the TableTheory release-lane scaffolding:
# - one lane: staging -> premain -> main -> staging
# - full gov-infra rubric only on staging PRs and workflow_dispatch
# - lightweight release hygiene on premain/main PRs and workflow_dispatch
# - direct protected-branch PRs with strict live-ref provenance; no merge queue
# - premain cuts RCs; main cuts stable releases only
# - no post-stable CI direct-push sync to protected branches
#
# This is a deterministic grep-based check, not a full YAML parser.

failures=0

fail() {
  echo "branch-release: $1"
  failures=$((failures + 1))
}

require_file() {
  local path="$1"
  if [[ ! -f "${path}" ]]; then
    fail "missing ${path}"
  fi
}

require_fixed() {
  local needle="$1"
  local path="$2"
  local message="$3"

  grep -Fq -- "${needle}" "${path}" || fail "${message}"
}

forbid_fixed() {
  local needle="$1"
  local path="$2"
  local message="$3"

  if grep -Fq -- "${needle}" "${path}"; then
    fail "${message}"
  fi
}

require_regex() {
  local pattern="$1"
  local path="$2"
  local message="$3"

  grep -Eq -- "${pattern}" "${path}" || fail "${message}"
}

required_files=(
  "docs/development/planning/theorydb-branch-release-policy.md"
  "docs/development/planning/theorydb-release-cycle-recovery-1.9.3.md"
  "docs/development/planning/templates/high-risk-branch-release-policy.template.md"
  ".github/workflows/quality-gates.yml"
  ".github/workflows/release-hygiene.yml"
  ".github/workflows/prerelease.yml"
  ".github/workflows/prerelease-pr.yml"
  ".github/workflows/release.yml"
  ".github/workflows/release-pr.yml"
  "release-please-config.premain.json"
  "release-please-config.json"
  ".release-please-manifest.json"
  "scripts/verify-go-semantic-import-version.sh"
  "scripts/prepare-release-package-versions.py"
  "scripts/verify-release-package-version-assets.py"
  "scripts/verify-release-package-version-build.sh"
  "scripts/verify-main-release-pr-postcondition.sh"
  "scripts/verify-prerelease-pr-postcondition.sh"
  "scripts/verify-premain-pending-stable-repair.sh"
  "scripts/verify-release-lane-provenance.sh"
  "scripts/verify-promotion-release-driver.sh"
  "scripts/verify-release-created-postcondition.sh"
  "scripts/create-stable-release-pr.py"
  "scripts/test-release-pr-tool-policy.sh"
  "scripts/watch-release-cycle.sh"
)

for path in "${required_files[@]}"; do
  require_file "${path}"
done

# TACTICAL (replaced-by-wave): materialization fidelity, see factory docs/049
# AGENTS.md is materialized content and may be untracked/gitignored, so a CI
# checkout may legitimately not contain it. PASS when it exists on disk OR when
# a gitignore rule covers it; FAIL only when neither holds (merge-order
# independent with the untrack PR that introduces the .gitignore rule).
if [[ ! -f "AGENTS.md" ]] && ! git check-ignore -q --no-index -- AGENTS.md 2>/dev/null; then
  fail "missing AGENTS.md (materialized content absent and no gitignore rule covers it)"
fi

retired_files=(
  "scripts/prepare-stable-promotion.sh"
  "scripts/sync-post-stable-release-baselines.sh"
  "scripts/release-please-cli"
)

for path in "${retired_files[@]}"; do
  if [[ -e "${path}" ]]; then
    fail "${path} must remain retired; use deterministic stable Release PRs and normal main -> staging PR backmerges"
  fi
  grep_targets=(
    AGENTS.md
    docs/development/planning/theorydb-branch-release-policy.md
    docs/development/planning/theorydb-release-cycle-recovery-1.9.3.md
    docs/development/planning/templates/high-risk-branch-release-policy.template.md
    .github/workflows
  )
  if [[ "${path}" != "scripts/release-please-cli" ]]; then
    grep_targets+=(scripts/test-release-*.sh)
  fi
  if grep -RInF "${path}" "${grep_targets[@]}" >/dev/null 2>&1; then
    fail "${path} must not be referenced by release docs or workflows after retirement"
  fi
done

if [[ -f "scripts/watch-release-cycle.sh" ]]; then
  require_fixed "isDraft" "scripts/watch-release-cycle.sh" \
    "watch-release-cycle must check GitHub release draft state for --tag"
  require_fixed "publishedAt" "scripts/watch-release-cycle.sh" \
    "watch-release-cycle must check GitHub release publishedAt for --tag"
  require_fixed "git/ref/tags" "scripts/watch-release-cycle.sh" \
    "watch-release-cycle must check git tag refs for --tag"
  require_fixed "untagged-" "scripts/watch-release-cycle.sh" \
    "watch-release-cycle must reject untagged draft release URLs for --tag"
  require_fixed "targetCommitish" "scripts/watch-release-cycle.sh" \
    "watch-release-cycle must compare release targetCommitish with the tag ref"
fi

if [[ -f ".github/workflows/quality-gates.yml" ]]; then
  q=".github/workflows/quality-gates.yml"
  require_fixed "pull_request:" "${q}" \
    "quality-gates must run on pull_request"
  forbid_fixed "merge_group:" "${q}" \
    "quality-gates must not use the prohibited merge-queue event"
  require_fixed 'branches: ["staging"]' "${q}" \
    "quality-gates pull_request must target staging only"
  require_fixed "workflow_dispatch:" "${q}" \
    "quality-gates must support workflow_dispatch"
  # Verify-only: the gates run on the production host and CI verifies the
  # input-bound record. The pre-merge floor legs the retired language matrices
  # used to provide (the oldest supported Node and Python lines, and the newest
  # ones) are verified here as tracked floor records, so a broken floor on any
  # supported line still blocks the merge.
  # The product gates are produced inside the contained Linux arm64 toolchain, so
  # the lane asks for the profile the record declares; `examples-local` keeps the
  # host profile because it is the one gate that declares host execution.
  require_fixed "bash scripts/evidence/verify-gate.sh --gate rubric --profile linux-arm64" "${q}" \
    "quality-gates must verify the recorded rubric"
  require_fixed "bash scripts/evidence/verify-gate.sh --gate py --profile floor-py3.12" "${q}" \
    "quality-gates must verify the recorded Python 3.12 floor"
  require_fixed "bash scripts/evidence/verify-gate.sh --gate ts --profile floor-node22" "${q}" \
    "quality-gates must verify the recorded Node 22 floor"
  require_fixed "bash scripts/evidence/verify-gate.sh --gate py --profile floor-py3.15" "${q}" \
    "quality-gates must verify the recorded Python 3.15 floor"
  require_fixed "bash scripts/evidence/verify-gate.sh --gate ts --profile floor-node26" "${q}" \
    "quality-gates must verify the recorded Node 26 floor"
  require_fixed "bash scripts/evidence/verify-gate.sh --gate go-integration --profile linux-arm64" "${q}" \
    "quality-gates must verify the recorded Linux Go integration floor"
  if grep -Eq 'run:\s*make rubric' "${q}"; then
    fail "quality-gates must not execute the rubric; CI verifies the recorded result"
  fi
  for unprovisioned in "actions/setup-go@" "actions/setup-node@" "actions/setup-python@" "actions/upload-artifact@"; do
    if grep -Fq -- "${unprovisioned}" "${q}"; then
      fail "quality-gates must not provision or upload ${unprovisioned}; verification reads a committed record"
    fi
  done
  legacy_evidence_path="hgm""-infra/evidence"
  if grep -Fq "${legacy_evidence_path}" "${q}"; then
    fail "quality-gates must not reference legacy governance evidence"
  fi
  if grep -Eq '^[[:space:]]*push:' "${q}"; then
    fail "quality-gates must not run on push"
  fi
  if grep -Eq 'branches:.*premain|branches:.*main' "${q}"; then
    fail "quality-gates must not target premain/main PRs"
  fi
  if grep -Fq "RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION" "${q}"; then
    fail "quality-gates must not carry premain/main pending-promotion logic"
  fi
fi

require_fixed "mode=premain-rc-repair" "scripts/lib/release-cycle-core.sh" \
  "release-cycle-state must expose verified in-flight premain RC repair mode"
require_fixed "origin/premain does not contain origin/staging" "scripts/lib/release-cycle-core.sh" \
  "release-cycle-state must prove premain contains staging before accepting RC repair into staging"
require_fixed "mode=staging-rc-followup-repair" "scripts/lib/release-cycle-core.sh" \
  "release-cycle-state must expose verified staging RC follow-up repair mode"
require_fixed "scripts/verify-go-semantic-import-version.sh" "scripts/verify-release-cycle-state.sh" \
  "release-cycle-state must verify Go semantic import path against manifest major"
require_fixed "scripts/verify-go-semantic-import-version.sh" "scripts/verify-builds.sh" \
  "build verification must include Go semantic import versioning"

if [[ -f ".github/workflows/release-hygiene.yml" ]]; then
  h=".github/workflows/release-hygiene.yml"
  require_fixed 'branches: ["premain", "main"]' "${h}" \
    "release-hygiene must target premain and main PRs"
  forbid_fixed "merge_group:" "${h}" \
    "release-hygiene must not use the prohibited merge-queue event"
  # Single-source gate (operator ruling 2026-10-12): every check in the workflow
  # executes from ONE checkout of the promoted head. The retired base-SHA second
  # checkout, the verifier-source selector, and its marker negotiation must not
  # come back, so the workflow can no longer be blocked by an older base-branch
  # copy of its own verifiers.
  require_fixed "scripts/verify-release-lane-provenance.sh" "${h}" \
    "release-hygiene must verify release-lane same-repository provenance"
  forbid_fixed "trusted-release" "${h}" \
    "release-hygiene must not reintroduce the retired second checkout"
  forbid_fixed "VERIFIER_ROOT" "${h}" \
    "release-hygiene must not reintroduce verifier-source indirection"
  forbid_fixed "--queue-freshness" "${h}" \
    "release-hygiene must not bypass strict live-ref freshness"
  require_fixed "github.event.pull_request.head.sha" "${h}" \
    "release-hygiene must check out the PR head by exact SHA"
  require_fixed "persist-credentials: false" "${h}" \
    "release-hygiene checkouts must not persist GitHub credentials"
  require_fixed 'HEAD_REPOSITORY: ${{ github.event.pull_request.head.repo.full_name }}' "${h}" \
    "release-hygiene must pass PR head repository metadata to provenance guard"
  require_fixed 'BASE_REPOSITORY: ${{ github.event.pull_request.base.repo.full_name }}' "${h}" \
    "release-hygiene must pass PR base repository metadata to provenance guard"
  require_fixed 'release-please--branches--premain' "scripts/verify-release-lane-provenance.sh" \
    "release-hygiene must explicitly gate generated premain release-please PRs"
  require_fixed 'release-please--branches--main' "scripts/verify-release-lane-provenance.sh" \
    "release-hygiene must explicitly gate generated main release-please PRs"
  require_fixed "scripts/verify-release-cycle-state.sh" "${h}" \
    "release-hygiene must verify release-cycle state"
  require_fixed 'RELEASE_CYCLE_REPO_ROOT: ${{ github.workspace }}' "${h}" \
    "release-hygiene must point the release-cycle verifier at the single head checkout"
  require_fixed "RELEASE_CYCLE_REPO_ROOT" "scripts/verify-release-cycle-state.sh" \
    "release-cycle-state verifier must support an explicit target repo root"
  require_fixed "scripts/verify-branch-release-supply-chain.sh" "${h}" \
    "release-hygiene must verify release supply-chain scaffolding"
  require_fixed "--forbid-rc-only" "${h}" \
    "release-hygiene must forbid RC-shaped main Release PRs"
  require_fixed "scripts/verify-promotion-release-driver.sh" "${h}" \
    "release-hygiene must verify human promotion release drivers"
  require_fixed "steps.context.outputs.base_ref == 'premain' && steps.context.outputs.head_ref == 'staging'" "${h}" \
    "release-hygiene must run the release driver guard on staging -> premain PRs"
  require_fixed "steps.context.outputs.base_ref == 'main' && steps.context.outputs.head_ref == 'premain'" "${h}" \
    "release-hygiene must run the release driver guard on premain -> main PRs"
  require_fixed "bash scripts/verify-promotion-release-driver.sh" "${h}" \
    "release-hygiene must run the promotion driver from the head checkout"
  require_fixed "github.event_name == 'workflow_dispatch'" "${h}" \
    "release-hygiene must retain read-only manual dispatch validation"
  # A generated release pull request is opened with GITHUB_TOKEN, so its
  # pull_request runs arrive in an approval-required state. The dispatch is the
  # lane's early head-bound verdict and never satisfies the ruleset; the eligible
  # run is the code-owner review. The dispatch must be bound to the pull request
  # head before any check runs, or the context would attest a tree the pull
  # request does not contain.
  require_fixed "pull_request_review:" "${h}" \
    "release-hygiene must also run on the eligible pull_request_review event"
  require_fixed "types: [submitted]" "${h}" \
    "release-hygiene must run pull_request_review for submitted reviews only"
  require_fixed "release_pr_number" "${h}" \
    "release-hygiene dispatch must name the generated release pull request"
  require_fixed "scripts/resolve-release-pr-head.sh" "${h}" \
    "release-hygiene dispatch must bind the run to the generated release PR head"
  require_fixed "scripts/verify-release-pr-check-lane.sh" "${h}" \
    "release-hygiene must verify the generated release PR check lane"
  if grep -Fq "secrets.RELEASE_PLEASE_TOKEN" "${h}"; then
    fail "release-hygiene must not expose release-please token"
  fi
  if grep -Eq 'make rubric|verify-rubric' "${h}"; then
    fail "release-hygiene must not run the full rubric"
  fi
fi

# The standalone language matrices are retired: their coverage lives in the
# evidence record, and a re-appearing workflow would re-execute a suite on a
# push or a promotion pull request.
for retired in python.yml typescript.yml unit-cover.yml codeql.yml examples-local.yml; do
  if [[ -e ".github/workflows/${retired}" ]]; then
    fail ".github/workflows/${retired} must stay deleted; its coverage lives in the evidence record"
  fi
done

for doc in \
  "AGENTS.md" \
  "docs/development/planning/theorydb-branch-release-policy.md" \
  "docs/development/planning/theorydb-release-cycle-recovery-1.9.3.md" \
  "docs/development/planning/templates/high-risk-branch-release-policy.template.md"; do
  [[ -f "${doc}" ]] || continue
  require_fixed "staging -> premain -> main -> staging" "${doc}" \
    "${doc} must describe the one release lane"
done

require_fixed "tag_name was used by an immutable release" \
  "docs/development/planning/theorydb-branch-release-policy.md" \
  "branch release policy must document immutable release tag-name reuse recovery"
require_fixed "one-time-use" \
  "docs/development/planning/theorydb-branch-release-policy.md" \
  "branch release policy must name one-time-use immutable release versions"
# TACTICAL (replaced-by-wave): materialization fidelity, see factory docs/049
# AGENTS.md may be absent in CI (materialized, untracked); gate the content
# greps on file presence and do not count failures when it is absent.
if [[ -f "AGENTS.md" ]]; then
  require_fixed "Do not manually recreate tags" "AGENTS.md" \
    "AGENTS.md must prohibit manual tag recreation during release recovery"
  require_fixed "Release-As: 1.9.3-rc.1" "AGENTS.md" \
    "AGENTS.md must document the THE-1869 1.9.3 recovery footer"
else
  echo "SKIP (replaced-by-wave): AGENTS.md materialized/absent in CI; content claims pending relocation to a tracked gov-infra surface"
fi
require_fixed "tag_name was used by an immutable release" \
  "docs/development/planning/templates/high-risk-branch-release-policy.template.md" \
  "high-risk branch policy template must include immutable release reuse recovery"
require_fixed "Release-As:" \
  "docs/development/planning/templates/high-risk-branch-release-policy.template.md" \
  "high-risk branch policy template must document release-please Release-As version recovery"

if grep -RInE 'two release lanes|separate release lanes' \
  AGENTS.md docs/development/planning/theorydb-branch-release-policy.md \
  docs/development/planning/theorydb-release-cycle-recovery-1.9.3.md \
  docs/development/planning/templates/high-risk-branch-release-policy.template.md; then
  fail "docs must not describe TableTheory as having two release lanes"
fi

if [[ -f ".github/workflows/prerelease.yml" ]]; then
  p=".github/workflows/prerelease.yml"
  require_regex 'branches:.*premain' "${p}" \
    "prerelease workflow must target premain"
  require_regex 'googleapis/release-please-action@[0-9a-fA-F]{40}.*\bv5\b' "${p}" \
    "prerelease workflow must pin release-please v5 by commit SHA"
  require_regex 'contents:\s*write' "${p}" \
    "prerelease workflow must request contents: write"
  require_regex 'config-file:\s*release-please-config\.premain\.json' "${p}" \
    "prerelease workflow must reference release-please-config.premain.json"
  require_regex 'manifest-file:\s*\.release-please-manifest\.json' "${p}" \
    "prerelease workflow must reference the single release-please manifest"
  require_fixed "scripts/verify-release-cycle-state.sh" "${p}" \
    "prerelease workflow must verify release-cycle state before release-please"
  require_fixed "scripts/verify-branch-version-sync.sh" "${p}" \
    "prerelease workflow must verify branch version sync before release-please"
  require_fixed "scripts/verify-premain-pending-stable-repair.sh" "${p}" \
    "prerelease workflow must classify pending stable repair before release-please"
  require_fixed "pending_stable_repair != 'true'" "${p}" \
    "prerelease workflow must skip prerelease publication during pending stable repair"
  require_fixed "pending stable repair accepted; skipping prerelease publication" "${p}" \
    "prerelease workflow must log pending stable repair no-op"
  require_regex 'release_created' "${p}" \
    "prerelease workflow must use release-please outputs"
  require_fixed "scripts/verify-release-created-postcondition.sh" "${p}" \
    "prerelease workflow must require release_created/tag_name on generated RC release PR merges"
  require_fixed "generated RC release PR merge" "scripts/verify-release-created-postcondition.sh" \
    "release-created postcondition must classify generated RC release PR merges"
  require_fixed "release_created=false" "scripts/verify-release-created-postcondition.sh" \
    "release-created postcondition must fail release_created=false for generated release PR merges"
  require_fixed "prerelease-pr.yml must require the generated RC release-please PR" "scripts/verify-release-created-postcondition.sh" \
    "prerelease publish postcondition must classify plain staging -> premain merges as PR-generation setup"
  require_regex 'pushd ts' "${p}" \
    "prerelease workflow must package TypeScript from ts/"
  require_fixed "scripts/prepare-release-package-versions.py --tag-name" "${p}" \
    "prerelease workflow must stamp TS/Py versions from tag_name before packaging"
  require_fixed "scripts/verify-release-package-version-assets.py" "${p}" \
    "prerelease workflow must verify TS/Py asset metadata matches tag_name"
  require_regex 'npm pack --pack-destination \.\./release-assets' "${p}" \
    "prerelease workflow must attach TypeScript npm pack artifact"
  require_regex 'python -m build --outdir \.\./release-assets' "${p}" \
    "prerelease workflow must attach Python wheel/sdist artifacts"
  require_regex 'actions/setup-go@[0-9a-fA-F]{40}' "${p}" \
    "prerelease workflow must set up Go for the CLI release asset build"
  require_fixed './cmd/tabletheory' "${p}" \
    "prerelease workflow must build the tabletheory CLI as a release asset"
  require_fixed 'release-assets/tabletheory-${os}-${arch}' "${p}" \
    "prerelease workflow must attach tabletheory CLI binaries per os/arch"
  require_fixed 'tabletheory-SHA256SUMS.txt' "${p}" \
    "prerelease workflow must publish CLI binary checksums"
  require_regex 'gh release upload' "${p}" \
    "prerelease workflow must upload release assets"
fi

if [[ -f ".github/workflows/prerelease-pr.yml" ]]; then
  pp=".github/workflows/prerelease-pr.yml"
  require_regex 'branches:.*premain' "${pp}" \
    "prerelease-pr workflow must target premain"
  require_regex 'googleapis/release-please-action@[0-9a-fA-F]{40}.*\bv5\b' "${pp}" \
    "prerelease-pr workflow must pin release-please v5 by commit SHA"
  require_regex 'config-file:\s*release-please-config\.premain\.json' "${pp}" \
    "prerelease-pr workflow must reference release-please-config.premain.json"
  require_regex 'manifest-file:\s*\.release-please-manifest\.json' "${pp}" \
    "prerelease-pr workflow must reference the single release-please manifest"
  require_fixed "scripts/verify-release-cycle-state.sh" "${pp}" \
    "prerelease-pr workflow must verify release-cycle state before release-please"
  require_fixed "scripts/verify-branch-version-sync.sh" "${pp}" \
    "prerelease-pr workflow must verify branch version sync before release-please"
  require_fixed "scripts/verify-premain-pending-stable-repair.sh" "${pp}" \
    "prerelease-pr workflow must classify pending stable repair before release-please"
  require_fixed "pending_stable_repair != 'true'" "${pp}" \
    "prerelease-pr workflow must skip RC PR generation during pending stable repair"
  require_fixed "pending stable repair accepted; skipping RC PR generation" "${pp}" \
    "prerelease-pr workflow must log pending stable repair no-op"
  require_regex 'skip-github-release:\s*true' "${pp}" \
    "prerelease-pr workflow must set skip-github-release: true"
  require_fixed "scripts/verify-prerelease-pr-postcondition.sh" "${pp}" \
    "prerelease-pr workflow must require an open generated RC release-please PR"
  require_fixed "No user facing commits" "scripts/verify-prerelease-pr-postcondition.sh" \
    "prerelease PR postcondition must treat release-please no-op as a failed gate"
fi

if [[ -f ".github/workflows/release.yml" ]]; then
  r=".github/workflows/release.yml"
  require_regex 'branches:.*main' "${r}" \
    "release workflow must target main"
  require_regex 'googleapis/release-please-action@[0-9a-fA-F]{40}.*\bv5\b' "${r}" \
    "release workflow must pin release-please v5 by commit SHA"
  require_regex 'contents:\s*write' "${r}" \
    "release workflow must request contents: write"
  require_regex 'config-file:\s*release-please-config\.json' "${r}" \
    "release workflow must reference release-please-config.json"
  require_regex 'manifest-file:\s*\.release-please-manifest\.json' "${r}" \
    "release workflow must reference .release-please-manifest.json"
  require_fixed "scripts/verify-release-cycle-state.sh" "${r}" \
    "release workflow must verify release-cycle state before release-please"
  require_fixed "RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true" "${r}" \
    "release workflow must explicitly verify pending stable promotion mode"
  require_fixed "pending_stable_promotion" "${r}" \
    "release workflow must classify pending stable promotion"
  require_fixed "stable release creation is skipped" "${r}" \
    "release workflow must skip stable release creation during pending promotion"
  require_fixed "steps.cycle.outputs.pending_stable_promotion != 'true'" "${r}" \
    "release workflow must gate stable release publication on strict release-cycle state"
  require_regex 'missing tag_name output' "${r}" \
    "release workflow must fail asset/publish steps when tag_name is missing"
  require_regex 'release_created' "${r}" \
    "release workflow must use release-please outputs"
  require_fixed "scripts/verify-release-created-postcondition.sh" "${r}" \
    "release workflow must require release_created/tag_name on generated stable release PR merges"
  require_fixed "generated stable release PR merge" "scripts/verify-release-created-postcondition.sh" \
    "release-created postcondition must classify generated stable release PR merges"
  require_fixed "release-pr.yml must require the deterministic stable Release PR" "scripts/verify-release-created-postcondition.sh" \
    "stable publish postcondition must classify plain premain -> main promotions as PR-generation setup"
  require_fixed "main stable publish workflow observed an RC-shaped release message" "scripts/verify-release-created-postcondition.sh" \
    "stable publish postcondition must forbid RC-shaped main releases"
  require_regex 'pushd ts' "${r}" \
    "release workflow must package TypeScript from ts/"
  require_fixed "scripts/prepare-release-package-versions.py --tag-name" "${r}" \
    "release workflow must stamp TS/Py versions from tag_name before packaging"
  require_fixed "scripts/verify-release-package-version-assets.py" "${r}" \
    "release workflow must verify TS/Py asset metadata matches tag_name"
  require_regex 'npm pack --pack-destination \.\./release-assets' "${r}" \
    "release workflow must attach TypeScript npm pack artifact"
  require_regex 'python -m build --outdir \.\./release-assets' "${r}" \
    "release workflow must attach Python wheel/sdist artifacts"
  require_regex 'actions/setup-go@[0-9a-fA-F]{40}' "${r}" \
    "release workflow must set up Go for the CLI release asset build"
  require_fixed './cmd/tabletheory' "${r}" \
    "release workflow must build the tabletheory CLI as a release asset"
  require_fixed 'release-assets/tabletheory-${os}-${arch}' "${r}" \
    "release workflow must attach tabletheory CLI binaries per os/arch"
  require_fixed 'tabletheory-SHA256SUMS.txt' "${r}" \
    "release workflow must publish CLI binary checksums"
  require_regex 'gh release upload' "${r}" \
    "release workflow must upload release assets"
  if grep -Fq "SYNC_RELEASE_BASELINE" "${r}"; then
    fail "release workflow must not configure post-stable direct-push sync"
  fi
  if grep -Fq "gh release create" "${r}"; then
    fail "release workflow must not hand-create releases for existing tags"
  fi
  if grep -Fq "inputs.tag_name" "${r}"; then
    fail "release workflow must not expose manual tag-name release mutation"
  fi
fi

if [[ -f ".github/workflows/release-pr.yml" ]]; then
  rp=".github/workflows/release-pr.yml"
  require_regex 'branches:.*main' "${rp}"     "release-pr workflow must target main"
  if grep -Fq "googleapis/release-please-action" "${rp}"; then
    fail "release-pr workflow must not use release-please-action for stable PR generation"
  fi
  if grep -Fq "scripts/release-please-cli" "${rp}"; then
    fail "release-pr workflow must not depend on release-please CLI for stable PR generation"
  fi
  if grep -Fq -- "--release-as" "${rp}"; then
    fail "release-pr workflow must not rely on release-please release-as for stable PR generation"
  fi
  if grep -Fq ".release-please-manifest.premain.json" "${rp}"; then
    fail "release-pr workflow must not reference retired .release-please-manifest.premain.json"
  fi
  require_fixed "persist-credentials: false" "${rp}"     "release-pr checkout must not persist GitHub credentials"
  require_fixed "scripts/create-stable-release-pr.py" "${rp}"     "release-pr workflow must create the stable Release PR deterministically"
  require_fixed "--head release-please--branches--main" "${rp}"     "release-pr workflow must use the canonical stable release branch"
  require_fixed "scripts/verify-release-cycle-state.sh" "${rp}"     "release-pr workflow must verify release-cycle state before stable PR generation"
  require_fixed "RELEASE_CYCLE_ALLOW_PENDING_STABLE_PROMOTION=true" "${rp}"     "release-pr workflow must explicitly allow pending stable promotion verification"
  require_fixed "pending stable promotion accepted for stable Release PR generation" "${rp}"     "release-pr workflow must document pending promotion PR generation"
  require_fixed "steps.cycle.outputs.pending_stable_promotion == 'true'" "${rp}"     "release-pr workflow must gate stable PR creation on pending promotion"
  require_fixed "single-manifest pending stable promotion did not compute a stable release-as" "${rp}"     "release-pr workflow must fail if pending promotion has no stable version"
  require_fixed "steps.version.outputs.release_as" "${rp}"     "release-pr workflow must use the stable version computed from the RC baseline"
  require_fixed "--forbid-rc-only" "${rp}"     "release-pr workflow must forbid RC-shaped main Release PRs"
  require_fixed "scripts/verify-main-release-pr-postcondition.sh" "${rp}"     "release-pr workflow must verify the stable Release PR postcondition"
fi

if [[ -f "scripts/create-stable-release-pr.py" ]]; then
  stable_pr_generator="scripts/create-stable-release-pr.py"
  require_fixed "stable_pull_request_body" "${stable_pr_generator}" \
    "stable Release PR generator must create a Release Please-compatible body"
  require_fixed "autorelease: pending" "${stable_pr_generator}" \
    "stable Release PR generator must apply the Release Please pending label"
  require_fixed "createCommitOnBranch" "${stable_pr_generator}" \
    "stable Release PR generator must create the release commit through GitHub's signed commit path"
  require_fixed "expectedHeadOid" "${stable_pr_generator}" \
    "stable Release PR generator must use GitHub branch-head lease protection"
  require_fixed "GitHub did not report a verified signature" "${stable_pr_generator}" \
    "stable Release PR generator must reject unsigned generated commits"
  require_fixed "create_or_reset_branch" "${stable_pr_generator}" \
    "stable Release PR generator must replace stale generated branch heads before creating the signed commit"
fi

if [[ -f "scripts/verify-main-release-pr-postcondition.sh" ]]; then
  postcondition="scripts/verify-main-release-pr-postcondition.sh"
  require_fixed "expected version must be stable X.Y.Z" "${postcondition}" \
    "main Release PR postcondition must reject RC-valued expected versions"
  require_fixed "advertises an RC version" "${postcondition}" \
    "main Release PR postcondition must reject open RC-valued main release PRs"
  require_fixed "--forbid-rc-only" "${postcondition}" \
    "main Release PR postcondition must support read-only RC-only checks"
  for path in \
    ".release-please-manifest.json" \
    "CHANGELOG.md"; do
    require_fixed "${path}" "${postcondition}" \
      "main Release PR postcondition must require ${path}"
  done
  require_fixed "autorelease: pending" "${postcondition}" \
    "main Release PR postcondition must require the Release Please pending label"
  require_fixed "release-note delimiters" "${postcondition}" \
    "main Release PR postcondition must require a Release Please-compatible body"
fi

if [[ -f "scripts/verify-promotion-release-driver.sh" ]]; then
  driver="scripts/verify-promotion-release-driver.sh"
  require_fixed "staging -> premain promotion lacks a release-eligible conventional" "${driver}" \
    "promotion release driver guard must fail staging -> premain no-driver PRs"
  require_fixed "premain -> main pending stable promotion" "${driver}" \
    "promotion release driver guard must validate premain -> main pending stable promotion"
  require_fixed "Release-As footers must be RC-shaped" "${driver}" \
    "promotion release driver guard must require RC-shaped Release-As for premain promotions"
  require_fixed "Release-As footers must be stable X.Y.Z" "${driver}" \
    "promotion release driver guard must reject RC-shaped Release-As for main promotions"
  require_fixed "No user facing commits" "${driver}" \
    "promotion release driver guard must name release-please no-op as a failed precondition"
  require_fixed "do not use tags, resets, manual manifests" "${driver}" \
    "promotion release driver guard must instruct normal PR-flow remediation"
  require_fixed "X.Y.Z-rc or X.Y.Z-rc.N" "${driver}" \
    "promotion release driver guard must accept release-please first RC and numbered later RC syntax"
  require_fixed "newest Release-As footer wins" "${driver}" \
    "promotion release driver guard must match release-please Release-As supersession"
fi

if [[ -f "scripts/verify-release-lane-provenance.sh" ]]; then
  provenance="scripts/verify-release-lane-provenance.sh"
  require_fixed "release-lane PRs must be same-repository" "${provenance}" \
    "release-lane provenance guard must reject fork/name-spoofed PRs"
  require_fixed "does not match same-repository refs/heads" "${provenance}" \
    "release-lane provenance guard must require exact live branch SHAs"
  forbid_fixed "--queue-freshness" "${provenance}" \
    "release-lane provenance guard must not expose a merge-queue freshness bypass"
  require_fixed "-rc(\\.[0-9]+)?" "${provenance}" \
    "release-lane provenance guard must accept release-please first RC and numbered later RC PR titles"
fi

if [[ -f "scripts/verify-prerelease-pr-postcondition.sh" ]]; then
  prerelease_postcondition="scripts/verify-prerelease-pr-postcondition.sh"
  require_fixed "release-please--branches--premain" "${prerelease_postcondition}" \
    "prerelease PR postcondition must require the generated premain head branch"
  require_fixed "rc_title_re = re.compile" "${prerelease_postcondition}" \
    "prerelease PR postcondition must require RC-shaped release titles"
  require_fixed "-rc(?:\\.\\d+)?" "${prerelease_postcondition}" \
    "prerelease PR postcondition must accept release-please first RC and numbered later RC version syntax"
  require_fixed ".release-please-manifest.json" "${prerelease_postcondition}" \
    "prerelease PR postcondition must require the single manifest"
fi

if [[ -f "scripts/verify-premain-pending-stable-repair.sh" ]]; then
  premain_repair="scripts/verify-premain-pending-stable-repair.sh"
  require_fixed "origin/main" "${premain_repair}" \
    "premain pending-stable repair verifier must compare against origin/main"
  require_fixed "scripts/create-stable-release-pr.py" "${premain_repair}" \
    "premain pending-stable repair verifier must require deterministic stable PR support"
  require_fixed "premain != main" "${premain_repair}" \
    "premain pending-stable repair verifier must require exact RC equality"
fi

if grep -RInF "SYNC_RELEASE_BASELINE" .github/workflows; then
  fail "workflows must not configure post-stable baseline sync"
fi

if grep -RInE 'git[[:space:]].*push.*(refs/heads/)?(main|premain|staging)|gh[[:space:]]+api[[:space:]].*(git/refs|contents).*(main|premain|staging)' \
  .github/workflows scripts | grep -v 'verify-release-cycle-state.sh'; then
  fail "release automation contains direct protected branch mutation"
fi

if [[ -f "ts/package.json" ]]; then
  require_regex '"private"\s*:\s*true' "ts/package.json" \
    "ts/package.json must remain private (no npm publishing)"

  for cfg in "release-please-config.premain.json" "release-please-config.json"; do
    [[ -f "${cfg}" ]] || continue
    if grep -Fq '"extra-files"' "${cfg}"; then
      fail "${cfg}: must not use extra-files for tag-derived SDK package versions"
    fi
    if grep -Eq 'ts/package(-lock)?\.json|py/src/tabletheory_py/version\.json|\.release-please-manifest\.premain\.json' "${cfg}"; then
      fail "${cfg}: must not list SDK versions or retired prerelease manifest as release-please extra files"
    fi
  done
fi

for cfg in "release-please-config.json" "release-please-config.premain.json"; do
  [[ -f "${cfg}" ]] || continue
  if ! CFG="${cfg}" python3 - <<'PY'
import json
import os
from pathlib import Path

config = json.loads(Path(os.environ["CFG"]).read_text(encoding="utf-8"))
if config.get("packages", {}).get(".") != {}:
    raise SystemExit(1)
PY
  then
    fail "${cfg} must leave SDK/package versioning to tag-derived release-build scripts"
  fi
done

if [[ -f "py/pyproject.toml" ]]; then
  for cfg in "release-please-config.premain.json" "release-please-config.json"; do
    [[ -f "${cfg}" ]] || continue
    if grep -Fq "py/src/tabletheory_py/version.json" "${cfg}"; then
      fail "${cfg}: must not bump py/src/tabletheory_py/version.json through release-please"
    fi
  done
fi

# --- Release/publishing trust boundaries (TTSEC-M0-T2..T6) --------------------
# These are grep/py assertions only. This verifier runs against the PR head in
# release-hygiene, so it must never execute a PR-head script; behavioral
# coverage for the same guards lives in the focused test scripts referenced
# below and runs in the staging rubric (scripts/verify-rubric.sh).

# TTSEC-M0-T2: same-repository head ownership + deterministic commit identity.
if [[ -f "scripts/create-stable-release-pr.py" ]]; then
  gen_t2="scripts/create-stable-release-pr.py"
  require_fixed "deterministic_expected_tree" "${gen_t2}" \
    "stable Release PR generator must derive a deterministic tree for a reused commit"
  require_fixed "commit_signer_is_automation" "${gen_t2}" \
    "stable Release PR generator must bind a reused commit to the expected automation signer"
  require_fixed "is_same_repository_pr" "${gen_t2}" \
    "stable Release PR generator must require same-repository head ownership for candidate PRs"
  require_fixed "headRepositoryOwner" "${gen_t2}" \
    "stable Release PR generator must request head repository ownership metadata"
  require_fixed "isCrossRepository" "${gen_t2}" \
    "stable Release PR generator must request cross-repository status"
fi
if [[ -f "scripts/verify-main-release-pr-postcondition.sh" ]]; then
  post_t2="scripts/verify-main-release-pr-postcondition.sh"
  require_fixed "isCrossRepository" "${post_t2}" \
    "main Release PR postcondition must reject cross-repository release PRs"
  require_fixed "headRepositoryOwner" "${post_t2}" \
    "main Release PR postcondition must verify same-repository head ownership"
fi
require_file "scripts/test-release-pr-postcondition-policy.sh"
require_file "scripts/test-release-pr-tool-policy.sh"

# TTSEC-M0-T3: prerelease errexit + manual-dispatch gates.
for wf in ".github/workflows/prerelease.yml" ".github/workflows/prerelease-pr.yml"; do
  [[ -f "${wf}" ]] || continue
  require_fixed "verify-branch-version-sync.sh &&" "${wf}" \
    "${wf} must join the strict verifiers with && so either failure reaches the classifier"
done
# Release intent is a promotion-time invariant, not a staging-PR one. The former
# staging-side eligibility step in quality-gates.yml keyed on the head branch NAME
# and the feat/fix/perf label set, so it false-blocked valid staging work (a
# breaking refactor, and a content-identical main back-merge whose head branch was
# not literally named `main`). It is removed by operator ruling; the invariant it
# claimed is enforced where release intent is actually consumed, by
# release-hygiene.yml running the promotion driver on the release-lane PRs
# (pinned just below and above).
if [[ -f ".github/workflows/quality-gates.yml" ]]; then
  q_t3=".github/workflows/quality-gates.yml"
  forbid_fixed "Verify staged PR is release-eligible" "${q_t3}" \
    "quality-gates must not reintroduce a staging-side release-eligibility step; promotion-time enforcement owns that invariant"
  forbid_fixed "staging-release-driver" "${q_t3}" \
    "quality-gates must not reintroduce the retired staging-release-driver check"
fi
if [[ -f ".github/workflows/release-hygiene.yml" ]]; then
  h_t3=".github/workflows/release-hygiene.yml"
  require_fixed "bash scripts/verify-promotion-release-driver.sh" "${h_t3}" \
    "release intent must stay enforced at promotion time by the release-hygiene driver step"
  require_fixed "steps.context.outputs.base_ref == 'premain' && steps.context.outputs.head_ref == 'staging'" "${h_t3}" \
    "the release-hygiene driver step must cover staging -> premain promotion PRs"
fi

# TTSEC-M0-T4: pinned publish tooling installed before role assumption.
if [[ -f ".github/workflows/theorycloud-tabletheory-publish.yml" ]]; then
  pub_t4=".github/workflows/theorycloud-tabletheory-publish.yml"
  require_fixed "scripts/requirements/theorycloud-publish.txt" "${pub_t4}" \
    "publish workflow must install the hash-pinned tooling lock"
  require_fixed "--require-hashes" "${pub_t4}" \
    "publish workflow must verify dependency hashes"
  if ! python3 - "${pub_t4}" <<'PY'
import sys
from pathlib import Path

lines = Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()


def step_index(name):
    for i, line in enumerate(lines):
        if line.strip() == f"- name: {name}":
            return i
    raise SystemExit(1)


if step_index("Install pinned publish tooling (before role assumption)") > step_index(
    "Assume stage-scoped theorycloud publish role"
):
    raise SystemExit(1)
if any("--upgrade pip" in line for line in lines):
    raise SystemExit(1)
PY
  then
    fail "publish tooling must install before role assumption and must not upgrade pip unpinned"
  fi
  require_file "scripts/requirements/theorycloud-publish.txt"
fi
require_fixed "invoke_status=\$?" "scripts/trigger_theorycloud_publish.sh" \
  "publish trigger helper must capture awscurl's actual exit status"

# TTSEC-M0-T6: branch-up-to-date freshness evidence + private staged manifests.
policy_t6="docs/development/planning/theorydb-branch-release-policy.md"
if [[ -f "${policy_t6}" ]]; then
  require_fixed "Require branches to be up to date before merging" "${policy_t6}" \
    "branch release policy must require the GitHub branch-up-to-date setting"
fi
if [[ -f "scripts/watch-release-cycle.sh" ]]; then
  require_fixed "required_status_checks" "scripts/watch-release-cycle.sh" \
    "watch-release-cycle must read branch-protection required status checks"
  require_fixed "requires up-to-date (strict)" "scripts/watch-release-cycle.sh" \
    "watch-release-cycle must report whether up-to-date (strict) checks are required"
fi
for staging_script in "scripts/stage_theorycloud_tabletheory_subtree.sh" "scripts/verify-theorycloud-tabletheory-subtree.sh"; do
  [[ -f "${staging_script}" ]] || continue
  require_fixed "parse_remote_identity" "${staging_script}" \
    "${staging_script} must parse remote identity instead of prefix-stripping"
  require_fixed "userinfo" "${staging_script}" \
    "${staging_script} must reject/strip URL userinfo so credentials never enter the manifest"
done
if [[ -f "scripts/stage_theorycloud_tabletheory_subtree.sh" ]]; then
  require_fixed "0o700" "scripts/stage_theorycloud_tabletheory_subtree.sh" \
    "staging helper must create private directories"
  require_fixed "0o600" "scripts/stage_theorycloud_tabletheory_subtree.sh" \
    "staging helper must create a private manifest file"
fi

# TTSEC2-M3-T3: every next-version candidate must be strictly greater than the
# highest published release, whatever its origin. The promotion driver derives
# candidates from a Release-As footer and the single manifest; the stable
# Release PR generator consumes the release-please computation. A dropped
# baseline flag would silently disable the check, so pin both the guard text and
# both workflow call sites.
if [[ -f "scripts/verify-promotion-release-driver.sh" ]]; then
  require_fixed "strictly greater than the highest published release" \
    "scripts/verify-promotion-release-driver.sh" \
    "promotion release driver must reject a candidate that is not strictly newer than the highest published release"
fi
require_fixed "--published-baseline" ".github/workflows/release-hygiene.yml" \
  "release-hygiene must pass the highest published release baseline to the promotion driver"
require_fixed "--published-baseline" ".github/workflows/release-pr.yml" \
  "release-pr must pass the highest published release baseline to the stable Release PR generator"
# A truncated, newest-created-first, draft-including read under-reports the
# baseline and lets an already published version pass `> baseline`, so pin the
# resolver's behavior — drafts and prereleases excluded, semver maximum, paged
# REST read — at both call sites, not just the flag name.
require_fixed "Resolve highest published release" ".github/workflows/release-hygiene.yml" \
  "release-hygiene must resolve the highest published release through the resolver step"
require_fixed "Resolve highest published release" ".github/workflows/release-pr.yml" \
  "release-pr must resolve the highest published release through the resolver step"
for release_workflow in "release-hygiene.yml" "release-pr.yml"; do
  require_fixed 'select(.draft == false and .prerelease == false)' ".github/workflows/${release_workflow}" \
    "${release_workflow} baseline resolver must exclude drafts and prereleases"
  require_fixed 'sort_by(split(".") | map(tonumber))' ".github/workflows/${release_workflow}" \
    "${release_workflow} baseline resolver must take the semver maximum over published stable releases"
  require_fixed 'per_page=100&page=${page}' ".github/workflows/${release_workflow}" \
    "${release_workflow} baseline resolver must page the releases API"
done
if [[ -f "scripts/create-stable-release-pr.py" ]]; then
  require_fixed "strictly greater than the highest published release" \
    "scripts/create-stable-release-pr.py" \
    "stable Release PR generator must reject a computed version that is not strictly newer than the highest published release"
fi

if [[ "${failures}" -ne 0 ]]; then
  echo "branch-release: FAIL (${failures} issue(s))"
  exit 1
fi

echo "branch-release: PASS"
