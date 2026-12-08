#!/usr/bin/env bash
# Purpose: require the Factory provenance trailer on commits that claim a Factory
# assignment, without rewriting history and without demanding a trailer from
# ordinary maintenance.
#
# THE-3825: the seven commits of PR #922 landed without the repository's
# `Refs Factory docs/058 <assignment>.` trailer, so the accepted history no longer
# says which Factory assignment produced it. That history is not rewritten here.
# What this check does instead is bind the requirement to the pull request that
# declares an assignment, and apply it from the next commit onward.
#
# Opt-in, not blanket:
#   * A pull request whose body begins with YAML front matter carrying
#     `assignment_id:` is a Factory-assigned pull request. Every commit it adds -
#     every commit reachable from the head and not from the base - must carry
#     `Refs Factory docs/058 <assignment_id>.` on its own line.
#   * A pull request with no front matter, or with front matter that names no
#     assignment, is ordinary maintenance: nothing is required. Historical
#     commits are therefore never re-judged, and no old commit can start failing
#     this check retroactively.
#   * Release-process-generated commits are exempt: merge commits (the release
#     lane merges with pull requests, and a merge is a fact about the branch, not
#     an authored change) and release-please's own release commits.
#
# Fail closed: a declared assignment whose value is malformed fails, and so does
# an opted-in pull request that exposes no commits at all, because in both cases
# the check cannot show that the requirement was met.
#
# Usage:
#   bash scripts/verify-factory-provenance.sh --event "$GITHUB_EVENT_PATH"
#   bash scripts/verify-factory-provenance.sh --pr-body FILE --base SHA --head REF
#   bash scripts/verify-factory-provenance.sh --pr-body FILE --base SHA --head REF --repo DIR
#
# Exit codes: 0 the requirement holds or does not apply; 1 it does not hold; 2 usage.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

event_file=""
pr_body_file=""
base=""
head=""
repo="${repo_root}"
want_commits=0

usage() {
  sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --event)
      event_file="${2:-}"
      shift 2
      ;;
    --pr-body)
      pr_body_file="${2:-}"
      shift 2
      ;;
    --base)
      base="${2:-}"
      shift 2
      ;;
    --head)
      head="${2:-}"
      shift 2
      ;;
    --repo)
      repo="${2:-}"
      shift 2
      ;;
    --print-commits)
      want_commits=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "factory-provenance: unknown argument $1" >&2
      exit 2
      ;;
  esac
done

workdir="$(mktemp -d)"
cleanup() { rm -rf -- "${workdir}"; }
trap cleanup EXIT

body_file=""
if [[ -n "${event_file}" ]]; then
  if [[ ! -f "${event_file}" ]]; then
    echo "factory-provenance: FAIL (event payload ${event_file} is missing)" >&2
    exit 1
  fi
  # A workflow_dispatch run has no pull request: there is nothing to bind the
  # requirement to, so the check does not apply. The reader signals that case with
  # its own exit status (3), so the status is captured directly. It must not be
  # captured from a negated command: `if ! python3 ...; then status=$?` reads the
  # negated status, which is 0 exactly when the reader failed, so the 3 was lost
  # and every `--event` run without a pull request - the manual rubric dispatch
  # included - printed the intended skip and then failed as unreadable
  # (ADV-TT923-R4-1).
  set +e
  python3 - "${event_file}" "${workdir}" <<'PY'
import json
import sys

event_path, workdir = sys.argv[1], sys.argv[2]
try:
    with open(event_path, encoding="utf-8") as handle:
        event = json.load(handle)
except (OSError, UnicodeDecodeError, ValueError) as error:
    # A payload that cannot be read is a failure, never a skip: report why and let
    # the caller turn the non-zero status into its own FAIL line.
    print(f"factory-provenance: the event payload {event_path} is unreadable: {error}", file=sys.stderr)
    raise SystemExit(1)
if not isinstance(event, dict):
    print(f"factory-provenance: the event payload {event_path} is not a JSON object", file=sys.stderr)
    raise SystemExit(1)
pull_request = event.get("pull_request")
if not pull_request:
    print("factory-provenance: SKIP (this run has no pull request to bind an assignment to)")
    raise SystemExit(3)
body = pull_request.get("body") or ""
with open(f"{workdir}/body.txt", "w", encoding="utf-8") as handle:
    handle.write(body)
with open(f"{workdir}/base.txt", "w", encoding="utf-8") as handle:
    handle.write(((pull_request.get("base") or {}).get("sha") or "").strip())
with open(f"{workdir}/head.txt", "w", encoding="utf-8") as handle:
    handle.write(((pull_request.get("head") or {}).get("sha") or "").strip())
PY
  event_status=$?
  set -e
  if [[ ${event_status} -eq 3 ]]; then
    exit 0
  fi
  if [[ ${event_status} -ne 0 ]]; then
    echo "factory-provenance: FAIL (the event payload could not be read)" >&2
    exit 1
  fi
  body_file="${workdir}/body.txt"
  [[ -z "${base}" ]] && base="$(cat "${workdir}/base.txt")"
  [[ -z "${head}" ]] && head="$(cat "${workdir}/head.txt")"
elif [[ -n "${pr_body_file}" ]]; then
  if [[ ! -f "${pr_body_file}" ]]; then
    echo "factory-provenance: FAIL (pull request body ${pr_body_file} is missing)" >&2
    exit 1
  fi
  body_file="${pr_body_file}"
fi

if [[ -z "${body_file}" ]]; then
  echo "factory-provenance: nothing to check: pass --event or --pr-body" >&2
  exit 2
fi

# The assignment the pull request declares, or nothing when the front matter does
# not opt in. Front matter is the leading `---` block only: a `---` further down
# the body is prose, not metadata.
set +e
assignment="$(python3 - "${body_file}" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read()
lines = text.splitlines()
if not lines or lines[0].strip() != "---":
    print("")
    raise SystemExit(0)
for index in range(1, len(lines)):
    if lines[index].strip() == "---":
        block = lines[1:index]
        break
else:
    # An unterminated block is not front matter: the body simply starts with a
    # horizontal rule.
    print("")
    raise SystemExit(0)

value = None
for line in block:
    match = re.match(r"^assignment_id\s*:\s*(.*)$", line)
    if match:
        value = match.group(1).strip().strip('"').strip("'")
if value is None:
    # No key: the pull request does not opt in.
    print("")
    raise SystemExit(0)
if value == "":
    # The key is present and names nothing: a broken opt-in, not an exemption.
    print("__empty__")
    raise SystemExit(0)
print(value)
PY
)"
assignment_status=$?
set -e
if [[ ${assignment_status} -ne 0 ]]; then
  echo "factory-provenance: FAIL (the pull request front matter could not be read)" >&2
  exit 1
fi

if [[ -z "${assignment}" ]]; then
  echo "factory-provenance: SKIP (no assignment_id in the front matter: this is ordinary maintenance)"
  exit 0
fi

if [[ "${assignment}" == "__empty__" ]]; then
  echo "factory-provenance: FAIL (the front matter declares assignment_id with no value; declare the assignment or drop the key)" >&2
  exit 1
fi

if [[ ! "${assignment}" =~ ^asgn_[a-z0-9][a-z0-9_]*$ ]]; then
  echo "factory-provenance: FAIL (assignment_id '${assignment}' is not an assignment id of the form asgn_...)" >&2
  exit 1
fi

if [[ -z "${base}" || -z "${head}" ]]; then
  echo "factory-provenance: FAIL (a declared assignment needs --base and --head to enumerate its commits)" >&2
  exit 1
fi

if ! git -C "${repo}" rev-parse --git-dir >/dev/null 2>&1; then
  echo "factory-provenance: FAIL (${repo} is not a git repository)" >&2
  exit 1
fi
for ref in "${base}" "${head}"; do
  if ! git -C "${repo}" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null; then
    echo "factory-provenance: FAIL (commit ${ref} is not present in ${repo}; fetch the pull request range)" >&2
    exit 1
  fi
done

# The commits the pull request adds. Merge commits are exempt below; they are
# enumerated so the reason is visible rather than implied.
# Enumerated with a portable read loop rather than `mapfile`: this check runs on
# the producing host as well as in CI, and a macOS /bin/bash 3.2 has no mapfile.
commits=()
while IFS= read -r line; do
  [[ -n "${line}" ]] && commits+=("${line}")
done < <(git -C "${repo}" rev-list "${base}..${head}")
if [[ ${#commits[@]} -eq 0 ]]; then
  echo "factory-provenance: FAIL (assignment ${assignment} declares no commits in ${base}..${head}, so the trailer cannot be shown)" >&2
  exit 1
fi

if [[ ${want_commits} -eq 1 ]]; then
  printf '%s\n' "${commits[@]}"
  exit 0
fi

checked=0
exempt=0
missing=()
wrong=()

# The subject release-please generates for a release: it names the release branch
# and a full version. Nothing a human writes by hand is required to look like this,
# and `chore(release): ...`, `chore(main): ...` without a version, and every other
# chore shape are deliberately not exempt (ADV-TT923-R4-2).
release_subject_re='^chore\((main|premain)\): release [0-9]+\.[0-9]+\.[0-9]+(-rc(\.[0-9]+)?)?$'

# is_generated_release_commit SHA SUBJECT: whether the commit carries the message
# release-please generates.
#
# The message is the whole of the evidence: the subject names the release branch and
# the version, and the rest of the message is the generated template - the subject
# repeated, or nothing, or the generated changelog (a `## [<version>]` heading
# naming the version the subject names, plus at least one `### ` section). A
# multi-line prose message, or a changelog heading naming a different version, is an
# authored message and is not exempt.
is_generated_release_commit() {
  local sha="$1"
  local subject="$2"
  local version="${subject#*release }"
  local body
  body="$(git -C "${repo}" log -1 --format=%b "${sha}")"

  local line authored=0 changelog_heading=0 changelog_section=0
  while IFS= read -r line; do
    [[ -z "${line//[[:space:]]/}" ]] && continue
    [[ "${line}" == "${subject}" ]] && continue
    if [[ "${line}" == "## [${version}]"* ]]; then
      changelog_heading=1
      continue
    fi
    if [[ "${line}" == "### "* ]]; then
      changelog_section=1
      continue
    fi
    authored=1
  done < <(printf '%s\n' "${body}")

  if [[ ${changelog_heading} -eq 1 && ${changelog_section} -eq 1 ]]; then
    # A generated changelog: its bullet lines are expected, and the heading names
    # the version the subject names.
    return 0
  fi
  [[ ${authored} -eq 0 ]]
}

# looks_like_release_automation IDENTITY: whether an author or committer identity
# is spelled like the release automation. This is reported, never trusted: the same
# identity can be typed into any local commit, so it cannot confer an exemption.
looks_like_release_automation() {
  local identity="$1"
  [[ "${identity}" == *"release-please"* || "${identity}" == *"github-actions\[bot\]"* ||
    "${identity}" == *"github-actions[bot]"* ]]
}

for sha in "${commits[@]}"; do
  subject="$(git -C "${repo}" log -1 --format=%s "${sha}")"
  author="$(git -C "${repo}" log -1 --format='%an <%ae>' "${sha}")"

  # Exemption 1: a merge commit. The release lane merges with pull requests, and a
  # merge is a fact about the branch rather than an authored change.
  if [[ "$(git -C "${repo}" rev-list --no-walk --count --min-parents=2 "${sha}")" != "0" ]]; then
    exempt=$((exempt + 1))
    continue
  fi

  # Exemption 2: the release commit release-please generates, judged by the message
  # it generates rather than by a name it can claim.
  if [[ "${subject}" =~ ${release_subject_re} ]] && is_generated_release_commit "${sha}" "${subject}"; then
    exempt=$((exempt + 1))
    if ! looks_like_release_automation "${author}"; then
      echo "factory-provenance: NOTE (commit ${sha} is exempt as a generated release commit by its message structure; its author '${author}' does not name the release automation, so it is reported rather than relied upon)" >&2
    fi
    continue
  fi
  if looks_like_release_automation "${author}"; then
    echo "factory-provenance: NOTE (commit ${sha} names the release automation as its author but does not carry the generated release message, so it is not exempt: '${subject}')" >&2
  fi

  checked=$((checked + 1))

  message="$(git -C "${repo}" log -1 --format=%B "${sha}")"
  trailer="Refs Factory docs/058 ${assignment}."
  if grep -Eq "^Refs Factory docs/058 ${assignment}\\.?[[:space:]]*$" <<<"${message}"; then
    continue
  fi
  if grep -Eq "^Refs Factory docs/058 " <<<"${message}"; then
    wrong+=("${sha} ${subject}")
    continue
  fi
  missing+=("${sha} ${subject}")
done

if [[ ${#missing[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  for entry in "${missing[@]+"${missing[@]}"}"; do
    sha="${entry%% *}"
    echo "factory-provenance: FAIL (commit ${sha} has no 'Refs Factory docs/058 ${assignment}.' trailer: ${entry#* })" >&2
  done
  for entry in "${wrong[@]+"${wrong[@]}"}"; do
    sha="${entry%% *}"
    echo "factory-provenance: FAIL (commit ${sha} carries another assignment's trailer, not 'Refs Factory docs/058 ${assignment}.': ${entry#* })" >&2
  done
  echo "factory-provenance: FAIL (assignment ${assignment}: every commit it adds must carry its own trailer)" >&2
  exit 1
fi

echo "factory-provenance: PASS (assignment ${assignment}: ${checked} authored commit(s) carry the trailer, ${exempt} release-process commit(s) exempt)"
