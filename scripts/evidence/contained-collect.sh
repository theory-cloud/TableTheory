#!/usr/bin/env bash
# Purpose: produce a profile's evidence records through the contained path.
#
# One command does what row 01 requires of a producing host: build the pinned
# toolchain image family, capture the replay closure (the provisioning phase, which
# may reach a declared origin), produce the records from an execution that cannot
# reach anything but that closure, and then verify every record it wrote against
# this checkout. Nothing here writes to the working tree except the evidence
# records themselves.
#
# The producing path is a script so that it is reviewed, reproduced and run
# identically by whoever produces a record: there is no stage-specific branch, no
# operator-set variable, and no path where a record is written by a run that did
# not execute. It runs on the steward's host; no CI job produces a record, because
# a record produced by the run that exists to read it proves nothing and cannot be
# read back within a pull request's time budget.
#
# Usage:
#   scripts/evidence/contained-collect.sh --profile linux-arm64 [--run DIR]
#   scripts/evidence/contained-collect.sh --profile floor-node22 --run DIR --reuse-closure DIR
#   scripts/evidence/contained-collect.sh --profile linux-arm64 --check-records-only
#
# Options:
#   --profile <id>       proof profile to produce (required)
#   --run <dir>          run directory (default: $HOME/.tabletheory-isolated/runs/<profile>)
#   --reuse-closure <d>  reuse a capture closure instead of capturing into --run
#   --skip-toolchains    use the images already built on this host
#   --jobs <n>           collector worker count (default 1: contained runs are I/O
#                        bound and one at a time keeps the closure deterministic)
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${repo_root}"

profile=""
run=""
closure=""
skip_toolchains="false"
jobs="1"
extra_args=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) profile="${2:-}"; shift 2 ;;
    --run) run="${2:-}"; shift 2 ;;
    --reuse-closure) closure="${2:-}"; shift 2 ;;
    --skip-toolchains) skip_toolchains="true"; shift ;;
    --jobs) jobs="${2:-}"; shift 2 ;;
    --)
      shift
      extra_args=("$@")
      break
      ;;
    --help|-h)
      sed -n '2,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "contained-collect: FAIL (unknown argument: $1)" >&2; exit 2 ;;
  esac
done

if [[ -z "${profile}" ]]; then
  echo "contained-collect: FAIL (--profile is required)" >&2
  exit 2
fi

if [[ -z "${run}" ]]; then
  run="${HOME}/.tabletheory-isolated/runs/${profile}"
fi
if [[ -z "${closure}" ]]; then
  closure="${run}/closure"
fi
mkdir -p "${run}"

# The producing path binds to one daemon for every command it starts, and says
# which: the proof profiles declare linux/arm64 and every toolchain image is built
# for it, so the daemon is discovered and asked rather than read off the host's
# active context. Exported here so the toolchain build, the capture phase, the
# contained execution and the verification all inherit the same selection; the
# host's own configuration is untouched. A refusal stops the collection here,
# before any container or image exists.
#
# The assignment and the eval are two statements on purpose: `eval "$(...)"`
# reports the status of `eval`, not of the substitution, so a refusal would be
# swallowed by the shell's own success. The resolver's line is an *exporting*
# block, evaluated with `export` so the endpoint reaches every docker command this
# script starts -- and every child of it -- instead of only this shell: a bare
# assignment is a shell variable, and the docker calls would have run on whatever
# context the host last had active while the log named the selected endpoint.
docker_selection="$(python3 scripts/contained/docker_profile.py env)"
eval "export ${docker_selection}"
python3 scripts/contained/docker_profile.py show >&2

if [[ "${skip_toolchains}" != "true" ]]; then
  bash scripts/evidence/build-toolchains.sh >&2
else
  bash scripts/evidence/build-toolchains.sh --check >&2
fi

if [[ ! -f "${closure}/mirror/manifest.json" ]]; then
  echo "contained-collect: capture (provisioning phase) -> ${closure}" >&2
  python3 scripts/evidence/validation_evidence.py collect \
    --all --profile "${profile}" --phase capture --jobs "${jobs}" \
    --state-dir "${run}/state-capture" --closure "${closure}" \
    ${extra_args[@]+"${extra_args[@]}"}
fi

echo "contained-collect: execute (no egress) -> records for ${profile}" >&2
python3 scripts/evidence/validation_evidence.py collect \
  --all --profile "${profile}" --phase execute --jobs "${jobs}" \
  --state-dir "${run}/state-execute" --closure "${closure}" \
  ${extra_args[@]+"${extra_args[@]}"}

echo "contained-collect: verify every record against this checkout" >&2
python3 - <<'PY'
import json
import subprocess
import sys
from pathlib import Path

records = sorted(Path("gov-infra/evidence/validation").glob("*/*.json"))
if not records:
    raise SystemExit("contained-collect: FAIL (no records were written)")
failed = []
for record in records:
    document = json.loads(record.read_text(encoding="utf-8"))
    gate = document.get("gate")
    profile = document.get("profile")
    completed = subprocess.run(
        [
            sys.executable,
            "scripts/evidence/validation_evidence.py",
            "verify",
            "--gate",
            gate,
            "--profile",
            profile,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    status = "PASS" if completed.returncode == 0 else "FAIL"
    print(f"contained-collect: verify {gate}/{profile} {status}")
    if completed.returncode != 0:
        failed.append(
            f"{gate}/{profile}: " + (completed.stderr or completed.stdout).strip()[-400:]
        )
if failed:
    for item in failed:
        print("contained-collect: FAIL " + item, file=sys.stderr)
    raise SystemExit(1)
print("contained-collect: PASS (every record verifies against this checkout)")
PY
