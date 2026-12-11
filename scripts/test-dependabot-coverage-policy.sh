#!/usr/bin/env bash
# Purpose: prove .github/dependabot.yml covers every dependency manifest this
# repository tracks, and prove the check is not vacuous.
#
# The gap this closes is concrete: `examples/blog` carries its own Go module and
# was outside the configured update directories, so its dependencies were only
# ever noticed when a security alert fired (the #910 follow-up recorded as a
# named residual of the dependency consolidation). A repository that gains
# another manifest must extend the configuration in the same change, and this
# policy test makes that visible instead of silent.
#
# Manifests are derived from `git ls-files`, so a newly tracked manifest is
# covered by construction. Hostile fixtures prove the check can fail: one drops a
# configured directory, one adds a manifest for a directory with no entry.
#
# Usage: bash scripts/test-dependabot-coverage-policy.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

config_path=".github/dependabot.yml"
if [[ ! -f "${config_path}" ]]; then
  echo "dependabot-coverage-policy: FAIL (${config_path} is missing)" >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# check <root> <config-relative-path>: enumerate every tracked dependency
# manifest under <root>, resolve its ecosystem, and require one matching
# dependabot update entry per (ecosystem, directory) pair.
check() {
  local root="$1"
  local config="$2"
  python3 - "${root}" "${config}" <<'PY'
import os
import re
import subprocess
import sys

root, config_path = sys.argv[1], sys.argv[2]

ECOSYSTEM = {
    "go.mod": "gomod",
    "package.json": "npm",
    "pyproject.toml": "pip",
    "requirements.txt": "pip",
}

tracked = subprocess.run(
    ["git", "-C", root, "ls-files"],
    check=True,
    capture_output=True,
    text=True,
).stdout.splitlines()

manifests: dict[str, set[str]] = {}
for line in tracked:
    if "/node_modules/" in f"/{line}/":
        continue
    name = os.path.basename(line)
    if name not in ECOSYSTEM:
        continue
    directory = os.path.dirname(line)
    manifests.setdefault("/" if directory == "" else f"/{directory}", set()).add(
        ECOSYSTEM[name]
    )

if not manifests:
    print("dependabot-coverage-policy: no tracked dependency manifest found", file=sys.stderr)
    raise SystemExit(1)

text = open(os.path.join(root, config_path), encoding="utf-8").read()
entries = re.findall(
    r"-\s*package-ecosystem:\s*(\S+)\s*\n\s*directory:\s*[\"']([^\"']+)[\"']",
    text,
)
configured = {(ecosystem, directory) for ecosystem, directory in entries}

missing = [
    f"{ecosystem} {directory}"
    for directory, ecosystems in sorted(manifests.items())
    for ecosystem in sorted(ecosystems)
    if (ecosystem, directory) not in configured
]
if missing:
    for item in missing:
        print(
            f"dependabot-coverage-policy: FAIL ({item} has no {config_path} entry)",
            file=sys.stderr,
        )
    raise SystemExit(1)

print(
    "dependabot-coverage-policy: "
    f"{sum(len(ecosystems) for ecosystems in manifests.values())} manifests covered"
)
PY
}

# new_fixture <name> <manifest...>: a throwaway repository carrying exactly the
# named manifests and this repository's real configuration.
new_fixture() {
  local name="$1"
  shift
  local fixture="${work}/${name}"
  mkdir -p "${fixture}/.github"
  cp "${config_path}" "${fixture}/.github/dependabot.yml"
  local manifest
  for manifest in "$@"; do
    mkdir -p "$(dirname "${fixture}/${manifest}")"
    : >"${fixture}/${manifest}"
  done
  git -C "${fixture}" init -q .
  git -C "${fixture}" add -A
  printf '%s' "${fixture}"
}

# Positive control: the real repository passes.
if ! check "${repo_root}" "${config_path}"; then
  echo "dependabot-coverage-policy: FAIL (the tracked manifests are not all configured)" >&2
  exit 1
fi

# Negative control 1: a manifest in a directory with no entry is refused.
uncovered="$(new_fixture uncovered examples/blog/go.mod examples/unconfigured/go.mod)"
if check "${uncovered}" ".github/dependabot.yml" >"${work}/uncovered.out" 2>&1; then
  echo "dependabot-coverage-policy: FAIL (an uncovered manifest was accepted)" >&2
  cat "${work}/uncovered.out" >&2
  exit 1
fi
if ! grep -Fq "npm /unconfigured" "${work}/uncovered.out" \
  && ! grep -Fq "gomod /examples/unconfigured" "${work}/uncovered.out"; then
  echo "dependabot-coverage-policy: FAIL (the refusal did not name the uncovered manifest)" >&2
  cat "${work}/uncovered.out" >&2
  exit 1
fi

# Negative control 2: dropping the configured entry the repository just added is
# refused, so the examples/blog coverage cannot be removed silently.
dropped="$(new_fixture dropped examples/blog/go.mod)"
python3 - "${dropped}/.github/dependabot.yml" <<'PY'
import re
import sys

path = sys.argv[1]
text = open(path, encoding="utf-8").read()
pattern = re.compile(
    r"\n  - package-ecosystem: gomod\n    directory: \"/examples/blog\"\n"
    r"(?:    .+\n|      .+\n|        .+\n|          .+\n)*"
)
match = pattern.search(text)
if match is None:
    raise SystemExit("fixture: the /examples/blog entry is not in the configuration")
open(path, "w", encoding="utf-8").write(text[: match.start()] + "\n" + text[match.end() :])
PY
if check "${dropped}" ".github/dependabot.yml" >"${work}/dropped.out" 2>&1; then
  echo "dependabot-coverage-policy: FAIL (a removed examples/blog entry was accepted)" >&2
  cat "${work}/dropped.out" >&2
  exit 1
fi
grep -Fq "gomod /examples/blog" "${work}/dropped.out" || {
  echo "dependabot-coverage-policy: FAIL (the refusal did not name /examples/blog)" >&2
  cat "${work}/dropped.out" >&2
  exit 1
}

echo "dependabot-coverage-policy: PASS"
