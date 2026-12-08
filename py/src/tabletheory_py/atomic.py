"""Atomic per-item primitives: a sequence counter and a monotonic floor.

Every product that keeps a per-partition sequence or a "how far retention has
passed this partition" marker was writing its own ``ADD 1`` and its own
conditional ``SET``. Both are one ``UpdateItem`` with an operator that is silent
when it is wrong: a lost increment, or a floor that moves backwards because the
condition was written the wrong way round.

The two primitives below exist so no product re-derives them. They reach
:class:`~.table.Table` through this mixin, which keeps ``table.py`` inside its
size budget while leaving the calls as ordinary table methods.

Go and TypeScript ship the same semantics — ``tabletheory.Increment`` /
``core.AtomicCounter`` and ``TheorydbClient.increment`` — and
``contract-tests/serialization/atomic-primitives.yml`` pins all three runtimes
against one table of facts.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from botocore.exceptions import ClientError

from .aws_errors import map_client_error as _map_client_error
from .errors import ConditionFailedError, ValidationError
from .write_policy import assert_mutable_write_policy, assert_protected_fields_can_mutate

_ATTRIBUTE_REF = "#atomic_attribute"
_OPERAND_REF = ":atomic_operand"


@dataclass(frozen=True)
class AdvanceResult:
    """The outcome of one :meth:`AtomicPrimitives.advance` call.

    ``advanced`` is False when the attribute already held a value at least as
    high as the proposed one. That is a report, not a failure: a retention floor
    can be advanced from any number of concurrent writers and never moves
    backwards.
    """

    advanced: bool
    value: int


class AtomicPrimitives:
    """Mixin that adds the two atomic primitives to :class:`~.table.Table`."""

    def _atomic_attribute(self: Any, attribute: str) -> Any:
        """Resolve and validate the attribute one primitive operates on.

        The attribute is validated against the model before the request is
        built, so a typo is an error instead of a new attribute silently
        appearing in the item, and an attribute the primitive must never rewrite
        — a key, the optimistic-lock version, a managed lifecycle timestamp, the
        TTL or an encrypted field — is refused rather than corrupted.
        """
        attributes = self._model.attributes
        attr_def = attributes.get(attribute)
        if attr_def is None:
            for candidate in attributes.values():
                if candidate.attribute_name == attribute:
                    attr_def = candidate
                    break
        if attr_def is None:
            raise ValidationError(f"unknown attribute for table {self._table_name}: {attribute}")

        roles = attr_def.roles
        if "pk" in roles or "sk" in roles:
            raise ValidationError(f"{attribute} is part of the primary key")
        if "version" in roles:
            raise ValidationError(f"{attribute} is the optimistic-lock version field")
        if "created_at" in roles or "updated_at" in roles:
            raise ValidationError(f"{attribute} is a managed lifecycle timestamp")
        if "ttl" in roles:
            raise ValidationError(f"{attribute} is the TTL attribute")
        if attr_def.encrypted:
            raise ValidationError(f"{attribute} is an encrypted field")

        storage_type = self._attribute_storage_type(attr_def)
        if storage_type != "N" or attr_def.set:
            raise ValidationError(f"{attribute} must be a numeric attribute, found {storage_type}")

        # The primitives are generic high-level write APIs, so the model's
        # declared mutation policy applies to them exactly as it applies to the
        # query, transaction and batch writers: a ``write_once`` model may be
        # created but not mutated, and a protected attribute never changes
        # through a generic mutation. Reading the policy here is what stops a
        # counter increment from being the narrowest bypass of it.
        assert_mutable_write_policy(self._model, f"atomic write to {attr_def.attribute_name}")
        assert_protected_fields_can_mutate(self._model, (attr_def.attribute_name,))
        return attr_def

    def _atomic_request(self: Any, pk: Any, sk: Any | None, attribute: str) -> tuple[Any, dict[str, Any]]:
        attr_def = self._atomic_attribute(attribute)
        return attr_def, self._to_key(pk, sk)

    def increment(self: Any, pk: Any, sk: Any | None, attribute: str, *, by: int = 1) -> int:
        """Atomically add ``by`` to ``attribute`` and return the new value.

        The whole addition is one ``UpdateItem`` with ``ADD`` and
        ``ReturnValues: UPDATED_NEW``, so there is no read-modify-write and
        concurrent increments cannot lose each other. An absent attribute is a
        counter at zero, so the first increment of a fresh item yields ``by``;
        the item need not exist.
        """
        attr_def, key = self._atomic_request(pk, sk, attribute)
        try:
            response = self._client.update_item(
                TableName=self._table_name,
                Key=key,
                UpdateExpression=f"ADD {_ATTRIBUTE_REF} {_OPERAND_REF}",
                ExpressionAttributeNames={_ATTRIBUTE_REF: attr_def.attribute_name},
                ExpressionAttributeValues={_OPERAND_REF: self._serialize_attr_value(attr_def, by)},
                ReturnValues="UPDATED_NEW",
            )
        except ClientError as err:
            raise _map_client_error(err) from err
        written: int = self._atomic_number(response.get("Attributes"), attr_def.attribute_name)
        return written

    def advance(self: Any, pk: Any, sk: Any | None, attribute: str, value: int) -> AdvanceResult:
        """Move ``attribute`` to ``value`` only when that moves it forward.

        The write is conditional on the attribute being absent or smaller, so a
        concurrent writer that already moved the floor further makes this call a
        no-op instead of a regression. A no-op returns
        ``AdvanceResult(advanced=False, value=<held>)``; it never raises. The
        held value comes from a read after the condition failed — that read only
        reports, because DynamoDB already made the decision atomically.
        """
        attr_def, key = self._atomic_request(pk, sk, attribute)
        try:
            response = self._client.update_item(
                TableName=self._table_name,
                Key=key,
                UpdateExpression=f"SET {_ATTRIBUTE_REF} = {_OPERAND_REF}",
                ConditionExpression=(
                    f"attribute_not_exists({_ATTRIBUTE_REF}) OR {_ATTRIBUTE_REF} < {_OPERAND_REF}"
                ),
                ExpressionAttributeNames={_ATTRIBUTE_REF: attr_def.attribute_name},
                ExpressionAttributeValues={_OPERAND_REF: self._serialize_attr_value(attr_def, value)},
                ReturnValues="UPDATED_NEW",
            )
        except ClientError as err:
            # The condition failing is how a no-op is reported. Anything else
            # stays an error, so a real fault is never mistaken for a lost race.
            mapped = _map_client_error(err)
            if not isinstance(mapped, ConditionFailedError):
                raise mapped from err
        else:
            advanced = self._atomic_number(response.get("Attributes"), attr_def.attribute_name)
            return AdvanceResult(advanced=True, value=advanced)

        try:
            held = self._client.get_item(
                TableName=self._table_name,
                Key=key,
                ConsistentRead=True,
                ProjectionExpression=_ATTRIBUTE_REF,
                ExpressionAttributeNames={_ATTRIBUTE_REF: attr_def.attribute_name},
            )
        except ClientError as err:
            raise _map_client_error(err) from err
        return AdvanceResult(
            advanced=False,
            value=self._atomic_number(held.get("Item"), attr_def.attribute_name),
        )

    def _atomic_number(self: Any, attributes: dict[str, Any] | None, attribute: str) -> int:
        """Read the numeric attribute out of an ``UpdateItem`` or ``GetItem`` result."""
        if not attributes:
            return 0
        raw = attributes.get(attribute)
        if raw is None:
            return 0
        try:
            return int(self._deserializer.deserialize(raw))
        except (TypeError, ValueError) as err:
            raise ValidationError(f"attribute {attribute} is not an integer: {raw!r}") from err
