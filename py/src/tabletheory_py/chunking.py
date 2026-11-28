"""Sequence chunking shared by the batch and transaction writer paths.

DynamoDB caps a batch write at 25 items and a batch get at 100 keys, so both
writer paths split their input the same way. Keeping the helper here rather than
in ``table.py`` keeps the request-shaping module inside its size budget.
"""

from __future__ import annotations

from collections.abc import Sequence


def chunked[T](items: Sequence[T], size: int) -> Sequence[Sequence[T]]:
    if size <= 0:
        raise ValueError("size must be > 0")
    return [items[i : i + size] for i in range(0, len(items), size)]
