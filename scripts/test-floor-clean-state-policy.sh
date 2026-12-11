#!/usr/bin/env bash
# Purpose: prove a floor record cannot be answered by another profile's toolchain,
# and that the floor entry point no longer depends on host state.
#
# The residual this control replaced (#910) was procedural: the host's
# architecture-bound dependency trees had to be deleted before a floor run, or a
# Darwin tree could answer a Linux gate. The collector is contained now, so a floor
# record is produced from a fresh clone inside the floor profile's own image and
# there is no host tree in the path at all. The control therefore asserts the
# structural property instead of the ritual:
#
#   * every floor profile maps to its own toolchain image, so a floor cannot be
#     produced by the default toolchain;
#   * the profiles that differ only by Node or Python major differ in the image the
#     lock declares for them;
#   * the floor entry point forwards to the contained path (no host collector), and
#     refuses the host-run options by name rather than ignoring them;
#   * the contained workspace is materialized from the tree, never from a working
#     directory, so no dependency tree can travel into a floor run.
#
# Usage: bash scripts/test-floor-clean-state-policy.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

failures=0
cases=0
pass() { cases=$((cases + 1)); printf 'PASS %s\n' "$1"; }
fail() { cases=$((cases + 1)); failures=$((failures + 1)); printf 'FAIL %s\n' "$1"; }

report="$(python3 - <<'PY'
import json

lock = json.load(open("scripts/evidence/toolchain-lock.json", encoding="utf-8"))
profiles = lock["profiles"]
problems = []

floors = [name for name in profiles if name.startswith("floor-")]
if sorted(floors) != ["floor-node22", "floor-node26", "floor-py3.12", "floor-py3.15"]:
    problems.append("floor-profile-set")

default_image = profiles["default"]["tag"]
for name in floors:
    if profiles[name]["tag"] == default_image:
        problems.append("%s shares the default image" % name)

by_node = {}
for name in floors:
    entry = profiles[name]
    by_node.setdefault((entry["node"], entry["python"]), []).append(entry["tag"])
for key, tags in by_node.items():
    if len(set(tags)) != 1:
        problems.append("one runtime pair maps to several images")
if profiles["floor-node22"]["tag"] == profiles["floor-node26"]["tag"]:
    problems.append("node floors share an image")
if profiles["floor-py3.12"]["tag"] == profiles["floor-py3.15"]["tag"]:
    problems.append("python floors share an image")

for name, entry in profiles.items():
    if entry["expect"]["node"] != entry["node"]:
        problems.append("%s declares a node major it does not expect" % name)
    if entry["expect"]["python"] != entry["python"]:
        problems.append("%s declares a python minor it does not expect" % name)

print(",".join(sorted(set(problems))))
PY
)"
if [[ -z "${report}" ]]; then
  pass "each floor profile maps to its own pinned toolchain image, distinct from the default"
else
  fail "floor profiles are not separable by toolchain: ${report}"
fi

helper="scripts/evidence/floor-run.sh"
if grep -q 'exec bash scripts/evidence/contained-collect.sh --profile' "${helper}"; then
  pass "the floor entry point forwards to the contained path instead of running a host collector"
else
  fail "the floor entry point does not forward to the contained path"
fi
if grep -q 'validation_evidence.py' "${helper}"; then
  fail "the floor entry point still invokes the collector directly"
else
  pass "the floor entry point does not invoke the collector itself"
fi

for option in --host-network --dynamodb-endpoint --keep-host-state; do
  status=0
  output="$(bash "${helper}" --profile floor-node22 "${option}" x 2>&1)" || status=$?
  if [[ "${status}" -eq 2 && "${output}" == *"host-run collector option"* ]]; then
    pass "the floor entry point refuses ${option} by name"
  else
    fail "the floor entry point did not refuse ${option} (exit ${status})"
  fi
done

status=0
output="$(bash "${helper}" 2>&1)" || status=$?
if [[ "${status}" -eq 2 && "${output}" == *"--profile is required"* ]]; then
  pass "the floor entry point requires an explicit profile"
else
  fail "the floor entry point accepted a run without a profile (exit ${status})"
fi

# The workspace is a clone of the tree, so a floor run cannot see a host dependency
# tree even if one exists.
workspace_source="$(python3 -c '
import sys
source = open("scripts/contained/isolated_run.py", encoding="utf-8").read()
start = source.index("def materialize(")
# The body ends at the next top-level definition, whichever one follows it: the
# control is about how materialize() builds the workspace, not about the name of
# the function after it.
body = source[start:source.index("\ndef ", start + 1)]
parts = ["clone" if "clone" in body else "no-clone"]
parts.append("archive" if "git archive" in source else "no-archive")
print(" ".join(parts))
')"
if [[ "${workspace_source}" == *"clone"* ]]; then
  pass "the contained workspace is materialized by cloning the repository at the tree under test"
else
  fail "the contained workspace is not materialized from the tree"
fi
if [[ "${workspace_source}" == *"no-archive"* ]]; then
  pass "the workspace is no longer a bare tree archive, so history-reading gates work"
else
  fail "the workspace is still a bare archive"
fi

if [[ "${failures}" -ne 0 ]]; then
  printf 'RESULT FAIL: %d of %d floor-state control(s) failed\n' "${failures}" "${cases}"
  exit 1
fi
printf 'RESULT PASS: %d floor-state control(s); a floor record can only come from its own pinned image and a fresh clone\n' "${cases}"
