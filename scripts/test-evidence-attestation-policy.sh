#!/usr/bin/env bash
# Purpose: prove the TableTheory-local execution-attestation trust layer fails closed.
#
# Every case is a control pair: an ordinary valid execution must succeed, and each
# forged, stale, mismatched, candidate-owned or legacy state must be refused for
# its own reason. The contract fixtures themselves are validated by the vendored
# offline validator, so this file never re-implements contract rules; it proves the
# TableTheory consumer, the protected producer and the migration boundary.
#
# Phase: R3-3a verifier bootstrap. The producer controls below prove two separate
# things: that the protected producer's own checks (head, tree, attempt, manifest,
# verifier ancestry, candidate-owned verifier) are real, and that eligibility is a
# policy decision read from the producer's own protected tree - so this bootstrap
# phase cannot emit a merge-eligible attestation and a candidate cannot enable its
# own. The last case proves the switch itself works when the policy enables it, so
# none of the review-only results above are vacuous.
#
# Nothing here needs network access, cloud credentials, a docker daemon or an
# operator-set environment variable.
set -euo pipefail

# These are offline controls, and they have to be able to exercise the offline
# stand-ins even when the suite runs inside GitHub Actions: the stand-ins are how
# the readback logic is proven without network or credentials. The production guard
# is unaffected - it is proven by the control below that sets GITHUB_ACTIONS=true
# explicitly and requires the refusal.
unset GITHUB_ACTIONS

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

# The migration boundary is proven against a real validation record, so the fixture
# is the record the registry actually produces rather than a path remembered from a
# retired producing profile. A registry entry whose record is absent still fails
# closed here, by name, instead of quietly testing nothing.
legacy_record="$(python3 - <<'LEGACY_RECORD'
import json
import sys
from pathlib import Path

registry = json.load(open("scripts/evidence/validation-gates.json", encoding="utf-8"))
# The boundary is proven against a real committed validation record. Which one is
# not the point of the control - record coverage has its own gate - so the fixture
# is the first record the registry declares that is actually present, and unit is
# preferred because it is the smallest. A tree with no record at all fails closed
# here rather than testing nothing.
preferred = ["unit"]
order = preferred + [gate for gate in registry["gates"] if gate not in preferred]
for gate in order:
    for profile in registry["gates"][gate].get("profiles") or []:
        candidate = Path(registry["evidenceDirectory"]) / gate / ("%s.json" % profile)
        if candidate.is_file():
            print(candidate)
            raise SystemExit(0)
print("no validation record is present in the evidence tree", file=sys.stderr)
raise SystemExit(1)
LEGACY_RECORD
)"

failures=0
cases=0

pass() {
  cases=$((cases + 1))
  printf 'PASS %s\n' "$1"
}

fail() {
  cases=$((cases + 1))
  failures=$((failures + 1))
  printf 'FAIL %s\n' "$1"
}

# expect_exit <code> <description> <command...>
expect_exit() {
  local want="$1" description="$2"
  shift 2
  local got=0
  "$@" >/dev/null 2>&1 || got=$?
  if [[ "${got}" -eq "${want}" ]]; then
    pass "${description} (exit ${got})"
  else
    fail "${description} (wanted exit ${want}, got ${got})"
  fi
}

# expect_refusal <description> <reason-marker> <command...>
expect_refusal() {
  local description="$1" marker="$2"
  shift 2
  local output got=0
  output="$("$@" 2>&1)" || got=$?
  if [[ "${got}" -ne 1 ]]; then
    fail "${description} (wanted refusal exit 1, got ${got})"
    return
  fi
  if [[ -n "${marker}" && "${output}" != *"${marker}"* ]]; then
    fail "${description} (refused but not for '${marker}'): ${output}"
    return
  fi
  pass "${description} (refused: ${marker})"
}

# expect_contains <description> <needle> <haystack>
expect_contains() {
  if [[ "$3" == *"$2"* ]]; then
    pass "$1"
  else
    fail "$1 (missing '$2')"
  fi
}

attest="scripts/attestation/attest.sh"
base="scripts/fixtures/evidence-attestation/protected-eligible.json"
head="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['sha'])" "${base}")"
tree="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['tree'])" "${base}")"
mutants="$(mktemp -d)"
sandbox="$(mktemp -d)"
trap 'rm -rf "${mutants}" "${sandbox}"' EXIT

# ---------------------------------------------------------------------------
# 0. The contract itself: vendored byte-identically, and green offline.
# ---------------------------------------------------------------------------
contract_dir="gov-infra/contracts/gov-evidence/execution-attestation/v0.1"
for required in schema.json README.md CHANGELOG.md; do
  if [[ -f "${contract_dir}/${required}" ]]; then
    pass "contract package carries ${required}"
  else
    fail "contract package is missing ${required}"
  fi
done
valid_count="$(find "${contract_dir}/fixtures/valid" -name '*.json' | wc -l | tr -d ' ')"
invalid_count="$(find "${contract_dir}/fixtures/invalid" -name '*.json' | wc -l | tr -d ' ')"
if [[ "${valid_count}" == "2" && "${invalid_count}" == "19" ]]; then
  pass "contract package carries the accepted 2 valid and 19 invalid fixtures"
else
  fail "contract package fixture counts are ${valid_count} valid / ${invalid_count} invalid"
fi
expect_exit 0 "vendored contract fixtures validate offline (2 valid, 19 refused for intended reasons)" \
  python3 scripts/validate-execution-attestation-v0_1-fixtures.py

# ---------------------------------------------------------------------------
# 1. A self-declared claim is not a decision; an authenticated one is.
#
# `protected-eligible.json` is exactly the document ADV-TT926-F2 named: fully
# contract-valid, every field internally consistent, backed by no run at all. The
# pre-adoption consumer accepted it because it read `acceptance.merge_eligible`
# and `verification.verified` as written. It is refused here until an
# authoritative readback agrees with every field it claims, and the same document
# is accepted as eligible once one does.
# ---------------------------------------------------------------------------
readback_fixtures="scripts/fixtures/evidence-attestation"

expect_refusal "a fully forged contract-valid eligibility claim is refused" \
  "unauthenticated-eligible-claim" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" --require-merge-eligible

expect_exit 1 "the forged document is refused even without an eligibility requirement" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}"

expect_exit 0 "contract validator accepts the TableTheory protected fixture" \
  bash "${attest}" validate "${base}"

# Every disagreement between the document and the run it claims is refused, and
# each one names the field it disagreed on.
expect_refusal "a readback for a different head is refused" "authenticated-head-mismatch" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-other-run.json" --offline-test \
  --require-merge-eligible
expect_refusal "a stale run attempt is refused" "authenticated-attempt-mismatch" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-stale-attempt.json" --offline-test \
  --require-merge-eligible
expect_refusal "a run that executed a different workflow is refused" \
  "authenticated-workflow-mismatch" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-other-workflow.json" --offline-test \
  --require-merge-eligible
expect_refusal "a different artifact manifest is refused" "authenticated-manifest-mismatch" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-other-manifest.json" --offline-test \
  --require-merge-eligible
expect_refusal "a verifier outside the protected history is refused" \
  "authenticated-ancestry-mismatch" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-not-ancestor.json" --offline-test \
  --require-merge-eligible

# The R0 attack: a forged document naming a run that does not exist. The readback
# refuses before any field of the document is believed.
expect_refusal "a forged document naming a nonexistent run is refused" \
  "run-readback-unavailable" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-missing-run.json" --offline-test \
  --require-merge-eligible

expect_exit 0 "an ordinary protected execution is merge-eligible once authenticated" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-ok.json" --offline-test \
  --require-merge-eligible

expect_refusal "a readback stand-in is refused without --offline-test" \
  "api-fixture-requires-offline-test" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-ok.json"

# ---------------------------------------------------------------------------
# 2. Mutants: each of these must be refused for its own reason.
# A mutant is the same document with exactly one field changed.
# ---------------------------------------------------------------------------
mutate() { # mutate <name> <python-expression operating on doc>
  python3 - "${base}" "${mutants}/$1.json" "$2" <<'PY'
import json
import sys

source, destination, expression = sys.argv[1], sys.argv[2], sys.argv[3]
doc = json.load(open(source))
exec(expression, {"doc": doc})
with open(destination, "w", encoding="utf-8") as handle:
    json.dump(doc, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

mutate head-mismatch "doc['attestation']['verification']['run_readback']['head_sha'] = '9'*40"
mutate tree-mismatch "doc['attestation']['verification']['run_readback']['tree_sha'] = '9'*40"
mutate attempt-mismatch "doc['attestation']['verification']['run_readback']['run_attempt'] = 2"
mutate manifest-mismatch "doc['inputs']['manifest_sha256'] = 'sha256:' + '9'*64"
mutate verifier-is-candidate "doc['attestation']['verification']['verifier_checkout_sha'] = doc['source']['sha']"
mutate verifier-not-ancestor "doc['attestation']['verification']['protected_ref_readback']['verifier_checkout_ancestor'] = False"
mutate verifier-lineage-missing "doc['attestation']['verification'].pop('protected_ref_readback')"
mutate dispatch-eligible "doc['source']['event_name'] = 'workflow_dispatch'; doc['source']['ref'] = 'release-please--branches--main'"
mutate branch-ref-under-pull-request "doc['source']['ref'] = 'refs/heads/staging'"
mutate stale-attempt "doc['producer']['run_attempt'] = 2"
mutate fail-marked-eligible "doc['records'][0]['status'] = 'FAIL'"
mutate pass-record-with-nonzero-exit "doc['execution']['commands'][0]['exit_code'] = 1"
mutate unprotected-ref "doc['attestation']['verification']['protected_ref'] = 'refs/heads/feature/x'; doc['attestation']['verification']['protected_ref_readback']['ref'] = 'refs/heads/feature/x'"
mutate local-claiming-protected "doc['source']['event_name'] = 'local'; doc['source']['ref'] = 'local'; doc['execution']['runner']['kind'] = 'isolated_local_container'"
mutate credential-in-document "doc['acceptance']['reason'] = 'token ghp_' + 'a'*30"
mutate temporal-inversion "doc['attestation']['verification']['verified_at'] = '2026-12-08T08:00:00Z'"
mutate local-class-eligible "doc['producer']['trust_class'] = 'isolated_local'"
mutate missing-nonclaim "doc['proof']['does_not_prove'] = ['deployment']"

expect_refusal "head mismatch fails closed" "does not match source.sha" \
  bash "${attest}" consume --attestation "${mutants}/head-mismatch.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "tree mismatch fails closed" "does not match source.tree" \
  bash "${attest}" consume --attestation "${mutants}/tree-mismatch.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "run attempt mismatch fails closed" "does not match producer run_attempt" \
  bash "${attest}" consume --attestation "${mutants}/attempt-mismatch.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "artifact manifest mismatch fails closed" "does not match input manifest" \
  bash "${attest}" consume --attestation "${mutants}/manifest-mismatch.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "candidate cannot verify itself" "candidate cannot verify itself" \
  bash "${attest}" consume --attestation "${mutants}/verifier-is-candidate.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "unproven verifier ancestry fails closed" "verifier_checkout_ancestor: must be true" \
  bash "${attest}" consume --attestation "${mutants}/verifier-not-ancestor.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "missing protected-ref readback fails closed" "required for every verified protected producer" \
  bash "${attest}" consume --attestation "${mutants}/verifier-lineage-missing.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "dispatch evidence can never authorize a merge" "only pull_request evidence" \
  bash "${attest}" consume --attestation "${mutants}/dispatch-eligible.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "branch-shaped ref under a pull_request event fails closed" "refs/pull/<number>/head" \
  bash "${attest}" consume --attestation "${mutants}/branch-ref-under-pull-request.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "stale attempt fails closed" "does not match producer run_attempt" \
  bash "${attest}" consume --attestation "${mutants}/stale-attempt.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "FAIL-marked evidence is never merge-eligible" "FAIL/BLOCKED records are ineligible" \
  bash "${attest}" consume --attestation "${mutants}/fail-marked-eligible.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "a failing command cannot be recorded as PASS" "nonzero exit cannot be PASS" \
  bash "${attest}" consume --attestation "${mutants}/pass-record-with-nonzero-exit.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "an unprotected ref cannot host the verifier" "does not match required pattern" \
  bash "${attest}" consume --attestation "${mutants}/unprotected-ref.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "local execution cannot become merge-eligible by claiming the protected class" "local evidence cannot be merge-eligible" \
  bash "${attest}" consume --attestation "${mutants}/local-claiming-protected.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "credential-shaped content is refused" "credential-shaped content is forbidden" \
  bash "${attest}" consume --attestation "${mutants}/credential-in-document.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "attestation before execution completion is refused" "must not precede execution completion" \
  bash "${attest}" consume --attestation "${mutants}/temporal-inversion.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "isolated_local can never be merge-eligible" "isolated local evidence is review-only" \
  bash "${attest}" consume --attestation "${mutants}/local-class-eligible.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "the required proof non-claims cannot be dropped" "too few items" \
  bash "${attest}" consume --attestation "${mutants}/missing-nonclaim.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "a candidate head that is not the attested head fails closed" "head-mismatch" \
  bash "${attest}" consume --attestation "${base}" --candidate-head "8"*40 --candidate-tree "${tree}"

# A head mismatch reason is the consumer's own; make sure the request asked for
# the attested head in the positive case above (guards a copy-paste regression).
if [[ "${head}" == "8"*40 ]]; then
  fail "fixture head collides with the mismatch probe"
else
  pass "mismatch probe uses a head distinct from the attested one"
fi

# ---------------------------------------------------------------------------
# 3. Review-only evidence is usable for review and never for acceptance.
# ---------------------------------------------------------------------------
review_only="gov-infra/contracts/gov-evidence/execution-attestation/v0.1/fixtures/valid/isolated-local-review-only.json"
ro_head="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['sha'])" "${review_only}")"
ro_tree="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['tree'])" "${review_only}")"

expect_exit 3 "isolated local evidence is accepted as review-only" \
  bash "${attest}" consume --attestation "${review_only}" \
  --repo-slug theory-cloud/Autheory \
  --candidate-head "${ro_head}" --candidate-tree "${ro_tree}"

expect_exit 1 "review-only evidence cannot satisfy a merge-eligibility requirement" \
  bash "${attest}" consume --attestation "${review_only}" \
  --repo-slug theory-cloud/Autheory \
  --candidate-head "${ro_head}" --candidate-tree "${ro_tree}" --require-merge-eligible

# ---------------------------------------------------------------------------
# 4. The migration boundary: the legacy record model is refused as an attestation.
# This is the old-behaviour control. The legacy verifier still verifies its own
# records (unchanged); what changes is that such a record can never be read as an
# execution attestation, and it carries no run/attempt/head/tree binding at all,
# which is why it could not be one.
# ---------------------------------------------------------------------------
expect_refusal "a legacy validation record is not an attestation" "legacy-evidence-not-an-attestation" \
  bash "${attest}" consume --attestation "${legacy_record}" \
  --candidate-head "${head}" --candidate-tree "${tree}"

legacy_missing="$(python3 - "${legacy_record}" <<'PY'
import json
import sys

record = json.load(open(sys.argv[1]))
needed = {"headSha", "treeSha", "runId", "runAttempt"}
sys.stdout.write(",".join(sorted(needed - set(record))) or "")
PY
)"
if [[ "${legacy_missing}" == "headSha,runAttempt,runId,treeSha" ]]; then
  pass "the legacy record model carries no run/attempt/head/tree binding at all"
else
  fail "the legacy record model unexpectedly carries binding fields (${legacy_missing})"
fi


# ---------------------------------------------------------------------------
# 4b. The migration boundary as a lane: the consumer's legacy sweep refuses a
# committed document that borrows attestation authority it does not have.
# ---------------------------------------------------------------------------
expect_exit 0 "the committed evidence tree carries no document that mixes the generations" \
  python3 scripts/attestation/attestation_gate.py legacy --evidence-root gov-infra/evidence

mkdir -p "${sandbox}/evidence-mixed"
python3 - "${legacy_record}" "${sandbox}/evidence-mixed/mixed.json" <<'PY'
import json
import sys

record = json.load(open(sys.argv[1], encoding="utf-8"))
record["acceptance"] = {"merge_eligible": True, "reason": "self-declared", "post_merge_recheck_required": False}
json.dump(record, open(sys.argv[2], "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
expect_refusal "a legacy record that claims attestation acceptance is refused by the sweep" \
  "legacy record carries attestation acceptance fields" \
  python3 scripts/attestation/attestation_gate.py legacy --evidence-root "${sandbox}/evidence-mixed"

python3 - "${legacy_record}" "${sandbox}/evidence-mixed/mixed.json" <<'PY'
import json
import sys

document = json.load(open(sys.argv[1], encoding="utf-8"))
document.pop("acceptance", None)
document["contract"] = "theorycloud_execution_attestation.v0.1"
json.dump(document, open(sys.argv[2], "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
expect_refusal "a document that names the contract without satisfying it is refused" \
  "claims the attestation contract but fails it" \
  python3 scripts/attestation/attestation_gate.py legacy --evidence-root "${sandbox}/evidence-mixed"

# ---------------------------------------------------------------------------
# 5. Unreadable and hostile input.
# ---------------------------------------------------------------------------
printf 'not json\n' >"${mutants}/garbage.json"
expect_exit 1 "an unreadable attestation is refused" \
  bash "${attest}" consume --attestation "${mutants}/garbage.json" \
  --candidate-head "${head}" --candidate-tree "${tree}"
expect_exit 1 "a missing attestation is refused" \
  bash "${attest}" consume --attestation "${mutants}/absent.json" \
  --candidate-head "${head}" --candidate-tree "${tree}"

# A document from another repository can never authorize this one.
expect_refusal "another repository's attestation cannot authorize this candidate" "source-repo-mismatch" \
  bash "${attest}" consume \
  --attestation "${contract_dir}/fixtures/valid/protected-ci-attested-pass.json" \
  --candidate-head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  --candidate-tree bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# ---------------------------------------------------------------------------
# 6. The protected producer, executed for real against a controlled topology.
#
# This is the same two-checkout shape the workflow uses: a candidate repository,
# a *separate* verifier checkout that carries the trust layer, and a readback that
# stands in for the GitHub API (the workflow uses the live API; the offline test
# uses this explicit stand-in so the controls need no network and no credentials).
# ---------------------------------------------------------------------------
git_identity=(-c user.name="attestation-control" -c user.email="control@example.invalid")

make_verifier() { # make_verifier <dir> <consumer-enabled>
  local dir="$1" enabled="$2"
  git "${git_identity[@]}" -c init.defaultBranch=main init -q "${dir}"
  cat >"${dir}/.keep" <<'TXT'
verifier checkout
TXT
  mkdir -p "${dir}/scripts/attestation" "${dir}/.github/trust" "${dir}/.github/workflows"
  cp scripts/attestation/attest.py "${dir}/scripts/attestation/attest.py"
  cp scripts/attestation/attest.sh "${dir}/scripts/attestation/attest.sh"
  cp .github/trust/verifier-pin.json "${dir}/.github/trust/verifier-pin.json"
  cp .github/workflows/protected-evidence-attestation.yml "${dir}/.github/workflows/"
  mkdir -p "${dir}/gov-infra/contracts"
  cp -R gov-infra/contracts/gov-evidence "${dir}/gov-infra/contracts/"
  cp scripts/validate-execution-attestation-v0_1-fixtures.py "${dir}/scripts/"
  python3 - "${dir}/.github/trust/attestation-phase.json" "${enabled}" <<'PY'
import json
import sys

phase = json.load(open(".github/trust/attestation-phase.json"))
phase["consumerEnabled"] = sys.argv[2] == "true"
if phase["consumerEnabled"]:
    phase["phase"] = "R3-3b-attested-adoption-control"
    phase["reviewOnlyReason"] = "review-only: control phase that enables the consumer"
else:
    phase["phase"] = "R3-3a-bootstrap-control"
    phase["reviewOnlyReason"] = "review-only: control phase that disables the consumer"
json.dump(phase, open(sys.argv[1], "w", encoding="utf-8"), indent=2, sort_keys=True)
open(sys.argv[1], "a", encoding="utf-8").write("\n")
PY
  git -C "${dir}" add -A
  git -C "${dir}" "${git_identity[@]}" commit -qm "verifier checkout"
  git -C "${dir}" update-ref refs/remotes/origin/staging "$(git -C "${dir}" rev-parse HEAD)"
}

make_candidate() { # make_candidate <dir> <pinned-change:true|false> <plant-enabling-phase:true|false>
  local dir="$1" pinned="$2" plant="$3"
  git "${git_identity[@]}" -c init.defaultBranch=main init -q "${dir}"
  printf 'candidate note\n' >"${dir}/README.md"
  mkdir -p "${dir}/.github/workflows"
  cp .github/workflows/protected-evidence-attestation.yml "${dir}/.github/workflows/"
  if [[ "${plant}" == "true" ]]; then
    mkdir -p "${dir}/.github/trust"
    cat >"${dir}/.github/trust/attestation-phase.json" <<'JSON'
{
  "schemaVersion": 1,
  "phase": "candidate-declared",
  "consumerEnabled": true,
  "reviewOnlyReason": "candidate says it is eligible"
}
JSON
  fi
  git -C "${dir}" add -A
  git -C "${dir}" "${git_identity[@]}" commit -qm "candidate base"
  # The producer derives its diff base from the candidate's own view of the
  # protected branch, so that ref has to exist the way it does in the workflow.
  git -C "${dir}" update-ref refs/remotes/origin/staging "$(git -C "${dir}" rev-parse HEAD)"
  if [[ "${pinned}" == "true" ]]; then
    mkdir -p "${dir}/scripts/attestation"
    printf '# candidate rewrite of the verifier\n' >"${dir}/scripts/attestation/attest.py"
  fi
  printf 'candidate change\n' >>"${dir}/README.md"
  git -C "${dir}" add -A
  git -C "${dir}" "${git_identity[@]}" commit -qm "candidate change"
}

verifier="${sandbox}/verifier"
verifier_open="${sandbox}/verifier-open"
candidate="${sandbox}/candidate"
candidate_pinned="${sandbox}/candidate-pinned"
candidate_plant="${sandbox}/candidate-plant"
make_verifier "${verifier}" false
make_verifier "${verifier_open}" true
make_candidate "${candidate}" false false
make_candidate "${candidate_pinned}" true false
make_candidate "${candidate_plant}" false true

cand_head="$(git -C "${candidate}" rev-parse HEAD)"
cand_tree="$(git -C "${candidate}" rev-parse 'HEAD^{tree}')"
cand_base="$(git -C "${candidate}" rev-parse HEAD^)"

readback() { # readback <file> <head> <tree> <attempt>
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import json
import sys

document = {
    "head_sha": sys.argv[2],
    "tree_sha": sys.argv[3],
    "run_attempt": int(sys.argv[4]),
    "event": "pull_request",
}
json.dump(document, open(sys.argv[1], "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
}

readback "${sandbox}/readback-ok.json" "${cand_head}" "${cand_tree}" 1
readback "${sandbox}/readback-head.json" "$(printf '9%.0s' {1..40})" "${cand_tree}" 1
readback "${sandbox}/readback-tree.json" "${cand_head}" "$(printf '9%.0s' {1..40})" 1
readback "${sandbox}/readback-attempt.json" "${cand_head}" "${cand_tree}" 2

produce() { # produce <verifier-root> <candidate-root> <readback> <out>
  env -u GH_TOKEN \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    GITHUB_RUN_ID=424242 \
    GITHUB_RUN_ATTEMPT=1 \
    GITHUB_JOB=attest \
    GITHUB_EVENT_NAME=pull_request \
    GITHUB_WORKFLOW_REF="theory-cloud/TableTheory/.github/workflows/protected-evidence-attestation.yml@refs/heads/staging" \
    GITHUB_SERVER_URL=https://github.com \
    GITHUB_BASE_REF=staging \
    CANDIDATE_HEAD_SHA="$(git -C "$2" rev-parse HEAD)" \
    CANDIDATE_BASE_SHA="$(git -C "$2" rev-parse HEAD^)" \
    PR_NUMBER=777 \
    bash "$1/scripts/attestation/attest.sh" produce \
    --candidate-root "$2" --verifier-root "$1" --readback "$3" --out "$4" \
    --protected-ref refs/heads/staging --offline-test
}

producer_field() { # producer_field <document> <python-expression on doc>
  python3 - "$1" "$2" <<'PY'
import json
import sys

doc = json.load(open(sys.argv[1]))
print(eval(sys.argv[2], {"doc": doc}))
PY
}

out_ok="${sandbox}/attestation-ok.json"
status=0
produce_output="$(produce "${verifier}" "${candidate}" "${sandbox}/readback-ok.json" "${out_ok}" 2>&1)" || status=$?
if [[ "${status}" -eq 3 ]]; then
  pass "an exact protected run produces review-only evidence in the bootstrap phase (exit 3)"
else
  fail "an exact protected run did not produce review-only evidence (exit ${status}: ${produce_output})"
fi
claim="$(producer_field "${out_ok}" "(doc['attestation']['verification']['verified'], doc['acceptance']['merge_eligible'], doc['records'][0]['status'])")"
if [[ "${claim}" == "(True, False, 'PASS')" ]]; then
  pass "the exact run is verified by the protected verifier yet not merge-eligible in this phase"
else
  fail "the exact run's claim is ${claim}"
fi
expect_contains "the review-only reason names the control phase that disables the consumer" \
  "control phase that disables the consumer" \
  "$(producer_field "${out_ok}" "doc['acceptance']['reason']")"
expect_contains "the run is read back against the candidate head and tree" "${cand_head}" \
  "$(producer_field "${out_ok}" "doc['attestation']['verification']['run_readback']['head_sha']")"
expect_contains "the verifier identity is the protected checkout" "$(git -C "${verifier}" rev-parse HEAD)" \
  "$(producer_field "${out_ok}" "doc['attestation']['verification']['verifier_checkout_sha']")"
expect_contains "the protected-ref ancestry is read back as an ancestor" "True" \
  "$(producer_field "${out_ok}" "doc['attestation']['verification']['protected_ref_readback']['verifier_checkout_ancestor']")"
expect_exit 0 "the produced review-only document satisfies the accepted contract" \
  bash "${attest}" validate "${out_ok}"

# Readback mismatches must fail closed, each naming its own field.
expect_contains "a readback head mismatch is refused by the producer" "readback head" \
  "$(produce "${verifier}" "${candidate}" "${sandbox}/readback-head.json" "${sandbox}/attestation-head.json" 2>&1 || true)"
expect_contains "a readback tree mismatch is refused by the producer" "readback tree" \
  "$(produce "${verifier}" "${candidate}" "${sandbox}/readback-tree.json" "${sandbox}/attestation-tree.json" 2>&1 || true)"
expect_contains "a readback attempt mismatch is refused by the producer" "readback attempt" \
  "$(produce "${verifier}" "${candidate}" "${sandbox}/readback-attempt.json" "${sandbox}/attestation-attempt.json" 2>&1 || true)"
expect_contains "a candidate that changes its own verifier is refused by the producer" \
  "candidate-controlled verifier change" \
  "$(produce "${verifier}" "${candidate_pinned}" "${sandbox}/readback-ok.json" "${sandbox}/attestation-pinned.json" 2>&1 || true)"


# ---------------------------------------------------------------------------
# 6b. ADV-TT926-F1, part one: the diff base is derived, not accepted.
#
# The attack: run the producer with CANDIDATE_BASE_SHA set to the candidate head.
# The old rule asked "does this pull request touch a pinned path?" and answered it
# with `git diff <caller base>...<head>`, so a self-referential base produced an
# empty diff and every pinned change became invisible. The reproduction below
# states that old rule explicitly (an empty diff is what it would have relied on),
# and the producer is shown refusing the base instead of silently using it.
# ---------------------------------------------------------------------------
lexical_base_rule() { # the pre-adoption rule: diff the caller-supplied base
  git -C "$1" diff --name-only "$2...$3" | wc -l | tr -d ' '
}
suppressed="$(lexical_base_rule "${candidate_pinned}" "$(git -C "${candidate_pinned}" rev-parse HEAD)" "${candidate_pinned_head_placeholder:-$(git -C "${candidate_pinned}" rev-parse HEAD)}")"
if [[ "${suppressed}" == "0" ]]; then
  pass "the caller-chosen base reproduces the old rule: a self-referential base hides every change"
else
  fail "the self-referential base reproduction is not empty (${suppressed} paths), so it isolates nothing"
fi

candidate_pinned_head="$(git -C "${candidate_pinned}" rev-parse HEAD)"
self_base_output=""
status=0
self_base_output="$(
  env -u GH_TOKEN \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    GITHUB_RUN_ID=424242 \
    GITHUB_RUN_ATTEMPT=1 \
    GITHUB_JOB=attest \
    GITHUB_EVENT_NAME=pull_request \
    GITHUB_WORKFLOW_REF="theory-cloud/TableTheory/.github/workflows/protected-evidence-attestation.yml@refs/heads/staging" \
    GITHUB_SERVER_URL=https://github.com \
    GITHUB_BASE_REF=staging \
    CANDIDATE_HEAD_SHA="${candidate_pinned_head}" \
    CANDIDATE_BASE_SHA="${candidate_pinned_head}" \
    PR_NUMBER=777 \
    bash "${verifier_open}/scripts/attestation/attest.sh" produce \
    --candidate-root "${candidate_pinned}" --verifier-root "${verifier_open}" \
    --readback "${sandbox}/readback-ok.json" --offline-test \
    --out "${sandbox}/attestation-self-base.json" --protected-ref refs/heads/staging 2>&1
)" || status=$?
if [[ "${status}" -eq 1 && "${self_base_output}" == *"self-referential-base"* ]]; then
  pass "a caller-supplied base equal to the candidate head is refused by name"
else
  fail "a self-referential base was not refused by name (exit ${status}: ${self_base_output})"
fi

# The protected verifier then judges the same pinned-path candidate without any
# caller base at all: the derived base still sees the change, so the suppression
# cannot be reintroduced by the caller.
pinned_doc="${sandbox}/attestation-pinned.json"
readback "${sandbox}/readback-pinned.json" \
  "$(git -C "${candidate_pinned}" rev-parse HEAD)" \
  "$(git -C "${candidate_pinned}" rev-parse 'HEAD^{tree}')" 1
status=0
env -u GH_TOKEN -u CANDIDATE_BASE_SHA \
  GITHUB_REPOSITORY=theory-cloud/TableTheory \
  GITHUB_RUN_ID=424242 \
  GITHUB_RUN_ATTEMPT=1 \
  GITHUB_JOB=attest \
  GITHUB_EVENT_NAME=pull_request \
  GITHUB_WORKFLOW_REF="theory-cloud/TableTheory/.github/workflows/protected-evidence-attestation.yml@refs/heads/staging" \
  GITHUB_SERVER_URL=https://github.com \
  GITHUB_BASE_REF=staging \
  CANDIDATE_HEAD_SHA="$(git -C "${candidate_pinned}" rev-parse HEAD)" \
  PR_NUMBER=777 \
  bash "${verifier_open}/scripts/attestation/attest.sh" produce \
  --candidate-root "${candidate_pinned}" --verifier-root "${verifier_open}" \
  --readback "${sandbox}/readback-pinned.json" --offline-test \
  --out "${pinned_doc}" --protected-ref refs/heads/staging >/dev/null 2>&1 || status=$?
pinned_claim="$(producer_field "${pinned_doc}" "(doc['acceptance']['merge_eligible'], doc['acceptance']['reason'])" 2>/dev/null || echo missing)"
if [[ "${status}" -eq 3 && "${pinned_claim}" == *"candidate-controlled verifier change"* ]]; then
  pass "the derived base detects the pinned change without any caller-supplied base"
else
  fail "the derived base did not detect the pinned change (exit ${status}: ${pinned_claim})"
fi

# A review-only document for such a candidate must still be a truthful, valid
# document: the refusal is the verdict, not a malformed artifact.
expect_exit 0 "the review-only document for a pinned-path candidate satisfies the contract" \
  bash "${attest}" validate "${pinned_doc}"
expect_refusal "a pinned-path candidate's document is review-only and authenticatable, never eligible" \
  "ineligible" \
  python3 scripts/attestation/attestation_gate.py consume --attestation "${pinned_doc}" \
  --candidate-head "$(git -C "${candidate_pinned}" rev-parse HEAD)" \
  --candidate-tree "$(git -C "${candidate_pinned}" rev-parse 'HEAD^{tree}')" \
  --api-fixture "${sandbox}/readback-pinned.json" --offline-test --require-merge-eligible

# The producer's readback stand-in is an offline-test affordance: an ordinary
# invocation cannot hand the producer the identity it is meant to verify.
no_offline=""
status=0
no_offline="$(
  env -u GH_TOKEN \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    GITHUB_RUN_ID=424242 \
    GITHUB_RUN_ATTEMPT=1 \
    GITHUB_JOB=attest \
    GITHUB_EVENT_NAME=pull_request \
    GITHUB_WORKFLOW_REF="theory-cloud/TableTheory/.github/workflows/protected-evidence-attestation.yml@refs/heads/staging" \
    GITHUB_SERVER_URL=https://github.com \
    GITHUB_BASE_REF=staging \
    CANDIDATE_HEAD_SHA="${cand_head}" \
    CANDIDATE_BASE_SHA="${cand_base}" \
    PR_NUMBER=777 \
    bash "${verifier_open}/scripts/attestation/attest.sh" produce \
    --candidate-root "${candidate}" --verifier-root "${verifier_open}" \
    --readback "${sandbox}/readback-ok.json" \
    --out "${sandbox}/attestation-no-offline.json" --protected-ref refs/heads/staging 2>&1
)" || status=$?
if [[ "${status}" -eq 1 && "${no_offline}" == *"readback-requires-offline-test"* ]]; then
  pass "a supplied readback is refused unless the invocation declares itself an offline test"
else
  fail "a supplied readback was accepted from an ordinary invocation (exit ${status}: ${no_offline})"
fi

status=0
hosted=""
hosted="$(
  env -u GH_TOKEN \
    GITHUB_ACTIONS=true \
    GITHUB_REPOSITORY=theory-cloud/TableTheory \
    GITHUB_RUN_ID=424242 \
    GITHUB_RUN_ATTEMPT=1 \
    GITHUB_JOB=attest \
    GITHUB_EVENT_NAME=pull_request \
    GITHUB_WORKFLOW_REF="theory-cloud/TableTheory/.github/workflows/protected-evidence-attestation.yml@refs/heads/staging" \
    GITHUB_SERVER_URL=https://github.com \
    GITHUB_BASE_REF=staging \
    CANDIDATE_HEAD_SHA="${cand_head}" \
    CANDIDATE_BASE_SHA="${cand_base}" \
    PR_NUMBER=777 \
    bash "${verifier_open}/scripts/attestation/attest.sh" produce \
    --candidate-root "${candidate}" --verifier-root "${verifier_open}" \
    --readback "${sandbox}/readback-ok.json" --offline-test \
    --out "${sandbox}/attestation-hosted.json" --protected-ref refs/heads/staging 2>&1
)" || status=$?
if [[ "${status}" -eq 1 && "${hosted}" == *"offline-readback-in-hosted-run"* ]]; then
  pass "a hosted run refuses an offline readback and must read the run back from the API"
else
  fail "a hosted run accepted an offline readback (exit ${status}: ${hosted})"
fi

# The eligibility switch is a policy in the producer's own tree, so a candidate
# that declares itself eligible cannot enable anything.
candidate_plant_head="$(git -C "${candidate_plant}" rev-parse HEAD)"
candidate_plant_tree="$(git -C "${candidate_plant}" rev-parse 'HEAD^{tree}')"
readback "${sandbox}/readback-plant.json" "${candidate_plant_head}" "${candidate_plant_tree}" 1
out_plant="${sandbox}/attestation-plant.json"
status=0
produce "${verifier}" "${candidate_plant}" "${sandbox}/readback-plant.json" "${out_plant}" >/dev/null 2>&1 || status=$?
plant_claim="$(producer_field "${out_plant}" "doc['acceptance']['merge_eligible']")"
if [[ "${status}" -eq 3 && "${plant_claim}" == "False" ]]; then
  pass "a candidate-side phase policy cannot make its own evidence merge-eligible"
else
  fail "a candidate-side phase policy changed eligibility (exit ${status}, eligible ${plant_claim})"
fi

# ...and the switch is real: when the *protected* phase enables the consumer, the
# same exact run does produce a merge-eligible attestation.
out_open="${sandbox}/attestation-open.json"
status=0
open_output="$(produce "${verifier_open}" "${candidate}" "${sandbox}/readback-ok.json" "${out_open}" 2>&1)" || status=$?
open_claim="$(producer_field "${out_open}" "(doc['attestation']['verification']['verified'], doc['acceptance']['merge_eligible'])")"
if [[ "${status}" -eq 0 && "${open_claim}" == "(True, True)" ]]; then
  pass "an enabled protected phase makes the same exact run merge-eligible"
else
  fail "an enabled protected phase did not make the run eligible (exit ${status}: ${open_output})"
fi
expect_exit 0 "the eligible document satisfies the accepted contract" \
  bash "${attest}" validate "${out_open}"
expect_refusal "an eligible document is refused while it cannot be authenticated" \
  "unauthenticated-eligible-claim" \
  bash "${attest}" consume --attestation "${out_open}" \
  --candidate-head "${cand_head}" --candidate-tree "${cand_tree}" --require-merge-eligible

readback_from_document() { # readback_from_document <document> <out>
  python3 - "$1" "$2" <<'PY'
import json
import sys

doc = json.load(open(sys.argv[1]))
verification = doc["attestation"]["verification"]
payload = {
    "head_sha": doc["source"]["sha"],
    "tree_sha": doc["source"]["tree"],
    "run_attempt": doc["producer"]["run_attempt"],
    "event": doc["source"]["event_name"],
    "conclusion": "success",
    "workflow_path": ".github/workflows/protected-evidence-attestation.yml",
    "manifest_sha256": doc["inputs"]["manifest_sha256"],
    "protected_head_sha": verification["protected_ref_readback"]["observed_head_sha"],
    "verifier_ancestor": True,
}
json.dump(payload, open(sys.argv[2], "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
}

readback_from_document "${out_open}" "${sandbox}/readback-open.json"
expect_exit 0 "an eligible document is accepted for its exact candidate once authenticated" \
  bash "${attest}" consume --attestation "${out_open}" \
  --candidate-head "${cand_head}" --candidate-tree "${cand_tree}" \
  --api-fixture "${sandbox}/readback-open.json" --offline-test --require-merge-eligible
expect_exit 1 "an eligible document is refused for a different candidate head" \
  bash "${attest}" consume --attestation "${out_open}" \
  --candidate-head "$(printf '7%.0s' {1..40})" --candidate-tree "${cand_tree}" --require-merge-eligible

# ---------------------------------------------------------------------------
# 6c. A pull request that changes the protected attestation workflow is judged,
# not refused.
#
# On a `pull_request` event the workflow definition that runs is the candidate's
# own copy at the merge ref, and the consumer re-reads that content from GitHub.
# Requiring it to equal the protected copy refused every honest pull request that
# touched that one file - a dependency pin bump, a step fix - and refused nothing
# a hostile candidate could not simply avoid by rewriting the file to delete the
# consumer step. The class that must stay refused is the *eligibility claim*, so
# these controls pin both sides of the line:
#
#   * an attributable candidate workflow change (the run executed exactly the
#     candidate's own copy) is authenticated on every other field and returns
#     review-only, naming the change;
#   * eligibility, an unattributable difference, a missing candidate checkout and
#     the release lane all stay refusals, and the review-only refusal is the same
#     reason it was.
# ---------------------------------------------------------------------------
# digest_of <path> -> the lowercase sha256 hex digest of a file, computed with the
# same primitive the verifier uses so the controls add no tool dependency of their
# own.
digest_of() {
  python3 - "$1" <<'PY_DIGEST'
import hashlib
import sys

print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())
PY_DIGEST
}

make_candidate_workflow() { # make_candidate_workflow <dir>
  local dir="$1"
  git "${git_identity[@]}" -c init.defaultBranch=main init -q "${dir}"
  printf 'candidate note\n' >"${dir}/README.md"
  mkdir -p "${dir}/.github/workflows"
  cp .github/workflows/protected-evidence-attestation.yml "${dir}/.github/workflows/"
  git -C "${dir}" add -A
  git -C "${dir}" "${git_identity[@]}" commit -qm "candidate base"
  # The producer derives its diff base from the candidate's own view of the
  # protected branch, so that ref has to exist the way it does in the workflow.
  git -C "${dir}" update-ref refs/remotes/origin/staging "$(git -C "${dir}" rev-parse HEAD)"
  # One line, exactly like the dependency-pin bump that exposed this: the pull
  # request edits the pinned attestation workflow it is judged by.
  python3 - "${dir}/.github/workflows/protected-evidence-attestation.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
source = path.read_text(encoding="utf-8")
needle = "uses: actions/upload-artifact@"
start = source.index(needle)
end = source.index("\n", start)
line = source[start:end]
replacement = "uses: actions/upload-artifact@%s # workflow-change-control" % ("a" * 40)
if line == replacement:
    raise SystemExit("the workflow-change control does not change the workflow")
path.write_text(source[:start] + replacement + source[end:], encoding="utf-8")
PY
  printf 'candidate change\n' >>"${dir}/README.md"
  git -C "${dir}" add -A
  git -C "${dir}" "${git_identity[@]}" commit -qm "candidate changes the attestation workflow"
}

candidate_workflow="${sandbox}/candidate-workflow"
make_candidate_workflow "${candidate_workflow}"
cw_head="$(git -C "${candidate_workflow}" rev-parse HEAD)"
cw_tree="$(git -C "${candidate_workflow}" rev-parse 'HEAD^{tree}')"
readback "${sandbox}/readback-workflow.json" "${cw_head}" "${cw_tree}" 1

cw_doc="${sandbox}/attestation-workflow.json"
status=0
produce "${verifier}" "${candidate_workflow}" "${sandbox}/readback-workflow.json" "${cw_doc}" >/dev/null 2>&1 || status=$?
cw_claim="$(producer_field "${cw_doc}" "(doc['attestation']['verification']['verified'], doc['acceptance']['merge_eligible'])" 2>/dev/null || echo missing)"
if [[ "${status}" -eq 3 && "${cw_claim}" == "(False, False)" ]]; then
  pass "a candidate that changes the attestation workflow is produced as review-only evidence (exit 3)"
else
  fail "a candidate that changes the attestation workflow was not classified review-only (exit ${status}: ${cw_claim})"
fi
# Non-vacuity: the candidate really does carry different workflow content, so the
# attributability controls below cannot pass by accident.
protected_workflow_digest="$(digest_of .github/workflows/protected-evidence-attestation.yml)"
candidate_workflow_digest="$(digest_of "${candidate_workflow}/.github/workflows/protected-evidence-attestation.yml")"
if [[ "${protected_workflow_digest}" != "${candidate_workflow_digest}" ]]; then
  pass "the workflow-change control candidate carries different workflow content from the protected copy"
else
  fail "the workflow-change control candidate carries the protected workflow content, so it isolates nothing"
fi

# The readback the live consumer composes for such a run: everything the run
# reports, with the workflow content that actually executed - the candidate's own
# copy at the merge ref.
readback_from_document "${cw_doc}" "${sandbox}/readback-workflow-ran.json"
python3 - "${sandbox}/readback-workflow-ran.json" "sha256:${candidate_workflow_digest}" <<'PY'
import json
import sys

path, digest = sys.argv[1], sys.argv[2]
payload = json.load(open(path, encoding="utf-8"))
payload["workflow_sha256"] = digest
json.dump(payload, open(path, "w", encoding="utf-8"), indent=2, sort_keys=True)
PY

status=0
cw_verdict="$(
  python3 scripts/attestation/attestation_gate.py consume --attestation "${cw_doc}" \
    --repo-slug theory-cloud/TableTheory \
    --candidate-head "${cw_head}" --candidate-tree "${cw_tree}" \
    --candidate-root "${candidate_workflow}" \
    --api-fixture "${sandbox}/readback-workflow-ran.json" --offline-test 2>&1
)" || status=$?
if [[ "${status}" -eq 3 ]]; then
  pass "review-only evidence for a candidate workflow change is authenticated and returned review-only (exit 3)"
else
  fail "review-only evidence for a candidate workflow change was not returned review-only (exit ${status}: ${cw_verdict})"
fi
expect_contains "the verdict names the workflow change" "workflow-changed=True" "${cw_verdict}"
expect_contains "the verdict names the content that changed" \
  "changes the protected attestation workflow" "${cw_verdict}"

# The same run data, with the claim flipped to eligibility, must stay refused: the
# tolerance above is for review-only evidence and never becomes a way to obtain a
# merge decision from the verifier being edited.
python3 - "${cw_doc}" "${sandbox}/attestation-workflow-eligible.json" <<'PY'
import json
import sys

document = json.load(open(sys.argv[1], encoding="utf-8"))
document["records"][0]["status"] = "PASS"
document["execution"]["commands"][0]["exit_code"] = 0
document["attestation"]["verification"]["verified"] = True
document["acceptance"]["merge_eligible"] = True
document["acceptance"]["reason"] = "merge-eligible: self-declared by the control"
json.dump(document, open(sys.argv[2], "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
expect_exit 0 "the flipped workflow-change document is still a contract-valid claim" \
  bash "${attest}" validate "${sandbox}/attestation-workflow-eligible.json"
expect_refusal "a workflow-changing candidate cannot claim eligibility from the verifier it edits" \
  "authenticated-workflow-content-mismatch" \
  python3 scripts/attestation/attestation_gate.py consume \
  --attestation "${sandbox}/attestation-workflow-eligible.json" \
  --repo-slug theory-cloud/TableTheory \
  --candidate-head "${cw_head}" --candidate-tree "${cw_tree}" \
  --candidate-root "${candidate_workflow}" \
  --api-fixture "${sandbox}/readback-workflow-ran.json" --offline-test --require-merge-eligible
# ...and the same refusal for a genuinely produced eligible document: eligibility
# is never decided from content that differs from the protected copy, even when the
# candidate checkout would explain the difference.
python3 - "${sandbox}/readback-open.json" "${sandbox}/readback-open-workflow.json" \
  "sha256:${candidate_workflow_digest}" <<'PY'
import json
import sys

payload = json.load(open(sys.argv[1], encoding="utf-8"))
payload["workflow_sha256"] = sys.argv[3]
json.dump(payload, open(sys.argv[2], "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
status=0
eligible_workflow_refusal="$(
  python3 scripts/attestation/attestation_gate.py consume --attestation "${out_open}" \
    --repo-slug theory-cloud/TableTheory \
    --candidate-head "${cand_head}" --candidate-tree "${cand_tree}" \
    --candidate-root "${candidate_workflow}" \
    --api-fixture "${sandbox}/readback-open-workflow.json" --offline-test --require-merge-eligible 2>&1
)" || status=$?
if [[ "${status}" -eq 1 && "${eligible_workflow_refusal}" == *"authenticated-workflow-content-mismatch"* ]]; then
  pass "an eligible document whose run executed other workflow content is refused (exit 1)"
else
  fail "an eligible document with mismatched workflow content was not refused (exit ${status}: ${eligible_workflow_refusal})"
fi

# An unexplained difference is not tolerated: the candidate checkout must carry
# exactly the content the run executed. A digest that matches neither copy, or no
# candidate checkout at all, stays a refusal.
python3 - "${sandbox}/readback-workflow-ran.json" "${sandbox}/readback-workflow-unattributable.json" <<'PY'
import json
import sys

payload = json.load(open(sys.argv[1], encoding="utf-8"))
payload["workflow_sha256"] = "sha256:" + "b" * 64
json.dump(payload, open(sys.argv[2], "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
expect_refusal "an unattributable workflow content difference is still refused" \
  "authenticated-workflow-content-mismatch" \
  python3 scripts/attestation/attestation_gate.py consume --attestation "${cw_doc}" \
  --repo-slug theory-cloud/TableTheory \
  --candidate-head "${cw_head}" --candidate-tree "${cw_tree}" \
  --candidate-root "${candidate_workflow}" \
  --api-fixture "${sandbox}/readback-workflow-unattributable.json" --offline-test
expect_refusal "a workflow content difference with no candidate checkout to attribute it to is refused" \
  "authenticated-workflow-content-mismatch" \
  python3 scripts/attestation/attestation_gate.py consume --attestation "${cw_doc}" \
  --repo-slug theory-cloud/TableTheory \
  --candidate-head "${cw_head}" --candidate-tree "${cw_tree}" \
  --api-fixture "${sandbox}/readback-workflow-ran.json" --offline-test
# The release lane keeps the strict comparison: a release cites evidence about
# content that was verified, and an unverified run is refused before the workflow
# comparison is even reached.
expect_refusal "the release lane does not inherit the review-only workflow tolerance" \
  "release-evidence-unverified" \
  python3 scripts/attestation/attestation_gate.py release \
  --attestation "${cw_doc}" --released-head "${cw_head}" --released-tree "${cw_tree}" \
  --api-fixture "${sandbox}/readback-workflow-ran.json" --offline-test

# Review-only evidence for a candidate that changes nothing keeps its existing
# verdict and says the workflow did not change, so the hosted log states which
# class a run was in rather than leaving a reviewer to infer it.
readback_from_document "${out_ok}" "${sandbox}/readback-ok-ran.json"
python3 - "${sandbox}/readback-ok-ran.json" "sha256:${protected_workflow_digest}" <<'PY'
import json
import sys

path, digest = sys.argv[1], sys.argv[2]
payload = json.load(open(path, encoding="utf-8"))
payload["workflow_sha256"] = digest
json.dump(payload, open(path, "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
status=0
ok_verdict="$(
  python3 scripts/attestation/attestation_gate.py consume --attestation "${out_ok}" \
    --repo-slug theory-cloud/TableTheory \
    --candidate-head "${cand_head}" --candidate-tree "${cand_tree}" \
    --candidate-root "${candidate}" \
    --api-fixture "${sandbox}/readback-ok-ran.json" --offline-test 2>&1
)" || status=$?
if [[ "${status}" -eq 3 ]]; then
  pass "review-only evidence for an unchanged workflow is still authenticated (exit 3)"
else
  fail "review-only evidence for an unchanged workflow was not authenticated (exit ${status}: ${ok_verdict})"
fi
expect_contains "an unchanged workflow is reported as not changed" "workflow-changed=False" "${ok_verdict}"
if [[ "${ok_verdict}" != *"changes the protected attestation workflow"* ]]; then
  pass "an unchanged workflow is not reported as a workflow change"
else
  fail "an unchanged workflow was reported as a workflow change: ${ok_verdict}"
fi

# An unreadable API is a named refusal, not a quiet downgrade. Review-only is a
# verdict about evidence the consumer could read and agree with; when the live
# readback itself fails, the consumer must say so instead of returning the
# no-readback review-only shape, which is green.
expect_refusal "a live readback that cannot read the API is a named refusal, not review-only" \
  "run-readback-unavailable" \
  env -u GH_TOKEN python3 scripts/attestation/attestation_gate.py consume \
  --attestation "${out_ok}" --repo-slug theory-cloud/TableTheory \
  --candidate-head "${cand_head}" --candidate-tree "${cand_tree}" \
  --candidate-root "${candidate}" --api

# The lane itself must treat the review-only exit as a pass - otherwise the
# consumer's exit 3 would be reclassified as a failure by the step that calls it.
if grep -Fq 'review-only:3) echo "attestation-consume: review-only and authenticated"' \
  .github/workflows/protected-evidence-attestation.yml; then
  pass "the attestation lane accepts the review-only exit as a pass"
else
  fail "the attestation lane does not accept the review-only exit as a pass"
fi

# A producer that cannot read the phase policy must refuse rather than guess.
mv "${verifier}/.github/trust/attestation-phase.json" "${sandbox}/phase-parked.json"
status=0
missing_phase="$(produce "${verifier}" "${candidate}" "${sandbox}/readback-ok.json" "${sandbox}/attestation-nophase.json" 2>&1)" || status=$?
if [[ "${status}" -eq 1 && "${missing_phase}" == *"attestation-phase-missing"* ]]; then
  pass "a producer without the encoded phase policy refuses to emit"
else
  fail "a producer without the phase policy did not refuse (exit ${status}: ${missing_phase})"
fi
mv "${sandbox}/phase-parked.json" "${verifier}/.github/trust/attestation-phase.json"

# ---------------------------------------------------------------------------
# 7. The pinned verifier set is coherent and covers the trust decisions.
# ---------------------------------------------------------------------------
pin_check="$(python3 - <<'PY'
import json
from pathlib import Path

pin = json.loads(Path(".github/trust/verifier-pin.json").read_text(encoding="utf-8"))
paths = pin["pinnedPaths"]
problems = []
for relative in paths:
    if not Path(relative).exists():
        problems.append("missing:" + relative)
for required in (
    "scripts/attestation/attest.py",
    "scripts/attestation/attestation_gate.py",
    ".github/trust/attestation-phase.json",
    ".github/trust/isolation.json",
    ".github/workflows/protected-evidence-attestation.yml",
    ".github/workflows/quality-gates.yml",
    ".github/workflows/release-hygiene.yml",
):
    if required not in paths:
        problems.append("unpinned:" + required)
print(",".join(problems))
PY
)"
if [[ -z "${pin_check}" ]]; then
  pass "the protected verifier pin covers every trust decision file and they all exist"
else
  fail "protected verifier pin problems: ${pin_check}"
fi

# ---------------------------------------------------------------------------
# 7b. ADV-TT926-F3: the enforcement surface that runs these controls is inside
# the trust boundary, so a candidate cannot remove the check that judges it.
#
# Failing-first: the stripped copy is shown to still be a valid workflow that
# simply no longer executes the trust tests - the mutation is silent - and the
# pin is then shown refusing the change by name. The non-vacuity assertion above
# (the real file still carries the step) keeps the pair honest.
# ---------------------------------------------------------------------------
stripped="${sandbox}/quality-gates-stripped.yml"
python3 - "${stripped}" <<'PY'
import sys

source = open(".github/workflows/quality-gates.yml", encoding="utf-8").read()
marker = "      - name: Execute the evidence-trust policy tests\n"
start = source.find(marker)
if start < 0:
    raise SystemExit("the trust-test step is missing from quality-gates.yml")
end = source.find("\n      - name:", start + len(marker))
stripped = source[:start] + source[end + 1 :]
open(sys.argv[1], "w", encoding="utf-8").write(stripped)
PY
if grep -Fq "test-evidence-attestation-policy.sh" "${stripped}"; then
  fail "the stripped quality-gates fixture still runs the trust tests, so it isolates nothing"
else
  pass "the stripped quality-gates fixture silently stops executing the trust tests"
fi
if grep -Fq "test-evidence-attestation-policy.sh" .github/workflows/quality-gates.yml; then
  pass "the real quality-gates workflow still executes the evidence-trust policy tests"
else
  fail "the real quality-gates workflow does not execute the evidence-trust policy tests"
fi
expect_exit 1 "a candidate that strips the trust tests from quality-gates is refused by the pin" \
  bash scripts/verify-protected-verifier-pin.sh --changed-file .github/workflows/quality-gates.yml
expect_exit 1 "a candidate that strips the trust tests from the isolation suite is refused by the pin" \
  bash scripts/verify-protected-verifier-pin.sh --changed-file scripts/test-evidence-isolation-policy.sh
expect_exit 1 "a candidate that changes the consumer is refused by the pin" \
  bash scripts/verify-protected-verifier-pin.sh --changed-file scripts/attestation/attestation_gate.py
expect_exit 0 "a candidate that touches no trust path is allowed" \
  bash scripts/verify-protected-verifier-pin.sh --changed-file docs/development/execution-attestation.md

# ---------------------------------------------------------------------------
# 8. Release evidence is bound to the released content (row 12).
#
# A release note cites evidence, and a committed record describes a tree only by
# label. The binding therefore requires the protected attestation to name the
# released commit's own tree and to still read back, and it refuses a legacy
# record, an unverified run and other content - each with its own reason.
# ---------------------------------------------------------------------------
expect_exit 0 "verified evidence bound to the released tree is accepted" \
  python3 scripts/attestation/attestation_gate.py release \
  --attestation "${base}" --released-head "${head}" --released-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-ok.json" --offline-test

expect_refusal "evidence describing other content cannot be released" \
  "released-tree-mismatch" \
  python3 scripts/attestation/attestation_gate.py release \
  --attestation "${base}" --released-head "${head}" \
  --released-tree "$(printf '5%.0s' {1..40})" \
  --api-fixture "${readback_fixtures}/api-readback-ok.json" --offline-test

expect_refusal "a legacy record cannot describe a release" \
  "legacy-evidence-not-an-attestation" \
  python3 scripts/attestation/attestation_gate.py release \
  --attestation "${legacy_record}" \
  --released-head "${head}" --released-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-ok.json" --offline-test

expect_refusal "release evidence must be authenticated, not read" \
  "release-evidence-unauthenticated" \
  python3 scripts/attestation/attestation_gate.py release \
  --attestation "${base}" --released-head "${head}" --released-tree "${tree}"

expect_refusal "a run that cannot be read back cannot describe a release" \
  "run-readback-unavailable" \
  python3 scripts/attestation/attestation_gate.py release \
  --attestation "${base}" --released-head "${head}" --released-tree "${tree}" \
  --api-fixture "${readback_fixtures}/api-readback-missing-run.json" --offline-test

# The lane wrapper refuses unusable input rather than guessing, and it refuses to
# run offline without the attestation it is supposed to bind.
expect_refusal "the release lane refuses an unknown commit" "release-commit-unknown" \
  bash scripts/attestation/release-evidence.sh --release-commit "$(printf '0%.0s' {1..40})"

expect_refusal "the release lane refuses an offline run with no attestation" \
  "offline-test-needs-attestation" \
  bash scripts/attestation/release-evidence.sh --release-commit "$(git rev-parse HEAD)" --offline-test

expect_refusal "the release lane refuses a legacy record supplied as release evidence" \
  "legacy-evidence-not-an-attestation" \
  bash scripts/attestation/release-evidence.sh --release-commit "$(git rev-parse HEAD)" \
  --attestation "${legacy_record}" \
  --api-fixture "${readback_fixtures}/api-readback-ok.json" --offline-test

# Both release workflows must actually call the lane, and only for a release they
# created; the wiring is asserted here and the lane's own controls above prove
# what it does when it runs.
release_binding_wiring="$(python3 scripts/attestation/check-release-wiring.py)"
if [[ -z "${release_binding_wiring}" ]]; then
  pass "both release workflows bind release evidence to the released commit, before any release note is applied"
else
  fail "release-evidence wiring problems: ${release_binding_wiring}"
fi


if [[ "${failures}" -ne 0 ]]; then
  printf 'RESULT FAIL: %d of %d evidence-attestation control(s) failed\n' "${failures}" "${cases}"
  exit 1
fi
printf 'RESULT PASS: %d evidence-attestation control(s); ordinary execution succeeds, forged/stale/mismatched/candidate-owned/legacy evidence fails closed, and eligibility is a policy read from the protected tree\n' "${cases}"
