#!/usr/bin/env bash
set -euo pipefail

# Legacy rubric entrypoint (kept for backwards compatibility).
#
# Canonical runner is the deterministic gov-infra verifier:
#   `bash gov-infra/verifiers/gov-verify-rubric.sh`
#
# This wrapper preserves the legacy `make rubric` surface while ensuring all
# gates produce evidence under `gov-infra/evidence/`.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

GO_TOOL_BIN="$(command -v go 2>/dev/null || true)"
if [[ -n "${GO_TOOL_BIN}" ]]; then
  GO_TOOL_DIR="$(dirname "${GO_TOOL_BIN}")"
  export PATH="${GO_TOOL_DIR}:${PATH}"
fi

GO_BIN_DIR="$(go env GOBIN)"
if [[ -z "${GO_BIN_DIR}" ]]; then
  GO_BIN_DIR="$(go env GOPATH)/bin"
fi
export PATH="${GO_BIN_DIR}:${PATH}"

bash gov-infra/verifiers/gov-verify-rubric.sh

# R-G1: the report the verifier just wrote must be a well-formed
# gov_rubric_report.v1 document. The self-test proves the validator is not
# vacuous (it rejects known mutations) before the real report is validated.
python3 scripts/verify-gov-rubric-report.py --self-test
python3 scripts/verify-gov-rubric-report.py gov-infra/evidence/gov-rubric-report.json

bash ./scripts/verify-theorycloud-tabletheory-subtree.sh

# TTSEC-M0-T2..T6 focused policy tests (release/publishing trust boundaries).
# These exercise hostile fixtures against the real guards, so they run in the
# full rubric on staging PRs rather than only as existence checks.
bash ./scripts/test-release-pr-postcondition-policy.sh
bash ./scripts/test-theorycloud-publish-policy.sh
bash ./scripts/test-consumer-dependency-policy.sh

# THE-3780 R3-3a: the contained evidence path is a policy, and the policy tests
# are the only place it is asserted. The isolation policy must keep ambient home,
# socket, credential and egress surfaces absent and refuse an unprovable
# restriction, and the collector must run every approved command through the
# contained runner rather than as a child of the host.
bash ./scripts/test-evidence-isolation-policy.sh
bash ./scripts/test-contained-collection-policy.sh

# The local harness selects its container daemon per command
# (asgn_20261211_tt_daemon_selection). The resolver's controls answer each row of
# the operator's actor/state table over a fake daemon, and the encoded half
# requires that every docker call site in the tree obtains its selection from that
# resolution -- and proves itself non-vacuous by removing each required use from a
# copy and requiring the check to fail. Hermetic: no daemon, no network.
bash ./scripts/test-docker-profile-policy.sh

# TTSEC2-M3-T2 Pages publication trust boundary: no workflow may deploy GitHub
# Pages from a `pull_request` trigger, and build-only runs must
# never share the publication concurrency queue. The checker reviews the real
# workflows and proves itself non-vacuous with hostile fixtures, an unreadable
# shape failing closed, and a minimum-reviewed-deploy-job assertion.
bash ./scripts/test-pages-publication-policy.sh

# TTSEC2-M3-T3 released-baseline trust boundary: the promotion driver, the
# stable Release PR generator, and both workflow baseline resolvers run against
# hostile fixtures and a stubbed `gh`. Equal or lower next-version candidates,
# truncated/out-of-order/draft-only baseline reads, and API, JSON, or semver
# faults must all fail closed, with no release, network, or cloud call.
bash ./scripts/test-release-hygiene-policy.sh

# TTSEC2-M4-T1 generated-key verifier: its name-splitting state must be
# initialized before the top-level await so contracts that omit optional
# helper/input names do not throw (finding 1a300492).
bash ./scripts/test-generated-ts-key-contract-tdz-policy.sh

# TTSEC2-M4-T4 coverage package floors: a package built into several test
# binaries repeats each source segment, so the aggregation must count unique
# segments once, matching `go tool cover` (finding 033ccfd5).
bash ./scripts/test-coverage-package-targets-policy.sh

# docs/162 R2 cleanup safety: the shared delete guard refuses `/`, $HOME, the
# working directory, this checkout, their ancestors, the shared temporary
# directory, an empty or relative target, a `..` escape and a symlinked target,
# still deletes an owned tree, and keeps a sentinel outside the deletion root.
bash ./scripts/test-cleanup-safety-policy.sh

# Dependency-update coverage: every tracked go.mod / package.json / pyproject.toml
# has a matching dependabot update entry, so a manifest added by a new example is
# covered by the same change rather than by a later security alert. The check
# derives its manifest list from `git ls-files` and proves itself against hostile
# fixtures (an uncovered directory, and a removed examples/blog entry).
bash ./scripts/test-dependabot-coverage-policy.sh

# premain/main up-to-date watchpoint (ADV-M3TT-R4-03): the required-status-check
# protection is a repository setting only an admin can read, so a strict run must
# fail when it cannot read it instead of passing on an unverified gate. The
# fixtures use a stubbed `gh` and prove all three outcomes without touching
# GitHub.
bash ./scripts/test-release-strict-watch-policy.sh

# Floor evidence host state: a Linux floor record must be produced from clean host
# state, so the architecture-bound trees are removed by default and
# --keep-host-state is the single, reported exception. The fixture stubs `docker`
# (no container runs) and asserts both outcomes.
bash ./scripts/test-floor-clean-state-policy.sh

# Operator-surface injection: DYNAMODB_ENDPOINT is interpolated into recipes, so a
# value carrying a shell metacharacter must be refused before a recipe runs. The
# check is make-only (no candidate value reaches shell text) and the test proves the
# refusal for `;`, `&&`, `|`, backticks and quotes, plus a valid endpoint expanding.
bash ./scripts/test-makefile-endpoint-injection-policy.sh

# Example integration coverage (THE-3822): examples/multi-tenant is its own Go
# module, so the root module's integration test list can never reach its
# DynamoDB-backed suites. The lane is what runs them; this check derives, from the
# tree, every example module that reaches a live DynamoDB and fails when one is
# neither in the lane list nor exempted with a written reason. The fixtures prove
# each failure mode fires and that the good tree is accepted, and the check also
# requires the standard `integration` recipe to invoke the lane.
bash ./scripts/test-example-integration-lane-policy.sh

# Factory provenance (THE-3825): a pull request that declares a Factory assignment
# in its front matter must have every commit it adds carry
# `Refs Factory docs/058 <assignment>.`. The requirement is opt-in, so ordinary
# maintenance and accepted history are never re-judged; the control proves the
# pass, the release-process exemptions, and each failure mode - including the
# accepted #922 history it was filed about, which is reported, never rewritten.
bash ./scripts/test-factory-provenance-policy.sh

# Preserve legacy success line for scripts that grep for it.
echo "rubric: PASS"
