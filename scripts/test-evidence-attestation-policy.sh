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

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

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
# 1. Ordinary valid execution succeeds.
# ---------------------------------------------------------------------------
expect_exit 0 "ordinary protected execution is merge-eligible" \
  bash "${attest}" consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" --require-merge-eligible

expect_exit 0 "contract validator accepts the TableTheory protected fixture" \
  bash "${attest}" validate "${base}"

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
  bash "${attest}" consume --attestation gov-infra/evidence/validation/unit/default.json \
  --candidate-head "${head}" --candidate-tree "${tree}"

legacy_missing="$(python3 - <<'PY'
import json
import sys

record = json.load(open("gov-infra/evidence/validation/unit/default.json"))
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
  mkdir -p "${dir}/scripts/attestation" "${dir}/.github/trust"
  cp scripts/attestation/attest.py "${dir}/scripts/attestation/attest.py"
  cp scripts/attestation/attest.sh "${dir}/scripts/attestation/attest.sh"
  cp .github/trust/verifier-pin.json "${dir}/.github/trust/verifier-pin.json"
  mkdir -p "${dir}/gov-infra/contracts"
  cp -R gov-infra/contracts/gov-evidence "${dir}/gov-infra/contracts/"
  cp scripts/validate-execution-attestation-v0_1-fixtures.py "${dir}/scripts/"
  python3 - "${dir}/.github/trust/attestation-phase.json" "${enabled}" <<'PY'
import json
import sys

phase = json.load(open(".github/trust/attestation-phase.json"))
phase["consumerEnabled"] = sys.argv[2] == "true"
if phase["consumerEnabled"]:
    phase["phase"] = "R3-3b-attested-adoption"
    phase["reviewOnlyReason"] = "review-only: consumer enabled control"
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
    --protected-ref refs/heads/staging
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
expect_contains "the review-only reason names the bootstrap phase" "phase R3-3a" \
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
expect_exit 0 "an eligible document is accepted only for its exact candidate" \
  bash "${attest}" consume --attestation "${out_open}" \
  --candidate-head "${cand_head}" --candidate-tree "${cand_tree}" --require-merge-eligible
expect_exit 1 "an eligible document is refused for a different candidate head" \
  bash "${attest}" consume --attestation "${out_open}" \
  --candidate-head "$(printf '7%.0s' {1..40})" --candidate-tree "${cand_tree}" --require-merge-eligible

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
    ".github/trust/attestation-phase.json",
    ".github/trust/isolation.json",
    ".github/workflows/protected-evidence-attestation.yml",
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

if [[ "${failures}" -ne 0 ]]; then
  printf 'RESULT FAIL: %d of %d evidence-attestation control(s) failed\n' "${failures}" "${cases}"
  exit 1
fi
printf 'RESULT PASS: %d evidence-attestation control(s); ordinary execution succeeds, forged/stale/mismatched/candidate-owned/legacy evidence fails closed, and eligibility is a policy read from the protected tree\n' "${cases}"
