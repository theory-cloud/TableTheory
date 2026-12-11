#!/usr/bin/env bash
# Purpose: compatibility entry point for a Linux floor proof.
#
# A floor record used to be produced by running the collector inside a floor
# container from this host, with the host's dependency trees removed first so a
# macOS tree could not answer a Linux gate. The collector is now contained for
# every gate, so that concern is structural rather than procedural: a floor record
# is produced in the floor profile's own toolchain image, from a fresh clone of the
# tree under test, and there is no host tree in the path to remove.
#
# This wrapper therefore keeps the old command surface and forwards it to
# scripts/evidence/contained-collect.sh. The options that only made sense for a
# host-run collector are refused by name instead of being silently ignored: a
# caller that asks for one is told what replaced it.
#
# Usage:
#   scripts/evidence/floor-run.sh --profile floor-py3.12 [--gate py]
#   scripts/evidence/floor-run.sh --profile floor-node26 [--all] [--force]
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${repo_root}"

profile=""
forward=()

usage() {
  sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      profile="${2:-}"
      shift 2
      ;;
    --gate|--review-ref)
      forward+=("$1" "${2:-}")
      shift 2
      ;;
    --all|--force|--dry-run)
      forward+=("$1")
      shift
      ;;
    --host-network|--dynamodb-endpoint|--keep-host-state)
      echo "floor-run: FAIL ($1 is a host-run collector option; the collector is contained now." >&2
      echo "floor-run:   the backend is a service container on the run's internal network and the" >&2
      echo "floor-run:   workspace is a fresh clone, so there is no host state to keep or reach." >&2
      exit 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "floor-run: FAIL (unknown argument: $1)" >&2
      exit 2
      ;;
  esac
done

if [[ -z "${profile}" ]]; then
  echo "floor-run: FAIL (--profile is required)" >&2
  exit 2
fi

# A floor record is produced inside the profile's own Linux arm64 toolchain
# image, so this lane binds to one arm64 daemon for every command it starts and
# says which. The daemon is discovered and asked for its architecture rather than
# read off whatever context the host last had active; the host's own
# configuration is untouched, and no context is switched and no colima profile is
# started or stopped. A refusal prints the table of what it saw and stops the run
# before any container exists.
#
# The assignment and the eval are two statements on purpose: `eval "$(...)"`
# reports the status of `eval`, not of the substitution, so a refusal would be
# swallowed by the shell's own success. The resolver's line is an *exporting*
# block, evaluated with `export` so the endpoint reaches the collection this run
# execs into and every docker command it starts, rather than only this shell.
docker_selection="$(python3 scripts/contained/docker_profile.py env)"
eval "export ${docker_selection}"
python3 scripts/contained/docker_profile.py show >&2

exec bash scripts/evidence/contained-collect.sh --profile "${profile}" -- "${forward[@]}"
