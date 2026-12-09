#!/usr/bin/env bash
# Purpose: controls for the release-history input class of the validation
# evidence producer and verifier.
#
# A generated release moves exactly two tracked files: the release-please
# manifest and the changelog. Neither carries product bytes, so neither may be
# able to stale a record; everything else must still fail closed. Every case
# below runs the real scripts against a throwaway git repository, and the policy
# cases run the real scripts/evidence/check-policy.py, so nothing is mocked at
# the entry point.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python_bin="${PYTHON:-python3}"
evidence_py="${repo_root}/scripts/evidence/validation_evidence.py"
policy_py="${repo_root}/scripts/evidence/check-policy.py"
registry_real="${repo_root}/scripts/evidence/validation-gates.json"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/tabletheory-validation-evidence.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

# The rubric collector runs this self-test with its own evidence environment
# exported (force/reuse/profile). The fixture controls those itself.
unset TABLE_THEORY_EVIDENCE_FORCE TABLE_THEORY_EVIDENCE_REUSE TABLE_THEORY_EVIDENCE_PROFILE \
  TABLE_THEORY_EVIDENCE_CONSUME_LOG

scratch="${tmp}/repo"
registry="${tmp}/registry.json"
mkdir -p "${scratch}/evidence" "${scratch}/features"

cat >"${registry}" <<'JSON'
{
  "schemaVersion": 1,
  "evidenceDirectory": "evidence",
  "localLogDirectory": "evidence/local",
  "clockSkewSeconds": 300,
  "securityMaxAgeSeconds": 86400,
  "runner": {"maxWorkers": 2, "resources": {"cpu": 2, "repo-write": 1, "docker": 1, "network": 1}},
  "nonProductPaths": ["docs/", "scripts/"],
  "releaseOnly": {
    "exact": ["CHANGELOG.md", ".release-please-manifest.json"],
    "prefixes": [],
    "patterns": []
  },
  "releaseNotes": {
    "exact": ["CHANGELOG.md", ".release-please-manifest.json"]
  },
  "securityInputs": {
    "exact": [],
    "patterns": []
  },
  "proofProfiles": {
    "default": {
      "environment": {
        "go": "go1.27.4",
        "node": "24",
        "python": "3.14",
        "platform": {"os": "linux", "arch": "arm64"}
      }
    }
  },
  "gates": {
    "unit": {
      "kind": "source",
      "environment": ["go", "node", "python"],
      "profiles": ["default"],
      "resource": "cpu",
      "paths": ["src.txt", "features/", "CHANGELOG.md", ".release-please-manifest.json"],
      "commands": [{"id": "unit", "argv": ["true"]}]
    }
  }
}
JSON

# The collector is a client of the contained runner, so this self-test supplies a
# recorded double of that CLI instead of a container: the subject here is the
# collector's record semantics (scope digests, applicability, release-history
# projection), and it must be exercisable on a machine with no container runtime -
# including inside a contained gate, where `make rubric` runs this file.
stub_runner="${tmp}/stub-runner.py"
cat >"${stub_runner}" <<'STUB'
#!/usr/bin/env python3
"""Recorded double of scripts/attestation/isolated_run.py for the collector self-test."""
import hashlib
import json
import os
import subprocess
import sys

ENVIRONMENT = {
    "go": "go1.27.4",
    "node": "v24.11.0",
    "python": "3.14.1",
    "platform": {"os": "linux", "arch": "arm64"},
}


def flag(name):
    if name in sys.argv:
        return sys.argv[sys.argv.index(name) + 1]
    return ""


command = sys.argv[1] if len(sys.argv) > 1 else ""
if command == "prepare":
    state_dir = flag("--state")
    os.makedirs(state_dir, exist_ok=True)
    workspace = os.path.join(state_dir, "workspace")
    os.makedirs(workspace, exist_ok=True)
    state = {
        "id": "stub",
        "profile": flag("--profile"),
        "workspace": workspace,
        "closure": flag("--closure") or os.path.join(state_dir, "closure"),
        "head": "0" * 40,
        "tree": "0" * 40,
        "image": {
            "ref": "tabletheory-evidence:stub",
            "id": "sha256:" + "0" * 64,
            "digest": "tabletheory-evidence:stub@sha256:" + "0" * 64,
            "lockDigest": "sha256:" + "0" * 64,
            "profile": "stub",
        },
        "phase": flag("--phase"),
    }
    os.makedirs(state["closure"], exist_ok=True)
    with open(os.path.join(state_dir, "state.json"), "w", encoding="utf-8") as handle:
        json.dump(state, handle)
    print(json.dumps(state))
elif command == "probe":
    print(json.dumps({"environment": ENVIRONMENT, "image": {"ref": "stub"}, "profile": flag("--profile")}))
elif command == "finalize-closure":
    print(json.dumps({"entries": 0, "digest": "sha256:" + "1" * 64}))
elif command == "exec":
    argv = json.loads(flag("--argv"))
    log_path = flag("--log")
    environment = dict(os.environ)
    index = [i for i, item in enumerate(sys.argv) if item == "--env"]
    for position in index:
        key, _, value = sys.argv[position + 1].partition("=")
        environment[key] = value
    os.makedirs(os.path.dirname(log_path), exist_ok=True)
    with open(log_path, "wb") as handle:
        completed = subprocess.run(argv, stdout=handle, stderr=subprocess.STDOUT, env=environment, check=False)
    digest = hashlib.sha256(open(log_path, "rb").read()).hexdigest()
    print(
        json.dumps(
            {
                "gate": flag("--gate"),
                "phase": flag("--phase"),
                "exitCode": completed.returncode,
                "logPath": log_path,
                "logSha256": "sha256:" + digest,
                "consumeLog": None,
                "environment": ENVIRONMENT,
                "services": [],
                "image": {"ref": "tabletheory-evidence:stub", "id": "sha256:" + "0" * 64, "lockDigest": "sha256:" + "0" * 64},
                "probe": {"logPath": log_path, "logSha256": "sha256:" + digest, "passed": True},
                "networks": {"gate": ["internal"], "mirror": ["internal"]},
                "closureDigest": "sha256:" + "1" * 64,
            }
        )
    )
else:
    print("stub-runner: unknown command %s" % command, file=sys.stderr)
    raise SystemExit(2)
STUB
chmod +x "${stub_runner}"

# The fixture's proof profile and the double describe the same container, and the
# collector refuses a record when they disagree. Both live in this file, so this
# is a check on the collector's binding rather than a second source of truth.
"${python_bin}" "${evidence_py}" --registry "${registry}" probe --profile default \
  --runner "${stub_runner}" --state-dir "${tmp}/probe-state" >"${tmp}/probe.log"

init_repo() {
  (
    cd "${scratch}"
    git init -q -b staging
    git config user.name "validation-evidence self-test"
    git config user.email "validation-evidence@example.invalid"
    git config commit.gpgsign false
    printf 'one\n' >src.txt
    printf 'feature\n' >features/a.txt
    printf '# Changelog\n\n## [1.0.0](https://example.invalid/compare/v0.9.0...v1.0.0) (2026-01-01)\n\n* seed\n' >CHANGELOG.md
    printf '{\n  ".": "1.0.0"\n}\n' >.release-please-manifest.json
    printf 'keep\n' >evidence/.gitkeep
    git add -A
    git commit -q -m "fix: seed"
  )
}

commit_all() {
  local message="$1"
  (
    cd "${scratch}"
    git add -A
    git commit -q -m "${message}"
  )
}

collect() {
  "${python_bin}" "${evidence_py}" --registry "${registry}" collect --root "${scratch}" \
    --runner "${stub_runner}" --state-dir "${tmp}/state" --closure "${tmp}/closure" "$@"
}

verify() {
  "${python_bin}" "${evidence_py}" --registry "${registry}" verify --root "${scratch}" "$@"
}

pass_count=0
expect_ok() {
  local label="$1"
  shift
  if ! "$@" >"${tmp}/out.log" 2>&1; then
    echo "test-validation-evidence: FAIL (${label})" >&2
    cat "${tmp}/out.log" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
  echo "test-validation-evidence: PASS ${label}"
}

expect_fail() {
  local label="$1"
  shift
  if "$@" >"${tmp}/out.log" 2>&1; then
    echo "test-validation-evidence: FAIL (${label}; command unexpectedly passed)" >&2
    cat "${tmp}/out.log" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
  echo "test-validation-evidence: PASS ${label}"
}

expect_output() {
  local label="$1"
  local needle="$2"
  shift 2
  if ! "$@" >"${tmp}/out.log" 2>&1; then
    echo "test-validation-evidence: FAIL (${label})" >&2
    cat "${tmp}/out.log" >&2
    exit 1
  fi
  if ! grep -Fq -- "${needle}" "${tmp}/out.log"; then
    echo "test-validation-evidence: FAIL (${label}; missing ${needle})" >&2
    cat "${tmp}/out.log" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
  echo "test-validation-evidence: PASS ${label}"
}

# 1. Baseline: collect once, then verify the identical tree.
init_repo
expect_ok "collect the release-history fixture" collect --gate unit
expect_output "verify identical inputs" "mode=evidence-verified" verify --gate unit

# 2. The release transform itself: release-please bumps the manifest value and
# prepends a generated section to the changelog, exactly the two paths a
# TableTheory release commit modifies.
cat >"${scratch}/.release-please-manifest.json" <<'JSON'
{
  ".": "1.2.0"
}
JSON
cat >"${tmp}/changelog.new" <<'MD'
## [1.2.0](https://example.invalid/compare/v1.1.0...v1.2.0) (2026-01-02)


### Bug Fixes

* **release:** keep the generated section out of product proof ([abcdef1](https://example.invalid/commit/abcdef1))
MD
printf '# Changelog\n\n' >"${scratch}/CHANGELOG.md.merged"
cat "${tmp}/changelog.new" >>"${scratch}/CHANGELOG.md.merged"
printf '\n' >>"${scratch}/CHANGELOG.md.merged"
tail -n +3 "${scratch}/CHANGELOG.md" >>"${scratch}/CHANGELOG.md.merged"
mv "${scratch}/CHANGELOG.md.merged" "${scratch}/CHANGELOG.md"
commit_all "fix: release 1.2.0 generated by release-please"
expect_output "verify accepts a release-please back-merge unchanged records" \
  "mode=release-transformation-verified" verify --gate unit

# 3. Release history may be edited by hand without staling product proof.
printf '\n* a hand-written note in an existing section\n' >>"${scratch}/CHANGELOG.md"
commit_all "fix: add a hand-written note to an existing section"
expect_ok "a changelog prose edit does not stale a record" verify --gate unit

# 4. The manifest's structure still binds: an unexpected package fails closed.
cp "${scratch}/.release-please-manifest.json" "${tmp}/manifest.json.bak"
cat >"${scratch}/.release-please-manifest.json" <<'JSON'
{
  ".": "1.2.0",
  "ts": "9.9.9"
}
JSON
commit_all "fix: add an unexpected package to the release manifest"
expect_fail "a release-manifest structural edit still stales the record" verify --gate unit
cp "${tmp}/manifest.json.bak" "${scratch}/.release-please-manifest.json"
commit_all "fix: restore the release manifest"

# 5. A product byte still fails closed behind release history.
cp "${scratch}/src.txt" "${tmp}/src.txt.bak"
printf 'x\n' >>"${scratch}/src.txt"
commit_all "fix: change a product byte"
expect_fail "a product byte still stales the record behind release history" verify --gate unit
cp "${tmp}/src.txt.bak" "${scratch}/src.txt"
commit_all "fix: restore the product byte"
expect_output "verify recovers when the product byte returns" \
  "mode=release-transformation-verified" verify --gate unit

# 6. The policy holds the class to the reviewed allowlist. Each case mutates a
#    copy of the real registry, so the real tree is what the final case proves.
policy_case() {
  local label="$1"
  local expected="$2"
  shift 2
  cp "${registry_real}" "${tmp}/registry-under-test.json"
  "${python_bin}" - "${tmp}/registry-under-test.json" "$@" <<'PY'
import json
import sys

path, mutation = sys.argv[1], sys.argv[2]
data = json.loads(open(path, encoding="utf-8").read())
if mutation == "drop":
    data.pop("releaseNotes", None)
elif mutation == "unreviewed":
    data["releaseNotes"]["exact"].append("docs/notes.md")
elif mutation == "prefixes":
    data["releaseNotes"] = {"prefixes": ["CHANGELOG.md"]}
else:
    raise SystemExit(f"unknown mutation {mutation}")
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2)
    handle.write("\n")
PY
  local output
  if output="$("${python_bin}" "${policy_py}" --registry "${tmp}/registry-under-test.json" 2>&1)"; then
    echo "test-validation-evidence: FAIL (${label}; policy accepted the mutation)" >&2
    printf '%s\n' "${output}" >&2
    exit 1
  fi
  if ! grep -Fq -- "${expected}" <<<"${output}"; then
    echo "test-validation-evidence: FAIL (${label}; missing ${expected})" >&2
    printf '%s\n' "${output}" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
  echo "test-validation-evidence: PASS ${label}"
}

policy_case "a registry without the class fails the policy" \
  "must declare the releaseNotes class" drop
policy_case "an unreviewed release-notes path fails the policy" \
  "must match the reviewed allowlist exactly" unreviewed
policy_case "a prefixed release-notes class fails the policy" \
  "must declare exact paths only" prefixes
expect_ok "the real registry satisfies the release-notes policy" \
  "${python_bin}" "${policy_py}"

# The integration gate's declared scope must actually bind the lane it runs. A
# declared path only proves something if changing that file changes the gate's
# scope digest, so this case mutates each lane input in memory against the real
# registry and the real snapshot: the collector's own scope_digest decides, nothing
# is stubbed. Before the scope was widened, every file here lived under the
# non-product `scripts/` path, so mutating it left the digest identical and a
# recorded integration proof kept verifying a tree the lane had changed under it
# (THE-3778). A docs file that the gate does not claim is the negative control: it
# must leave the digest alone, or the check would pass on any file and prove
# nothing.
if ! "${python_bin}" - "${evidence_py}" "${registry_real}" "${repo_root}" >"${tmp}/scope.log" 2>&1 <<'PY'
import importlib.util
import sys
from dataclasses import replace
from pathlib import Path

module_path, registry_path, root = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
spec = importlib.util.spec_from_file_location("validation_evidence", module_path)
module = importlib.util.module_from_spec(spec)
# Register before executing: the collector's dataclasses resolve their string
# annotations through sys.modules, and an unregistered module makes that lookup
# fail before any control runs.
sys.modules["validation_evidence"] = module
spec.loader.exec_module(module)

registry = module.load_registry(registry_path)
snapshot = module.load_snapshot(root, registry)
gate = registry.gates["integration"]
paths = gate["paths"]

# The independent expectation: the lane machinery plus every module the lane file
# names. Kept here rather than imported from the policy checker so this control can
# disagree with it.
lane_machinery = [
    "scripts/verify-example-integration.sh",
    "scripts/example-integration-lanes.txt",
    "scripts/example-integration-exemptions.txt",
    "scripts/example_integration_lanes.py",
    "scripts/test-example-integration-lane-policy.sh",
    "scripts/fixtures/example-integration-lanes/good/exemptions.txt",
]
modules = [
    line.split("#", 1)[0].strip()
    for line in (root / "scripts/example-integration-lanes.txt").read_text(encoding="utf-8").splitlines()
    if line.split("#", 1)[0].strip()
]
targets = lane_machinery + [f"{name}/go.mod" for name in modules]

failures = []
baseline, baseline_count = module.scope_digest(snapshot, paths)
if baseline_count < 1:
    failures.append("the integration gate scope matched no file at all")


def mutate(relative):
    entry = snapshot.files.get(relative)
    if entry is None:
        failures.append(f"{relative}: not present in the snapshot")
        return None
    files = dict(snapshot.files)
    files[relative] = replace(entry, data=entry.data + b"\n# scoped-input mutation\n")
    return replace(snapshot, files=files)


for target in targets:
    mutated = mutate(target)
    if mutated is None:
        continue
    digest, _ = module.scope_digest(mutated, paths)
    if digest == baseline:
        failures.append(f"{target}: changing it does not stale the integration record")

negative = "docs/development/validation-evidence.md"
mutated = mutate(negative)
if mutated is not None:
    digest, _ = module.scope_digest(mutated, paths)
    if digest != baseline:
        failures.append(f"{negative}: a file the gate does not claim must not stale it")

if failures:
    for failure in failures:
        print(f"scope-binding: {failure}")
    raise SystemExit(1)
print(f"scope-binding: PASS ({len(targets)} lane input(s) stale the integration record)")
PY
then
  echo "test-validation-evidence: FAIL (the integration scope does not bind the lane it runs)" >&2
  cat "${tmp}/scope.log" >&2
  exit 1
fi
pass_count=$((pass_count + 1))
echo "test-validation-evidence: PASS the integration scope binds every input its lane runs"

echo "test-validation-evidence: PASS (${pass_count} checks)"
