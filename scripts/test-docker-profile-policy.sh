#!/usr/bin/env bash
# Purpose: prove the local harness selects its container daemon per command.
#
# The claim has two halves and both are asserted here, hermetically (standard
# library only, no daemon, no network, no credential):
#
# * executable — the resolver's own controls. Each row of the operator's actor /
#   state table is one test method over a fake daemon
#   (scripts/contained/test_docker_profile.py), so a claim is answered by the
#   control that proves it rather than by a reading of the code.
# * encoded — every docker call site in the tree obtains its selection from the
#   resolution and none of them inherits one. This half is a structural check on
#   the real files, and it proves itself non-vacuous by removing each required
#   use from a copy and requiring the check to fail.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

echo "docker-profile-policy-test: running the resolver's controls"
python3 scripts/contained/test_docker_profile.py
echo "docker-profile-policy-test: PASS (resolver controls)"

# The shell callers, read from the child's side.
#
# A control is not a proof. What a shell caller *intends* is the text of its eval
# line; what its docker commands *get* is the environment the kernel handed them,
# and those are different questions. `DOCKER_HOST=...` evaluated on its own is a
# shell variable: it is not exported, so the docker calls the caller starts
# inherit the operator's context instead, and `show >&2` writes the selected
# endpoint into the log while a different daemon answers. These controls therefore
# read the environment of a command the caller starts.
#
# The stub below answers the resolver's read-only discovery questions (two
# contexts, one arm64 and one amd64, and a stopped colima profile), so the
# selection is deterministic without a daemon; for any other argv -- a command a
# caller started -- it records the environment that command was given.
echo "docker-profile-policy-test: checking what the shell callers' children inherit"
shell_controls_dir="$(mktemp -d)"
cleanup_shell_controls() { rm -rf "${shell_controls_dir}"; }
trap cleanup_shell_controls EXIT

mkdir -p "${shell_controls_dir}/bin" "${shell_controls_dir}/config"
cat >"${shell_controls_dir}/bin/docker" <<'STUB'
#!/bin/sh
case "${1:-}" in
  --version)
    echo "Docker version 0.0.0-stub, build 0000000"
    exit 0
    ;;
  context)
    case "${2:-}" in
      ls)
        printf 'colima\ncolima-amd64\n'
        exit 0
        ;;
      inspect)
        case "${3:-}" in
          colima) echo "unix:///stub/arm64/docker.sock" ;;
          colima-amd64) echo "unix:///stub/amd64/docker.sock" ;;
          *) exit 1 ;;
        esac
        exit 0
        ;;
    esac
    exit 1
    ;;
  --host)
    case "${2:-}" in
      unix:///stub/arm64/docker.sock) echo arm64 ;;
      unix:///stub/amd64/docker.sock) echo amd64 ;;
      *) exit 1 ;;
    esac
    exit 0
    ;;
esac
{
  printf 'argv=%s\n' "$*"
  printf 'DOCKER_HOST=%s\n' "${DOCKER_HOST-<unset>}"
  printf 'DOCKER_CONTEXT=%s\n' "${DOCKER_CONTEXT-<unset>}"
  printf 'DOCKER_TLS_VERIFY=%s\n' "${DOCKER_TLS_VERIFY-<unset>}"
  printf 'DOCKER_CERT_PATH=%s\n' "${DOCKER_CERT_PATH-<unset>}"
} >"${DOCKER_PROFILE_STUB_LOG}"
exit 0
STUB
chmod +x "${shell_controls_dir}/bin/docker"

cat >"${shell_controls_dir}/bin/colima" <<'STUB'
#!/bin/sh
# The amd64 VM is stopped: a stopped profile is not a candidate, and starting one
# is exactly the host change the harness may not make.
if [ "${1:-}" = "list" ]; then
  printf '{"name":"colima-amd64","status":"Stopped","socket":"unix:///stub/amd64/docker.sock"}\n'
  exit 0
fi
exit 1
STUB
chmod +x "${shell_controls_dir}/bin/colima"

printf '{"currentContext":"colima-amd64"}\n' >"${shell_controls_dir}/config/config.json"
mkdir -p "${shell_controls_dir}/certs"
echo stale-client-material >"${shell_controls_dir}/certs/ca.pem"

# One run of one caller: its own selection lines, taken verbatim from the file so
# the control cannot drift from it, followed by the first docker command a caller
# would start. `unset DOCKER_HOST` ahead of them is the ordinary case this work
# exists for: the host is steered by its current context and no DOCKER_HOST is set.
shell_child_report() {
  local caller="$1" driver="$2" selection="${2}.selection"
  printf 'unset DOCKER_HOST\n' >"${driver}"
  awk '
    /^docker_selection="\$\(python3 scripts\/contained\/docker_profile\.py env\)"$/ {
      print; found = 1; next
    }
    found == 1 && /^eval / { print; exit }
  ' "${caller}" >"${selection}"
  if [[ "$(grep -c '^eval ' "${selection}" || true)" -ne 1 ]]; then
    echo "docker-profile-policy-test: FAIL ${caller} has no selection to evaluate"
    exit 1
  fi
  cat "${selection}" >>"${driver}"
  printf 'docker build --tag daemon-selection-control .\n' >>"${driver}"
}

shell_child_environment() {
  local scenario="$1" driver="$2" log="$3"
  shift 3
  : >"${log}"
  (
    cd "${repo_root}"
    env \
      "${@}" \
      DOCKER_PROFILE_STUB_LOG="${log}" \
      PATH="${shell_controls_dir}/bin:${PATH}" \
      bash "${driver}"
  ) >/dev/null 2>&1 || true
  if [[ ! -s "${log}" ]]; then
    echo "docker-profile-policy-test: FAIL ${scenario}: no docker command ran, so"
    echo "docker-profile-policy-test: FAIL nothing was shown about the child"
    exit 1
  fi
}

shell_callers_checked=0
for caller in \
  scripts/evidence/build-toolchains.sh \
  scripts/evidence/contained-collect.sh \
  scripts/evidence/floor-run.sh; do
  driver="${shell_controls_dir}/driver-$(basename "${caller}")"
  shell_child_report "${caller}" "${driver}"
  log="${shell_controls_dir}/log-$(basename "${caller}")"

  # 1. Steered by a context that differs from the selection, with no DOCKER_HOST.
  shell_child_environment \
    "${caller}: context steering" "${driver}" "${log}" \
    DOCKER_CONTEXT=colima-amd64 DOCKER_CONFIG="${shell_controls_dir}/config"
  got="$(cat "${log}")"
  if ! grep -qx 'DOCKER_HOST=unix:///stub/arm64/docker.sock' <<<"${got}"; then
    echo "docker-profile-policy-test: FAIL ${caller}: the command it started did"
    echo "docker-profile-policy-test: FAIL not inherit the selected endpoint"
    echo "${got}" | sed 's/^/docker-profile-policy-test:   /'
    exit 1
  fi
  for name in DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH; do
    if ! grep -qx "${name}=<unset>" <<<"${got}"; then
      echo "docker-profile-policy-test: FAIL ${caller}: ${name} reached the command"
      echo "${got}" | sed 's/^/docker-profile-policy-test:   /'
      exit 1
    fi
  done
  echo "docker-profile-policy-test: PASS (${caller}: context steering, $(
    grep -v '^argv=' <<<"${got}" | tr '\n' ' '
  ))"

  # 2. The same under a scratch DOCKER_CONFIG whose current context is the amd64
  #    one and no DOCKER_CONTEXT at all: the host's configuration is not an input.
  shell_child_environment \
    "${caller}: config steering" "${driver}" "${log}" \
    DOCKER_CONFIG="${shell_controls_dir}/config"
  got="$(cat "${log}")"
  if ! grep -qx 'DOCKER_HOST=unix:///stub/arm64/docker.sock' <<<"${got}" ||
    ! grep -qx 'DOCKER_CONTEXT=<unset>' <<<"${got}"; then
    echo "docker-profile-policy-test: FAIL ${caller}: the host's current context"
    echo "docker-profile-policy-test: FAIL reached the command the caller started"
    echo "${got}" | sed 's/^/docker-profile-policy-test:   /'
    exit 1
  fi
  echo "docker-profile-policy-test: PASS (${caller}: config steering)"

  # 3. A stale exported TLS pair, which belongs to another endpoint.
  shell_child_environment \
    "${caller}: stale TLS" "${driver}" "${log}" \
    DOCKER_CONTEXT=colima-amd64 \
    DOCKER_TLS_VERIFY=1 \
    DOCKER_CERT_PATH="${shell_controls_dir}/certs"
  got="$(cat "${log}")"
  if ! grep -qx 'DOCKER_HOST=unix:///stub/arm64/docker.sock' <<<"${got}" ||
    ! grep -qx 'DOCKER_TLS_VERIFY=<unset>' <<<"${got}" ||
    ! grep -qx "DOCKER_CERT_PATH=<unset>" <<<"${got}"; then
    echo "docker-profile-policy-test: FAIL ${caller}: a stale TLS pair reached the"
    echo "docker-profile-policy-test: FAIL command the caller started"
    echo "${got}" | sed 's/^/docker-profile-policy-test:   /'
    exit 1
  fi
  echo "docker-profile-policy-test: PASS (${caller}: stale TLS cleared)"
  shell_callers_checked=$((shell_callers_checked + 3))
done

# And the controls can see the difference: the same caller with the `export` gone
# -- the form every caller had before this change -- must be refused, or the three
# controls above would pass on a caller whose commands still miss the selection.
bare_caller="${shell_controls_dir}/bare-caller.sh"
sed 's/^eval "export \${docker_selection}"$/eval "${docker_selection}"/' \
  scripts/evidence/contained-collect.sh >"${bare_caller}"
if cmp -s "${bare_caller}" scripts/evidence/contained-collect.sh; then
  echo "docker-profile-policy-test: FAIL the non-exporting form could not be built"
  exit 1
fi
shell_child_report "${bare_caller}" "${shell_controls_dir}/driver-bare.sh"
shell_child_environment \
  "the non-exporting form" "${shell_controls_dir}/driver-bare.sh" \
  "${shell_controls_dir}/log-bare" \
  DOCKER_CONTEXT=colima-amd64 DOCKER_CONFIG="${shell_controls_dir}/config"
got="$(cat "${shell_controls_dir}/log-bare")"
if grep -qx 'DOCKER_HOST=unix:///stub/arm64/docker.sock' <<<"${got}"; then
  echo "docker-profile-policy-test: FAIL the controls are vacuous: a caller that"
  echo "docker-profile-policy-test: FAIL only assigns the selection still exports it"
  echo "${got}" | sed 's/^/docker-profile-policy-test:   /'
  exit 1
fi
if ! grep -qx 'DOCKER_HOST=<unset>' <<<"${got}"; then
  echo "docker-profile-policy-test: FAIL the non-exporting form still handed the"
  echo "docker-profile-policy-test: FAIL command an endpoint:"
  echo "${got}" | sed 's/^/docker-profile-policy-test:   /'
  exit 1
fi
shell_callers_checked=$((shell_callers_checked + 1))
bare_child="$(grep -v '^argv=' "${shell_controls_dir}/log-bare" | tr '\n' ' ')"
echo "docker-profile-policy-test: PASS (the non-exporting form: the command the"
echo "docker-profile-policy-test: PASS caller started ran without the selection:"
echo "docker-profile-policy-test: PASS ${bare_child})"
echo "docker-profile-policy-test: PASS (${shell_callers_checked} shell caller child environments)"

echo "docker-profile-policy-test: checking every docker call site obtains the selection"
python3 - "${repo_root}" <<'PY'
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path(sys.argv[1])

# Each call site that starts a container, and the resolution it must obtain. A
# call site is listed here rather than discovered, so adding one without adding
# it to this list is a review question instead of a silent gap.
REQUIRED = {
    "scripts/contained/isolated_run.py": [
        "import docker_profile",
        "env=container_environment()",
        "return docker_profile.child_environment(container_profile())",
    ],
    "scripts/evidence/build-toolchains.sh": [
        'docker_selection="$(python3 scripts/contained/docker_profile.py env)"',
        'eval "export ${docker_selection}"',
    ],
    "scripts/evidence/contained-collect.sh": [
        'docker_selection="$(python3 scripts/contained/docker_profile.py env)"',
        'eval "export ${docker_selection}"',
    ],
    "scripts/evidence/floor-run.sh": [
        'docker_selection="$(python3 scripts/contained/docker_profile.py env)"',
        'eval "export ${docker_selection}"',
    ],
    "scripts/local/examples_local_backends.py": [
        "import docker_profile",
        "docker_profile.child_environment(container_profile())",
    ],
}

# The shapes that mean a call site still inherits the host's own selection. An
# inherited environment is what made the daemon depend on the last session.
FORBIDDEN = {
    "scripts/contained/isolated_run.py": ["env=os.environ.copy()"],
    "scripts/local/examples_local_backends.py": ["env=dict(os.environ)"],
}

# The three argv shapes that change the operator's host. None may appear as a
# docker or colima argv literal in a call site.
HOST_MUTATIONS = (("docker", "context", "use"), ("colima", "start"), ("colima", "stop"))


def host_mutations(path: Path) -> list:
    import ast

    tree = ast.parse(path.read_text(encoding="utf-8"))
    found = []
    for node in ast.walk(tree):
        if not isinstance(node, (ast.List, ast.Tuple)):
            continue
        words = [
            element.value
            for element in node.elts
            if isinstance(element, ast.Constant) and isinstance(element.value, str)
        ]
        if not words or words[0] not in ("docker", "colima"):
            continue
        for command in HOST_MUTATIONS:
            length = len(command)
            for index in range(0, len(words) - length + 1):
                if tuple(words[index : index + length]) == command:
                    found.append((" ".join(command), words))
    return found


def check(tree: Path) -> list:
    """Every reason a tree fails the requirement, by file and reason."""
    failures = []
    for relative, snippets in REQUIRED.items():
        path = tree / relative
        if not path.is_file():
            failures.append(f"{relative}: missing")
            continue
        text = path.read_text(encoding="utf-8")
        for snippet in snippets:
            if snippet not in text:
                failures.append(f"{relative}: does not obtain the selection ({snippet})")
    for relative, snippets in FORBIDDEN.items():
        path = tree / relative
        if not path.is_file():
            continue
        text = path.read_text(encoding="utf-8")
        for snippet in snippets:
            if snippet in text:
                failures.append(f"{relative}: still inherits the host selection ({snippet})")
    for relative in list(REQUIRED) + ["scripts/contained/docker_profile.py"]:
        path = tree / relative
        if not path.is_file() or path.suffix != ".py":
            continue
        try:
            mutations = host_mutations(path)
        except SyntaxError as error:
            # A control below removes a required use from a copy, which can leave
            # the copy unparseable. That is a failure of the tree under test, not
            # of the check: report it rather than crash, so the removal is still
            # seen to be refused.
            failures.append(f"{relative}: source does not parse ({error.msg})")
            continue
        for command, argv in mutations:
            failures.append(f"{relative}: builds a host-mutating argv ({command}: {argv})")
    return failures


failures = check(root)
for failure in failures:
    print(f"docker-profile-policy-test: FAIL {failure}")
if failures:
    raise SystemExit(1)

# Non-vacuity: every check above must fail when its subject is removed. A check
# that passes on a mutated tree proves nothing about the real one.
cases = 0
for relative, snippets in REQUIRED.items():
    original = (root / relative).read_text(encoding="utf-8")
    for snippet in snippets:
        with tempfile.TemporaryDirectory() as directory:
            copy = Path(directory) / "tree"
            shutil.copytree(root / "scripts", copy / "scripts")
            mutated = original.replace(snippet, "removed_by_the_control")
            (copy / relative).write_text(mutated, encoding="utf-8")
            if not check(copy):
                print(
                    "docker-profile-policy-test: FAIL the check is vacuous: "
                    f"{relative} still passes without {snippet!r}"
                )
                raise SystemExit(1)
            cases += 1

for relative, snippets in FORBIDDEN.items():
    original = (root / relative).read_text(encoding="utf-8")
    for snippet in snippets:
        with tempfile.TemporaryDirectory() as directory:
            copy = Path(directory) / "tree"
            shutil.copytree(root / "scripts", copy / "scripts")
            (copy / relative).write_text(
                original + "\n" + snippet + "\n", encoding="utf-8"
            )
            if not check(copy):
                print(
                    "docker-profile-policy-test: FAIL the inheritance check is vacuous: "
                    f"{relative} still passes with {snippet!r}"
                )
                raise SystemExit(1)
            cases += 1

with tempfile.TemporaryDirectory() as directory:
    copy = Path(directory) / "tree"
    shutil.copytree(root / "scripts", copy / "scripts")
    probe = copy / "scripts" / "contained" / "isolated_run.py"
    probe.write_text(
        probe.read_text(encoding="utf-8")
        + '\nDOCTOR = ["docker", "context", "use", "colima"]\n',
        encoding="utf-8",
    )
    if not check(copy):
        print(
            "docker-profile-policy-test: FAIL the host-mutation check is vacuous: "
            "a call site switching the context still passes"
        )
        raise SystemExit(1)
    cases += 1

# The form that was required before this change: a caller that evaluates the
# resolver's line without `export`. It is not a different spelling of the same
# thing -- it is a shell variable that no started command inherits -- so the
# requirement must refuse it rather than accept it as equivalent.
NON_EXPORTING = 'eval "${docker_selection}"'
with tempfile.TemporaryDirectory() as directory:
    copy = Path(directory) / "tree"
    shutil.copytree(root / "scripts", copy / "scripts")
    caller = copy / "scripts" / "evidence" / "contained-collect.sh"
    caller.write_text(
        caller.read_text(encoding="utf-8").replace(
            'eval "export ${docker_selection}"', NON_EXPORTING
        ),
        encoding="utf-8",
    )
    if not check(copy):
        print(
            "docker-profile-policy-test: FAIL the exporting check is vacuous: "
            f"a caller evaluating {NON_EXPORTING!r} still passes"
        )
        raise SystemExit(1)
    cases += 1

print(f"docker-profile-policy-test: PASS ({len(REQUIRED)} call sites, {cases} non-vacuity cases)")
PY

echo "docker-profile-policy-test: PASS"
