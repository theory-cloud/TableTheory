#!/usr/bin/env bash
# Purpose: prove the TableTheory-local execution-attestation trust layer fails closed.
#
# Every case is a control pair: an ordinary valid execution must succeed, and
# each forged, stale, mismatched, candidate-owned or legacy state must be
# refused for its own reason. The contract fixtures themselves are validated by
# the vendored offline validator, so this file never re-implements contract
# rules; it proves the TableTheory consumer and the migration boundary.
#
# Nothing here needs network access, cloud credentials, docker or an operator
# set environment variable.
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
    fail "${description} (refused but not for '${marker}': ${output})"
    return
  fi
  pass "${description} (refused: ${marker})"
}

base="scripts/fixtures/evidence-attestation/protected-eligible.json"
head="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['sha'])" "${base}")"
tree="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['source']['tree'])" "${base}")"
mutants="$(mktemp -d)"
trap 'rm -rf "${mutants}"' EXIT

# ---------------------------------------------------------------------------
# 0. The contract itself: vendored byte-identical, and green offline.
# ---------------------------------------------------------------------------
contract_dir="contracts/gov-evidence/execution-attestation/v0.1"
for required in schema.json README.md CHANGELOG.md; do
  if [[ -f "${contract_dir}/${required}" ]]; then
    pass "contract package carries ${required}"
  else
    fail "contract package is missing ${required}"
  fi
done
expect_exit 0 "vendored contract fixtures validate offline (2 valid, 19 refused for intended reasons)" \
  python3 scripts/validate-execution-attestation-v0_1-fixtures.py

# ---------------------------------------------------------------------------
# 1. Ordinary valid execution succeeds.
# ---------------------------------------------------------------------------
expect_exit 0 "ordinary protected execution is merge-eligible" \
  bash scripts/evidence/attest.sh consume --attestation "${base}" \
  --candidate-head "${head}" --candidate-tree "${tree}" --require-merge-eligible

expect_exit 0 "contract validator accepts the TableTheory protected fixture" \
  bash scripts/evidence/attest.sh validate "${base}"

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
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/head-mismatch.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "tree mismatch fails closed" "does not match source.tree" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/tree-mismatch.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "run attempt mismatch fails closed" "does not match producer run_attempt" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/attempt-mismatch.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "artifact manifest mismatch fails closed" "does not match input manifest" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/manifest-mismatch.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "candidate cannot verify itself" "candidate cannot verify itself" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/verifier-is-candidate.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "unproven verifier ancestry fails closed" "verifier_checkout_ancestor: must be true" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/verifier-not-ancestor.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "missing protected-ref readback fails closed" "required for every verified protected producer" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/verifier-lineage-missing.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "dispatch evidence can never authorize a merge" "only pull_request evidence" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/dispatch-eligible.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "branch-shaped ref under a pull_request event fails closed" "refs/pull/<number>/head" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/branch-ref-under-pull-request.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "stale attempt fails closed" "does not match producer run_attempt" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/stale-attempt.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "FAIL-marked evidence is never merge-eligible" "FAIL/BLOCKED records are ineligible" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/fail-marked-eligible.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "a failing command cannot be recorded as PASS" "nonzero exit cannot be PASS" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/pass-record-with-nonzero-exit.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "an unprotected ref cannot host the verifier" "does not match required pattern" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/unprotected-ref.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "local execution cannot become merge-eligible by claiming the protected class" "local evidence cannot be merge-eligible" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/local-claiming-protected.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "credential-shaped content is refused" "credential-shaped content is forbidden" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/credential-in-document.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "attestation before execution completion is refused" "must not precede execution completion" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/temporal-inversion.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "isolated_local can never be merge-eligible" "isolated local evidence is review-only" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/local-class-eligible.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "the required proof non-claims cannot be dropped" "too few items" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/missing-nonclaim.json" --candidate-head "${head}" --candidate-tree "${tree}"
expect_refusal "a candidate head that is not the attested head fails closed" "head-mismatch" \
  bash scripts/evidence/attest.sh consume --attestation "${base}" --candidate-head "8"*40 --candidate-tree "${tree}"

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
expect_exit 3 "isolated local evidence is accepted as review-only" \
  bash scripts/evidence/attest.sh consume \
  --attestation contracts/gov-evidence/execution-attestation/v0.1/fixtures/valid/isolated-local-review-only.json \
  --repo-slug theory-cloud/Autheory \
  --candidate-head "$(python3 -c "import json;print(json.load(open('contracts/gov-evidence/execution-attestation/v0.1/fixtures/valid/isolated-local-review-only.json'))['source']['sha'])")" \
  --candidate-tree "$(python3 -c "import json;print(json.load(open('contracts/gov-evidence/execution-attestation/v0.1/fixtures/valid/isolated-local-review-only.json'))['source']['tree'])")"

expect_exit 1 "review-only evidence cannot satisfy a merge-eligibility requirement" \
  bash scripts/evidence/attest.sh consume \
  --attestation contracts/gov-evidence/execution-attestation/v0.1/fixtures/valid/isolated-local-review-only.json \
  --repo-slug theory-cloud/Autheory \
  --candidate-head "$(python3 -c "import json;print(json.load(open('contracts/gov-evidence/execution-attestation/v0.1/fixtures/valid/isolated-local-review-only.json'))['source']['sha'])")" \
  --candidate-tree "$(python3 -c "import json;print(json.load(open('contracts/gov-evidence/execution-attestation/v0.1/fixtures/valid/isolated-local-review-only.json'))['source']['tree'])")" \
  --require-merge-eligible

# ---------------------------------------------------------------------------
# 4. The migration boundary: the legacy record model is refused as attestation.
# This is the old-behaviour control. The legacy verifier still verifies its own
# records (unchanged); what changes is that such a record can never be read as
# an execution attestation, and it carries no run/attempt/head/tree binding at
# all, which is why it could not be one.
# ---------------------------------------------------------------------------
expect_refusal "a legacy validation record is not an attestation" "legacy-evidence-not-an-attestation" \
  bash scripts/evidence/attest.sh consume --attestation gov-infra/evidence/validation/unit/default.json \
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

python3 - "${mutants}/legacy-claiming-eligibility.json" <<'PY'
import json
import sys

record = json.load(open("gov-infra/evidence/validation/unit/default.json"))
record["acceptance"] = {"merge_eligible": True, "reason": "forged", "post_merge_recheck_required": False}
json.dump(record, open(sys.argv[1], "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
mkdir -p "${mutants}/evidence"
cp "${mutants}/legacy-claiming-eligibility.json" "${mutants}/evidence/forged.json"
expect_refusal "a legacy record presenting attestation eligibility is refused" "legacy record carries attestation acceptance fields" \
  bash scripts/evidence/attestation-gate.sh legacy --evidence-root "${mutants}/evidence"

mkdir -p "${mutants}/evidence2"
python3 - "${mutants}/evidence2/forged.json" <<'PY'
import json
import sys

doc = json.load(open("scripts/fixtures/evidence-attestation/protected-eligible.json"))
doc["acceptance"]["merge_eligible"] = True
doc["attestation"]["verification"]["run_readback"]["head_sha"] = "9" * 40
json.dump(doc, open(sys.argv[1], "w", encoding="utf-8"), indent=2, sort_keys=True)
PY
expect_refusal "a committed document claiming the contract but failing it is refused" "claims the attestation contract but fails it" \
  bash scripts/evidence/attestation-gate.sh legacy --evidence-root "${mutants}/evidence2"

expect_exit 0 "the real evidence tree mixes no legacy record with attestation eligibility" \
  bash scripts/evidence/attestation-gate.sh legacy

# ---------------------------------------------------------------------------
# 5. Unreadable and hostile input.
# ---------------------------------------------------------------------------
printf 'not json\n' >"${mutants}/garbage.json"
expect_exit 1 "an unreadable attestation is refused" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/garbage.json" \
  --candidate-head "${head}" --candidate-tree "${tree}"
expect_exit 1 "a missing attestation is refused" \
  bash scripts/evidence/attest.sh consume --attestation "${mutants}/absent.json" \
  --candidate-head "${head}" --candidate-tree "${tree}"

# A document from another repository can never authorize this one.
expect_refusal "another repository's attestation cannot authorize this candidate" "source-repo-mismatch" \
  bash scripts/evidence/attest.sh consume \
  --attestation contracts/gov-evidence/execution-attestation/v0.1/fixtures/valid/protected-ci-attested-pass.json \
  --candidate-head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  --candidate-tree bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# ---------------------------------------------------------------------------
# 6. The pinned verifier set is coherent and covers the trust decisions.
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
for required in ("scripts/evidence/attest.py", "scripts/evidence/attestation-gate.py",
                 ".github/trust/isolation.json", ".github/workflows/protected-evidence-attestation.yml"):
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
printf 'RESULT PASS: %d evidence-attestation control(s); ordinary execution succeeds, forged/stale/mismatched/candidate-owned/legacy evidence fails closed\n' "${cases}"
