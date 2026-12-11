from __future__ import annotations

import base64
import json
import os
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from typing import Any, cast

from boto3.dynamodb.types import Binary
from botocore.exceptions import ClientError
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from .errors import AwsError, InvalidEncryptedEnvelopeError, ValidationError


@dataclass(frozen=True)
class RecordBinding:
    """Identity of the stored row an encrypted envelope belongs to.

    ``partition_key`` and ``sort_key`` are boto3 AttributeValue maps such as
    ``{"S": "..."}``. Envelope v2 authenticates this binding in the AES-GCM
    additional data, so an envelope copied onto another record or table fails
    to decrypt.
    """

    table: str
    partition_key: Any
    sort_key: Any | None = None

    def __post_init__(self) -> None:
        if isinstance(self.table, str):
            object.__setattr__(self, "table", self.table.strip())

    def valid(self) -> bool:
        return bool(self.table) and self.partition_key is not None


def canonical_key_value(av: Any) -> str:
    """Encode a key attribute value unambiguously for the v2 AAD contract.

    S and N keep their stored text; B is standard base64. The type prefix
    keeps a string key from colliding with a numeric key of the same text.
    Unsupported key types fail closed rather than canonicalizing to an empty
    value.
    """

    kind, value = _ensure_single_key_map(av, context="record binding")
    if kind == "S":
        if not isinstance(value, str):
            raise InvalidEncryptedEnvelopeError("record binding: S must be a string")
        return f"S:{value}"
    if kind == "N":
        if not isinstance(value, str):
            raise InvalidEncryptedEnvelopeError("record binding: N must be a string")
        return f"N:{value}"
    if kind == "B":
        if isinstance(value, (bytes, bytearray)):
            payload = bytes(value)
        elif isinstance(value, Binary):
            payload = bytes(cast(Any, value))
        else:
            raise InvalidEncryptedEnvelopeError("record binding: B must be bytes")
        return f"B:{base64.b64encode(payload).decode('ascii')}"
    raise InvalidEncryptedEnvelopeError(f"record binding: unsupported key attribute value type: {kind}")


def _length_prefixed(name: str, value: str) -> str:
    """Length-prefix an AAD component with its UTF-8 byte length.

    Length framing keeps a delimiter inside a table, attribute, or key value
    from making two distinct record identities produce the same AAD.
    """

    return f"|{name}={len(value.encode('utf-8'))}:{value}"


def build_aad(attr_name: str, binding: RecordBinding | None = None) -> bytes:
    """Return the AES-GCM additional authenticated data for an envelope.

    The v2 format is a cross-runtime contract: Go, TypeScript, and Python must
    produce exactly this string so envelopes stay readable across runtimes.
    """

    if binding is None:
        return f"theorydb:encrypted:v1|attr={attr_name}".encode()

    return (
        "theorydb:encrypted:v2"
        + _length_prefixed("attr", attr_name)
        + _length_prefixed("table", binding.table)
        + _length_prefixed("pk", canonical_key_value(binding.partition_key))
        + (
            _length_prefixed("sk", canonical_key_value(binding.sort_key))
            if binding.sort_key is not None
            else ""
        )
    ).encode()


def _ensure_single_key_map(value: Any, *, context: str) -> tuple[str, Any]:
    if not isinstance(value, dict) or len(value) != 1:
        raise ValidationError(f"{context}: attribute value must be a single-key map")
    (key, inner), *_ = value.items()
    return str(key), inner


def marshal_attribute_value_json(av: Any) -> dict[str, Any]:
    kind, value = _ensure_single_key_map(av, context="marshal")

    if kind == "S":
        if not isinstance(value, str):
            raise ValidationError("marshal: S must be a string")
        return {"t": "S", "s": value}
    if kind == "N":
        if not isinstance(value, str):
            raise ValidationError("marshal: N must be a string")
        return {"t": "N", "n": value}
    if kind == "B":
        if not isinstance(value, (bytes, bytearray)):
            raise ValidationError("marshal: B must be bytes")
        return {"t": "B", "b": base64.b64encode(bytes(value)).decode("ascii")}
    if kind == "BOOL":
        if not isinstance(value, bool):
            raise ValidationError("marshal: BOOL must be bool")
        return {"t": "BOOL", "bool": value}
    if kind == "NULL":
        if value is not True:
            raise ValidationError("marshal: NULL must be true")
        return {"t": "NULL", "null": True}

    if kind == "SS":
        if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
            raise ValidationError("marshal: SS must be list[str]")
        return {"t": "SS", "ss": value}
    if kind == "NS":
        if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
            raise ValidationError("marshal: NS must be list[str]")
        return {"t": "NS", "ns": value}
    if kind == "BS":
        if not isinstance(value, list) or not all(isinstance(v, (bytes, bytearray)) for v in value):
            raise ValidationError("marshal: BS must be list[bytes]")
        return {
            "t": "BS",
            "bs": [base64.b64encode(bytes(v)).decode("ascii") for v in value],
        }

    if kind == "L":
        if not isinstance(value, list):
            raise ValidationError("marshal: L must be list")
        return {"t": "L", "l": [marshal_attribute_value_json(v) for v in value]}
    if kind == "M":
        if not isinstance(value, dict):
            raise ValidationError("marshal: M must be map")
        return {
            "t": "M",
            "m": {k: marshal_attribute_value_json(value[k]) for k in sorted(value.keys())},
        }

    raise ValidationError(f"marshal: unsupported attribute value type: {kind}")


def unmarshal_attribute_value_json(enc: Any) -> dict[str, Any]:
    if not isinstance(enc, dict) or "t" not in enc:
        raise ValidationError("unmarshal: encoded attribute value must be a map with t")

    kind = enc.get("t")
    if kind == "S":
        value = enc.get("s")
        if not isinstance(value, str):
            raise ValidationError("unmarshal: S must be a string")
        return {"S": value}
    if kind == "N":
        value = enc.get("n")
        if not isinstance(value, str):
            raise ValidationError("unmarshal: N must be a string")
        return {"N": value}
    if kind == "B":
        value = enc.get("b")
        if not isinstance(value, str):
            raise ValidationError("unmarshal: B must be base64 string")
        try:
            return {"B": base64.b64decode(value)}
        except Exception as err:
            raise ValidationError("unmarshal: invalid base64 in B") from err
    if kind == "BOOL":
        value = enc.get("bool")
        if not isinstance(value, bool):
            raise ValidationError("unmarshal: BOOL must be bool")
        return {"BOOL": value}
    if kind == "NULL":
        value = enc.get("null")
        if value is not True:
            raise ValidationError("unmarshal: NULL must be true")
        return {"NULL": True}

    if kind == "SS":
        value = enc.get("ss")
        if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
            raise ValidationError("unmarshal: SS must be list[str]")
        return {"SS": value}
    if kind == "NS":
        value = enc.get("ns")
        if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
            raise ValidationError("unmarshal: NS must be list[str]")
        return {"NS": value}
    if kind == "BS":
        value = enc.get("bs")
        if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
            raise ValidationError("unmarshal: BS must be list[str]")
        try:
            return {"BS": [base64.b64decode(v) for v in value]}
        except Exception as err:
            raise ValidationError("unmarshal: invalid base64 in BS") from err

    if kind == "L":
        value = enc.get("l")
        if not isinstance(value, list):
            raise ValidationError("unmarshal: L must be list")
        return {"L": [unmarshal_attribute_value_json(v) for v in value]}
    if kind == "M":
        value = enc.get("m")
        if not isinstance(value, dict):
            raise ValidationError("unmarshal: M must be map")
        return {"M": {k: unmarshal_attribute_value_json(value[k]) for k in sorted(value.keys())}}

    raise ValidationError(f"unmarshal: unsupported encoded attribute value type: {kind}")


_KMS_ENCRYPTION_CONTEXT_AAD_KEY = "theorydb:encryption:aad"

# The AES-GCM nonce length every envelope carries. A nonce of any other length
# cannot be opened, so it is refused while parsing the envelope instead of after a
# KMS Decrypt call.
_AEAD_NONCE_BYTES = 12


def _kms_encryption_context(aad: bytes, version: int) -> dict[str, str] | None:
    """Bind the AAD into the wrapped data key for v2 envelopes.

    KMS authenticates the context on decrypt, so a data key wrapped for one
    record cannot be unwrapped for another even before AES-GCM runs. v1
    envelopes carry no context so existing data stays readable.
    """

    if version != 2:
        return None
    return {_KMS_ENCRYPTION_CONTEXT_AAD_KEY: aad.decode("utf-8")}


def encrypt_attribute_value(
    av: Any,
    *,
    attr_name: str,
    kms_key_arn: str,
    kms_client: Any,
    rand_bytes: Callable[[int], bytes] = os.urandom,
    binding: RecordBinding | None = None,
) -> dict[str, Any]:
    if binding is not None and not binding.valid():
        raise InvalidEncryptedEnvelopeError(
            "encrypted envelope record binding requires a table name and partition key"
        )

    version = 2 if binding is not None else 1
    aad = build_aad(attr_name, binding)
    generate_kwargs: dict[str, Any] = {"KeyId": kms_key_arn, "KeySpec": "AES_256"}
    encryption_context = _kms_encryption_context(aad, version)
    if encryption_context is not None:
        generate_kwargs["EncryptionContext"] = encryption_context

    try:
        data_key = kms_client.generate_data_key(**generate_kwargs)
        dek = data_key["Plaintext"]
        edk = data_key["CiphertextBlob"]
    except ClientError as err:
        code = str(err.response.get("Error", {}).get("Code", ""))
        message = str(err.response.get("Error", {}).get("Message", ""))
        raise AwsError(code=code or "KMSGenerateDataKeyError", message=message or str(err)) from err

    if not isinstance(dek, (bytes, bytearray)) or not isinstance(edk, (bytes, bytearray)):
        raise InvalidEncryptedEnvelopeError("kms GenerateDataKey returned invalid key types")

    plaintext = json.dumps(
        marshal_attribute_value_json(av),
        separators=(",", ":"),
        ensure_ascii=False,
    ).encode("utf-8")
    nonce = rand_bytes(12)
    ct = AESGCM(bytes(dek)).encrypt(nonce, plaintext, aad)

    return {"v": version, "edk": bytes(edk), "nonce": nonce, "ct": ct}


def decrypt_attribute_value(
    envelope: Mapping[str, Any],
    *,
    attr_name: str,
    kms_key_arn: str,
    kms_client: Any,
    binding: RecordBinding | None = None,
) -> dict[str, Any]:
    version = envelope.get("v")
    if version is None:
        raise InvalidEncryptedEnvelopeError("encrypted envelope is missing v")
    try:
        version_int = int(version)
    except Exception as err:
        raise InvalidEncryptedEnvelopeError("encrypted envelope is missing v") from err
    if version_int not in (1, 2):
        raise InvalidEncryptedEnvelopeError(f"unsupported encrypted envelope version: {version_int}")

    if version_int == 2:
        if binding is None or not binding.valid():
            raise InvalidEncryptedEnvelopeError("encrypted envelope v2 requires the record binding")
        aad = build_aad(attr_name, binding)
    else:
        # v1 authenticates only the attribute name; the binding is irrelevant.
        aad = build_aad(attr_name)

    def _as_bytes(value: Any, *, field: str) -> bytes:
        if isinstance(value, (bytes, bytearray)):
            return bytes(value)
        if isinstance(value, Binary):
            return bytes(cast(Any, value))
        raise InvalidEncryptedEnvelopeError(f"encrypted envelope field is not bytes: {field}")

    edk = _as_bytes(envelope.get("edk"), field="edk")
    nonce = _as_bytes(envelope.get("nonce"), field="nonce")
    ct = _as_bytes(envelope.get("ct"), field="ct")

    # The AEAD is opened with this nonce, so a length other than the AEAD nonce
    # size is not decryptable at all. Go and TypeScript both refuse it before any
    # key operation; without the check this runtime paid for a KMS Decrypt call and
    # then reported a generic decrypt failure, so a corrupted nonce was both a
    # wasted key operation and a less specific error (scan row 18, Python parity).
    if len(nonce) != _AEAD_NONCE_BYTES:
        raise InvalidEncryptedEnvelopeError(
            f"encrypted envelope field has an invalid length: nonce ({len(nonce)})"
        )

    decrypt_kwargs: dict[str, Any] = {"CiphertextBlob": edk, "KeyId": kms_key_arn}
    encryption_context = _kms_encryption_context(aad, version_int)
    if encryption_context is not None:
        decrypt_kwargs["EncryptionContext"] = encryption_context

    try:
        resp = kms_client.decrypt(**decrypt_kwargs)
        dek = resp["Plaintext"]
    except ClientError as err:
        code = str(err.response.get("Error", {}).get("Code", ""))
        message = str(err.response.get("Error", {}).get("Message", ""))
        raise AwsError(code=code or "KMSDecryptError", message=message or str(err)) from err

    if not isinstance(dek, (bytes, bytearray)):
        raise InvalidEncryptedEnvelopeError("kms Decrypt returned invalid key types")

    try:
        plaintext = AESGCM(bytes(dek)).decrypt(nonce, ct, aad)
    except Exception as err:
        raise InvalidEncryptedEnvelopeError("failed to decrypt encrypted envelope") from err

    try:
        enc = json.loads(plaintext.decode("utf-8"))
    except Exception as err:
        raise InvalidEncryptedEnvelopeError("failed to parse decrypted attribute payload") from err

    return unmarshal_attribute_value_json(enc)
