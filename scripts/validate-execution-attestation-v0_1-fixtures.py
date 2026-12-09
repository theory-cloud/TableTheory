#!/usr/bin/env python3
"""Validate theorycloud_execution_attestation v0.1 fixtures without network access."""
from __future__ import annotations

import json
import re
from datetime import datetime
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
# TableTheory vendors the accepted package at gov-infra/contracts/ rather than
# at the Factory's own contracts/ path: gov-infra/ is declared non-product, so the
# trust layer stays outside every digest-pinned product gate scope while the
# package bytes remain identical to the accepted source.
CONTRACT_DIR = ROOT / "gov-infra" / "contracts" / "gov-evidence" / "execution-attestation" / "v0.1"
CONTRACT = "theorycloud_execution_attestation.v0.1"
TOP = {
    "contract", "execution_id", "created_at", "producer", "source", "inputs",
    "execution", "records", "attestation", "acceptance", "proof",
}
SHA256 = re.compile(r"^sha256:[a-f0-9]{64}$")
SHA = re.compile(r"^[a-f0-9]{40}$")
SECRET_PATTERNS = [
    re.compile(r"Bearer\s+[A-Za-z0-9._~+/=-]{10,}"),
    re.compile(r"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"),
    re.compile(r"(?:AKIA|ASIA)[0-9A-Z]{16}"),
    re.compile(r"(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|npm_[A-Za-z0-9]{20,}|pypi-[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|sk-[A-Za-z0-9]{20,}|FwoG[A-Za-z0-9+/=]{20,})"),
    re.compile(r"(?i)(?:aws_secret_access_key|api_key)\s*="),
    re.compile(r"AIza[0-9A-Za-z_-]{20,}"),
    re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |)?PRIVATE KEY-----"),
]
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
SUPPORTED_SCHEMA_KEYWORDS = {
    "$schema", "$id", "$defs", "$ref", "title", "const", "enum", "type",
    "properties", "required", "additionalProperties", "items", "minItems",
    "uniqueItems", "minLength", "maxLength", "pattern", "format", "minimum",
    "maximum",
}


def walk(value: Any, path: str = "$"):
    yield path, value
    if isinstance(value, dict):
        for key, child in value.items():
            yield from walk(child, f"{path}.{key}")
    elif isinstance(value, list):
        for index, child in enumerate(value):
            yield from walk(child, f"{path}[{index}]")


def require(data: dict[str, Any], errors: list[str], path: str, obj: Any, fields: set[str]) -> bool:
    if not isinstance(obj, dict):
        errors.append(f"{path}: must be an object")
        return False
    missing = fields - set(obj)
    if missing:
        errors.append(f"{path}: missing fields {sorted(missing)}")
        return False
    return True


def digest(errors: list[str], path: str, value: Any) -> None:
    if not isinstance(value, str) or not SHA256.fullmatch(value):
        errors.append(f"{path}: must be a sha256 digest")


def parse_datetime(value: Any) -> datetime | None:
    if not isinstance(value, str) or not re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})", value):
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def schema_errors(value: Any, schema: dict[str, Any], path: str = "$", root: dict[str, Any] | None = None) -> list[str]:
    """Evaluate the JSON Schema keywords used by this package, offline."""
    root = schema if root is None else root
    errors: list[str] = []
    for keyword in set(schema) - SUPPORTED_SCHEMA_KEYWORDS:
        errors.append(f"{path}: unsupported JSON Schema keyword {keyword}")
    if "$ref" in schema:
        ref = schema["$ref"]
        assert ref.startswith("#/")
        target: Any = root
        for part in ref[2:].split("/"):
            target = target[part.replace("~1", "/").replace("~0", "~")]
        return schema_errors(value, target, path, root)
    if "const" in schema and value != schema["const"]:
        errors.append(f"{path}: must be {schema['const']!r}")
    if "enum" in schema and value not in schema["enum"]:
        errors.append(f"{path}: must be one of {schema['enum']}")
    expected = schema.get("type")
    type_checks = {
        "object": lambda item: isinstance(item, dict),
        "array": lambda item: isinstance(item, list),
        "string": lambda item: isinstance(item, str),
        "boolean": lambda item: isinstance(item, bool),
        "integer": lambda item: isinstance(item, int) and not isinstance(item, bool),
    }
    if expected and not type_checks[expected](value):
        errors.append(f"{path}: must be {expected}")
        return errors
    if isinstance(value, dict):
        properties = schema.get("properties", {})
        for field in schema.get("required", []):
            if field not in value:
                errors.append(f"{path}: missing required field {field}")
        if schema.get("additionalProperties") is False:
            for field in set(value) - set(properties):
                errors.append(f"{path}: unexpected field {field}")
        for field, child in value.items():
            if field in properties:
                errors.extend(schema_errors(child, properties[field], f"{path}.{field}", root))
    elif isinstance(value, list):
        if len(value) < schema.get("minItems", 0):
            errors.append(f"{path}: too few items")
        if schema.get("uniqueItems"):
            encoded = [json.dumps(item, sort_keys=True) for item in value]
            if len(encoded) != len(set(encoded)):
                errors.append(f"{path}: items must be unique")
        if "items" in schema:
            for index, child in enumerate(value):
                errors.extend(schema_errors(child, schema["items"], f"{path}[{index}]", root))
    elif isinstance(value, str):
        if len(value) < schema.get("minLength", 0):
            errors.append(f"{path}: shorter than minLength")
        if len(value) > schema.get("maxLength", 2**63 - 1):
            errors.append(f"{path}: longer than maxLength")
        if "pattern" in schema and not re.search(schema["pattern"], value):
            errors.append(f"{path}: does not match required pattern")
        if schema.get("format") == "date-time" and parse_datetime(value) is None:
            errors.append(f"{path}: must be a valid RFC3339 date-time")
    elif isinstance(value, int) and not isinstance(value, bool):
        if value < schema.get("minimum", -(2**63)):
            errors.append(f"{path}: below minimum")
        if value > schema.get("maximum", 2**63 - 1):
            errors.append(f"{path}: above maximum")
    return errors


def validate(data: Any) -> list[str]:
    errors: list[str] = []
    schema = json.loads((CONTRACT_DIR / "schema.json").read_text())
    errors.extend(schema_errors(data, schema))
    if not isinstance(data, dict):
        return ["$: fixture must be an object"]
    if not require(data, errors, "$", data, TOP):
        return errors
    if set(data) != TOP:
        errors.append(f"$: unexpected fields {sorted(set(data) - TOP)}")
    if data["contract"] != CONTRACT:
        errors.append(f"$.contract: must be {CONTRACT}")

    producer_fields = {"repo", "workflow", "run_id", "run_attempt", "job_id", "trust_class"}
    source_fields = {"repo", "sha", "tree", "ref", "event_name"}
    input_fields = {"manifest_sha256", "command_plan_sha256", "toolchain_lock_sha256"}
    execution_fields = {"started_at", "completed_at", "runner", "commands"}
    runner_fields = {"kind", "image_sha256", "fresh_workspace", "credentials", "network_egress", "host_socket_mounted", "host_home_mounted"}
    command_fields = {"gate", "profile", "argv_sha256", "exit_code", "log_sha256"}
    record_fields = {"gate", "profile", "status", "record_sha256", "artifact_uri"}
    attestation_fields = {"issuer", "subject", "bundle_uri", "verification"}
    verification_fields = {"verified", "verifier", "verified_at", "verification_log_sha256", "verifier_checkout_sha", "protected_ref", "run_readback"}
    readback_fields = {"head_sha", "tree_sha", "run_attempt", "artifact_manifest_sha256"}
    acceptance_fields = {"merge_eligible", "reason", "post_merge_recheck_required"}
    proof_fields = {"execution_observed", "source_bound", "does_not_prove"}

    producer = data["producer"]
    source = data["source"]
    inputs = data["inputs"]
    execution = data["execution"]
    records = data["records"]
    attestation = data["attestation"]
    acceptance = data["acceptance"]
    proof = data["proof"]
    require(data, errors, "$.producer", producer, producer_fields)
    require(data, errors, "$.source", source, source_fields)
    require(data, errors, "$.inputs", inputs, input_fields)
    require(data, errors, "$.execution", execution, execution_fields)
    require(data, errors, "$.attestation", attestation, attestation_fields)
    require(data, errors, "$.acceptance", acceptance, acceptance_fields)
    require(data, errors, "$.proof", proof, proof_fields)
    if errors:
        return errors

    for field in ("manifest_sha256", "command_plan_sha256", "toolchain_lock_sha256"):
        digest(errors, f"$.inputs.{field}", inputs.get(field))
    if not isinstance(source["sha"], str) or not SHA.fullmatch(source["sha"]):
        errors.append("$.source.sha: must be a full lowercase git SHA")
    if not isinstance(source["tree"], str) or not SHA.fullmatch(source["tree"]):
        errors.append("$.source.tree: must be a full lowercase git tree SHA")
    if not isinstance(producer["run_attempt"], int) or producer["run_attempt"] < 1:
        errors.append("$.producer.run_attempt: must be a positive integer")
    if not isinstance(producer["run_id"], str) or not producer["run_id"].isdigit() or int(producer["run_id"]) < 1:
        errors.append("$.producer.run_id: must be a positive integer string")
    if producer["trust_class"] not in {"protected_attestation_workflow", "isolated_local"}:
        errors.append("$.producer.trust_class: unknown producer class")

    runner = execution["runner"]
    require(data, errors, "$.execution.runner", runner, runner_fields)
    commands = execution["commands"]
    if not isinstance(commands, list) or not commands:
        errors.append("$.execution.commands: must be a nonempty array")
        commands = []
    if runner.get("fresh_workspace") is not True:
        errors.append("$.execution.runner.fresh_workspace: must be true")
    if runner.get("host_socket_mounted") is not False:
        errors.append("$.execution.runner.host_socket_mounted: must be false")
    if runner.get("host_home_mounted") is not False:
        errors.append("$.execution.runner.host_home_mounted: must be false")
    if runner.get("credentials") not in {"none", "bounded_lease"}:
        errors.append("$.execution.runner.credentials: unknown credential mode")
    if runner.get("credentials") == "bounded_lease" and not str(runner.get("lease_ref", "")).startswith("lease://"):
        errors.append("$.execution.runner.lease_ref: required for bounded_lease")
    if runner.get("credentials") == "none" and "lease_ref" in runner:
        errors.append("$.execution.runner.lease_ref: inert lease references are forbidden when credentials are none")
    if runner.get("network_egress") not in {"none", "restricted"}:
        errors.append("$.execution.runner.network_egress: must be none or restricted")
    digest(errors, "$.execution.runner.image_sha256", runner.get("image_sha256"))

    command_pairs: set[tuple[Any, Any]] = set()
    for index, command in enumerate(commands):
        path = f"$.execution.commands[{index}]"
        require(data, errors, path, command, command_fields)
        if not isinstance(command, dict):
            continue
        pair = (command.get("gate"), command.get("profile"))
        if pair in command_pairs:
            errors.append(f"{path}: duplicate gate/profile command")
        command_pairs.add(pair)
        digest(errors, f"{path}.argv_sha256", command.get("argv_sha256"))
        digest(errors, f"{path}.log_sha256", command.get("log_sha256"))
        if not isinstance(command.get("exit_code"), int) or not 0 <= command["exit_code"] <= 255:
            errors.append(f"{path}.exit_code: must be an integer from 0 to 255")

    if not isinstance(records, list) or not records:
        errors.append("$.records: must be a nonempty array")
        records = []
    record_pairs: set[tuple[Any, Any]] = set()
    record_status: dict[tuple[Any, Any], Any] = {}
    for index, record in enumerate(records):
        path = f"$.records[{index}]"
        require(data, errors, path, record, record_fields)
        if not isinstance(record, dict):
            continue
        pair = (record.get("gate"), record.get("profile"))
        if pair in record_pairs:
            errors.append(f"{path}: duplicate gate/profile record")
        record_pairs.add(pair)
        record_status[pair] = record.get("status")
        if record.get("status") not in {"PASS", "FAIL", "BLOCKED"}:
            errors.append(f"{path}.status: unknown status")
        digest(errors, f"{path}.record_sha256", record.get("record_sha256"))
        if not str(record.get("artifact_uri", "")).startswith("evidence://"):
            errors.append(f"{path}.artifact_uri: must be a governed evidence pointer")
    if command_pairs != record_pairs:
        errors.append("$.records: gate/profile set must exactly match executed commands")
    for index, command in enumerate(commands):
        pair = (command.get("gate"), command.get("profile"))
        status = record_status.get(pair)
        if command.get("exit_code") == 0 and status != "PASS":
            errors.append(f"$.execution.commands[{index}]: zero exit requires PASS")
        if command.get("exit_code") != 0 and status == "PASS":
            errors.append(f"$.execution.commands[{index}]: nonzero exit cannot be PASS")

    verification = attestation["verification"]
    require(data, errors, "$.attestation.verification", verification, verification_fields)
    readback = verification["run_readback"]
    require(data, errors, "$.attestation.verification.run_readback", readback, readback_fields)
    if readback.get("head_sha") != source["sha"]:
        errors.append("$.attestation.verification.run_readback.head_sha: does not match source.sha")
    if readback.get("tree_sha") != source["tree"]:
        errors.append("$.attestation.verification.run_readback.tree_sha: does not match source.tree")
    if readback.get("run_attempt") != producer["run_attempt"]:
        errors.append("$.attestation.verification.run_readback.run_attempt: does not match producer run_attempt")
    if readback.get("artifact_manifest_sha256") != inputs["manifest_sha256"]:
        errors.append("$.attestation.verification.run_readback.artifact_manifest_sha256: does not match input manifest")
    if verification.get("verifier_checkout_sha") == source["sha"]:
        errors.append("$.attestation.verification.verifier_checkout_sha: candidate cannot verify itself")
    if verification.get("protected_ref") not in {"refs/heads/staging", "refs/heads/premain", "refs/heads/main"}:
        errors.append("$.attestation.verification.protected_ref: must name a protected branch")
    digest(errors, "$.attestation.verification.verification_log_sha256", verification.get("verification_log_sha256"))
    started = parse_datetime(execution.get("started_at"))
    completed = parse_datetime(execution.get("completed_at"))
    verified_at = parse_datetime(verification.get("verified_at"))
    created_at = parse_datetime(data.get("created_at"))
    if started is None or completed is None or verified_at is None or created_at is None:
        errors.append("$.temporal: valid RFC3339 timestamps are required")
    else:
        if completed < started:
            errors.append("$.execution.completed_at: must not precede started_at")
        if verified_at < completed:
            errors.append("$.attestation.verification.verified_at: must not precede execution completion")
        if created_at < verified_at:
            errors.append("$.created_at: must not precede attestation verification")

    eligible = acceptance.get("merge_eligible")
    if not isinstance(eligible, bool):
        errors.append("$.acceptance.merge_eligible: must be boolean")
    if producer["trust_class"] == "protected_attestation_workflow" and verification.get("verified") is True:
        lineage = verification.get("protected_ref_readback")
        if not isinstance(lineage, dict):
            errors.append("$.attestation.verification.protected_ref_readback: required for every verified protected producer")
        else:
            if lineage.get("ref") != verification.get("protected_ref"):
                errors.append("$.attestation.verification.protected_ref_readback.ref: must match protected_ref")
            if lineage.get("verifier_checkout_ancestor") is not True:
                errors.append("$.attestation.verification.protected_ref_readback.verifier_checkout_ancestor: must be true")
    if producer["trust_class"] == "isolated_local" and eligible:
        errors.append("$.acceptance.merge_eligible: isolated local evidence is review-only")
    if eligible and source.get("event_name") == "pull_request" and not re.fullmatch(r"refs/pull/[0-9]+/head", source.get("ref", "")):
        errors.append("$.source.ref: pull_request evidence must use refs/pull/<number>/head")
    if eligible and (source.get("event_name") == "local" or runner.get("kind") == "isolated_local_container"):
        errors.append("$.acceptance.merge_eligible: local evidence cannot be merge-eligible regardless of claimed producer class")
    if eligible and source.get("event_name") != "pull_request":
        errors.append("$.acceptance.merge_eligible: only pull_request evidence can authorize a candidate merge")
    if eligible:
        if producer["trust_class"] != "protected_attestation_workflow":
            errors.append("$.acceptance.merge_eligible: protected attestation producer required")
        if verification.get("verified") is not True:
            errors.append("$.acceptance.merge_eligible: independent verification required")
        if any(status != "PASS" for status in record_status.values()):
            errors.append("$.acceptance.merge_eligible: FAIL/BLOCKED records are ineligible")
        if runner.get("credentials") != "none":
            errors.append("$.acceptance.merge_eligible: initial merge lane requires no execution credentials")
    if proof.get("execution_observed") is not True or proof.get("source_bound") is not True:
        errors.append("$.proof: execution_observed and source_bound must be true")
    required_nonclaims = {"deployment", "customer_workload", "live_github_enforcement", "cloud_configuration", "red_team_result"}
    if not isinstance(proof.get("does_not_prove"), list) or not required_nonclaims <= set(proof["does_not_prove"]):
        errors.append("$.proof.does_not_prove: required proof limits are missing")

    for path, value in walk(data):
        if isinstance(value, str):
            for pattern in SECRET_PATTERNS:
                if pattern.search(value):
                    errors.append(f"{path}: credential-shaped content is forbidden")
            for email in EMAIL.findall(value):
                if email != "factory@theorycloud.ai":
                    errors.append(f"{path}: personal email is forbidden")
    return errors


EXPECTED_REFUSALS = {
    "ambient-authority.json": "host_socket_mounted",
    "candidate-controls-verifier.json": "protected_ref",
    "fail-marked-eligible.json": "FAIL/BLOCKED records are ineligible",
    "head-mismatch.json": "head_sha: does not match source.sha",
    "raw-credential.json": "credential-shaped content is forbidden",
    "self-attested-pass.json": "isolated local evidence is review-only",
    "stale-attempt.json": "run_attempt: does not match producer run_attempt",
    "claimed-protected-local.json": "local evidence cannot be merge-eligible regardless of claimed producer class",
    "credential-variants.json": "credential-shaped content is forbidden",
    "unprotected-verifier-lineage.json": "verifier_checkout_ancestor: must be true",
    "dispatch-event-eligible.json": "only pull_request evidence can authorize a candidate merge",
    "candidate-verifier-checkout.json": "candidate cannot verify itself",
    "credential-variant-matrix.json": "credential-shaped content is forbidden",
    "temporal-inversion.json": "must not precede execution completion",
    "invalid-run-id.json": "run_id: must be a positive integer string",
    "impossible-date.json": "must be a valid RFC3339 date-time",
    "inert-lease-and-google-key.json": ["inert lease references are forbidden", "credential-shaped content is forbidden"],
    "pull-request-ref-mismatch.json": "pull_request evidence must use refs/pull/<number>/head",
    "review-only-protected-missing-lineage.json": "required for every verified protected producer",
}


def keyword_coverage_self_test() -> bool:
    schema = json.loads((CONTRACT_DIR / "schema.json").read_text())
    probe = {"const": "theorycloud_execution_attestation.v0.1", "futureKeyword": True}
    return any("unsupported JSON Schema keyword futureKeyword" in error for error in schema_errors("theorycloud_execution_attestation.v0.1", probe))


def main() -> int:
    failures = 0
    if not keyword_coverage_self_test():
        failures += 1
        print("FAIL schema keyword coverage guard")
    else:
        print("PASS schema keyword coverage guard")
    valid_dir = CONTRACT_DIR / "fixtures" / "valid"
    invalid_dir = CONTRACT_DIR / "fixtures" / "invalid"
    for path in sorted(valid_dir.glob("*.json")):
        errors = validate(json.loads(path.read_text()))
        if errors:
            failures += 1
            print(f"FAIL valid {path.name}")
            for error in errors:
                print(f"  {error}")
        else:
            print(f"PASS valid {path.name}")
    invalid_paths = sorted(invalid_dir.glob("*.json"))
    for path in invalid_paths:
        errors = validate(json.loads(path.read_text()))
        if not errors:
            failures += 1
            print(f"FAIL invalid {path.name}: fixture was accepted")
        elif path.name not in EXPECTED_REFUSALS or any(marker not in "\n".join(errors) for marker in (EXPECTED_REFUSALS[path.name] if isinstance(EXPECTED_REFUSALS[path.name], list) else [EXPECTED_REFUSALS[path.name]])):
            failures += 1
            print(f"FAIL invalid {path.name}: refused for an unintended reason: {errors}")
        else:
            print(f"PASS invalid {path.name}: refused for intended reason")
    if len(list(valid_dir.glob("*.json"))) != 2 or len(invalid_paths) != 19:
        failures += 1
        print("FAIL fixture census: expected 2 valid and 19 invalid")
    if failures:
        print(f"RESULT FAIL: {failures} fixture group(s) failed")
        return 1
    print("RESULT PASS: offline schema validation and keyword coverage; 2 valid accepted; 19 invalid refused for intended reasons; no network or credentials used")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
