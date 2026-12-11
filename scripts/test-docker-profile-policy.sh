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
        'eval "${docker_selection}"',
    ],
    "scripts/evidence/contained-collect.sh": [
        'docker_selection="$(python3 scripts/contained/docker_profile.py env)"',
        'eval "${docker_selection}"',
    ],
    "scripts/evidence/floor-run.sh": [
        'docker_selection="$(python3 scripts/contained/docker_profile.py env)"',
        'eval "${docker_selection}"',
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

print(f"docker-profile-policy-test: PASS ({len(REQUIRED)} call sites, {cases} non-vacuity cases)")
PY

echo "docker-profile-policy-test: PASS"
