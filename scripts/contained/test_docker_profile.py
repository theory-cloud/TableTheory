#!/usr/bin/env python3
"""Controls for the container-daemon resolver.

Every control here is hermetic: the docker client is a fake that answers from a
declared host shape, so no daemon, no container runtime, no network and no
credential is involved and the class also holds inside a contained gate. The
scenario names are the assignment's scenario table, one test method each, so a
reader can map a claim to the control that proves it.

Run directly (``python3 scripts/contained/test_docker_profile.py``) or through
``scripts/test-docker-profile-policy.sh``.
"""

import ast
import json
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from collections import namedtuple
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import docker_profile  # noqa: E402  (path first, import second)

Completed = namedtuple("Completed", "returncode stdout stderr")

ARM64_ENDPOINT = "unix:///fake/.colima/default/docker.sock"
OTHER_ARM64_ENDPOINT = "unix:///fake/.colima/second/docker.sock"
AMD64_ENDPOINT = "unix:///fake/.colima/ck-amd64/docker.sock"


class FakeHost:
    """A declared host shape answered by a fake docker client.

    ``endpoints`` maps an endpoint to the architecture that daemon reports, or to
    ``None`` for a daemon that cannot be reached. Anything the resolver asks that
    this shape does not declare is recorded in ``unexpected`` rather than
    answered, which is how a control proves a question was never asked.
    """

    def __init__(self, contexts=None, profiles=None, endpoints=None):
        self.contexts = dict(contexts or {})
        self.profiles = list(profiles or [])
        self.endpoints = dict(endpoints or {})
        self.argvs = []
        self.unexpected = []

    def runner(self, argv, *, timeout=None, environ=None):
        argv = list(argv)
        self.argvs.append(argv)
        if argv == ["docker", "context", "ls", "--format", "{{.Name}}"]:
            return Completed(0, "\n".join(self.contexts) + ("\n" if self.contexts else ""), "")
        if len(argv) == 6 and argv[:3] == ["docker", "context", "inspect"]:
            endpoint = self.contexts.get(argv[3])
            if endpoint is None:
                return Completed(1, "", "no such context")
            return Completed(0, endpoint + "\n", "")
        if argv == ["colima", "list", "--json"]:
            return Completed(
                0,
                "".join(json.dumps(profile) + "\n" for profile in self.profiles),
                "",
            )
        if len(argv) == 6 and argv[:2] == ["docker", "--host"]:
            # probe_argv: docker --host <endpoint> info --format {{.Architecture}}
            architecture = self.endpoints.get(argv[2], "UNSET")
            if architecture is None:
                return Completed(1, "", "dial unix: connect: no such file or directory")
            if architecture == "UNSET":
                self.unexpected.append(argv)
                return Completed(1, "", "unexpected endpoint")
            return Completed(0, architecture + "\n", "")
        self.unexpected.append(argv)
        return Completed(1, "", "the resolver must not run this")


def host_with_one_arm64_daemon():
    """The approved host: one arm64 daemon registered as a context, one amd64."""
    return FakeHost(
        contexts={"colima": ARM64_ENDPOINT, "colima-ck-amd64": AMD64_ENDPOINT},
        profiles=[
            {"name": "default", "status": "Running", "arch": "aarch64"},
            {"name": "ck-amd64", "status": "Running", "arch": "x86_64"},
        ],
        endpoints={
            ARM64_ENDPOINT: "arm64",
            OTHER_ARM64_ENDPOINT: "arm64",
            AMD64_ENDPOINT: "amd64",
        },
    )


def literal_argvs(path):
    """Every ``["docker", ...]`` / ``["colima", ...]`` literal in a source file.

    Parsed rather than grepped, so a documented spelling in a docstring is not
    mistaken for a call site: what this returns is what a program can build and
    run, which is exactly what the host-mutation assertion is about.
    """
    tree = ast.parse(Path(path).read_text(encoding="utf-8"))
    found = []
    for node in ast.walk(tree):
        if not isinstance(node, (ast.List, ast.Tuple)):
            continue
        words = [
            element.value
            for element in node.elts
            if isinstance(element, ast.Constant) and isinstance(element.value, str)
        ]
        if words and words[0] in ("docker", "colima"):
            found.append(words)
    return found


HOST_MUTATING_COMMANDS = (
    ("docker", "context", "use"),
    ("colima", "start"),
    ("colima", "stop"),
)


def host_mutations(argv):
    """The host-mutating commands an argv would run, if any.

    ``docker context use`` is matched on its three words and ``colima start`` /
    ``colima stop`` on their two, because those are the argv shapes that change
    the operator's host. Anything else is a read.
    """
    found = []
    words = [str(value) for value in argv]
    for command in HOST_MUTATING_COMMANDS:
        length = len(command)
        for index in range(0, len(words) - length + 1):
            if tuple(words[index : index + length]) == command:
                found.append(" ".join(command))
    return found


class DiscoveryTests(unittest.TestCase):
    def test_current_context_native_is_discovered(self):
        """Scenario: the host's current context is the native daemon."""
        host = host_with_one_arm64_daemon()
        profile = docker_profile.resolve(
            environ={}, runner=host.runner, home=Path("/fake")
        )
        self.assertEqual(profile.candidate.endpoint, ARM64_ENDPOINT)
        self.assertEqual(profile.candidate.architecture, "arm64")
        self.assertEqual(profile.chosen, "discovered")
        self.assertEqual(profile.required_architecture, "arm64")
        # The run log names the endpoint, its architecture and how it was chosen.
        described = profile.describe()
        self.assertIn(ARM64_ENDPOINT, described)
        self.assertIn("architecture=arm64", described)
        self.assertIn("chosen=discovered", described)
        self.assertEqual(host.unexpected, [])

    def test_current_context_x86_64_still_selects_the_native_daemon(self):
        """Scenario: the host's current context is an x86_64 daemon.

        The current context is not an input to the decision, so a session that
        left an amd64 daemon active cannot move the selection -- and the host's
        setting is not changed either. The fake answers no ``context show`` at
        all, so consulting it would land in ``unexpected``.
        """
        host = host_with_one_arm64_daemon()
        profile = docker_profile.resolve(
            environ={"DOCKER_CONTEXT": "colima-ck-amd64"},
            runner=host.runner,
            home=Path("/fake"),
        )
        self.assertEqual(profile.candidate.endpoint, ARM64_ENDPOINT)
        self.assertEqual(profile.candidate.architecture, "arm64")
        self.assertEqual(host.unexpected, [])
        self.assertNotIn(["docker", "context", "show"], host.argvs)

    def test_every_daemon_is_asked_and_never_trusted_by_name(self):
        """The architecture of every candidate comes from that daemon."""
        host = host_with_one_arm64_daemon()
        profile = docker_profile.resolve(
            environ={}, runner=host.runner, home=Path("/fake")
        )
        observed = {candidate.name: candidate for candidate in profile.observed}
        # Two contexts and one running colima profile, deduplicated by endpoint
        # because the profile and its context are the same daemon.
        self.assertEqual(sorted(observed), ["colima", "colima-ck-amd64"])
        self.assertEqual(observed["colima"].architecture, "arm64")
        self.assertEqual(observed["colima-ck-amd64"].architecture, "amd64")
        for endpoint in (ARM64_ENDPOINT, AMD64_ENDPOINT):
            self.assertIn(docker_profile.probe_argv(endpoint), host.argvs)

    def test_context_name_that_lies_about_its_architecture(self):
        """Scenario: a context whose name says amd64 but which serves arm64."""
        lying = "unix:///fake/.colima/lies/docker.sock"
        host = FakeHost(
            contexts={"colima-amd64": lying},
            profiles=[],
            endpoints={lying: "arm64"},
        )
        profile = docker_profile.resolve(
            environ={}, runner=host.runner, home=Path("/fake")
        )
        self.assertEqual(profile.candidate.name, "colima-amd64")
        self.assertEqual(profile.candidate.architecture, "arm64")

    def test_context_named_arm64_serving_amd64_is_not_selected(self):
        """The same judgement in the other direction: the name proves nothing."""
        misleading = "unix:///fake/.colima/misleading/docker.sock"
        host = FakeHost(
            contexts={"colima-arm64": misleading},
            profiles=[],
            endpoints={misleading: "amd64"},
        )
        with self.assertRaises(docker_profile.DockerProfileRefused):
            docker_profile.resolve(environ={}, runner=host.runner, home=Path("/fake"))

    def test_one_daemon_under_two_names_is_one_candidate(self):
        """A colima profile and its context are one daemon, not two to choose."""
        host = FakeHost(
            contexts={"colima": ARM64_ENDPOINT},
            profiles=[{"name": "default", "status": "Running", "arch": "aarch64"}],
            endpoints={ARM64_ENDPOINT: "arm64"},
        )
        profile = docker_profile.resolve(
            environ={}, runner=host.runner, home=Path("/fake")
        )
        self.assertEqual(len(profile.observed), 1)
        self.assertEqual(profile.chosen, "discovered")

    def test_stopped_colima_profile_is_not_a_candidate(self):
        """A stopped profile is reported as stopped, never started."""
        host = FakeHost(
            contexts={},
            profiles=[{"name": "stopped", "status": "Stopped", "arch": "aarch64"}],
            endpoints={"unix:///fake/.colima/stopped/docker.sock": "arm64"},
        )
        with self.assertRaises(docker_profile.DockerProfileRefused):
            docker_profile.resolve(environ={}, runner=host.runner, home=Path("/fake"))
        stopped_argv = [
            argv
            for argv in host.argvs
            if any("stopped" in str(word) for word in argv)
        ]
        self.assertEqual(stopped_argv, [])


class SelectionAndRefusalTests(unittest.TestCase):
    def test_explicit_docker_host_serving_the_required_architecture_is_used(self):
        """Scenario: a caller exports DOCKER_HOST and that daemon serves arm64."""
        host = host_with_one_arm64_daemon()
        profile = docker_profile.resolve(
            environ={"DOCKER_HOST": OTHER_ARM64_ENDPOINT},
            runner=host.runner,
            home=Path("/fake"),
        )
        self.assertEqual(profile.candidate.endpoint, OTHER_ARM64_ENDPOINT)
        self.assertEqual(profile.chosen, "explicit")
        self.assertIn("chosen=explicit", profile.describe())

    def test_explicit_docker_host_serving_x86_64_is_refused(self):
        """Scenario: a caller exports DOCKER_HOST and it serves x86_64.

        The refusal happens before any container exists: the resolver builds no
        container argument vector at all, and an explicit selection is not
        quietly replaced by a different daemon.
        """
        host = host_with_one_arm64_daemon()
        with self.assertRaises(docker_profile.DockerProfileRefused) as caught:
            docker_profile.resolve(
                environ={"DOCKER_HOST": AMD64_ENDPOINT},
                runner=host.runner,
                home=Path("/fake"),
            )
        self.assertIn("serves amd64", str(caught.exception))
        containers = [
            argv
            for argv in host.argvs
            if len(argv) > 1 and argv[:2] == ["docker", "run"]
        ]
        self.assertEqual(containers, [])
        self.assertIn("context", docker_profile.selection_table(
            caught.exception.observed, caught.exception.required
        ))

    def test_no_native_daemon_is_refused_with_the_table(self):
        """Scenario: no arm64 daemon is reachable."""
        host = FakeHost(
            contexts={"colima-ck-amd64": AMD64_ENDPOINT},
            profiles=[{"name": "ck-amd64", "status": "Running", "arch": "x86_64"}],
            endpoints={AMD64_ENDPOINT: "amd64"},
        )
        with self.assertRaises(docker_profile.DockerProfileRefused) as caught:
            docker_profile.resolve(environ={}, runner=host.runner, home=Path("/fake"))
        self.assertIn("no reachable daemon reports the required architecture arm64",
                      str(caught.exception))
        table = docker_profile.selection_table(
            caught.exception.observed, caught.exception.required
        )
        self.assertIn("colima-ck-amd64", table)
        self.assertIn("amd64", table)

    def test_two_native_daemons_are_refused(self):
        """Scenario: two distinct arm64 daemons and no explicit selection."""
        host = FakeHost(
            contexts={"colima": ARM64_ENDPOINT, "second": OTHER_ARM64_ENDPOINT},
            profiles=[],
            endpoints={ARM64_ENDPOINT: "arm64", OTHER_ARM64_ENDPOINT: "arm64"},
        )
        with self.assertRaises(docker_profile.DockerProfileRefused) as caught:
            docker_profile.resolve(environ={}, runner=host.runner, home=Path("/fake"))
        self.assertIn("set DOCKER_HOST", str(caught.exception))
        self.assertIn("2 distinct arm64 daemons", str(caught.exception))

    def test_two_native_daemons_can_be_chosen_explicitly(self):
        """The human chooses with DOCKER_HOST, and the choice is verified."""
        host = FakeHost(
            contexts={"colima": ARM64_ENDPOINT, "second": OTHER_ARM64_ENDPOINT},
            profiles=[],
            endpoints={ARM64_ENDPOINT: "arm64", OTHER_ARM64_ENDPOINT: "arm64"},
        )
        profile = docker_profile.resolve(
            environ={"DOCKER_HOST": OTHER_ARM64_ENDPOINT},
            runner=host.runner,
            home=Path("/fake"),
        )
        self.assertEqual(profile.candidate.endpoint, OTHER_ARM64_ENDPOINT)
        self.assertEqual(profile.chosen, "explicit")

    def test_unknown_host_architecture_is_refused(self):
        """A host architecture the harness does not name is not guessed."""
        with unittest.mock.patch.object(docker_profile, "host_architecture", lambda: None):
            with self.assertRaises(docker_profile.DockerProfileRefused):
                docker_profile.resolve(
                    environ={},
                    runner=FakeHost().runner,
                    home=Path("/fake"),
                    registry_path=Path("/nonexistent/registry.json"),
                )
        with self.assertRaises(docker_profile.DockerProfileRefused):
            docker_profile.resolve(
                environ={},
                runner=FakeHost().runner,
                home=Path("/fake"),
                required="sparc",
            )


class RuntimeInterfaceTests(unittest.TestCase):
    def test_probe_asks_the_daemon_one_question_about_one_endpoint(self):
        """The endpoint is one argument, so it can never be read as shell text."""
        self.assertEqual(
            docker_profile.probe_argv(ARM64_ENDPOINT),
            ["docker", "--host", ARM64_ENDPOINT, "info", "--format", "{{.Architecture}}"],
        )
        recorded = []

        def runner(argv):
            recorded.append(list(argv))
            return Completed(0, "arm64\n", "")

        self.assertEqual(docker_profile.probe(runner, ARM64_ENDPOINT), ("arm64", ""))
        self.assertEqual(recorded, [docker_profile.probe_argv(ARM64_ENDPOINT)])
        self.assertIsInstance(recorded[0], list)
        self.assertTrue(all(isinstance(part, str) for part in recorded[0]))
        # An unreachable daemon is a row in the table, not an exception.
        self.assertEqual(
            docker_profile.probe(lambda argv: Completed(1, "", "no route"), ARM64_ENDPOINT)[0],
            None,
        )

    def test_the_default_runner_uses_no_shell_and_a_bounded_timeout(self):
        """The real client invocation is a list, with a timeout and no shell."""
        seen = {}

        def fake_run(argv, **kwargs):
            seen["argv"] = argv
            seen["kwargs"] = kwargs
            return Completed(0, "arm64\n", "")

        with unittest.mock.patch.object(subprocess, "run", fake_run):
            docker_profile.probe(docker_profile._run, ARM64_ENDPOINT)
        self.assertIsInstance(seen["argv"], list)
        self.assertNotIn("shell", seen["kwargs"])
        self.assertEqual(
            seen["kwargs"]["timeout"], docker_profile.PROBE_TIMEOUT_SECONDS
        )
        # The probe's own environment cannot be steered by an ambient selector.
        for name in ("DOCKER_HOST",) + docker_profile.SELECTOR_VARIABLES:
            self.assertNotIn(name, seen["kwargs"]["env"])

    def test_import_has_no_side_effect(self):
        """The collector imports this module; importing runs nothing."""
        here = str(Path(__file__).resolve().parent)
        program = (
            "import sys; sys.path.insert(0, %r); import docker_profile; "
            "print(docker_profile.SCHEMA)" % here
        )
        completed = subprocess.run(
            [sys.executable, "-c", program],
            capture_output=True,
            text=True,
            check=False,
            env={"PATH": "/nonexistent", "PYTHONDONTWRITEBYTECODE": "1"},
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(completed.stdout.strip(), docker_profile.SCHEMA)
        self.assertEqual(completed.stderr, "")

    def test_environment_updates_express_the_selection_as_docker_host(self):
        """A started command gets DOCKER_HOST and none of the selector variables."""
        host = host_with_one_arm64_daemon()
        profile = docker_profile.resolve(
            environ={}, runner=host.runner, home=Path("/fake")
        )
        base = {
            "PATH": "/usr/bin",
            "DOCKER_HOST": AMD64_ENDPOINT,
            "DOCKER_CONTEXT": "colima-ck-amd64",
            "DOCKER_TLS_VERIFY": "1",
            "DOCKER_CERT_PATH": "/stale",
        }
        environment = docker_profile.child_environment(profile, base)
        self.assertEqual(environment["DOCKER_HOST"], ARM64_ENDPOINT)
        self.assertEqual(environment["PATH"], "/usr/bin")
        for name in docker_profile.SELECTOR_VARIABLES:
            self.assertNotIn(name, environment)

    def test_shell_line_is_one_safe_assignment(self):
        """A shell caller evaluates one exported assignment, then the unsets."""
        profile = docker_profile.Profile(
            required_architecture="arm64",
            required_source="the proof profiles",
            host_architecture="arm64",
            candidate=docker_profile.Candidate(
                source="context",
                name="colima",
                endpoint="unix:///a path/with space/docker.sock",
                architecture="arm64",
            ),
            chosen="discovered",
        )
        line = docker_profile.shell_line(profile)
        self.assertEqual(line.count("\n"), 0)
        self.assertTrue(line.startswith("DOCKER_HOST="))
        self.assertIn("'unix:///a path/with space/docker.sock'", line)
        # The block a caller evaluates carries the assignment and clears the
        # variables it outranks, and the caller exports it so the commands it
        # starts inherit the selection and nothing that could contradict it.
        assignments = docker_profile.shell_assignments(profile).splitlines()
        self.assertEqual(len(assignments), 4)
        self.assertEqual(assignments[0], line)
        self.assertEqual(
            assignments[1:],
            [f"unset {name}" for name in docker_profile.SELECTOR_VARIABLES],
        )

    def test_python_interface_is_a_dict(self):
        """A Python caller gets the selection as a dict from the same resolver."""
        host = host_with_one_arm64_daemon()
        profile = docker_profile.resolve(
            environ={}, runner=host.runner, home=Path("/fake")
        )
        record = docker_profile.selection_dict(profile)
        self.assertEqual(
            record["environment"], {"DOCKER_HOST": ARM64_ENDPOINT}
        )
        self.assertEqual(
            sorted(record["cleared"]),
            sorted(docker_profile.SELECTOR_VARIABLES),
        )
        self.assertEqual(record["selected"]["architecture"], "arm64")
        self.assertEqual(record["schema"], docker_profile.SCHEMA)
        json.dumps(record)

    def test_cli_refusal_exits_one_with_the_table_on_stderr_and_no_stdout(self):
        host = FakeHost(
            contexts={"colima-ck-amd64": AMD64_ENDPOINT},
            profiles=[],
            endpoints={AMD64_ENDPOINT: "amd64"},
        )
        out, err = StringIO(), StringIO()
        with unittest.mock.patch.object(docker_profile, "_run", host.runner):
            with redirect_stdout(out), redirect_stderr(err):
                status = docker_profile.main(["env"])
        self.assertEqual(status, 1)
        self.assertEqual(out.getvalue(), "")
        self.assertIn("SOURCE", err.getvalue())
        self.assertIn("colima-ck-amd64", err.getvalue())

    def test_cli_success_exits_zero_with_the_selection_block(self):
        host = host_with_one_arm64_daemon()
        out, err = StringIO(), StringIO()
        with unittest.mock.patch.object(docker_profile, "_run", host.runner):
            with redirect_stdout(out), redirect_stderr(err):
                status = docker_profile.main(["env"])
        self.assertEqual(status, 0)
        # The block a shell caller evaluates: the assignment and the unsets. The
        # caller exports it (``eval "export ${...}"``), which is what carries the
        # endpoint into the commands it starts; the policy test reads that from the
        # child's environment rather than trusting this text.
        self.assertEqual(
            out.getvalue().strip(),
            "\n".join(
                ["DOCKER_HOST=" + ARM64_ENDPOINT]
                + [f"unset {name}" for name in docker_profile.SELECTOR_VARIABLES]
            ),
        )
        self.assertEqual(len(out.getvalue().strip().splitlines()), 4)
        self.assertEqual(err.getvalue(), "")

    def test_declared_proof_architecture_is_the_registry_declaration(self):
        """The requirement comes from the tracked profiles, not the machine."""
        self.assertEqual(
            docker_profile.declared_proof_architecture(), "arm64"
        )
        with tempfile.TemporaryDirectory() as directory:
            registry = Path(directory) / "registry.json"
            registry.write_text(
                json.dumps(
                    {
                        "proofProfiles": {
                            "a": {"environment": {"platform": {"arch": "arm64"}}},
                            "b": {"environment": {"platform": {"arch": "aarch64"}}},
                        }
                    }
                ),
                encoding="utf-8",
            )
            self.assertEqual(
                docker_profile.declared_proof_architecture(registry), "arm64"
            )
            registry.write_text(
                json.dumps(
                    {
                        "proofProfiles": {
                            "a": {"environment": {"platform": {"arch": "arm64"}}},
                            "b": {"environment": {"platform": {"arch": "amd64"}}},
                        }
                    }
                ),
                encoding="utf-8",
            )
            self.assertIsNone(
                docker_profile.declared_proof_architecture(registry)
            )
        self.assertIsNone(
            docker_profile.declared_proof_architecture(Path("/nonexistent.json"))
        )

    def test_the_host_is_never_mutated_by_any_argv_built(self):
        """No argv the resolver or the collector builds changes the host.

        Both halves are asserted: the argvs a resolve really produces at run time
        (recorded from the fake), and every ``docker``/``colima`` argv literal a
        program can build is parsed out of both source files.
        """
        host = host_with_one_arm64_daemon()
        docker_profile.resolve(
            environ={"DOCKER_HOST": OTHER_ARM64_ENDPOINT},
            runner=host.runner,
            home=Path("/fake"),
        )
        runtime_argvs = list(host.argvs)
        runtime_argvs.append(docker_profile.probe_argv(ARM64_ENDPOINT))
        policy_path = (
            Path(__file__).resolve().parents[2]
            / ".github"
            / "trust"
            / "isolation.json"
        )
        policy = json.loads(policy_path.read_text(encoding="utf-8"))
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import isolated_run  # noqa: E402  (only after the resolver's own controls)

        # The collector's container argument vector is a builder, not a literal, so
        # it is built here rather than parsed: it is the argv a gate container runs.
        runtime_argvs.append(isolated_run._container_common_argv(policy, "ttctl", "0:0"))
        self.assertGreater(len(runtime_argvs), 3)
        for argv in runtime_argvs:
            self.assertEqual(host_mutations(argv), [], argv)

        for source_name in ("docker_profile.py", "isolated_run.py"):
            source = Path(__file__).resolve().parent / source_name
            literals = literal_argvs(source)
            self.assertGreater(len(literals), 3, source_name)
            for argv in literals:
                self.assertEqual(host_mutations(argv), [], (source_name, argv))


if __name__ == "__main__":
    unittest.main(verbosity=2)
