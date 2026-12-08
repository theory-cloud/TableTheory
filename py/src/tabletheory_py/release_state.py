from __future__ import annotations

import math
import re
from collections.abc import Mapping
from datetime import datetime
from decimal import Decimal, InvalidOperation
from typing import Any

from botocore.exceptions import ClientError

from .aws_errors import map_transaction_error as _map_transaction_error
from .errors import RejectedDeployAuthorityEvidenceError, ValidationError
from .model import AttributeDefinition, ModelDefinition
from .table import Table
from .transaction import UpdateAdd

_RFC3339_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$")
_PROVENANCE_KEYS = {
    "mode",
    "system",
    "kind",
    "ref",
    "commit_sha",
    "observed_at",
    "recorded_at",
    "import_run_id",
    "digest",
    "evidence",
}
_EVIDENCE_KEYS = {"kind", "source", "ref", "observed_at", "digest"}
_CONFIDENCE_KEYS = {"level", "reasons"}
_PROVENANCE_MODES = {"native", "imported", "inferred"}


def transition_release_state(
    actual_table: Table[Any],
    event_table: Table[Any],
    *,
    actual_key: Mapping[str, Any],
    set_values: Mapping[str, Any],
    event_item: Any,
    outbox_item: Any | None = None,
    outbox_table: Table[Any] | None = None,
    expected_version: int | None = None,
    version_field: str = "version",
    event_binding: Mapping[str, str] | None = None,
    outbox_binding: Mapping[str, str] | None = None,
) -> None:
    """Transactionally update a release-state actual row and append an event.

    The two DynamoDB rows are written through a single TransactWriteItems call
    when both Table instances share the same local client/table context. When an
    ``outbox_item`` is supplied, its immutable write-once create joins the same
    transaction.

    ``event_binding`` and ``outbox_binding`` map a stored attribute name on the
    event/outbox row to the part of this transition that authorizes it:
    ``set:<field>``, ``actual:<key field>``, or ``nextVersion``. Any bound row
    that disagrees is rejected before the transaction is submitted.

    External side effects such as Lambda alias flips or CodePipeline executions
    are intentionally outside this helper's atomicity boundary. Callers should
    pair those side effects with explicit retry/reconciliation/outbox behavior.
    """

    _assert_same_transaction_context(actual_table, event_table)
    if not actual_key:
        raise ValidationError("actual_key is required")
    if not set_values:
        raise ValidationError("set_values is required")
    if event_item is None:
        raise ValidationError("event_item is required")

    event_item_map = event_table._to_item(event_item)
    _assert_event_binds_to_actual(actual_table, actual_key, event_table, event_item_map)

    outbox_target: Table[Any] | None = None
    outbox_item_map: dict[str, Any] | None = None
    if outbox_item is not None:
        outbox_target = outbox_table if outbox_table is not None else event_table
        _assert_same_transaction_context(actual_table, outbox_target)
        outbox_item_map = outbox_target._to_item(outbox_item)

    _assert_event_and_outbox_bindings(
        actual_table,
        actual_key,
        set_values=set_values,
        expected_version=expected_version,
        event_model=event_table._model,
        event_item=event_item_map,
        event_binding=event_binding,
        outbox_model=outbox_target._model if outbox_target is not None else None,
        outbox_item=outbox_item_map,
        outbox_binding=outbox_binding,
    )

    version_attr = _resolve_attribute(actual_table._model, version_field, role="version")
    updates = _canonical_updates(actual_table._model, set_values)
    if version_attr.python_name in updates or version_attr.attribute_name in set_values:
        raise ValidationError("transition set must not mutate version directly")
    updates[version_attr.python_name] = UpdateAdd(1)

    # An optimistic transition must be locked to the version it read. Without an
    # expected version the update would be unconditional, which is the bypass
    # this helper refuses rather than performs.
    if expected_version is None:
        raise ValidationError(
            "expected_version is required: an optimistic transition is locked to the version it read"
        )

    condition_expression = "#rs_version = :rs_expected_version"
    condition_names = {"#rs_version": version_attr.attribute_name}
    condition_values = {":rs_expected_version": expected_version}

    pk = _key_value(actual_table._model.pk, actual_key)
    sk = _key_value(actual_table._model.sk, actual_key) if actual_table._model.sk is not None else None

    update_req = actual_table._build_update_request(
        pk,
        sk,
        updates,
        condition_expression=condition_expression,
        expression_attribute_names=condition_names,
        expression_attribute_values=condition_values,
    )

    put_req: dict[str, Any] = {
        "TableName": event_table._table_name,
        "Item": event_item_map,
    }
    _apply_create_condition(event_table._model, put_req)

    transact_items: list[dict[str, Any]] = [
        {"Update": update_req},
        {"Put": put_req},
    ]
    if outbox_target is not None:
        assert outbox_item_map is not None
        outbox_req: dict[str, Any] = {
            "TableName": outbox_target._table_name,
            "Item": outbox_item_map,
        }
        _apply_create_condition(outbox_target._model, outbox_req)
        transact_items.append({"Put": outbox_req})

    try:
        actual_table._client.transact_write_items(TransactItems=transact_items)
    except ClientError as err:  # pragma: no cover
        raise _map_transaction_error(err) from err


def _assert_event_binds_to_actual(
    actual_table: Table[Any],
    actual_key: Mapping[str, Any],
    event_table: Table[Any],
    event_item: Mapping[str, Any],
) -> None:
    """Reject an event that does not describe the actual row being transitioned."""

    actual_pk = actual_table._model.pk
    event_pk = event_table._model.pk
    if actual_pk.attribute_name != event_pk.attribute_name:
        raise ValidationError("release-state event partition does not match the actual row partition")

    expected = actual_table._serialize_attr_value(
        actual_pk,
        _key_value(actual_pk, actual_key),
    )
    actual = event_item.get(event_pk.attribute_name)
    if actual is None:
        raise ValidationError(f"event item is missing partition key: {event_pk.attribute_name}")
    if expected != actual:
        raise ValidationError("release-state event partition does not match the actual row partition")


def _assert_event_and_outbox_bindings(
    actual_table: Table[Any],
    actual_key: Mapping[str, Any],
    *,
    set_values: Mapping[str, Any],
    expected_version: int | None,
    event_model: ModelDefinition[Any],
    event_item: Mapping[str, Any],
    event_binding: Mapping[str, str] | None,
    outbox_model: ModelDefinition[Any] | None,
    outbox_item: Mapping[str, Any] | None,
    outbox_binding: Mapping[str, str] | None,
) -> None:
    """Reject audit rows that disagree with the transition authorizing them."""

    _validate_declared_bindings(
        "event",
        event_model,
        event_item,
        event_binding,
        actual_table,
        actual_key,
        set_values=set_values,
        expected_version=expected_version,
    )

    if outbox_model is None:
        if outbox_binding:
            raise ValidationError("outbox binding requires an outbox row")
        return

    assert outbox_item is not None
    _assert_outbox_binds_to_actual_partition(actual_table, actual_key, outbox_model, outbox_item)
    _validate_declared_bindings(
        "outbox",
        outbox_model,
        outbox_item,
        outbox_binding,
        actual_table,
        actual_key,
        set_values=set_values,
        expected_version=expected_version,
    )


def _assert_outbox_binds_to_actual_partition(
    actual_table: Table[Any],
    actual_key: Mapping[str, Any],
    outbox_model: ModelDefinition[Any],
    outbox_item: Mapping[str, Any],
) -> None:
    """Reject an outbox row that shares the actual model's partition attribute
    but names a different partition. Differently-keyed outbox models are a
    legitimate shape and are left alone."""

    actual_pk = actual_table._model.pk
    outbox_pk = outbox_model.pk
    if actual_pk.attribute_name != outbox_pk.attribute_name:
        return

    expected = actual_table._serialize_attr_value(actual_pk, _key_value(actual_pk, actual_key))
    actual = outbox_item.get(outbox_pk.attribute_name)
    if actual is None:
        raise ValidationError(f"outbox item is missing partition key: {outbox_pk.attribute_name}")
    if expected != actual:
        raise ValidationError("release-state outbox partition does not match the actual row partition")


def _validate_declared_bindings(
    label: str,
    model: ModelDefinition[Any],
    item: Mapping[str, Any],
    bindings: Mapping[str, str] | None,
    actual_table: Table[Any],
    actual_key: Mapping[str, Any],
    *,
    set_values: Mapping[str, Any],
    expected_version: int | None,
) -> None:
    if not bindings:
        return

    for attribute, source in bindings.items():
        attribute_name = str(attribute)
        expected = _resolve_binding_source(
            str(source),
            label=label,
            attribute=attribute_name,
            actual_table=actual_table,
            actual_key=actual_key,
            set_values=set_values,
            expected_version=expected_version,
        )
        if attribute_name not in item:
            raise ValidationError(f"{label} row is missing bound attribute: {attribute_name}")
        if not _binding_values_equal(expected, item[attribute_name]):
            raise ValidationError(
                f'{label} attribute "{attribute_name}" does not match its authorizing transition value'
            )


def _resolve_binding_source(
    source: str,
    *,
    label: str,
    attribute: str,
    actual_table: Table[Any],
    actual_key: Mapping[str, Any],
    set_values: Mapping[str, Any],
    expected_version: int | None,
) -> Any:
    text = source.strip()
    if text == "nextVersion":
        if expected_version is None:
            raise ValidationError(f'{label} binding for "{attribute}": nextVersion requires expected_version')
        return expected_version + 1

    prefix, separator, name = text.partition(":")
    name = name.strip()
    if separator and prefix == "set":
        attr, value = _set_binding_value(actual_table._model, set_values, name)
        if attr is None:
            raise ValidationError(
                f'{label} binding for "{attribute}": set field "{name}" is not part of the transition'
            )
        return actual_table._serialize_attr_value(attr, value)
    if separator and prefix == "actual":
        attr = _actual_binding_attribute(actual_table._model, name)
        if attr is None:
            raise ValidationError(f'{label} binding for "{attribute}": actual field "{name}" does not exist')
        return actual_table._serialize_attr_value(attr, _key_value(attr, actual_key))
    raise ValidationError(f'{label} binding for "{attribute}": unsupported binding source "{source}"')


def _set_binding_value(
    model: ModelDefinition[Any],
    set_values: Mapping[str, Any],
    wanted: str,
) -> tuple[AttributeDefinition | None, Any]:
    by_attribute_name = {attr.attribute_name: attr for attr in model.attributes.values()}
    for field, value in set_values.items():
        name = str(field)
        attr = model.attributes.get(name) or by_attribute_name.get(name)
        if attr is None:
            continue
        if wanted in {attr.python_name, attr.attribute_name}:
            return attr, value
    return None, None


def _actual_binding_attribute(model: ModelDefinition[Any], wanted: str) -> AttributeDefinition | None:
    candidates = [model.pk]
    if model.sk is not None:
        candidates.append(model.sk)
    for attr in candidates:
        if wanted in {attr.python_name, attr.attribute_name}:
            return attr
    return None


def _binding_values_equal(left: Any, right: Any) -> bool:
    # Python equates bools with 0/1; Go and TypeScript do not, so a boolean
    # attribute must never satisfy a numeric binding.
    if isinstance(left, bool) != isinstance(right, bool):
        return False
    if left == right:
        return True

    left_kind = _attribute_value_discriminator(left)
    right_kind = _attribute_value_discriminator(right)
    if left_kind is not None and right_kind is not None:
        # Serialized AttributeValues keep their DynamoDB type. Only the same
        # discriminator may compare, so S never satisfies N.
        if left_kind != right_kind:
            return False
        return _same_discriminator_values_equal(left_kind, left, right)
    if left_kind is not None or right_kind is not None:
        # A serialized AttributeValue may match a plain numeric transition
        # value only when it is N; strings are never parsed as numbers.
        if left_kind != "N" and right_kind != "N":
            return False
        left_number = _exact_number(left)
        right_number = _exact_number(right)
        return left_number is not None and right_number is not None and left_number == right_number

    left_number = _exact_number(left)
    right_number = _exact_number(right)
    return left_number is not None and right_number is not None and left_number == right_number


def _attribute_value_discriminator(value: Any) -> str | None:
    if isinstance(value, Mapping) and len(value) == 1:
        kind = next(iter(value))
        if isinstance(kind, str):
            return kind
    return None


def _same_discriminator_values_equal(kind: str, left: Any, right: Any) -> bool:
    if kind == "N":
        left_number = _exact_number(left)
        right_number = _exact_number(right)
        return left_number is not None and right_number is not None and left_number == right_number
    if kind == "M":
        left_map = left[kind]
        right_map = right[kind]
        if not isinstance(left_map, Mapping) or not isinstance(right_map, Mapping):
            return False
        if set(left_map) != set(right_map):
            return False
        return all(_binding_values_equal(left_map[key], right_map[key]) for key in left_map)
    if kind == "L":
        left_list = left[kind]
        right_list = right[kind]
        if not isinstance(left_list, list) or not isinstance(right_list, list):
            return False
        if len(left_list) != len(right_list):
            return False
        return all(
            _binding_values_equal(left_item, right_item)
            for left_item, right_item in zip(left_list, right_list, strict=True)
        )
    return False


def _exact_number(value: Any) -> Decimal | None:
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, Mapping):
        if _attribute_value_discriminator(value) != "N":
            return None
        inner = value["N"]
        if isinstance(inner, bool):
            return None
        if isinstance(inner, str):
            return _decimal_string(inner)
        return _exact_number(inner)
    if isinstance(value, Decimal):
        return value if value.is_finite() else None
    if isinstance(value, int):
        return Decimal(value)
    if isinstance(value, float):
        return Decimal(value) if math.isfinite(value) else None
    return None


def _decimal_string(value: str) -> Decimal | None:
    try:
        parsed = Decimal(value)
    except (InvalidOperation, ValueError):
        return None
    return parsed if parsed.is_finite() else None


def validate_deploy_authority_metadata(item: Mapping[str, Any]) -> None:
    """Validate deterministic provenance/confidence deploy authority metadata.

    Ambiguous/conflicting or low-confidence evidence is rejected so it cannot be
    persisted as deploy authority. Preserve that evidence as separate immutable
    visibility/event records instead.
    """

    has_provenance = "provenance" in item
    has_confidence = "confidence" in item
    if not has_provenance and not has_confidence:
        return
    if not has_provenance or not has_confidence:
        raise ValidationError("provenance and confidence must be provided together")

    provenance = _mapping_value(item["provenance"], "provenance")
    confidence = _mapping_value(item["confidence"], "confidence")
    _validate_allowed_keys("provenance", provenance, _PROVENANCE_KEYS)
    _validate_allowed_keys("confidence", confidence, _CONFIDENCE_KEYS)
    _validate_provenance_shape(provenance)

    reason, authority = _derive_deploy_authority(provenance)
    _validate_provenance_evidence_alignment(provenance, authority)
    _validate_confidence(confidence, reason)


def _validate_provenance_evidence_alignment(
    provenance: Mapping[str, Any],
    authority: Mapping[str, Any],
) -> None:
    """Require the top-level provenance identity to describe the same artifact.

    Unrelated evidence must not bless a different top-level artifact.
    """

    kind = _required_string(provenance, "kind")
    system = _required_string(provenance, "system")
    ref = _required_string(provenance, "ref")
    authority_digest = authority.get("digest")
    if not isinstance(authority_digest, str):
        authority_digest = ""

    if (
        kind != _required_string(authority, "kind")
        or system != _required_string(authority, "source")
        or ref != _required_string(authority, "ref")
    ):
        raise RejectedDeployAuthorityEvidenceError(
            "provenance identity does not match the deploy authority evidence"
        )

    if "digest" in provenance:
        digest = _evidence_digest(provenance)
        if not digest or digest != authority_digest:
            raise RejectedDeployAuthorityEvidenceError(
                "provenance digest does not match the deploy authority evidence"
            )


def _assert_same_transaction_context(actual_table: Table[Any], event_table: Table[Any]) -> None:
    # Compare the canonical raw client, not the per-Table redaction proxy: two
    # independently constructed redaction-enabled Tables over one raw client must
    # join the same transaction, while genuinely different clients must fail
    # before any SDK submission.
    if actual_table._raw_client is not event_table._raw_client:
        raise ValidationError("release-state transaction requires both tables to share one DynamoDB client")
    if actual_table._table_name != event_table._table_name:
        raise ValidationError("release-state transaction requires both rows to share one DynamoDB table")


def _key_value(attr: AttributeDefinition, values: Mapping[str, Any]) -> Any:
    if attr.python_name in values:
        return values[attr.python_name]
    if attr.attribute_name in values:
        return values[attr.attribute_name]
    raise ValidationError(f"missing key attribute: {attr.attribute_name}")


def _canonical_updates(model: ModelDefinition[Any], values: Mapping[str, Any]) -> dict[str, Any]:
    by_attribute_name = {attr.attribute_name: attr.python_name for attr in model.attributes.values()}
    updates: dict[str, Any] = {}
    for field, value in values.items():
        name = str(field)
        python_name = name if name in model.attributes else by_attribute_name.get(name)
        if python_name is None:
            raise ValidationError(f"unknown field: {name}")
        updates[python_name] = value
    return updates


def _validate_provenance_shape(provenance: Mapping[str, Any]) -> None:
    mode = _required_string(provenance, "mode")
    if mode not in _PROVENANCE_MODES:
        raise ValidationError(f"unsupported provenance.mode: {mode}")
    for key in ("system", "kind", "ref"):
        _required_string(provenance, key)
    for key in ("observed_at", "recorded_at"):
        _validate_rfc3339(key, _required_string(provenance, key))
    for key in ("commit_sha", "import_run_id", "digest"):
        if key in provenance and not isinstance(provenance[key], str):
            raise ValidationError(f"provenance.{key} must be a string")


def _derive_deploy_authority(provenance: Mapping[str, Any]) -> tuple[str, Mapping[str, Any]]:
    evidence = _evidence_values(provenance.get("evidence"))
    if not evidence:
        raise RejectedDeployAuthorityEvidenceError("deploy authority requires evidence")

    signature: str | None = None
    first: Mapping[str, Any] | None = None
    for entry in evidence:
        _validate_allowed_keys("provenance.evidence", entry, _EVIDENCE_KEYS)
        kind = _required_string(entry, "kind")
        source = _required_string(entry, "source")
        ref = _required_string(entry, "ref")
        _validate_rfc3339("evidence.observed_at", _required_string(entry, "observed_at"))

        current_signature = f"{kind}|{source}|{ref}|{_evidence_digest(entry)}"
        if signature is None:
            signature = current_signature
            first = entry
            continue
        if current_signature != signature:
            raise RejectedDeployAuthorityEvidenceError("conflicting deploy authority evidence")

    assert first is not None
    kind = _required_string(first, "kind")
    source = _required_string(first, "source")
    return _authority_reason(kind, source), first


def _evidence_digest(entry: Mapping[str, Any]) -> str:
    if "digest" not in entry:
        return ""
    if not isinstance(entry["digest"], str):
        raise ValidationError("evidence.digest must be a string")
    return entry["digest"]


def _authority_reason(kind: str, source: str) -> str:
    if kind == "operator_command" and source == "release-control-plane":
        return "operator_command_authority"
    if kind == "factory_batch_manifest" and source == "partner-factory":
        return "unique_factory_manifest_match"
    if kind == "codepipeline_execution" and source == "service-ci":
        return "codepipeline_execution_authority"
    if kind == "submodule_pin" and source == "service-ci":
        return "unique_submodule_pin_match"
    raise RejectedDeployAuthorityEvidenceError(f"unsupported deploy authority evidence: {source}/{kind}")


def _validate_confidence(confidence: Mapping[str, Any], expected_reason: str) -> None:
    level = _required_string(confidence, "level")
    if level != "high":
        raise RejectedDeployAuthorityEvidenceError(f"{level} confidence cannot authorize deploy state")
    reasons = _string_list(confidence.get("reasons"))
    if len(reasons) != 1 or reasons[0] != expected_reason:
        raise RejectedDeployAuthorityEvidenceError("confidence reasons do not match deterministic authority")


def _validate_allowed_keys(label: str, values: Mapping[str, Any], allowed: set[str]) -> None:
    for key in values:
        if key not in allowed:
            raise ValidationError(f"unsupported {label} key: {key}")


def _required_string(values: Mapping[str, Any], key: str) -> str:
    value = values.get(key)
    if not isinstance(value, str) or not value:
        raise ValidationError(f"{key} must be a non-empty string")
    return value


def _validate_rfc3339(label: str, value: str) -> None:
    if not _RFC3339_RE.match(value):
        raise ValidationError(f"{label} must be RFC3339")
    try:
        datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as err:
        raise ValidationError(f"{label} must be RFC3339") from err


def _mapping_value(value: Any, label: str) -> Mapping[str, Any]:
    if not isinstance(value, Mapping):
        raise ValidationError(f"{label} must be an object")
    return value


def _evidence_values(value: Any) -> list[Mapping[str, Any]]:
    if not isinstance(value, list):
        raise ValidationError("provenance.evidence must be an array")
    return [_mapping_value(entry, "provenance.evidence entry") for entry in value]


def _string_list(value: Any) -> list[str]:
    if not isinstance(value, list):
        raise ValidationError("confidence.reasons must be a string array")
    out: list[str] = []
    for entry in value:
        if not isinstance(entry, str) or not entry:
            raise ValidationError("confidence.reasons must contain strings")
        out.append(entry)
    return out


def _resolve_attribute(
    model: ModelDefinition[Any],
    name: str,
    *,
    role: str | None = None,
) -> AttributeDefinition:
    attr = model.attributes.get(name)
    if attr is None:
        attr = next(
            (candidate for candidate in model.attributes.values() if candidate.attribute_name == name), None
        )
    if attr is None and role is not None:
        attr = next((candidate for candidate in model.attributes.values() if role in candidate.roles), None)
    if attr is None:
        raise ValidationError(f"unknown field: {name}")
    return attr


def _apply_create_condition(model: ModelDefinition[Any], request: dict[str, Any]) -> None:
    names = dict(request.get("ExpressionAttributeNames") or {})
    placeholder = _pk_placeholder(names, model.pk.attribute_name)
    names[placeholder] = model.pk.attribute_name

    condition = f"attribute_not_exists({placeholder})"
    existing = request.get("ConditionExpression")
    if existing:
        request["ConditionExpression"] = f"({existing}) AND {condition}"
    else:
        request["ConditionExpression"] = condition
    request["ExpressionAttributeNames"] = names


def _pk_placeholder(names: Mapping[str, str], pk_attribute: str) -> str:
    if names.get("#pk") in {None, pk_attribute}:
        return "#pk"
    index = 1
    while f"#pk{index}" in names:
        index += 1
    return f"#pk{index}"
