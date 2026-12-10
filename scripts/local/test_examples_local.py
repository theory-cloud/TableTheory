#!/usr/bin/env python3
"""Mutation self-tests for the local examples harness (``make examples-local-selftest``).

The harness only holds if its classification and its local profile fail closed,
so these tests build throwaway repository trees, mutate them, and assert that
validation notices:

* a rogue ``.ts`` and a rogue ``.py`` under ``examples/`` that nothing classifies;
* a rogue ``.sh`` under ``ts/examples/`` that nothing classifies;
* a pending row that names a file which does not exist;
* a pending row that names a file discovery does not treat as an entrypoint;
* a profile image that is not digest-pinned, a fixed host port, a fixed
  container name, or an endpoint that omits the AWS-standard override.

They also pin the documented exclusions, so ``bin/app.ts`` stays visible while
``lib/``, ``test/`` and generated output stay out of the entrypoint set.

``BackendTopologyTests`` pins the rule that replaced the harness's own compose
stack: a run is handed a declared topology, refuses to run without one or with a
partial one, and — where a container runtime exists — two stacks started through
the provisioning wrapper still cannot recreate, remove or answer for each other.
"""

from __future__ import annotations

import os
import re
import shutil
import socket
import threading
import sys
import tempfile
import unittest
import unittest.mock
from http.server import BaseHTTPRequestHandler, HTTPServer
from types import SimpleNamespace
from pathlib import Path

HARNESS_DIR = Path(__file__).resolve().parent
LIB_DIR = HARNESS_DIR.parent / "lib"
sys.path.insert(0, str(HARNESS_DIR))
sys.path.insert(0, str(LIB_DIR))

import cleanup_safety  # noqa: E402
import run_examples_local as harness  # noqa: E402
import lambda_runtime  # noqa: E402

DIGEST = "a" * 64
DIGEST_B = "b" * 64
DIGEST_C = "c" * 64
DIGEST_D = "d" * 64
DIGEST_E = "e" * 64
DIGEST_F = "f" * 64
DIGEST_0 = "0" * 64

COMPOSE = f"""\
services:
  dynamodb-local:
    image: amazon/dynamodb-local@sha256:{DIGEST}
    ports:
      - 127.0.0.1::8000
  moto:
    image: motoserver/moto@sha256:{DIGEST_B}
    ports:
      - 127.0.0.1::5000
  s3proxy:
    image: andrewgaul/s3proxy@sha256:{DIGEST_C}
    ports:
      - 127.0.0.1::80
  elasticmq:
    image: softwaremill/elasticmq-native@sha256:{DIGEST_D}
    ports:
      - 127.0.0.1::9324
"""

PROFILE = {
    "name": "tabletheory-examples-local",
    "composeFile": "scripts/local/docker-compose.yml",
    "containers": {
        "dynamodb-local": {"image": f"amazon/dynamodb-local@sha256:{DIGEST}", "containerPort": 8000},
        "moto": {"image": f"motoserver/moto@sha256:{DIGEST_B}", "containerPort": 5000},
        "s3proxy": {"image": f"andrewgaul/s3proxy@sha256:{DIGEST_C}", "containerPort": 80},
        "elasticmq": {"image": f"softwaremill/elasticmq-native@sha256:{DIGEST_D}", "containerPort": 9324},
    },
    "endpoints": {
        "dynamodb": {
            "container": "dynamodb-local",
            "env": ["AWS_ENDPOINT_URL", "AWS_ENDPOINT_URL_DYNAMODB", "DYNAMODB_ENDPOINT"],
        },
        "kms": {"container": "moto", "env": ["AWS_ENDPOINT_URL_KMS", "KMS_ENDPOINT"]},
        "sts": {"container": "moto", "env": ["AWS_ENDPOINT_URL_STS", "STS_ENDPOINT"]},
        "s3": {"container": "s3proxy", "env": ["AWS_ENDPOINT_URL_S3", "S3_ENDPOINT"]},
        "sqs": {"container": "elasticmq", "env": ["AWS_ENDPOINT_URL_SQS", "SQS_ENDPOINT"]},
    },
    "lambda": {
        "images": {
            "go": {
                "tag": "public.ecr.aws/lambda/provided:al2023",
                "digest": f"sha256:{DIGEST_E}",
                "pinned": "2026-11-01",
            },
            "node": {
                "tag": "public.ecr.aws/lambda/nodejs:24",
                "digest": f"sha256:{DIGEST_F}",
                "pinned": "2026-11-01",
            },
            "python": {
                "tag": "public.ecr.aws/lambda/python:3.14",
                "digest": f"sha256:{DIGEST_0}",
                "pinned": "2026-11-01",
            },
        }
    },
}

GO_MAIN = "package main\n\nfunc main() {}\n"
NOOP_RUNNERS = {"noop": lambda harness: "ok"}

# The declared topology a run is handed, in the five AWS-standard overrides the
# harness reads. A test that builds a profile supplies one; the harness has no
# other way to learn where a backend is.
ENDPOINTS = {
    "dynamodb": "http://127.0.0.1:9001",
    "kms": "http://127.0.0.1:9002",
    "sts": "http://127.0.0.1:9002",
    "s3": "http://127.0.0.1:9003",
    "sqs": "http://127.0.0.1:9004",
}


def write(root: Path, relative: str, text: str = "", *, executable: bool = False) -> Path:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    if executable:
        path.chmod(0o755)
    return path


class HarnessTree:
    """A minimal repository tree with one classified Go entrypoint."""

    def __init__(self, root: Path) -> None:
        self.root = root
        write(root, "scripts/local/docker-compose.yml", COMPOSE)
        write(root, "examples/quickstart/main.go", GO_MAIN)
        self.entries = {"examples/quickstart/main.go": {"run": "noop", "class": "L1"}}

    def validate(self, entries: dict | None = None, profile: dict | None = None) -> list[str]:
        rows = [
            harness.Entry(key, "entrypoint", dict(data))
            for key, data in (entries if entries is not None else self.entries).items()
        ]
        return harness.validate_manifest(
            self.root,
            self.root / "scripts/local/examples-local.json",
            profile if profile is not None else PROFILE,
            rows,
            harness.discover(self.root),
            NOOP_RUNNERS,
        )


class SecretHygieneTests(unittest.TestCase):
    """The multi-tenant rows must never publish a signing secret.

    A checked-in signing constant is the whole TT-1 finding: anybody who reads
    the repository can mint an identity with it. The harness therefore generates
    the secret per run, and these tests keep it that way.
    """

    def test_no_pinned_multi_tenant_signing_secret(self) -> None:
        source = (harness.ROOT / "scripts" / "local" / "run_examples_local.py").read_text(
            encoding="utf-8"
        )
        self.assertNotIn("tabletheory-local-harness-secret", source)
        # No module-level assignment of a literal JWT secret may remain.
        pinned = re.findall(r"^JWT_SECRET\s*=\s*[\"']", source, re.MULTILINE)
        self.assertEqual(pinned, [], "the harness must not pin a JWT signing secret")

    def test_generated_secret_is_per_run_and_long(self) -> None:
        first = harness.Harness(env={}, ports={})
        second = harness.Harness(env={}, ports={})
        self.assertGreaterEqual(len(first.jwt_secret), 48)
        self.assertNotEqual(first.jwt_secret, second.jwt_secret)
        self.assertRegex(first.jwt_secret, r"^[0-9a-f]{64}$")

    def test_forged_tokens_differ_by_secret(self) -> None:
        claims = {"sub": "user#x", "org": "org#y", "exp": 1}
        first = harness.forge_token(claims, "one-secret")
        second = harness.forge_token(claims, "another-secret")
        self.assertNotEqual(first, second)
        self.assertEqual(len(first.split(".")), 3)


class DiscoveryTests(unittest.TestCase):
    def test_baseline_tree_validates(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(HarnessTree(Path(tmp)).validate(), [])

    def test_runtime_files_are_discovered_under_examples(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            HarnessTree(root)
            write(root, "examples/edge/bin/app.ts", "const app = 1;\n")
            write(root, "examples/edge/lambdas/node/handler.ts", "export const handler = 1;\n")
            write(root, "examples/edge/local/read.mts", "export {};\n")
            write(root, "examples/edge/local/read.py", "print('read')\n")
            write(root, "examples/edge/local/tool.mjs", "export {};\n")
            write(root, "examples/edge/local/run.sh", "#!/usr/bin/env bash\n", executable=True)
            write(root, "examples/edge/local/run.custom", "#!/usr/bin/env bash\n", executable=True)

            discovered = harness.discover(root)

            for path in (
                "examples/edge/bin/app.ts",
                "examples/edge/lambdas/node/handler.ts",
                "examples/edge/local/read.mts",
                "examples/edge/local/read.py",
                "examples/edge/local/tool.mjs",
                "examples/edge/local/run.sh",
                "examples/edge/local/run.custom",
            ):
                self.assertIn(path, discovered)
            self.assertEqual(discovered["examples/edge/local/run.sh"], "shell-runner")
            self.assertEqual(discovered["examples/edge/local/run.custom"], "executable")

    def test_shell_runners_under_runtime_example_trees_are_discovered(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            HarnessTree(root)
            write(root, "ts/examples/edge/run.sh", "#!/usr/bin/env bash\n", executable=True)
            write(root, "py/examples/edge/run.sh", "#!/usr/bin/env bash\n", executable=True)

            discovered = harness.discover(root)

            for path in ("ts/examples/edge/run.sh", "py/examples/edge/run.sh"):
                self.assertIn(path, discovered)
                self.assertEqual(discovered[path], "shell-runner")

    def test_documented_non_entrypoints_are_not_discovered(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            HarnessTree(root)
            write(root, "examples/edge/lib/stack.ts", "export const stack = 1;\n")
            write(root, "examples/edge/test/stack.test.ts", "export const test = 1;\n")
            write(root, "examples/edge/local/module_test.py", "print('test')\n")
            write(
                root,
                "examples/edge/local/generated-table.ts",
                "// Code generated by tabletheory gen --cdk; DO NOT EDIT.\nexport {};\n",
            )
            write(root, "examples/edge/node_modules/pkg/index.js", "module.exports = {};\n")
            write(root, "examples/edge/cdk.out/asset/app.js", "module.exports = {};\n")

            discovered = harness.discover(root)

            for path in (
                "examples/edge/lib/stack.ts",
                "examples/edge/test/stack.test.ts",
                "examples/edge/local/module_test.py",
                "examples/edge/local/generated-table.ts",
                "examples/edge/node_modules/pkg/index.js",
                "examples/edge/cdk.out/asset/app.js",
            ):
                self.assertNotIn(path, discovered)

    def test_repository_runtime_files_are_discovered_and_classified(self) -> None:
        discovered = harness.discover(harness.ROOT)
        expected = {
            "examples/blog/authorizer/main.go",
            "examples/blog/cmd/comments/main.go",
            "examples/blog/cmd/local/main.go",
            "examples/blog/cmd/posts/main.go",
            "examples/cdk-multilang/bin/app.ts",
            "examples/cdk-multilang/lambdas/archive/handler.ts",
            "examples/cdk-multilang/lambdas/go/main.go",
            "examples/cdk-multilang/lambdas/node/handler.ts",
            "examples/cdk-multilang/lambdas/python/handler.py",
            "examples/cdk-multilang/local/read.mts",
            "examples/cdk-multilang/local/read.py",
            "examples/cdk-multilang/scripts/smoke-local.sh",
            "examples/cdk-multilang/scripts/smoke.sh",
        }
        self.assertEqual(sorted(expected - set(discovered)), [])
        for path in (
            "examples/cdk-multilang/lib/multilang-demo-stack.ts",
            "examples/cdk-multilang/test/tabletheory-ttl-archive.test.ts",
            "examples/cdk-multilang/local/generated-table.ts",
        ):
            self.assertNotIn(path, discovered)

        profile, entries = harness.load_manifest(harness.MANIFEST_PATH)
        self.assertEqual(
            harness.validate_manifest(
                harness.ROOT, harness.MANIFEST_PATH, profile, entries, discovered, harness.RUNNERS
            ),
            [],
        )


class UnclassifiedMutationTests(unittest.TestCase):
    def test_rogue_typescript_under_examples_fails_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            self.assertEqual(tree.validate(), [])

            rogue = write(tree.root, "examples/rogue/main.ts", "console.log('rogue');\n")
            errors = tree.validate()

            self.assertIn("examples/rogue/main.ts", harness.discover(tree.root))
            self.assertTrue(
                any(
                    "unclassified entrypoint" in error and "examples/rogue/main.ts" in error
                    for error in errors
                ),
                errors,
            )

            rogue.unlink()
            self.assertEqual(tree.validate(), [])

    def test_rogue_python_under_examples_fails_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            self.assertEqual(tree.validate(), [])

            rogue = write(tree.root, "examples/rogue/tool.py", "print('rogue')\n")
            errors = tree.validate()

            self.assertIn("examples/rogue/tool.py", harness.discover(tree.root))
            self.assertTrue(
                any(
                    "unclassified entrypoint" in error and "examples/rogue/tool.py" in error
                    for error in errors
                ),
                errors,
            )

            rogue.unlink()
            self.assertEqual(tree.validate(), [])

    def test_rogue_shell_runner_under_ts_examples_fails_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            self.assertEqual(tree.validate(), [])

            rogue = write(
                tree.root,
                "ts/examples/rogue/run.sh",
                "#!/usr/bin/env bash\n",
                executable=True,
            )
            errors = tree.validate()

            self.assertIn("ts/examples/rogue/run.sh", harness.discover(tree.root))
            self.assertTrue(
                any(
                    "unclassified entrypoint" in error and "ts/examples/rogue/run.sh" in error
                    for error in errors
                ),
                errors,
            )

            rogue.unlink()
            self.assertEqual(tree.validate(), [])


class ManifestRowTests(unittest.TestCase):
    def test_pending_row_naming_a_missing_file_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            entries = dict(tree.entries)
            entries["examples/ghost/main.go"] = {"pending": "T2"}

            errors = tree.validate(entries)

            self.assertTrue(
                any(
                    "does not name a file in the tree" in error and "examples/ghost/main.go" in error
                    for error in errors
                ),
                errors,
            )

    def test_pending_row_naming_an_existing_entrypoint_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            write(tree.root, "examples/encryption/main.go", GO_MAIN)
            entries = dict(tree.entries)
            entries["examples/encryption/main.go"] = {"pending": "T3"}

            self.assertEqual(tree.validate(entries), [])

    def test_pending_row_naming_a_non_entrypoint_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            write(tree.root, "examples/edge/lib/helper.ts", "export const helper = 1;\n")
            entries = dict(tree.entries)
            entries["examples/edge/lib/helper.ts"] = {"pending": "T2"}

            errors = tree.validate(entries)

            self.assertTrue(
                any(
                    "must name a discovered entrypoint" in error
                    and "examples/edge/lib/helper.ts" in error
                    for error in errors
                ),
                errors,
            )

    def test_covered_by_may_reference_a_non_entrypoint_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            write(tree.root, "examples/edge/lib/helper.ts", "export const helper = 1;\n")
            entries = dict(tree.entries)
            entries["examples/edge/lib/helper.ts"] = {
                "coveredBy": "examples/quickstart/main.go",
                "class": "L1",
            }

            self.assertEqual(tree.validate(entries), [])


class ManifestGapTests(unittest.TestCase):
    def test_l3_and_i_rows_require_a_named_gap(self) -> None:
        for class_name in ("L3", "I"):
            with self.subTest(class_name=class_name), tempfile.TemporaryDirectory() as tmp:
                tree = HarnessTree(Path(tmp))
                entries = dict(tree.entries)
                entries["examples/quickstart/main.go"] = {"run": "noop", "class": class_name}

                errors = tree.validate(entries)

                self.assertTrue(
                    any("requires a named gap" in error for error in errors), errors
                )

    def test_l2_row_may_carry_a_fidelity_note(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            entries = dict(tree.entries)
            entries["examples/quickstart/main.go"] = {
                "run": "noop",
                "class": "L2",
                "gap": "KMS is emulated.",
            }

            self.assertEqual(tree.validate(entries), [])

    def test_gap_must_be_a_non_empty_string(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            entries = dict(tree.entries)
            entries["examples/quickstart/main.go"] = {
                "run": "noop",
                "class": "L2",
                "gap": "   ",
            }

            errors = tree.validate(entries)

            self.assertTrue(
                any("gap must be a non-empty string" in error for error in errors), errors
            )

    def test_repository_l3_and_i_rows_all_name_a_gap(self) -> None:
        _, entries = harness.load_manifest(harness.MANIFEST_PATH)

        missing = [
            entry.key
            for entry in entries
            if entry.class_name in ("L3", "I") and not entry.gap
        ]

        self.assertEqual(missing, [])


class SummaryTests(unittest.TestCase):
    def test_summary_prints_named_gaps_for_l2_l3_and_i(self) -> None:
        entries = [
            harness.Entry("examples/local/main.go", "entrypoint", {"class": "L1"}),
            harness.Entry(
                "examples/l2/main.go",
                "entrypoint",
                {"class": "L2", "gap": "KMS is emulated."},
            ),
            harness.Entry(
                "examples/l3/main.go",
                "entrypoint",
                {"class": "L3", "gap": "Example fidelity limit."},
            ),
            harness.Entry(
                "examples/infrastructure/bin/app.ts",
                "entrypoint",
                {"class": "I", "gap": "Infrastructure only."},
            ),
        ]
        results = {entry.key: ("PASS", "real checks") for entry in entries}

        lines = harness.summary_lines(entries, results)

        self.assertIn(" " * harness.SUMMARY_GAP_INDENT + "gap: KMS is emulated.", lines)
        self.assertIn(
            " " * harness.SUMMARY_GAP_INDENT + "gap: Example fidelity limit.", lines
        )
        self.assertIn(
            " " * harness.SUMMARY_GAP_INDENT + "gap: Infrastructure only.", lines
        )
        self.assertNotIn(
            "gap: ",
            "\n".join(line for line in lines if "examples/local/main.go" in line),
        )

    def test_gap_does_not_change_the_result_or_covered_note(self) -> None:
        target = harness.Entry(
            "examples/l3/main.go",
            "entrypoint",
            {"class": "L3", "gap": "Example fidelity limit."},
        )
        covered = harness.Entry(
            "examples/covered.sh",
            "entrypoint",
            {
                "coveredBy": target.key,
                "class": "L3",
                "gap": "Deployed-stack subject.",
            },
        )
        results = {target.key: ("FAIL", "boom"), covered.key: ("FAIL", "boom")}

        lines = harness.summary_lines([target, covered], results)
        text = "\n".join(lines)

        self.assertIn("  FAIL     L3                     examples/l3/main.go  (boom)", text)
        self.assertIn("examples/covered.sh  (via examples/l3/main.go)", text)
        self.assertIn(
            " " * harness.SUMMARY_GAP_INDENT + "gap: Deployed-stack subject.", lines
        )

    def test_every_manifest_gap_is_printed(self) -> None:
        _, entries = harness.load_manifest(harness.MANIFEST_PATH)
        results = {entry.key: ("PASS", "verified") for entry in entries if not entry.pending}

        text = "\n".join(harness.summary_lines(entries, results))

        for entry in entries:
            if entry.gap:
                self.assertIn("gap: " + entry.gap, text)


STREAM_ARN = (
    "arn:aws:dynamodb:ddblocal:000000000000:table/lambda_stream_notes/stream/"
    "2026-11-03T00:00:00.000"
)
STREAM_EVENT_ID = "c8c03763-3a2c-4de1-83d6-cd10df69e8f2"
STREAM_SEQUENCE = "000000000000000000009"
S3_BUCKET = "reconciliation-local"
S3_KEY = "reconciliation/merchant-1/2026-11-01.csv"


def stream_payload() -> dict:
    record = {
        "eventID": STREAM_EVENT_ID,
        "eventName": "INSERT",
        "eventVersion": "1.1",
        "eventSource": "aws:dynamodb",
        "awsRegion": "ddblocal",
        "eventSourceARN": STREAM_ARN,
        "dynamodb": {
            "Keys": {"pk": {"S": "NOTE#1"}, "sk": {"S": "META"}},
            "NewImage": {
                "pk": {"S": "NOTE#1"},
                "sk": {"S": "META"},
                "value": {"N": "42"},
            },
            "SequenceNumber": STREAM_SEQUENCE,
            "SizeBytes": 35,
            "StreamViewType": "NEW_AND_OLD_IMAGES",
        },
    }
    return {
        "source": "dynamodb-streams",
        "mode": "insert",
        "table": "lambda_stream_notes",
        "stream_arn": STREAM_ARN,
        "stream_label": "2026-11-03T00:00:00.000",
        "event": {"Records": [record]},
        "record": record,
        "event_id": STREAM_EVENT_ID,
        "sequence_number": STREAM_SEQUENCE,
        "event_name": "INSERT",
        "event_source_arn": STREAM_ARN,
    }


def notification_payload() -> dict:
    record = {
        "eventVersion": "2.1",
        "eventSource": "aws:s3",
        "awsRegion": "us-east-1",
        "eventTime": "2026-11-03T00:00:00.000Z",
        "eventName": "ObjectCreated:Put",
        "s3": {
            "s3SchemaVersion": "1.0",
            "configurationId": "tabletheory-reconcile",
            "bucket": {"name": S3_BUCKET, "arn": f"arn:aws:s3:::{S3_BUCKET}"},
            "object": {
                "key": "reconciliation%2Fmerchant-1%2F2026-11-01.csv",
                "size": 162,
                "eTag": "20102c522ac8eb5b520b5556b59c7a09",
            },
        },
    }
    return {
        "source": "moto-s3-notification",
        "bucket": S3_BUCKET,
        "key": S3_KEY,
        "queue_url": "http://127.0.0.1:1/123456789012/queue",
        "queue_arn": "arn:aws:sqs:us-east-1:123456789012:queue",
        "message_id": "533e8dbc-e87a-4a80-9952-17124f0dc341",
        "test_event_id": "3c01d58b-5c7b-447a-8036-96d868f9da33",
        "notification": {"Records": [record]},
        "event_name": "ObjectCreated:Put",
        "size": 162,
        "etag": "20102c522ac8eb5b520b5556b59c7a09",
    }


class RealDeliveryTests(unittest.TestCase):
    """The real-stream and S3-notification validators must fail closed."""

    def test_real_stream_payload_passes(self) -> None:
        record = harness.require_real_stream_event(
            stream_payload(),
            expected_event_name="INSERT",
            pk="NOTE#1",
            sk="META",
            label="stream",
        )
        self.assertEqual(record["eventID"], STREAM_EVENT_ID)

    def test_fabricated_event_id_fails(self) -> None:
        payload = stream_payload()
        payload["event"]["Records"][0]["eventID"] = "local-1793719980000000000"
        with self.assertRaises(harness.HarnessFailure):
            harness.require_real_stream_event(
                payload, expected_event_name="INSERT", label="stream"
            )

    def test_mismatched_stream_arn_fails(self) -> None:
        payload = stream_payload()
        payload["event"]["Records"][0]["eventSourceARN"] = STREAM_ARN.replace("lambda_stream_notes", "other")
        with self.assertRaises(harness.HarnessFailure):
            harness.require_real_stream_event(
                payload, expected_event_name="INSERT", label="stream"
            )

    def test_missing_source_marker_fails(self) -> None:
        payload = stream_payload()
        payload["source"] = "generated"
        with self.assertRaises(harness.HarnessFailure):
            harness.require_real_stream_event(
                payload, expected_event_name="INSERT", label="stream"
            )

    def test_missing_sequence_number_fails(self) -> None:
        payload = stream_payload()
        payload["event"]["Records"][0]["dynamodb"]["SequenceNumber"] = ""
        payload["sequence_number"] = ""
        with self.assertRaises(harness.HarnessFailure):
            harness.require_real_stream_event(
                payload, expected_event_name="INSERT", label="stream"
            )

    def test_real_s3_notification_passes(self) -> None:
        record = harness.require_real_s3_notification(
            notification_payload(), bucket=S3_BUCKET, key=S3_KEY, label="s3"
        )
        self.assertEqual(record["eventName"], "ObjectCreated:Put")

    def test_missing_notification_message_id_fails(self) -> None:
        payload = notification_payload()
        payload["message_id"] = ""
        with self.assertRaises(harness.HarnessFailure):
            harness.require_real_s3_notification(
                payload, bucket=S3_BUCKET, key=S3_KEY, label="s3"
            )

    def test_missing_dropped_test_event_id_fails(self) -> None:
        payload = notification_payload()
        payload["test_event_id"] = ""
        with self.assertRaises(harness.HarnessFailure):
            harness.require_real_s3_notification(
                payload, bucket=S3_BUCKET, key=S3_KEY, label="s3"
            )

    def test_event_name_with_configuration_prefix_fails(self) -> None:
        payload = notification_payload()
        payload["notification"]["Records"][0]["eventName"] = "s3:ObjectCreated:Put"
        with self.assertRaises(harness.HarnessFailure):
            harness.require_real_s3_notification(
                payload, bucket=S3_BUCKET, key=S3_KEY, label="s3"
            )

    def test_wrong_notification_key_fails(self) -> None:
        payload = notification_payload()
        payload["notification"]["Records"][0]["s3"]["object"]["key"] = "other.csv"
        with self.assertRaises(harness.HarnessFailure):
            harness.require_real_s3_notification(
                payload, bucket=S3_BUCKET, key=S3_KEY, label="s3"
            )


class ProfileValidationTests(unittest.TestCase):
    def mutate(self, mutate) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            tree = HarnessTree(Path(tmp))
            profile = {
                "name": PROFILE["name"],
                "composeFile": PROFILE["composeFile"],
                "containers": {
                    name: dict(spec) for name, spec in PROFILE["containers"].items()
                },
                "endpoints": {
                    name: {**spec, "env": list(spec["env"])}
                    for name, spec in PROFILE["endpoints"].items()
                },
                "lambda": {
                    "images": {
                        name: dict(spec) for name, spec in PROFILE["lambda"]["images"].items()
                    }
                },
            }
            mutate(profile, tree.root)
            return tree.validate(profile=profile)

    def test_tag_only_image_fails_digest_pinning(self) -> None:
        def mutate(profile, root):
            profile["containers"]["moto"]["image"] = "motoserver/moto:5.2.5"

        errors = self.mutate(mutate)
        self.assertTrue(
            any("pinned by digest" in error and "moto" in error for error in errors), errors
        )

    def test_tag_only_lambda_image_fails_digest_pinning(self) -> None:
        def mutate(profile, root):
            profile["lambda"]["images"]["node"]["digest"] = ""

        errors = self.mutate(mutate)
        self.assertTrue(
            any("pinned by digest" in error and "lambda.images.node" in error for error in errors),
            errors,
        )

    def test_lambda_runtime_pin_cannot_be_dropped(self) -> None:
        def mutate(profile, root):
            del profile["lambda"]["images"]["python"]

        errors = self.mutate(mutate)
        self.assertTrue(
            any("lambda.images.python is required" in error for error in errors), errors
        )

    def test_lambda_pin_records_the_date(self) -> None:
        def mutate(profile, root):
            profile["lambda"]["images"]["go"]["pinned"] = "whenever"

        errors = self.mutate(mutate)
        self.assertTrue(any("ISO date" in error and "go" in error for error in errors), errors)

    def test_lambda_tag_must_name_a_tag(self) -> None:
        def mutate(profile, root):
            profile["lambda"]["images"]["go"]["tag"] = "public.ecr.aws/lambda/provided"

        errors = self.mutate(mutate)
        self.assertTrue(
            any("tagged image reference" in error and "go" in error for error in errors), errors
        )

    def test_fixed_host_port_fails_ephemeral_isolation(self) -> None:
        def mutate(profile, root):
            write(
                root,
                "scripts/local/docker-compose.yml",
                COMPOSE.replace("127.0.0.1::8000", "127.0.0.1:8123:8000"),
            )

        errors = self.mutate(mutate)
        self.assertTrue(
            any("ephemeral loopback port" in error and "dynamodb-local" in error for error in errors),
            errors,
        )

    def test_fixed_container_name_fails(self) -> None:
        def mutate(profile, root):
            write(
                root,
                "scripts/local/docker-compose.yml",
                COMPOSE.replace("  moto:\n", "  moto:\n    container_name: tabletheory-moto\n"),
            )

        errors = self.mutate(mutate)
        self.assertTrue(any("container_name is fixed" in error for error in errors), errors)

    def test_fixed_compose_project_name_fails(self) -> None:
        def mutate(profile, root):
            write(root, "scripts/local/docker-compose.yml", "name: fixed\n" + COMPOSE)

        errors = self.mutate(mutate)
        self.assertTrue(any("top-level name fixes" in error for error in errors), errors)

    def test_missing_standard_endpoint_override_fails(self) -> None:
        def mutate(profile, root):
            profile["endpoints"]["kms"]["env"] = ["KMS_ENDPOINT"]

        errors = self.mutate(mutate)
        self.assertTrue(
            any("AWS_ENDPOINT_URL_KMS" in error for error in errors), errors
        )

    def test_missing_endpoint_service_fails(self) -> None:
        def mutate(profile, root):
            del profile["endpoints"]["sqs"]

        errors = self.mutate(mutate)
        self.assertTrue(any("endpoints.sqs is required" in error for error in errors), errors)

    def test_endpoint_variable_cannot_be_shared(self) -> None:
        def mutate(profile, root):
            profile["endpoints"]["sts"]["env"] = ["AWS_ENDPOINT_URL_KMS"]

        errors = self.mutate(mutate)
        self.assertTrue(any("used by both" in error for error in errors), errors)


class LambdaImagePinTests(unittest.TestCase):
    """Lambda runtime images must be digest-pinned in one place and nowhere else.

    A moving tag in the runtime module is exactly the supply-chain hole these
    tests close: the image reference may only come from the manifest, and the
    runtime must refuse a pin that is not ``tag@sha256:...``.
    """

    def profile(self) -> object:
        return harness.build_profile(PROFILE, Path("/tmp/checkout"), "run-1", ENDPOINTS)

    def runtime(self, profile) -> lambda_runtime.LambdaRuntime:
        # The runtime proves its scratch tree at construction, so a test that
        # builds one must hand it an owned path exactly as the harness does.
        return lambda_runtime.LambdaRuntime(
            harness.Harness(env={}, ports={}),
            profile,
            lambda_runtime.SCRATCH_ROOT / profile.project,
        )

    def test_runtime_module_names_no_image_literal(self) -> None:
        source = (HARNESS_DIR / "lambda_runtime.py").read_text(encoding="utf-8")
        literals = re.findall(
            r"public\.ecr\.aws/lambda/[a-z0-9-]+:[a-z0-9.]+(?:@sha256:[0-9a-f]{64})?", source
        )
        self.assertEqual(literals, [])
        for marker in ("al2023", "nodejs:24", "python:3.14"):
            self.assertNotIn(
                marker, source, f"lambda_runtime.py must not name an image literal: {marker!r}"
            )

    def test_runtime_readiness_requires_an_http_answer(self) -> None:
        """A published port is not a serving function.

        The RIE startup residual was timing-sensitive because readiness was a
        single TCP accept: under load the kernel accepts the published port
        before the emulator is serving, and the first invocation then fails. A
        listener that accepts and never answers must therefore not read as ready.
        """
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(4)
            port = listener.getsockname()[1]
            state, detail = lambda_runtime.LambdaRuntime._rie_state("127.0.0.1", port)
            self.assertEqual(state, "starting", detail)
            self.assertIn("not an HTTP request", detail)

    def test_runtime_readiness_accepts_any_http_status(self) -> None:
        """Any HTTP status is an answer; a 200 would be the wrong requirement.

        The emulator answers a path it does not serve with a 404, so readiness
        must not be a property of the request the probe happens to make.
        """

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802 - http.server's spelling
                self.send_response(405)
                self.end_headers()

            def log_message(self, *args: object) -> None:
                pass

        server = HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            port = server.server_address[1]
            state, detail = lambda_runtime.LambdaRuntime._rie_state(
                "127.0.0.1", server.server_address[1]
            )
            self.assertEqual(state, "ready", detail)
            self.assertIn("405", detail)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)

    def test_runtime_readiness_never_invokes_the_function(self) -> None:
        """A readiness probe must never reach the invocations endpoint.

        A GET to that endpoint is an invocation, not a liveness check: the
        emulator runs the handler, and when the runtime has not finished INIT a
        second overlapping probe makes it reserve the same sandbox twice
        ("ReserveFailed: AlreadyReserved") and panic with a nil-pointer
        dereference, killing the container and failing the row. That is what the
        Lambda rows hit intermittently, so the probed path is pinned here.
        """
        seen: list[str] = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802 - http.server's spelling
                seen.append(self.path)
                self.send_response(404)
                self.end_headers()

            def log_message(self, *args: object) -> None:
                pass

        server = HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            state, detail = lambda_runtime.LambdaRuntime._rie_state(
                "127.0.0.1", server.server_address[1]
            )
            self.assertEqual(state, "ready", detail)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)

        self.assertEqual(seen, [lambda_runtime.READINESS_PATH])
        self.assertNotIn("invocations", lambda_runtime.READINESS_PATH)

    def test_runtime_readiness_budget_is_bounded_and_named(self) -> None:
        """A container that never becomes ready fails with its budget, not a hang."""
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(8)
            port = listener.getsockname()[1]
            profile = self.profile()
            runtime = self.runtime(profile)

            function = lambda_runtime.LambdaFunction(
                runtime=runtime,
                name="bounded",
                address="127.0.0.8",
                api_port=port,
                container="bounded",
                image=runtime.image_for("go"),
                log_path=Path("/tmp/bounded.log"),
                process=None,
            )
            with self.assertRaises(lambda_runtime.LambdaFailure) as caught:
                runtime._await_ready(function, seconds=0.3)
            self.assertIn("did not become ready within 0.3s", str(caught.exception))

    def test_runtime_rejects_a_tag_only_pin(self) -> None:
        profile = self.profile()
        profile.lambda_images["node"] = "public.ecr.aws/lambda/nodejs:24"
        with self.assertRaises(lambda_runtime.LambdaFailure):
            self.runtime(profile).image_for("node")

    def test_runtime_rejects_a_missing_pin(self) -> None:
        profile = self.profile()
        del profile.lambda_images["python"]
        with self.assertRaises(lambda_runtime.LambdaFailure):
            self.runtime(profile).image_for("python")

    def test_every_runtime_starts_the_pinned_image(self) -> None:
        profile = self.profile()
        runtime = self.runtime(profile)
        runtime.build_go = lambda name, package, cwd=None: Path("/tmp/task")
        runtime.build_node = lambda name, entry: Path("/tmp/task")
        runtime.build_python = lambda name, handler, requirements=None: Path("/tmp/task")
        # The emulator tree is baked into the toolchain image (or provisioned from
        # the pinned images on a host); a unit test supplies the path so the
        # assertion is about *which image* each start names, not about the tree.
        runtime._runtime_root = Path("/tmp/lambda")
        runtime.runtime_dir = lambda name: Path("/tmp/lambda") / name
        images: dict[str, str] = {}

        def fake_start(name, runtime_name, task_dir, command, extra_env):
            images[name] = runtime.image_for(runtime_name)

        runtime._start = fake_start
        runtime.start_go("go-row", "./x")
        runtime.start_node("node-row", Path("/tmp/handler.ts"))
        runtime.start_python("python-row", Path("/tmp/handler.py"))

        self.assertEqual(
            images["go-row"], f"public.ecr.aws/lambda/provided:al2023@sha256:{DIGEST_E}"
        )
        self.assertEqual(images["node-row"], f"public.ecr.aws/lambda/nodejs:24@sha256:{DIGEST_F}")
        self.assertEqual(
            images["python-row"], f"public.ecr.aws/lambda/python:3.14@sha256:{DIGEST_0}"
        )

    def test_documented_pins_match_the_manifest(self) -> None:
        profile, _ = harness.load_manifest(harness.MANIFEST_PATH)
        document = (harness.ROOT / "docs/examples/local-harness.md").read_text(encoding="utf-8")
        for runtime, spec in profile["lambda"]["images"].items():
            reference = f"{spec['tag']}@{spec['digest']}"
            rows = [line for line in document.splitlines() if reference in line]
            self.assertTrue(
                rows, f"docs/examples/local-harness.md does not document {runtime}: {reference}"
            )
            self.assertTrue(
                any(spec["pinned"] in line for line in rows),
                f"docs/examples/local-harness.md does not record the pin date {spec['pinned']} for {runtime}",
            )


class EnvironmentTests(unittest.TestCase):
    def test_build_env_clears_proxy_and_aws_variables(self) -> None:
        injected = {
            "HTTP_PROXY": "http://proxy.invalid:3128",
            "http_proxy": "http://proxy.invalid:3128",
            "HTTPS_PROXY": "http://proxy.invalid:3128",
            "https_proxy": "http://proxy.invalid:3128",
            "ALL_PROXY": "socks5://proxy.invalid:1080",
            "all_proxy": "socks5://proxy.invalid:1080",
            "NO_PROXY": "example.test",
            "no_proxy": "example.test",
            "AWS_PROFILE": "production",
            "AWS_ACCESS_KEY_ID": "AKIAREALCREDENTIAL",
            "AWS_ENDPOINT_URL": "https://dynamodb.us-east-1.amazonaws.com",
            "AWS_ENDPOINT_URL_KMS": "https://kms.us-east-1.amazonaws.com",
            "AWS_ENDPOINT_URL_SQS": "https://sqs.us-east-1.amazonaws.com",
            "JWT_SECRET": "leaked",
            "KMS_KEY_ARN": "arn:aws:kms:us-east-1:1:key/leaked",
        }

        profile = harness.build_profile(PROFILE, Path("/tmp/checkout"), "run-1", ENDPOINTS)
        with unittest.mock.patch.dict(os.environ, injected):
            env = harness.build_env(profile)

        cleared = set(injected) - {
            "AWS_ACCESS_KEY_ID",
            "AWS_ENDPOINT_URL",
            "AWS_ENDPOINT_URL_KMS",
            "AWS_ENDPOINT_URL_SQS",
        }
        for name in sorted(cleared):
            self.assertNotIn(name, env)
        self.assertEqual(env["AWS_ACCESS_KEY_ID"], "dummy")
        self.assertEqual(env["AWS_SECRET_ACCESS_KEY"], "dummy")
        self.assertEqual(env["AWS_ENDPOINT_URL"], "http://127.0.0.1:9001")
        self.assertEqual(env["AWS_ENDPOINT_URL_DYNAMODB"], "http://127.0.0.1:9001")
        self.assertEqual(env["DYNAMODB_ENDPOINT"], "http://127.0.0.1:9001")
        self.assertEqual(env["AWS_ENDPOINT_URL_KMS"], "http://127.0.0.1:9002")
        self.assertEqual(env["KMS_ENDPOINT"], "http://127.0.0.1:9002")
        self.assertEqual(env["AWS_ENDPOINT_URL_STS"], "http://127.0.0.1:9002")
        self.assertEqual(env["AWS_ENDPOINT_URL_S3"], "http://127.0.0.1:9003")
        self.assertEqual(env["AWS_ENDPOINT_URL_SQS"], "http://127.0.0.1:9004")

    def test_kms_and_sts_share_the_moto_endpoint(self) -> None:
        profile = harness.build_profile(PROFILE, Path("/tmp/checkout"), "run-1", ENDPOINTS)
        self.assertEqual(profile.url("kms"), profile.url("sts"))
        self.assertEqual(
            profile.endpoints["kms"].container, profile.endpoints["sts"].container
        )


class ProjectIsolationTests(unittest.TestCase):
    def test_project_name_is_unique_per_checkout_and_run(self) -> None:
        a = harness.project_name("tabletheory-examples-local", Path("/tmp/checkout-a"), "run-1")
        b = harness.project_name("tabletheory-examples-local", Path("/tmp/checkout-b"), "run-1")
        c = harness.project_name("tabletheory-examples-local", Path("/tmp/checkout-a"), "run-2")
        d = harness.project_name("tabletheory-examples-local", Path("/tmp/checkout-a"), "run-1")

        self.assertNotEqual(a, b)
        self.assertNotEqual(a, c)
        self.assertEqual(a, d)
        self.assertTrue(a.startswith("tabletheory-examples-local-"))


class BackendTopologyTests(unittest.TestCase):
    """A run can only reach the backends it was handed.

    The property this class protects used to be "two compose stacks cannot share a
    container": the harness started its own stack and the risk was a fixed project
    or a fixed port. The harness no longer starts anything, so the property is the
    one that replaced it — a run is handed a declared topology, refuses to run
    without one, refuses one that is unreachable, and cannot reach a service the
    declaration does not name.

    Both halves are asserted where they can be observed. When a container runtime
    is available the two-stack control runs for real, through the same provisioning
    wrapper ``make examples-local`` uses; inside the contained sandbox there is no
    runtime to start, and the two controls that hold there are the declaration's
    own semantics.
    """

    def test_a_missing_override_is_refused_by_name(self) -> None:
        with unittest.mock.patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(harness.HarnessFailure) as caught:
                harness.declared_endpoints()
        message = str(caught.exception)
        for variable in (
            "AWS_ENDPOINT_URL_DYNAMODB",
            "AWS_ENDPOINT_URL_KMS",
            "AWS_ENDPOINT_URL_STS",
            "AWS_ENDPOINT_URL_S3",
            "AWS_ENDPOINT_URL_SQS",
        ):
            self.assertIn(variable, message)

    def test_a_partial_override_is_refused_by_name(self) -> None:
        partial = {"AWS_ENDPOINT_URL_DYNAMODB": ENDPOINTS["dynamodb"]}
        with unittest.mock.patch.dict(os.environ, partial, clear=True):
            with self.assertRaises(harness.HarnessFailure) as caught:
                harness.declared_endpoints()
        message = str(caught.exception)
        self.assertIn("AWS_ENDPOINT_URL_SQS", message)
        self.assertNotIn("AWS_ENDPOINT_URL_DYNAMODB", message)

    def test_a_declared_override_without_a_port_is_refused(self) -> None:
        broken = dict(ENDPOINTS)
        broken["s3"] = "http://127.0.0.1"
        env = {
            harness.STANDARD_ENDPOINT_ENV[service]: url for service, url in broken.items()
        }
        with unittest.mock.patch.dict(os.environ, env, clear=True):
            with self.assertRaises(harness.HarnessFailure) as caught:
                harness.declared_endpoints()
        self.assertIn("does not name a host and a port", str(caught.exception))

    def test_an_undeclared_service_has_no_url(self) -> None:
        profile = harness.build_profile(PROFILE, Path("/tmp/checkout"), "run-1", ENDPOINTS)
        self.assertEqual(profile.url("dynamodb"), ENDPOINTS["dynamodb"])
        with self.assertRaises(harness.HarnessFailure):
            profile.url("rds")

    def test_two_stacks_do_not_collide(self) -> None:
        """Two real backend stacks, through the provisioning wrapper.

        The wrapper names each stack after the checkout and the run id and asks the
        runtime for an ephemeral port per service, so a second run cannot recreate,
        remove or answer for the first. This is the control that keeps the local
        convenience path from regressing into a shared stack.
        """
        probe = harness.Harness(env=dict(os.environ), ports={})
        try:
            has_runtime = (
                probe.run(["docker", "info"], timeout=60, check=False).returncode == 0
            )
        except harness.HarnessFailure:
            # No container client at all is the same statement as no runtime.
            has_runtime = False
        if not has_runtime:
            # No container runtime here: the declaration controls above are the
            # ones that hold in a contained run, which is handed its topology.
            self.skipTest(
                "no container runtime in this environment: the two-stack control runs "
                "where a stack can be started, and the declaration controls cover the "
                "contained path"
            )
        import examples_local_backends as backends

        spec, _ = harness.load_manifest(harness.MANIFEST_PATH)
        project_a = backends.project_name(str(spec["name"]), "selftest-a")
        project_b = backends.project_name(str(spec["name"]), "selftest-b")
        self.assertNotEqual(project_a, project_b)

        try:
            endpoints_a = backends.start(spec, project_a)
            try:
                harness.wait_for_dynamodb_local(harness.Harness(env=dict(os.environ), ports={}), endpoints_a["dynamodb"])
                endpoints_b = backends.start(spec, project_b)
                self.assertNotEqual(endpoints_a["dynamodb"], endpoints_b["dynamodb"])
                self.assertNotEqual(endpoints_a["kms"], endpoints_b["kms"])
                # B's teardown must not remove A's stack, and A must still answer.
                backends.stop(spec, project_b)
                harness.wait_for_dynamodb_local(harness.Harness(env=dict(os.environ), ports={}), endpoints_a["dynamodb"])
            finally:
                backends.stop(spec, project_a)
        except backends.BackendFailure as failure:
            self.fail(f"the provisioning wrapper failed: {failure.message}\n{failure.output}")


class CleanupSafetyTests(unittest.TestCase):
    """The harness may only delete a scratch tree it owns (docs/162 R2).

    The harness derives its scratch directory from the manifest, so a manifest
    value is a delete-target ingress. These cases prove the two things that
    make such a delete safe: the value cannot carry a path separator at all,
    and the delete itself refuses every target that is not a strict descendant
    of the owned scratch root - while a sentinel kept outside the deletion root
    survives, so a "delete nothing" stub cannot pass.
    """

    def case(self) -> tuple[Path, Path, Path]:
        """A sandbox: the owned root, a tree inside it, and a sibling sentinel."""
        sandbox = Path(tempfile.mkdtemp(prefix="tabletheory-cleanup-"))
        self.addCleanup(shutil.rmtree, sandbox, True)
        owned = sandbox / "owned"
        (owned / "deep").mkdir(parents=True)
        (owned / "deep" / "file.txt").write_text("keep\n", encoding="utf-8")
        # The sentinel is addressed directly, never through the owned root: a
        # path like `owned/../sentinel` would stop resolving once the root was
        # deleted and would report survival for the wrong reason.
        sentinel = sandbox / "sentinel"
        sentinel.write_text("keep\n", encoding="utf-8")
        return sandbox, owned, sentinel

    def test_owned_tree_is_deleted_and_the_sentinel_survives(self) -> None:
        _, owned, sentinel = self.case()

        cleanup_safety.safe_rmtree(owned / "deep", owned, label="owned tree")

        self.assertFalse((owned / "deep").exists())
        self.assertTrue(sentinel.is_file(), "a sentinel outside the deletion root was destroyed")

    def test_traversal_out_of_the_owned_root_is_refused(self) -> None:
        _, owned, sentinel = self.case()

        with self.assertRaises(cleanup_safety.UnsafeCleanup):
            cleanup_safety.safe_rmtree(owned / ".." / "sentinel", owned, label="traversal")

        self.assertTrue(sentinel.is_file())

    def test_broad_and_ambiguous_roots_are_refused(self) -> None:
        sandbox, owned, _ = self.case()
        home = Path(os.path.expanduser("~"))
        for label, target, root in (
            ("filesystem root", Path("/"), owned),
            ("home", home, owned),
            ("checkout", harness.ROOT, owned),
            ("relative target", "owned/deep", owned),
            ("empty target", "", owned),
            ("home as root", home / "scratch", home),
            ("home ancestor as root", home.parent / "x", home.parent),
            ("shared temp as root", Path(tempfile.gettempdir()) / "x", Path(tempfile.gettempdir())),
            ("absolute traversal", owned / ".." / ".." / "escape", owned),
        ):
            with self.subTest(label=label):
                with self.assertRaises(cleanup_safety.UnsafeCleanup):
                    cleanup_safety.resolve_owned_target(target, root, label=label)
        # This checkout may own a delete inside itself - that is what
        # `make clean` and the harness scratch tree do - but it may never be
        # removed as a tree.
        with self.assertRaises(cleanup_safety.UnsafeCleanup):
            cleanup_safety.resolve_run_root(harness.ROOT, label="checkout as run root")

    def test_symlinked_target_is_refused_not_followed(self) -> None:
        _, owned, sentinel = self.case()
        link = owned / "link"
        link.symlink_to(sentinel)

        with self.assertRaises(cleanup_safety.UnsafeCleanup):
            cleanup_safety.safe_rmtree(link, owned, label="symlink")

        self.assertTrue(sentinel.is_file(), "a symlinked target was followed and its target removed")

    def test_pre_fix_shape_destroys_what_the_guard_refuses(self) -> None:
        """The defect is real: the unguarded delete destroys the sentinel.

        This runs only inside disposable state. Without it the refusal cases
        above would prove nothing about the behaviour they replaced.
        """
        _, owned, sentinel = self.case()
        # The pre-fix shape: a caller computes one level above the tree it
        # meant to clean and removes it with errors ignored. The sentinel lives
        # one level up, so it is destroyed and nothing reports it.
        legacy_target = owned.parent

        shutil.rmtree(legacy_target, ignore_errors=True)

        self.assertFalse(sentinel.exists(), "the pre-fix shape did not reproduce the defect")

    def test_manifest_name_cannot_carry_a_path_separator(self) -> None:
        for name in ("../../escape", "/absolute", "name/child", "..", "", "Upper"):
            with self.subTest(profile_name=name):
                with self.assertRaises(harness.HarnessFailure):
                    harness.project_name(name, harness.ROOT, "run-1")

    def test_runtime_refuses_an_unowned_scratch_directory(self) -> None:
        sandbox, _, _ = self.case()
        profile = harness.build_profile(PROFILE, harness.ROOT, "run-1", ENDPOINTS)

        with self.assertRaises(cleanup_safety.UnsafeCleanup):
            lambda_runtime.LambdaRuntime(
                harness.Harness(env={}, ports={}), profile, sandbox / "elsewhere"
            )

    def test_task_name_that_leaves_the_scratch_tree_is_refused(self) -> None:
        profile = harness.build_profile(PROFILE, harness.ROOT, "run-1", ENDPOINTS)
        runtime = lambda_runtime.LambdaRuntime(
            harness.Harness(env={}, ports={}),
            profile,
            lambda_runtime.SCRATCH_ROOT / profile.project,
        )
        for name in ("..", ".", "nested/task", "/absolute", ""):
            with self.subTest(task=name):
                with self.assertRaises((lambda_runtime.LambdaFailure, cleanup_safety.UnsafeCleanup)):
                    runtime._task_dir(name)


if __name__ == "__main__":
    unittest.main(verbosity=2)
